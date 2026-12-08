// [custom:remote-agents]
// Client adapter for ds-harness-remote's Codex App Server domain (`codex.app.*`)
// and Codex workspace file bridge (`harness.remote.call` with `codex:<threadId>`).

import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:dsh_remote/dsh_remote.dart';

import 'remote_agent_history_parser.dart';
import 'remote_agent_models.dart';
import 'remote_agent_upload.dart';
import 'remote_agent_uuid.dart';

const int _codexTransferChunkBytes = 512 * 1024;
const int _codexMaxTransferBytes = 288 * 1024 * 1024;
const int _codexFileBytesWindow = 512 * 1024;

/// Active subscription to a Codex thread's live frame stream.
class CodexStreamHandle {
  CodexStreamHandle({required this.streamId, required this.onClose});

  final String streamId;
  final Future<void> Function() onClose;
  bool _closed = false;

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await onClose();
  }
}

/// Paginated history load result for Codex.
class CodexHistoryResult {
  const CodexHistoryResult({
    this.conversation,
    this.entries = const [],
    this.activeTurnId,
    this.hasMore = false,
    this.oldestSeq,
    this.model,
    this.reasoningEffort,
    this.permissionPreset,
  });

  final RemoteAgentConversation? conversation;
  final List<RemoteChatEntry> entries;
  final String? activeTurnId;
  final bool hasMore;
  final int? oldestSeq;
  final String? model;
  final String? reasoningEffort;
  final String? permissionPreset;
}

/// Speaks `codex.app.*` RPCs, stream events, and `workspaceFiles/*` over [RemoteRpcClient].
class CodexRemoteAdapter {
  CodexRemoteAdapter(this.rpc, {String Function()? uuidGenerator})
    : _uuid = uuidGenerator ?? generateRemoteUuidV4;

  final RemoteRpcClient rpc;
  final String Function() _uuid;
  bool _previewSupported = true;

  Future<Object?> call(
    String method,
    Map<String, Object?> params, {
    bool useTransfer = false,
    Duration timeout = const Duration(seconds: 60),
  }) async {
    final envelope = <String, Object?>{'method': method, 'params': params};
    if (!useTransfer) {
      try {
        return await rpc.call('codex.app.call', envelope, timeout: timeout);
      } on RemoteRpcException catch (e) {
        if (e.code != 'RESPONSE_TOO_LARGE' && e.code != 'FRAME_TOO_LARGE') rethrow;
      }
    }
    return _callTransferred(envelope, timeout: timeout);
  }

  Future<Object?> _callTransferred(Map<String, Object?> envelope, {required Duration timeout}) async {
    final encoded = Uint8List.fromList(utf8.encode(jsonEncode(envelope)));
    if (encoded.isEmpty || encoded.length > _codexMaxTransferBytes) {
      throw const RemoteRpcException('INVALID_MESSAGE', 'Codex request exceeds transfer limit.', isLocal: true);
    }
    // ds-harness-remote validates `transferId` with `z.string().uuid()`.
    final transferId = _uuid();
    final totalChunks = (encoded.length + _codexTransferChunkBytes - 1) ~/ _codexTransferChunkBytes;
    var opened = false;
    try {
      await rpc.call(
        'codex.app.transfer.open',
        {'transferId': transferId, 'totalBytes': encoded.length, 'totalChunks': totalChunks},
        timeout: timeout,
      );
      opened = true;
      for (var i = 0; i < totalChunks; i++) {
        final start = i * _codexTransferChunkBytes;
        final end = min(start + _codexTransferChunkBytes, encoded.length);
        await rpc.call(
          'codex.app.transfer.chunk',
          {'transferId': transferId, 'index': i, 'data': base64Encode(encoded.sublist(start, end))},
          timeout: timeout,
        );
      }
      final committed = await rpc.call('codex.app.transfer.commit', {'transferId': transferId}, timeout: timeout);
      if (committed is! Map) {
        throw const RemoteRpcException('INVALID_RESPONSE', 'Invalid Codex transfer commit response.', isLocal: true);
      }
      if (committed['kind'] == 'inline') {
        return committed['response'];
      }
      final totalBytes = (committed['totalBytes'] as num?)?.toInt() ?? 0;
      final responseChunks = (committed['totalChunks'] as num?)?.toInt() ?? 0;
      if (totalBytes <= 0 || totalBytes > _codexMaxTransferBytes || responseChunks <= 0) {
        throw const RemoteRpcException('INVALID_RESPONSE', 'Invalid Codex transfer descriptor.', isLocal: true);
      }
      final builder = BytesBuilder(copy: false);
      for (var i = 0; i < responseChunks; i++) {
        final part = await rpc.call(
          'codex.app.transfer.read',
          {'transferId': transferId, 'index': i},
          timeout: timeout,
        );
        if (part is! Map || part['data'] is! String) {
          throw const RemoteRpcException('INVALID_RESPONSE', 'Invalid Codex transfer chunk.', isLocal: true);
        }
        builder.add(base64Decode(part['data'] as String));
      }
      return jsonDecode(utf8.decode(builder.takeBytes()));
    } finally {
      if (opened && !rpc.isClosed) {
        unawaited(
          rpc
              .call('codex.app.transfer.close', {'transferId': transferId}, timeout: const Duration(seconds: 10))
              .then((_) {}, onError: (Object _) {}),
        );
      }
    }
  }

  /// Loads Codex workspaces (`project/list` + thread cwds) and conversations (`thread/list`) in parallel.
  Future<({List<RemoteAgentWorkspace> workspaces, List<RemoteAgentConversation> conversations})> loadCatalog() async {
    final workspacesByKey = <String, RemoteAgentWorkspace>{};

    final projectsFuture = call('project/list', const {}).catchError((Object _) => null);
    final threadsFuture = call('thread/list', const {'limit': 100});

    final results = await Future.wait<Object?>([projectsFuture, threadsFuture]);
    final projRes = results[0];
    final threadsRes = results[1];

    final rawProjects = projRes is Map
        ? (projRes['data'] ?? projRes['projects'] ?? projRes['items'])
        : (projRes is List ? projRes : null);
    if (rawProjects is List) {
      for (final item in rawProjects) {
        if (item is! Map) continue;
        final path = _extractProjectPath(item);
        if (path == null || path.isEmpty) continue;
        final key = _normPath(path);
        workspacesByKey[key] = RemoteAgentWorkspace(
          path: path,
          name: _str(item['name']) ?? remoteWorkspaceBasename(path),
          updatedAtMs: _ts(item['updatedAt']),
        );
      }
    }

    final conversations = <RemoteAgentConversation>[];
    final rawThreads = threadsRes is Map ? threadsRes['data'] : null;
    if (rawThreads is List) {
      for (final raw in rawThreads) {
        if (raw is! Map) continue;
        final conv = parseThread(raw);
        if (conv == null) continue;
        conversations.add(conv);
        final cwd = conv.cwd;
        if (cwd != null && cwd.isNotEmpty) {
          final key = _normPath(cwd);
          final existing = workspacesByKey[key];
          if (existing == null) {
            workspacesByKey[key] = RemoteAgentWorkspace(
              path: cwd,
              name: remoteWorkspaceBasename(cwd),
              updatedAtMs: conv.updatedAtMs,
            );
          } else if (conv.updatedAtMs > existing.updatedAtMs) {
            workspacesByKey[key] = RemoteAgentWorkspace(
              path: existing.path,
              name: existing.name,
              updatedAtMs: conv.updatedAtMs,
            );
          }
        }
      }
    }

    conversations.sort((a, b) => b.updatedAtMs.compareTo(a.updatedAtMs));
    final workspaces = workspacesByKey.values.toList()..sort((a, b) => b.updatedAtMs.compareTo(a.updatedAtMs));
    return (workspaces: workspaces, conversations: conversations);
  }

  /// Loads paginated message history via 1-RTT `dsh/sessionHistory` with `previewHistory: true`,
  /// falling back to transfer or legacy `thread/read` only if required.
  Future<CodexHistoryResult> loadHistory(
    String threadId, {
    int? beforeSeq,
    int maxMessages = 30,
  }) async {
    final params = <String, Object?>{
      'threadId': threadId,
      'maxMessages': maxMessages,
      'beforeSeq': ?beforeSeq,
    };

    Object? result;
    var usedSessionHistory = true;
    try {
      if (_previewSupported) {
        try {
          result = await rpc.call(
            'codex.app.call',
            {'method': 'dsh/sessionHistory', 'params': params, 'previewHistory': true},
            timeout: const Duration(seconds: 60),
          );
        } on RemoteRpcException catch (e) {
          if (e.code == 'INVALID_MESSAGE') {
            _previewSupported = false;
            result = await call('dsh/sessionHistory', params);
          } else if (e.code == 'RESPONSE_TOO_LARGE' || e.code == 'FRAME_TOO_LARGE') {
            result = await call('dsh/sessionHistory', params, useTransfer: true);
          } else {
            rethrow;
          }
        }
      } else {
        result = await call('dsh/sessionHistory', params);
      }
    } on RemoteRpcException catch (e) {
      if (e.code == 'CODEX_UPSTREAM_ERROR' || e.code == 'CODEX_THREAD_UNMATERIALIZED') {
        return const CodexHistoryResult();
      }
      if (e.code == 'METHOD_NOT_ALLOWED' && beforeSeq == null) {
        usedSessionHistory = false;
        result = await _loadLegacyThreadRead(threadId);
      } else {
        rethrow;
      }
    }

    if (!usedSessionHistory) {
      if (result is! Map || result['thread'] is! Map) return const CodexHistoryResult();
      final legacy = parseThreadHistory(threadId, result['thread'] as Map);
      return CodexHistoryResult(
        conversation: legacy.conversation,
        entries: legacy.entries,
        activeTurnId: legacy.activeTurnId,
        model: legacy.conversation?.model,
      );
    }

    if (result is! Map) return const CodexHistoryResult();
    return parseSessionHistoryPage(threadId, result);
  }

  Future<Object?> _loadLegacyThreadRead(String threadId) async {
    try {
      return await call('thread/read', {'threadId': threadId, 'includeTurns': true}, useTransfer: true);
    } on RemoteRpcException catch (e) {
      if (e.code == 'CODEX_UPSTREAM_ERROR' || e.code == 'CODEX_THREAD_UNMATERIALIZED') {
        return null;
      }
      rethrow;
    }
  }

  /// Parses a Codex `dsh/sessionHistory` page response.
  static CodexHistoryResult parseSessionHistoryPage(String threadId, Map result) {
    final header = result['header'] is Map ? (result['header'] as Map) : const <Object?, Object?>{};
    final records = result['records'] is List ? (result['records'] as List) : const <Object?>[];
    final parsed = projectWrappedHistoryEvents('codex:$threadId', records);
    return CodexHistoryResult(
      entries: parsed.entries,
      activeTurnId: _str(result['activeTurnId']),
      hasMore: result['hasMore'] == true,
      oldestSeq: parsed.oldestSeq,
      model: _str(header['model']),
      reasoningEffort: _str(header['reasoningEffort']),
      permissionPreset: _str(result['permissionPreset']),
    );
  }

  /// Expands a preview-collapsed Codex tool output via `dsh/historyDetail`.
  Future<String?> loadHistoryDetail(String threadId, String detailId) async {
    final result = await call('dsh/historyDetail', {'threadId': threadId, 'detailId': detailId});
    if (result is! Map) return null;
    final parsed = projectWrappedHistoryEvents('codex:$threadId:detail', [result]);
    for (final entry in parsed.entries) {
      for (final tool in entry.tools) {
        if (tool.output != null && tool.output!.isNotEmpty) return tool.output;
      }
      if (entry.text.isNotEmpty) return entry.text;
    }
    // Direct fallback: unwrap `event.data.message.content` text blocks.
    final ev = result['event'] is Map ? (result['event'] as Map) : result;
    final data = ev['data'] is Map ? (ev['data'] as Map) : ev;
    final msg = data['message'] is Map ? (data['message'] as Map) : data;
    final content = msg['content'];
    if (content is List) {
      final buf = StringBuffer();
      for (final block in content) {
        if (block is Map) {
          final inner = block['content'];
          if (inner is List) {
            for (final sub in inner) {
              if (sub is Map && sub['text'] is String) {
                if (buf.isNotEmpty) buf.writeln();
                buf.write(sub['text'] as String);
              }
            }
          } else if (block['text'] is String) {
            if (buf.isNotEmpty) buf.writeln();
            buf.write(block['text'] as String);
          }
        }
      }
      if (buf.isNotEmpty) return buf.toString();
    }
    return null;
  }

  /// Lists models and supported reasoning efforts from Codex App Server (`model/list`).
  Future<List<RemoteModelOption>> listModels() async {
    final res = await call('model/list', const {});
    final rawList = res is Map ? (res['data'] ?? res['models']) : (res is List ? res : null);
    if (rawList is! List) return const [];
    final models = <RemoteModelOption>[];
    for (final raw in rawList) {
      if (raw is! Map) continue;
      if (raw['hidden'] == true) continue;
      final id = _str(raw['model']) ?? _str(raw['id']);
      if (id == null || id.isEmpty) continue;
      final name = _str(raw['displayName']) ?? _str(raw['name']) ?? id;
      final desc = _str(raw['description']);
      final isDefault = raw['isDefault'] == true;
      final defaultEffort = _str(raw['defaultReasoningEffort']);
      final efforts = <RemoteEffortOption>[];
      final rawEfforts = raw['supportedReasoningEfforts'];
      if (rawEfforts is List) {
        for (final e in rawEfforts) {
          if (e is String && e.isNotEmpty) {
            efforts.add(RemoteEffortOption(id: e, label: formatRemoteEffortLabel(e)));
          } else if (e is Map) {
            final eid = _str(e['reasoningEffort']) ?? _str(e['id']);
            if (eid == null || eid.isEmpty) continue;
            efforts.add(
              RemoteEffortOption(
                id: eid,
                label: formatRemoteEffortLabel(eid, _str(e['label'])),
                description: _str(e['description']),
              ),
            );
          }
        }
      }
      models.add(
        RemoteModelOption(
          id: id,
          name: name,
          description: desc,
          isDefault: isDefault,
          efforts: efforts,
          defaultEffort: defaultEffort,
        ),
      );
    }
    return models;
  }

  /// Parses a legacy `thread` payload from `thread/read` into conversation metadata, entries, and active turn ID.
  static ({RemoteAgentConversation? conversation, List<RemoteChatEntry> entries, String? activeTurnId})
  parseThreadHistory(String threadId, Map thread) {
    final conv = parseThread(thread);
    final entries = <RemoteChatEntry>[];
    String? activeTurnId;
    final turns = thread['turns'];
    if (turns is List) {
      for (final rawTurn in turns) {
        if (rawTurn is! Map) continue;
        final turnId = _str(rawTurn['id']) ?? '${entries.length}';
        if (_str(rawTurn['status']) == 'inProgress') {
          activeTurnId = _str(rawTurn['id']);
        }
        final items = rawTurn['items'];
        if (items is! List) continue;
        _appendTurnItems(entries, threadId, turnId, items);
      }
    }
    return (conversation: conv, entries: entries, activeTurnId: activeTurnId);
  }

  /// Starts a new Codex thread in [cwd].
  Future<RemoteAgentConversation> createThread(
    String cwd, {
    String? model,
    String? permissionPreset,
  }) async {
    final result = await call('thread/start', {
      'cwd': cwd,
      if (model != null && model.isNotEmpty) 'model': model,
      if (permissionPreset != null && permissionPreset.isNotEmpty) 'permissionPreset': permissionPreset,
    });
    if (result is Map && result['thread'] is Map) {
      final parsed = parseThread(result['thread'] as Map);
      if (parsed != null) return parsed.copyWith(isBlank: true);
    }
    throw const RemoteRpcException('INVALID_RESPONSE', 'Codex thread/start returned no thread.', isLocal: true);
  }

  /// Resumes a persisted Codex thread into Codex App Server memory before sending a turn.
  Future<void> resumeThread(
    String threadId, {
    String? model,
    String? permissionPreset,
  }) async {
    await call('thread/resume', {
      'threadId': threadId,
      if (model != null && model.isNotEmpty) 'model': model,
      if (permissionPreset != null && permissionPreset.isNotEmpty) 'permissionPreset': permissionPreset,
    });
  }

  /// Forks a Codex thread (`thread/fork`) into a new branch conversation, optionally up to [lastTurnId].
  Future<RemoteAgentConversation?> forkThread(
    String threadId, {
    String? lastTurnId,
    String? permissionPreset,
    String? fallbackCwd,
    String? fallbackTitle,
  }) async {
    final res = await call('thread/fork', {
      'threadId': threadId,
      if (lastTurnId != null && lastTurnId.isNotEmpty) 'lastTurnId': lastTurnId,
      if (permissionPreset != null && permissionPreset.isNotEmpty) 'permissionPreset': permissionPreset,
    });
    if (res is Map) {
      final rawThread = res['thread'] is Map ? res['thread'] as Map : res;
      final parsed = parseThread(rawThread);
      if (parsed != null) return parsed;
      final newId = _str(rawThread['id']) ?? _str(res['threadId']);
      if (newId != null && newId.isNotEmpty) {
        return RemoteAgentConversation(
          id: newId,
          kind: RemoteAgentKind.codex,
          title: fallbackTitle != null && fallbackTitle.isNotEmpty ? '$fallbackTitle (分支)' : 'Codex 分支对话',
          cwd: fallbackCwd,
          updatedAtMs: DateTime.now().millisecondsSinceEpoch,
        );
      }
    }
    return null;
  }

  /// Sends a text/image prompt to a Codex thread (`thread/resume` + `turn/start`).
  /// Uses chunked transfer automatically when inline images are attached.
  /// Returns the new turnId if provided.
  Future<String?> sendPrompt(
    String threadId,
    String text, {
    List<({String mediaType, Uint8List bytes})> images = const [],
    String? model,
    String? effort,
    String? permissionPreset,
    bool skipResume = false,
  }) async {
    if (!skipResume) {
      try {
        await resumeThread(threadId, model: model, permissionPreset: permissionPreset);
      } on RemoteRpcException catch (e) {
        if (e.code != 'CODEX_UPSTREAM_ERROR' && e.code != 'CODEX_THREAD_UNMATERIALIZED') rethrow;
      }
    }
    final input = <Map<String, Object?>>[
      if (text.isNotEmpty) {'type': 'text', 'text': text},
      for (final img in images)
        {
          'type': 'image',
          'mediaType': img.mediaType,
          'data': base64Encode(img.bytes),
        },
    ];
    if (input.isEmpty) return null;
    final result = await call(
      'turn/start',
      {
        'threadId': threadId,
        'input': input,
        if (model != null && model.isNotEmpty) 'model': model,
        if (effort != null && effort.isNotEmpty) 'effort': effort,
        if (permissionPreset != null && permissionPreset.isNotEmpty) 'permissionPreset': permissionPreset,
      },
      useTransfer: images.isNotEmpty,
      timeout: const Duration(seconds: 90),
    );
    if (result is Map) {
      final turn = result['turn'];
      if (turn is Map) return _str(turn['id']);
      return _str(result['turnId']);
    }
    return null;
  }

  /// Uploads a file directly into the Codex thread's workspace root via `workspace.upload.*`.
  Future<RemoteUploadedFile> uploadWorkspaceFile(
    String threadId, {
    required String name,
    required Uint8List bytes,
    void Function(int sent, int total)? onProgress,
  }) {
    return uploadRemoteWorkspaceFile(
      rpc,
      scopedSessionId: 'codex:$threadId',
      name: name,
      bytes: bytes,
      uuidGenerator: _uuid,
      onProgress: onProgress,
    );
  }

  /// Renames a Codex thread (`thread/name/set`).
  Future<void> renameThread(String threadId, String name) async {
    await call('thread/name/set', {'threadId': threadId, 'name': name.trim()});
  }

  /// Archives (deletes from active list) a Codex thread (`thread/archive`).
  Future<void> archiveThread(String threadId) async {
    await call('thread/archive', {'threadId': threadId});
  }

  /// Reads an inline image attachment from a Codex thread (`dsh/sessionAttachment`).
  Future<({Uint8List bytes, String? mimeType})?> readAttachment(String threadId, String attachmentId) async {
    final res = await call('dsh/sessionAttachment', {'threadId': threadId, 'attachmentId': attachmentId});
    if (res is! Map) return null;
    final data = _str(res['data']);
    if (data == null || data.isEmpty) return null;
    final attachment = res['attachment'] is Map ? (res['attachment'] as Map) : null;
    return (bytes: base64Decode(data), mimeType: _str(attachment?['mimeType']));
  }

  /// Lists entries in a Codex thread's workspace (`harness.remote.call` -> `workspaceFiles/list`).
  Future<({String path, List<RemoteFileEntry> entries, bool truncated})> listWorkspaceFiles(
    String threadId, {
    String path = '.',
  }) async {
    final wire = path.isEmpty ? '.' : path;
    final raw = await _callWorkspaceTool('workspaceFiles/list', {
      'workspaceFileScopeId': 'codex:$threadId',
      'path': wire,
    });
    return parseWorkspaceListing(raw, fallbackPath: wire == '.' ? '' : wire);
  }

  /// Reads UTF-8 text from a Codex workspace file (`workspaceFiles/read`, 0-based char offset).
  Future<RemoteFileContent> readWorkspaceFileText(
    String threadId,
    String path, {
    int offset = 0,
    int limit = 200000,
  }) async {
    final raw = await _callWorkspaceTool('workspaceFiles/read', {
      'workspaceFileScopeId': 'codex:$threadId',
      'path': path,
      'range': {'offset': offset, 'limit': limit},
    });
    return parseWorkspaceText(raw, fallbackPath: path, offset: offset);
  }

  /// Reads raw bytes from a Codex workspace file (`workspaceFiles/readBytes`) in windows up to [maxBytes].
  Future<RemoteFileContent> readWorkspaceFileBytes(
    String threadId,
    String path, {
    int maxBytes = 6 * 1024 * 1024,
  }) async {
    final builder = BytesBuilder(copy: false);
    var offset = 0;
    var absolutePath = path;
    var version = '';
    int? totalBytes;
    var eof = false;

    while (!eof && offset < maxBytes) {
      final length = min(_codexFileBytesWindow, maxBytes - offset);
      final raw = await _callWorkspaceTool('workspaceFiles/readBytes', {
        'workspaceFileScopeId': 'codex:$threadId',
        'path': path,
        'options': {
          'range': {'offset': offset, 'length': length},
        },
      });
      final map = raw is Map ? raw : const <Object?, Object?>{};
      absolutePath = _str(map['absolutePath']) ?? absolutePath;
      version = _str(map['version']) ?? version;
      totalBytes = (map['bytes'] as num?)?.toInt() ?? totalBytes;
      final b64 = _str(map['data']);
      if (b64 != null && b64.isNotEmpty) {
        final chunk = base64Decode(b64);
        builder.add(chunk);
        offset += chunk.length;
        if (chunk.isEmpty) break;
      } else {
        break;
      }
      eof = map['eof'] == true;
    }

    return RemoteFileContent(
      absolutePath: absolutePath,
      bytes: builder.takeBytes(),
      version: version,
      offset: 0,
      eof: eof,
      totalBytes: totalBytes,
    );
  }

  Future<Object?> _callWorkspaceTool(String endpoint, Map<String, Object?> args) async {
    final res = await rpc.call(
      'harness.remote.call',
      {
        'endpoint': endpoint,
        'payload': {'args': args},
      },
      timeout: const Duration(seconds: 45),
    );
    return unwrapWorkspaceToolResponse(res);
  }

  /// Interrupts an active Codex turn (`turn/interrupt`).
  /// Note: `ds-harness-remote` strictly requires a non-empty `turnId`.
  Future<bool> interrupt(String threadId, {String? turnId}) async {
    if (turnId == null || turnId.isEmpty) return false;
    await call('turn/interrupt', {'threadId': threadId, 'turnId': turnId});
    return true;
  }

  /// Responds to a Codex tool/file approval request (`accept` / `decline` / `cancel`).
  Future<void> respondApproval(String requestHandle, {required bool accept}) async {
    await rpc.call('codex.app.respond', {
      'requestHandle': requestHandle,
      'decision': accept ? 'accept' : 'decline',
    });
  }

  /// Subscribes to live `codex.app.frame` events for [threadId].
  Future<CodexStreamHandle> subscribe(
    String threadId, {
    required void Function(Map<String, Object?> frame) onFrame,
    void Function(String reason)? onClosed,
  }) async {
    final streamId = _uuid();
    var closed = false;
    late final StreamSubscription<RemoteEvent> sub;

    void markClosed() {
      if (closed) return;
      closed = true;
      unawaited(sub.cancel());
    }

    sub = rpc.events.listen((event) {
      final data = event.data;
      if (data is! Map || data['streamId'] != streamId) return;
      if (event.event == 'codex.app.stream.closed') {
        if (closed) return;
        markClosed();
        onClosed?.call(_str(data['reason']) ?? 'closed');
        return;
      }
      if (event.event == 'codex.app.frame') {
        final frame = data['frame'];
        if (frame is Map) {
          onFrame(Map<String, Object?>.from(frame));
        }
      }
    });

    try {
      await rpc.call(
        'codex.app.stream.open',
        {'streamId': streamId, 'threadId': threadId},
        timeout: const Duration(seconds: 20),
      );
    } catch (_) {
      markClosed();
      rethrow;
    }

    return CodexStreamHandle(
      streamId: streamId,
      onClose: () async {
        if (closed) return;
        markClosed();
        if (!rpc.isClosed) {
          await rpc
              .call('codex.app.stream.close', {'streamId': streamId}, timeout: const Duration(seconds: 10))
              .then((_) {}, onError: (Object _) {});
        }
      },
    );
  }

  /// Shared unwrapper for `{ ok: true, value: ... }` or `{ ok: false, error: ... }` tool results.
  static Object? unwrapWorkspaceToolResponse(Object? res) {
    if (res is Map && res.containsKey('ok')) {
      if (res['ok'] == true) return res['value'];
      final err = res['error'] is Map ? (res['error'] as Map) : const <Object?, Object?>{};
      throw RemoteRpcException(
        _str(err['code']) ?? 'WORKSPACE_ERROR',
        _str(err['message']) ?? '读取工作区文件失败',
      );
    }
    return res;
  }

  /// Shared parser for `workspaceFiles/list` value maps.
  static ({String path, List<RemoteFileEntry> entries, bool truncated}) parseWorkspaceListing(
    Object? raw, {
    String fallbackPath = '',
  }) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    final listedPath = _str(map['path']) ?? fallbackPath;
    final cleanBase = (listedPath == '.' || listedPath == './') ? '' : listedPath.replaceAll(RegExp(r'^/+|/+$'), '');
    final entries = <RemoteFileEntry>[];
    final rawEntries = map['entries'];
    if (rawEntries is List) {
      for (final item in rawEntries) {
        if (item is! Map) continue;
        final name = _str(item['name']);
        if (name == null || name.isEmpty) continue;
        final isDir = _str(item['type']) == 'directory';
        final rel = cleanBase.isEmpty ? name : '$cleanBase/$name';
        entries.add(
          RemoteFileEntry(
            name: name,
            relativePath: rel,
            isDirectory: isDir,
            size: (item['size'] as num?)?.toInt(),
          ),
        );
      }
    }
    entries.sort((a, b) {
      if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return (path: cleanBase, entries: entries, truncated: map['truncated'] == true);
  }

  /// Shared parser for `workspaceFiles/read` value maps.
  static RemoteFileContent parseWorkspaceText(Object? raw, {required String fallbackPath, int offset = 0}) {
    final map = raw is Map ? raw : const <Object?, Object?>{};
    return RemoteFileContent(
      absolutePath: _str(map['absolutePath']) ?? fallbackPath,
      text: _str(map['text']) ?? '',
      version: _str(map['version']) ?? '',
      offset: (map['offset'] as num?)?.toInt() ?? offset,
      eof: map['eof'] != false,
      totalBytes: (map['bytes'] as num?)?.toInt(),
    );
  }

  static String? _extractProjectPath(Map item) {
    final roots = item['roots'];
    if (roots is List && roots.isNotEmpty) {
      final first = roots.first;
      if (first is Map) {
        final p = _str(first['path']);
        if (p != null && p.isNotEmpty) return p;
      } else if (first is String && first.isNotEmpty) {
        return first;
      }
    }
    return _str(item['path']) ?? _str(item['cwd']) ?? _str(item['root']);
  }

  static RemoteAgentConversation? parseThread(Map raw) {
    final id = _str(raw['id']);
    if (id == null || id.isEmpty) return null;
    final name = _str(raw['name'])?.trim();
    final preview = _str(raw['preview'])?.trim();
    final title = (name != null && name.isNotEmpty)
        ? name
        : (preview != null && preview.isNotEmpty ? preview : 'Codex 对话');
    final statusObj = raw['status'];
    var status = 'idle';
    if (statusObj is Map) {
      final t = _str(statusObj['type']);
      if (t == 'systemError') {
        status = 'failed';
      } else if (t == 'active') {
        final flags = statusObj['activeFlags'];
        status = (flags is List && flags.contains('waitingOnApproval')) ? 'waiting' : 'running';
      }
    }
    return RemoteAgentConversation(
      id: id,
      kind: RemoteAgentKind.codex,
      title: title,
      cwd: _str(raw['cwd']),
      preview: preview,
      model: _str(raw['model']) ?? _str(raw['modelId']),
      status: status,
      updatedAtMs: _ts(raw['updatedAt']) > 0 ? _ts(raw['updatedAt']) : _ts(raw['createdAt']),
    );
  }

  static void _appendTurnItems(List<RemoteChatEntry> entries, String threadId, String turnId, List items) {
    final assistantReasoning = StringBuffer();
    final assistantText = StringBuffer();
    final assistantTools = <RemoteToolStep>[];
    final assistantPaths = <String>[];

    void flushAssistant(String suffix) {
      if (assistantText.isEmpty && assistantReasoning.isEmpty && assistantTools.isEmpty) return;
      final txt = assistantText.toString().trim();
      final paths = [...assistantPaths, ...extractRemoteFilePaths(txt)];
      entries.add(
        RemoteChatEntry(
          id: 'codex:$threadId:$turnId:a:$suffix',
          role: RemoteMessageRole.assistant,
          text: txt,
          reasoning: assistantReasoning.toString().trim(),
          tools: List<RemoteToolStep>.unmodifiable(assistantTools),
          filePaths: paths.toSet().toList(),
        ),
      );
      assistantReasoning.clear();
      assistantText.clear();
      assistantTools.clear();
      assistantPaths.clear();
    }

    for (var i = 0; i < items.length; i++) {
      final raw = items[i];
      if (raw is! Map) continue;
      final type = _str(raw['type']) ?? '';
      final itemId = _str(raw['id']) ?? '$turnId:$i';
      if (type == 'userMessage') {
        flushAssistant('$i');
        final txt = _extractItemText(raw);
        if (txt.isNotEmpty) {
          entries.add(
            RemoteChatEntry(
              id: 'codex:$threadId:$turnId:u:$itemId',
              role: RemoteMessageRole.user,
              text: txt,
              filePaths: extractRemoteFilePaths(txt),
            ),
          );
        }
      } else if (type == 'agentMessage') {
        final txt = _extractItemText(raw);
        if (txt.isNotEmpty) {
          if (assistantText.isNotEmpty) assistantText.writeln('\n');
          assistantText.write(txt);
        }
      } else if (type == 'reasoning' || type == 'plan') {
        final txt = _extractItemText(raw).isNotEmpty ? _extractItemText(raw) : _extractTextArray(raw['summary']);
        if (txt.isNotEmpty) {
          if (assistantReasoning.isNotEmpty) assistantReasoning.writeln('\n');
          assistantReasoning.write(txt);
        }
      } else if (type == 'commandExecution') {
        final cmd = _extractCommand(raw['command']);
        final output = _str(raw['aggregatedOutput']) ?? _str(raw['output']) ?? _str(raw['stdout']);
        assistantTools.add(
          RemoteToolStep(
            id: itemId,
            name: cmd.isNotEmpty ? '命令: $cmd' : '执行命令',
            output: output,
            status: _projectStatus(_str(raw['status'])),
          ),
        );
      } else if (type == 'fileChange') {
        final changes = raw['changes'];
        final summary = _summarizeFileChanges(changes);
        final changePaths = _extractChangePaths(changes);
        assistantPaths.addAll(changePaths);
        assistantTools.add(
          RemoteToolStep(
            id: itemId,
            name: '文件变更',
            output: summary.isNotEmpty ? summary : _extractItemText(raw),
            status: _projectStatus(_str(raw['status'])),
            filePaths: changePaths,
          ),
        );
      } else if (type == 'mcpToolCall') {
        final server = _str(raw['server']);
        final tool = _str(raw['tool']) ?? _str(raw['toolName']) ?? _str(raw['name']);
        final label = server != null && tool != null ? 'MCP: $server/$tool' : (tool != null ? 'MCP: $tool' : 'MCP 工具');
        final result = raw['result'];
        final out = result is Map ? _extractItemText(result) : _extractItemText(raw);
        assistantTools.add(
          RemoteToolStep(
            id: itemId,
            name: label,
            output: out.isNotEmpty ? out : null,
            status: _projectStatus(_str(raw['status'])),
          ),
        );
      } else if (type == 'imageView') {
        final path = _str(raw['path']);
        if (path != null && path.isNotEmpty) assistantPaths.add(path);
        assistantTools.add(
          RemoteToolStep(
            id: itemId,
            name: path != null && path.isNotEmpty ? '查看图片: ${remoteWorkspaceBasename(path)}' : '查看图片',
            status: _projectStatus(_str(raw['status'])),
            filePaths: path != null && path.isNotEmpty ? [path] : const [],
          ),
        );
      } else if (type == 'error') {
        flushAssistant('$i');
        final txt = _extractItemText(raw);
        if (txt.isNotEmpty) {
          entries.add(
            RemoteChatEntry(
              id: 'codex:$threadId:$turnId:err:$itemId',
              role: RemoteMessageRole.error,
              text: txt,
            ),
          );
        }
      } else if (type.isNotEmpty) {
        final name = _str(raw['toolName']) ?? _str(raw['name']) ?? type;
        final out = _extractItemText(raw);
        assistantTools.add(
          RemoteToolStep(
            id: itemId,
            name: name,
            output: out.isNotEmpty ? out : null,
            status: _projectStatus(_str(raw['status'])),
          ),
        );
      }
    }
    flushAssistant('end');
  }

  static List<String> _extractChangePaths(Object? changes) {
    if (changes is! List) return const [];
    final out = <String>[];
    for (final c in changes) {
      if (c is Map) {
        final p = _str(c['path']) ?? _str(c['file']);
        if (p != null && p.isNotEmpty) out.add(p);
      }
    }
    return out;
  }

  static String _projectStatus(String? raw) => switch (raw) {
    'inProgress' => 'running',
    'failed' => 'failed',
    'declined' => 'declined',
    _ => 'completed',
  };

  static String _extractItemText(Map item) {
    final direct = _str(item['text']) ?? _str(item['content']);
    if (direct != null) return direct;
    final list = item['content'] ?? item['input'];
    if (list is List) {
      final parts = <String>[];
      for (final p in list) {
        if (p is String) {
          parts.add(p);
        } else if (p is Map) {
          final t = _str(p['text']) ?? _str(p['content']);
          if (t != null && t.isNotEmpty) parts.add(t);
        }
      }
      return parts.join('\n');
    }
    return '';
  }

  static String _extractTextArray(Object? value) {
    if (value is String) return value;
    if (value is List) {
      return value
          .map((e) => e is String ? e : (e is Map ? (_str(e['text']) ?? '') : ''))
          .where((s) => s.isNotEmpty)
          .join('\n');
    }
    return '';
  }

  static String _extractCommand(Object? cmd) {
    if (cmd is String) return cmd;
    if (cmd is List) return cmd.whereType<String>().join(' ');
    return '';
  }

  static String _summarizeFileChanges(Object? changes) {
    if (changes is List) {
      final lines = <String>[];
      for (final c in changes) {
        if (c is Map) {
          final path = _str(c['path']) ?? _str(c['file']);
          final kind = _str(c['kind']) ?? _str(c['type']) ?? 'edit';
          if (path != null) lines.add('[$kind] $path');
        }
      }
      return lines.join('\n');
    }
    return '';
  }

  /// Reads live 5-hour and weekly rate limits via `account/rateLimits/read`,
  /// degrading gracefully to `account/read` (planType only) on unpatched hosts.
  Future<RemoteQuotaSnapshot> readRateLimits() async {
    try {
      final res = await call('account/rateLimits/read', const {}, timeout: const Duration(seconds: 15));
      return RemoteQuotaSnapshot.fromCodexJson(res);
    } on RemoteRpcException catch (e) {
      if (e.code == 'METHOD_NOT_ALLOWED' || e.code == 'CODEX_METHOD_NOT_FOUND') {
        String? planType;
        try {
          final acct = await call('account/read', const {'refreshToken': false}, timeout: const Duration(seconds: 10));
          if (acct is Map && acct['account'] is Map) {
            planType = _str((acct['account'] as Map)['planType']);
          }
        } catch (_) {}
        return RemoteQuotaSnapshot(
          kind: RemoteAgentKind.codex,
          planType: planType,
          fetchedAt: DateTime.now(),
          unsupported: true,
        );
      }
      rethrow;
    }
  }

  static String? _str(Object? v) => v is String ? v : null;

  static int _ts(Object? v) {
    if (v is num) {
      final n = v.toInt();
      return n > 0 && n < 100000000000 ? n * 1000 : n;
    }
    if (v is String) {
      final parsed = DateTime.tryParse(v);
      if (parsed != null) return parsed.millisecondsSinceEpoch;
    }
    return 0;
  }

  static String _normPath(String p) => p.replaceAll('\\', '/').replaceAll(RegExp(r'/+$'), '').toLowerCase();
}

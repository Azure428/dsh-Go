// [custom:remote-agents]
// Client adapter for ds-harness-remote's Antigravity / AGY ACP domain (`agent.acp.*`).

import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:dsh_remote/dsh_remote.dart';

import 'codex_remote_adapter.dart' show CodexRemoteAdapter;
import 'remote_agent_history_parser.dart';
import 'remote_agent_models.dart';
import 'remote_agent_upload.dart';
import 'remote_agent_uuid.dart';

const int _acpTransferChunkBytes = 512 * 1024;
const int _acpMaxTransferBytes = 288 * 1024 * 1024;
const int _acpFileBytesWindow = 512 * 1024;

/// Active subscription to an Antigravity ACP session stream.
class AgyStreamHandle {
  AgyStreamHandle({required this.streamId, required this.onClose});

  final String streamId;
  final Future<void> Function() onClose;
  bool _closed = false;

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await onClose();
  }
}

/// Paginated history load result for Antigravity ACP.
class AgyHistoryResult {
  const AgyHistoryResult({
    this.entries = const [],
    this.running = false,
    this.hasMore = false,
    this.oldestSeq,
    this.permissionPreset,
    this.currentModeId,
    this.availableModes = const [],
  });

  final List<RemoteChatEntry> entries;
  final bool running;
  final bool hasMore;
  final int? oldestSeq;
  final String? permissionPreset;
  final String? currentModeId;
  final List<RemoteModeOption> availableModes;
}

/// Model catalog & current selection returned by `dsh/sessionModels`.
class AgyModelCatalog {
  const AgyModelCatalog({
    this.current,
    this.models = const [],
    this.routable = false,
  });

  final RemoteModelSelection? current;
  final List<RemoteModelOption> models;
  final bool routable;
}

/// Speaks `agent.acp.*` RPCs and stream events for any Antigravity / AGY ACP [backend]
/// (e.g. `antigravity`, `agy-cli`, `agy-acc2`).
class AgyAcpAdapter {
  AgyAcpAdapter(this.rpc, {this.backend = 'antigravity', String Function()? uuidGenerator})
    : _uuid = uuidGenerator ?? generateRemoteUuidV4;

  final RemoteRpcClient rpc;
  final String backend;
  final String Function() _uuid;

  /// Scoped session ID required by `AcpWorkspaceTools` (`acp:<id>` for `antigravity`,
  /// `<backend>:<id>` for other ACP backends such as `agy-cli`).
  String scopedWorkspaceId(String sessionId) => '${backend == 'antigravity' ? 'acp' : backend}:$sessionId';

  Future<Object?> call(
    String method,
    Map<String, Object?> params, {
    bool useTransfer = false,
    Duration timeout = const Duration(seconds: 60),
  }) async {
    final envelope = <String, Object?>{'method': method, 'params': params};
    if (!useTransfer) {
      try {
        return await rpc.call('agent.acp.call', envelope, timeout: timeout);
      } on RemoteRpcException catch (e) {
        if (e.code != 'RESPONSE_TOO_LARGE' && e.code != 'FRAME_TOO_LARGE') rethrow;
      }
    }
    return _callTransferred(envelope, timeout: timeout);
  }

  Future<Object?> _callTransferred(Map<String, Object?> envelope, {required Duration timeout}) async {
    final encoded = Uint8List.fromList(utf8.encode(jsonEncode(envelope)));
    if (encoded.isEmpty || encoded.length > _acpMaxTransferBytes) {
      throw const RemoteRpcException('INVALID_MESSAGE', 'ACP transfer request exceeds limit.', isLocal: true);
    }
    // ds-harness-remote validates `transferId` with `z.string().uuid()`.
    final transferId = _uuid();
    final totalChunks = (encoded.length + _acpTransferChunkBytes - 1) ~/ _acpTransferChunkBytes;
    var opened = false;
    try {
      await rpc.call(
        'agent.acp.transfer.open',
        {'transferId': transferId, 'totalBytes': encoded.length, 'totalChunks': totalChunks},
        timeout: timeout,
      );
      opened = true;
      for (var i = 0; i < totalChunks; i++) {
        final start = i * _acpTransferChunkBytes;
        final end = min(start + _acpTransferChunkBytes, encoded.length);
        await rpc.call(
          'agent.acp.transfer.chunk',
          {'transferId': transferId, 'index': i, 'data': base64Encode(encoded.sublist(start, end))},
          timeout: timeout,
        );
      }
      final commit = await rpc.call('agent.acp.transfer.commit', {'transferId': transferId}, timeout: timeout);
      if (commit is! Map) {
        throw const RemoteRpcException('INVALID_RESPONSE', 'Invalid ACP transfer commit response.', isLocal: true);
      }
      if (commit['kind'] == 'inline') {
        return commit['response'];
      }
      final totalBytes = (commit['totalBytes'] as num?)?.toInt() ?? 0;
      final responseChunks = (commit['totalChunks'] as num?)?.toInt() ?? 0;
      if (totalBytes <= 0 || totalBytes > _acpMaxTransferBytes || responseChunks <= 0) {
        throw const RemoteRpcException('INVALID_RESPONSE', 'Invalid ACP transfer descriptor.', isLocal: true);
      }
      final builder = BytesBuilder(copy: false);
      for (var i = 0; i < responseChunks; i++) {
        final part = await rpc.call(
          'agent.acp.transfer.read',
          {'transferId': transferId, 'index': i},
          timeout: timeout,
        );
        if (part is! Map || part['data'] is! String) {
          throw const RemoteRpcException('INVALID_RESPONSE', 'Invalid ACP transfer chunk.', isLocal: true);
        }
        builder.add(base64Decode(part['data'] as String));
      }
      return jsonDecode(utf8.decode(builder.takeBytes()));
    } finally {
      if (opened && !rpc.isClosed) {
        unawaited(
          rpc
              .call('agent.acp.transfer.close', {'transferId': transferId}, timeout: const Duration(seconds: 10))
              .then((_) {}, onError: (Object _) {}),
        );
      }
    }
  }

  /// Loads Antigravity workspaces and conversations in 2 parallel RPCs (`dsh/workspaceList` +
  /// unfiltered `dsh/sessionList`), only falling back to per-workspace listing on legacy hosts.
  Future<({List<RemoteAgentWorkspace> workspaces, List<RemoteAgentConversation> conversations})> loadCatalog() async {
    final workspacesByKey = <String, RemoteAgentWorkspace>{};
    final conversationsById = <String, RemoteAgentConversation>{};
    final pinnedIds = <String>{};

    Object? sessionListError;
    var anySessionListSucceeded = false;

    void absorbSessionResponse(Object? res, {String fallbackCwd = ''}) {
      anySessionListSucceeded = true;
      if (res is Map && res['pinnedSessionIds'] is List) {
        for (final pid in res['pinnedSessionIds'] as List) {
          if (pid is String && pid.isNotEmpty) pinnedIds.add(pid);
        }
      }
      final items = res is Map ? res['items'] : (res is List ? res : null);
      if (items is! List) return;
      for (final raw in items) {
        if (raw is! Map) continue;
        final id = _str(raw['conversationId']) ?? _str(raw['sessionId']) ?? _str(raw['id']);
        if (id == null || id.isEmpty) continue;
        final title = _str(raw['title'])?.trim();
        final preview = _str(raw['preview'])?.trim();
        final itemCwd = _str(raw['cwd']) ?? _str(raw['path']) ?? (fallbackCwd.isNotEmpty ? fallbackCwd : null);
        final updatedAt = _ts(raw['updatedAt']) > 0 ? _ts(raw['updatedAt']) : _ts(raw['createdAt']);

        if (itemCwd != null && itemCwd.isNotEmpty) {
          final wKey = _normPath(itemCwd);
          final prevWs = workspacesByKey[wKey];
          if (prevWs == null || updatedAt > prevWs.updatedAtMs) {
            workspacesByKey[wKey] = RemoteAgentWorkspace(
              path: prevWs?.path ?? itemCwd,
              name: prevWs?.name ?? remoteWorkspaceBasename(itemCwd),
              updatedAtMs: max(prevWs?.updatedAtMs ?? 0, updatedAt),
            );
          }
        }

        final existing = conversationsById[id];
        if (existing != null) {
          if ((existing.cwd == null || existing.cwd!.isEmpty) && itemCwd != null && itemCwd.isNotEmpty) {
            conversationsById[id] = existing.copyWith(cwd: itemCwd);
          }
          continue;
        }
        conversationsById[id] = RemoteAgentConversation(
          id: id,
          kind: RemoteAgentKind.antigravity,
          backendId: backend,
          title: (title != null && title.isNotEmpty)
              ? title
              : (preview != null && preview.isNotEmpty ? preview : 'Antigravity 对话'),
          cwd: itemCwd,
          preview: preview,
          model: _str(raw['model']),
          status: raw['running'] == true ? 'running' : (_str(raw['status']) ?? 'idle'),
          updatedAtMs: updatedAt,
        );
      }
    }

    // Fast path: 2 parallel RPCs instead of 1 + 13 sequential/fanout RPCs.
    final results = await Future.wait<Object?>([
      call('dsh/workspaceList', {'backend': backend}).catchError((Object _) => null),
      call('dsh/sessionList', {'path': '', 'backend': backend, 'limit': 100}).catchError((Object e) {
        sessionListError = e;
        return null;
      }),
    ]);

    final rawWorkspaces = results[0];
    if (rawWorkspaces is List) {
      for (final raw in rawWorkspaces) {
        if (raw is! Map) continue;
        final path = _str(raw['path']) ?? _str(raw['cwd']);
        if (path == null || path.isEmpty) continue;
        final wKey = _normPath(path);
        workspacesByKey[wKey] = RemoteAgentWorkspace(
          path: path,
          name: _str(raw['title']) ?? _str(raw['name']) ?? remoteWorkspaceBasename(path),
          updatedAtMs: _ts(raw['updatedAt']),
        );
      }
    }

    if (results[1] != null) {
      absorbSessionResponse(results[1]);
    }

    // Legacy fallback: if unfiltered `path: ""` yielded zero conversations while
    // workspaces exist, query the first 12 workspaces in parallel.
    if (conversationsById.isEmpty && workspacesByKey.isNotEmpty) {
      final targets = workspacesByKey.values.take(12).toList();
      await Future.wait([
        for (final w in targets)
          call('dsh/sessionList', {'path': w.path, 'backend': backend, 'limit': 100})
              .then((res) => absorbSessionResponse(res, fallbackCwd: w.path))
              .catchError((Object e) {
                sessionListError = e;
              }),
      ]);
    }

    if (!anySessionListSucceeded && sessionListError != null) {
      throw sessionListError!;
    }

    final conversations = [
      for (final conv in conversationsById.values)
        pinnedIds.contains(conv.id) ? conv.copyWith(pinned: true) : conv,
    ]..sort((a, b) {
        if (a.pinned != b.pinned) return a.pinned ? -1 : 1;
        return b.updatedAtMs.compareTo(a.updatedAtMs);
      });
    final workspaces = workspacesByKey.values.toList()..sort((a, b) => b.updatedAtMs.compareTo(a.updatedAtMs));
    return (workspaces: workspaces, conversations: conversations);
  }

  /// Loads paginated history for an Antigravity ACP session via 1-RTT direct `agent.acp.call`
  /// (automatically falling back to UUID chunked transfer only on `RESPONSE_TOO_LARGE`,
  /// and backing off cleanly if a previous chat's history read is still finishing on the host).
  Future<AgyHistoryResult> loadHistory(
    String sessionId, {
    int? beforeSeq,
    int maxMessages = 30,
  }) async {
    Object? result;
    const retryDelaysMs = [700, 1200, 1800, 2500];
    for (var attempt = 0; ; attempt++) {
      try {
        result = await call(
          'dsh/sessionHistory',
          {
            'sessionId': sessionId,
            'backend': backend,
            'maxMessages': maxMessages,
            'beforeSeq': ?beforeSeq,
          },
          useTransfer: false,
          timeout: const Duration(seconds: 90),
        );
        break;
      } on RemoteRpcException catch (e) {
        final busy = e.code == 'ACP_PROCESS_LIMIT' || e.code == 'OPENCODE_HISTORY_BUSY';
        if (!busy || attempt >= retryDelaysMs.length || rpc.isClosed) rethrow;
        await Future<void>.delayed(Duration(milliseconds: retryDelaysMs[attempt]));
      }
    }
    if (result is! Map) {
      return const AgyHistoryResult();
    }
    final running = result['running'] == true;
    final rawEvents = result['events'];
    final parsed = rawEvents is List
        ? projectWrappedHistoryEvents('agy:$sessionId', rawEvents)
        : const ParsedHistoryPage(entries: []);
    final oldestSeq = (result['oldestSeq'] as num?)?.toInt() ?? parsed.oldestSeq;
    final modes = _parseModesPayload(result['modes']);
    return AgyHistoryResult(
      entries: parsed.entries,
      running: running,
      hasMore: result['hasMore'] == true,
      oldestSeq: oldestSeq,
      permissionPreset: _str(result['permissionPreset']),
      currentModeId: modes.currentModeId,
      availableModes: modes.availableModes,
    );
  }

  /// Creates a new blank Antigravity session in [cwd] (`session/new`).
  Future<RemoteAgentConversation> createSession(String cwd) async {
    final result = await call('session/new', {
      'cwd': cwd,
      'mcpServers': const <Object>[],
      'backend': backend,
    });
    final sessionId = result is Map ? _str(result['sessionId']) : null;
    if (sessionId == null || sessionId.isEmpty) {
      throw const RemoteRpcException('INVALID_RESPONSE', 'ACP session/new returned no sessionId.', isLocal: true);
    }
    return RemoteAgentConversation(
      id: sessionId,
      kind: RemoteAgentKind.antigravity,
      backendId: backend,
      title: '新 Antigravity 对话',
      cwd: cwd,
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
      isBlank: true,
    );
  }

  /// Loads an existing Antigravity ACP session into memory (`session/load`).
  /// Note: `ds-harness-remote` strict Zod schema only allows `{ sessionId, backend }`.
  Future<void> loadSession(String sessionId) async {
    await call('session/load', {
      'sessionId': sessionId,
      'backend': backend,
    });
  }

  /// Fetches available models and current selection (`dsh/sessionModels`).
  Future<AgyModelCatalog> loadSessionModels(String sessionId) async {
    final res = await call('dsh/sessionModels', {'sessionId': sessionId, 'backend': backend});
    if (res is! Map) return const AgyModelCatalog();
    return parseSessionModels(res);
  }

  static AgyModelCatalog parseSessionModels(Map res) {
    final models = <RemoteModelOption>[];
    final groups = res['groups'];
    if (groups is List) {
      for (final g in groups) {
        if (g is! Map || g['models'] is! List) continue;
        for (final raw in g['models'] as List) {
          if (raw is! Map) continue;
          final id = _str(raw['id']);
          if (id == null || id.isEmpty) continue;
          final name = _str(raw['name']) ?? id;
          final reasoning = raw['reasoning'] is Map ? (raw['reasoning'] as Map) : null;
          final efforts = <RemoteEffortOption>[];
          if (reasoning?['efforts'] is List) {
            for (final e in reasoning!['efforts'] as List) {
              if (e is Map) {
                final eid = _str(e['id']);
                if (eid == null || eid.isEmpty) continue;
                efforts.add(
                  RemoteEffortOption(
                    id: eid,
                    label: formatRemoteEffortLabel(eid, _str(e['name'])),
                  ),
                );
              }
            }
          }
          models.add(
            RemoteModelOption(
              id: id,
              name: name,
              description: _str(raw['description']),
              efforts: efforts,
              defaultEffort: _str(reasoning?['defaultEffort']),
            ),
          );
        }
      }
    }

    RemoteModelSelection? current;
    final cur = res['current'];
    if (cur is Map) {
      final curModel = _str(cur['model']);
      if (curModel != null && curModel.isNotEmpty) {
        String? curName;
        for (final m in models) {
          if (m.id == curModel) {
            curName = m.name;
            break;
          }
        }
        current = RemoteModelSelection(
          modelId: curModel,
          modelName: curName ?? curModel,
          reasoningEffort: _str(cur['reasoningEffort']),
        );
      }
    }

    return AgyModelCatalog(
      current: current,
      models: models,
      routable: res['routable'] == true || models.isNotEmpty,
    );
  }

  /// Selects a model and/or reasoning effort (`dsh/selectModel`).
  /// Enforces `ds-harness-remote`'s ACP 2-step rule: when changing to a DIFFERENT
  /// model ID, select the model first (without `reasoningEffort`), then optionally
  /// apply `reasoningEffort` in a second call.
  Future<RemoteModelSelection?> selectModel(
    String sessionId, {
    required String modelId,
    String? currentModelId,
    String? reasoningEffort,
  }) async {
    final modelChanged = currentModelId == null || modelId != currentModelId;
    Object? lastRes;
    if (modelChanged) {
      lastRes = await call('dsh/selectModel', {
        'sessionId': sessionId,
        'backend': backend,
        'model': modelId,
      });
      if (reasoningEffort != null && reasoningEffort.isNotEmpty) {
        try {
          lastRes = await call('dsh/selectModel', {
            'sessionId': sessionId,
            'backend': backend,
            'model': modelId,
            'reasoningEffort': reasoningEffort,
          });
        } on RemoteRpcException {
          // Some models don't support the previously chosen effort; keep the model change.
        }
      }
    } else {
      lastRes = await call('dsh/selectModel', {
        'sessionId': sessionId,
        'backend': backend,
        'model': modelId,
        if (reasoningEffort != null && reasoningEffort.isNotEmpty) 'reasoningEffort': reasoningEffort,
      });
    }
    if (lastRes is Map && lastRes['selected'] is Map) {
      final sel = lastRes['selected'] as Map;
      final id = _str(sel['model']) ?? modelId;
      return RemoteModelSelection(
        modelId: id,
        reasoningEffort: _str(sel['reasoningEffort']),
      );
    }
    return RemoteModelSelection(modelId: modelId, reasoningEffort: reasoningEffort);
  }

  /// Fetches available ACP operating modes (`dsh/sessionModes`).
  Future<({String? currentModeId, List<RemoteModeOption> availableModes})> loadSessionModes(String sessionId) async {
    final res = await call('dsh/sessionModes', {'sessionId': sessionId, 'backend': backend});
    return _parseModesPayload(res);
  }

  /// Changes the ACP operating mode (`session/set_mode`).
  Future<void> setMode(String sessionId, String modeId) async {
    await call('session/set_mode', {'sessionId': sessionId, 'backend': backend, 'modeId': modeId});
  }

  /// Sets the permission preset (`workspace-write` | `danger-full-access`) (`dsh/selectPermission`).
  Future<void> selectPermission(String sessionId, String preset) async {
    await call('dsh/selectPermission', {'sessionId': sessionId, 'backend': backend, 'preset': preset});
  }

  /// Renames an Antigravity session (`dsh/sessionRename`).
  Future<void> renameSession(String sessionId, String title) async {
    await call('dsh/sessionRename', {'backend': backend, 'sessionId': sessionId, 'title': title.trim()});
  }

  /// Pins or unpins an Antigravity session (`dsh/sessionPin` / `dsh/sessionUnpin`).
  Future<void> setSessionPinned(String sessionId, {required bool pinned}) async {
    await call(pinned ? 'dsh/sessionPin' : 'dsh/sessionUnpin', {'backend': backend, 'sessionId': sessionId});
  }

  /// Lists workspace files via `dsh/toolCall` (`workspaceFiles/list`).
  Future<({String path, List<RemoteFileEntry> entries, bool truncated})> listWorkspaceFiles(
    String sessionId, {
    String path = '.',
  }) async {
    final wire = path.isEmpty ? '.' : path;
    final res = await call('dsh/toolCall', {
      'sessionId': sessionId,
      'backend': backend,
      'endpoint': 'workspaceFiles/list',
      'args': {'workspaceFileScopeId': scopedWorkspaceId(sessionId), 'path': wire},
    });
    final unwrapped = CodexRemoteAdapter.unwrapWorkspaceToolResponse(res);
    return CodexRemoteAdapter.parseWorkspaceListing(unwrapped, fallbackPath: wire == '.' ? '' : wire);
  }

  /// Reads UTF-8 text from an Antigravity workspace file via `dsh/toolCall` (`workspaceFiles/read`).
  Future<RemoteFileContent> readWorkspaceFileText(
    String sessionId,
    String path, {
    int offset = 0,
    int limit = 200000,
  }) async {
    final res = await call('dsh/toolCall', {
      'sessionId': sessionId,
      'backend': backend,
      'endpoint': 'workspaceFiles/read',
      'args': {
        'workspaceFileScopeId': scopedWorkspaceId(sessionId),
        'path': path,
        'range': {'offset': offset, 'limit': limit},
      },
    });
    final unwrapped = CodexRemoteAdapter.unwrapWorkspaceToolResponse(res);
    return CodexRemoteAdapter.parseWorkspaceText(unwrapped, fallbackPath: path, offset: offset);
  }

  /// Reads raw bytes from an Antigravity workspace file via `dsh/toolCall` (`workspaceFiles/readBytes`).
  Future<RemoteFileContent> readWorkspaceFileBytes(
    String sessionId,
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
      final length = min(_acpFileBytesWindow, maxBytes - offset);
      final res = await call('dsh/toolCall', {
        'sessionId': sessionId,
        'backend': backend,
        'endpoint': 'workspaceFiles/readBytes',
        'args': {
          'workspaceFileScopeId': scopedWorkspaceId(sessionId),
          'path': path,
          'options': {
            'range': {'offset': offset, 'length': length},
          },
        },
      });
      final unwrapped = CodexRemoteAdapter.unwrapWorkspaceToolResponse(res);
      final map = unwrapped is Map ? unwrapped : const <Object?, Object?>{};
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

  /// Uploads a file directly into the Antigravity session's workspace root via `workspace.upload.*`.
  Future<RemoteUploadedFile> uploadWorkspaceFile(
    String sessionId, {
    required String name,
    required Uint8List bytes,
    void Function(int sent, int total)? onProgress,
  }) {
    return uploadRemoteWorkspaceFile(
      rpc,
      scopedSessionId: scopedWorkspaceId(sessionId),
      name: name,
      bytes: bytes,
      uuidGenerator: _uuid,
      onProgress: onProgress,
    );
  }

  /// Sends a text/image prompt to an Antigravity session (`session/prompt`).
  /// Uses chunked transfer automatically when inline images are attached.
  Future<({bool inProgress, String? turnId, String? stopReason})> sendPrompt(
    String sessionId,
    String text, {
    List<({String mimeType, Uint8List bytes})> images = const [],
  }) async {
    final prompt = <Map<String, Object?>>[
      if (text.isNotEmpty) {'type': 'text', 'text': text},
      for (final img in images)
        {
          'type': 'image',
          'mimeType': img.mimeType,
          'data': base64Encode(img.bytes),
        },
    ];
    if (prompt.isEmpty) {
      return (inProgress: false, turnId: null, stopReason: null);
    }
    final result = await call(
      'session/prompt',
      {
        'sessionId': sessionId,
        'backend': backend,
        'prompt': prompt,
      },
      useTransfer: images.isNotEmpty,
      timeout: const Duration(seconds: 120),
    );
    if (result is Map) {
      final stopReason = _str(result['stopReason']);
      final accepted = result['accepted'] == true;
      final inProgress = stopReason == 'in_progress' || (accepted && stopReason == null);
      return (inProgress: inProgress, turnId: _str(result['turnId']), stopReason: stopReason);
    }
    return (inProgress: false, turnId: null, stopReason: null);
  }

  /// Cancels an active Antigravity prompt (`session/cancel`).
  Future<void> cancel(String sessionId) async {
    await call('session/cancel', {'sessionId': sessionId});
  }

  /// Responds to an Antigravity permission prompt (`allow-once` / `reject-once`).
  Future<void> respondApproval(String requestHandle, {required bool allow}) async {
    await rpc.call('agent.acp.respond', {
      'requestHandle': requestHandle,
      'decision': allow ? 'allow-once' : 'reject-once',
    });
  }

  /// Checks whether an `agent.acp.frame` payload belongs to [streamId] or [sessionId],
  /// matching `ds-harness-remote`'s `frameMatchesSubscription`.
  static bool frameMatchesSubscription(Map data, String streamId, String sessionId) {
    final sid = _str(data['streamId']);
    if (sid == streamId || sid == 'session:$sessionId') return true;
    if (_str(data['sessionId']) == sessionId) return true;
    final frame = data['frame'];
    if (frame is Map) {
      final params = frame['params'];
      if (params is Map) {
        if (_str(params['sessionId']) == sessionId) return true;
        final update = params['update'];
        if (update is Map && _str(update['sessionId']) == sessionId) return true;
      }
    }
    return false;
  }

  /// Subscribes to live `agent.acp.frame` events for [sessionId].
  Future<AgyStreamHandle> subscribe(
    String sessionId, {
    required void Function(Map<String, Object?> data) onFrame,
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
      if (data is! Map) return;
      if (event.event == 'agent.acp.stream.closed' && data['streamId'] == streamId) {
        if (closed) return;
        markClosed();
        onClosed?.call(_str(data['reason']) ?? 'closed');
        return;
      }
      if (event.event == 'agent.acp.frame') {
        if (!frameMatchesSubscription(data, streamId, sessionId)) return;
        onFrame(Map<String, Object?>.from(data));
      }
    });

    try {
      await rpc.call(
        'agent.acp.stream.open',
        {'streamId': streamId, 'sessionId': sessionId},
        timeout: const Duration(seconds: 20),
      );
    } catch (_) {
      markClosed();
      rethrow;
    }

    return AgyStreamHandle(
      streamId: streamId,
      onClose: () async {
        if (closed) return;
        markClosed();
        if (!rpc.isClosed) {
          await rpc
              .call('agent.acp.stream.close', {'streamId': streamId}, timeout: const Duration(seconds: 10))
              .then((_) {}, onError: (Object _) {});
        }
      },
    );
  }

  /// Projects `dsh/sessionHistory` events emitted by `ds-harness-remote`'s ACP history builder.
  static List<RemoteChatEntry> projectHistoryEvents(String sessionId, List rawEvents) {
    return projectWrappedHistoryEvents('agy:$sessionId', rawEvents).entries;
  }

  static ({String? currentModeId, List<RemoteModeOption> availableModes}) _parseModesPayload(Object? raw) {
    if (raw is! Map) return (currentModeId: null, availableModes: const []);
    final modes = <RemoteModeOption>[];
    final list = raw['availableModes'];
    if (list is List) {
      for (final m in list) {
        if (m is! Map) continue;
        final id = _str(m['id']);
        if (id == null || id.isEmpty) continue;
        modes.add(RemoteModeOption(id: id, name: _str(m['name']) ?? id, description: _str(m['description'])));
      }
    }
    return (currentModeId: _str(raw['currentModeId']), availableModes: modes);
  }

  /// Forks an Antigravity ACP session (`session/fork`) into a new branch conversation.
  Future<RemoteAgentConversation?> forkSession(
    String sessionId, {
    String? cwd,
    String? title,
  }) async {
    final res = await call('session/fork', {
      'sessionId': sessionId,
      'backend': backend,
    });
    final newId = res is Map ? (_str(res['sessionId']) ?? _str(res['conversationId']) ?? _str(res['id'])) : null;
    if (newId == null || newId.isEmpty) return null;
    return RemoteAgentConversation(
      id: newId,
      kind: RemoteAgentKind.antigravity,
      backendId: backend,
      title: title != null && title.isNotEmpty ? '$title (分支)' : 'Antigravity 分支对话',
      cwd: cwd,
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
  }

  /// Reads live 5-hour and weekly Antigravity quotas via `dsh/quotaStatus`.
  /// Degrades gracefully if the host has not enabled the quota RPC extension.
  Future<RemoteQuotaSnapshot> readQuota({bool refresh = false}) async {
    try {
      final res = await call(
        'dsh/quotaStatus',
        {'backend': backend, if (refresh) 'refresh': true},
        timeout: const Duration(seconds: 25),
      );
      return RemoteQuotaSnapshot.fromAgyJson(res);
    } on RemoteRpcException catch (e) {
      if (e.code == 'METHOD_NOT_ALLOWED') {
        return RemoteQuotaSnapshot(
          kind: RemoteAgentKind.antigravity,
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

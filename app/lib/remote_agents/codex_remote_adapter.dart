// [custom:remote-agents]
// Client adapter for ds-harness-remote's Codex App Server domain (`codex.app.*`).

import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:dsh_remote/dsh_remote.dart';

import 'remote_agent_models.dart';
import 'remote_agent_uuid.dart';

const int _codexTransferChunkBytes = 512 * 1024;
const int _codexMaxTransferBytes = 288 * 1024 * 1024;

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

/// Speaks `codex.app.*` RPCs and stream events over an authenticated [RemoteRpcClient].
class CodexRemoteAdapter {
  CodexRemoteAdapter(this.rpc, {String Function()? uuidGenerator})
    : _uuid = uuidGenerator ?? generateRemoteUuidV4;

  final RemoteRpcClient rpc;
  final String Function() _uuid;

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

  /// Loads both Codex workspaces (`project/list` + derived thread cwds) and conversations (`thread/list`).
  Future<({List<RemoteAgentWorkspace> workspaces, List<RemoteAgentConversation> conversations})> loadCatalog() async {
    final workspacesByKey = <String, RemoteAgentWorkspace>{};

    // 1. Explicit projects if advertised by Codex App Server (`sanitizeProject`
    //    returns `{ id, name, roots: [{ path }], position, createdAt, updatedAt }`).
    try {
      final projRes = await call('project/list', const {});
      final rawList = projRes is Map
          ? (projRes['data'] ?? projRes['projects'] ?? projRes['items'])
          : (projRes is List ? projRes : null);
      if (rawList is List) {
        for (final item in rawList) {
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
    } catch (_) {
      // Fall back to deriving workspaces from thread cwds.
    }

    // 2. Threads from thread/list.
    final threadsRes = await call('thread/list', const {'limit': 100});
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

  /// Loads full message history for a Codex thread (`thread/read`).
  Future<({RemoteAgentConversation? conversation, List<RemoteChatEntry> entries, String? activeTurnId})> loadHistory(
    String threadId,
  ) async {
    final Object? result;
    try {
      result = await call(
        'thread/read',
        {'threadId': threadId, 'includeTurns': true},
        useTransfer: true,
      );
    } on RemoteRpcException catch (e) {
      // Freshly created blank threads are not persisted on disk yet; treat as empty history.
      if (e.code == 'CODEX_UPSTREAM_ERROR' || e.code == 'CODEX_THREAD_UNMATERIALIZED') {
        return (conversation: null, entries: const <RemoteChatEntry>[], activeTurnId: null);
      }
      rethrow;
    }
    if (result is! Map || result['thread'] is! Map) {
      return (conversation: null, entries: const <RemoteChatEntry>[], activeTurnId: null);
    }
    return parseThreadHistory(threadId, result['thread'] as Map);
  }

  /// Parses a `thread` payload from `thread/read` into conversation metadata, entries, and active turn ID.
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
  Future<RemoteAgentConversation> createThread(String cwd) async {
    final result = await call('thread/start', {'cwd': cwd});
    if (result is Map && result['thread'] is Map) {
      final parsed = parseThread(result['thread'] as Map);
      if (parsed != null) return parsed;
    }
    throw const RemoteRpcException('INVALID_RESPONSE', 'Codex thread/start returned no thread.', isLocal: true);
  }

  /// Resumes a persisted Codex thread into Codex App Server memory before sending a turn.
  Future<void> resumeThread(String threadId) async {
    await call('thread/resume', {'threadId': threadId});
  }

  /// Sends a text prompt to a Codex thread (`thread/resume` + `turn/start`).
  /// Returns the new turnId if provided.
  Future<String?> sendPrompt(String threadId, String text) async {
    // Persisted threads (or threads unloaded via thread_unload_delay_secs=0)
    // must be resumed before turn/start.
    try {
      await resumeThread(threadId);
    } on RemoteRpcException catch (e) {
      if (e.code != 'CODEX_UPSTREAM_ERROR' && e.code != 'CODEX_THREAD_UNMATERIALIZED') rethrow;
    }
    final result = await call('turn/start', {
      'threadId': threadId,
      'input': [
        {'type': 'text', 'text': text},
      ],
    });
    if (result is Map) {
      final turn = result['turn'];
      if (turn is Map) return _str(turn['id']);
      return _str(result['turnId']);
    }
    return null;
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

    void flushAssistant(String suffix) {
      if (assistantText.isEmpty && assistantReasoning.isEmpty && assistantTools.isEmpty) return;
      entries.add(
        RemoteChatEntry(
          id: 'codex:$threadId:$turnId:a:$suffix',
          role: RemoteMessageRole.assistant,
          text: assistantText.toString().trim(),
          reasoning: assistantReasoning.toString().trim(),
          tools: List<RemoteToolStep>.unmodifiable(assistantTools),
        ),
      );
      assistantReasoning.clear();
      assistantText.clear();
      assistantTools.clear();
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
        assistantTools.add(
          RemoteToolStep(
            id: itemId,
            name: '文件变更',
            output: summary.isNotEmpty ? summary : _extractItemText(raw),
            status: _projectStatus(_str(raw['status'])),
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
        assistantTools.add(
          RemoteToolStep(
            id: itemId,
            name: path != null && path.isNotEmpty ? '查看图片: ${remoteWorkspaceBasename(path)}' : '查看图片',
            status: _projectStatus(_str(raw['status'])),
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

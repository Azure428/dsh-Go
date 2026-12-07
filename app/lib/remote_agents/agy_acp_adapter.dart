// [custom:remote-agents]
// Client adapter for ds-harness-remote's Antigravity ACP domain (`agent.acp.*`).

import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:dsh_remote/dsh_remote.dart';

import 'remote_agent_models.dart';
import 'remote_agent_uuid.dart';

const int _acpTransferChunkBytes = 512 * 1024;
const int _acpMaxTransferBytes = 288 * 1024 * 1024;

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

/// Speaks `agent.acp.*` RPCs and stream events for `backend: "antigravity"`.
class AgyAcpAdapter {
  AgyAcpAdapter(this.rpc, {this.backend = 'antigravity', String Function()? uuidGenerator})
    : _uuid = uuidGenerator ?? generateRemoteUuidV4;

  final RemoteRpcClient rpc;
  final String backend;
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

  /// Loads Antigravity workspaces (`dsh/workspaceList`) and conversations across them (`dsh/sessionList`).
  Future<({List<RemoteAgentWorkspace> workspaces, List<RemoteAgentConversation> conversations})> loadCatalog() async {
    final rawWorkspaces = await call('dsh/workspaceList', {'backend': backend});
    final workspaces = <RemoteAgentWorkspace>[];
    if (rawWorkspaces is List) {
      for (final raw in rawWorkspaces) {
        if (raw is! Map) continue;
        final path = _str(raw['path']) ?? _str(raw['cwd']);
        if (path == null || path.isEmpty) continue;
        workspaces.add(
          RemoteAgentWorkspace(
            path: path,
            name: _str(raw['title']) ?? _str(raw['name']) ?? remoteWorkspaceBasename(path),
            updatedAtMs: _ts(raw['updatedAt']),
          ),
        );
      }
    }

    final conversationsById = <String, RemoteAgentConversation>{};
    Object? lastError;
    var anySucceeded = false;

    Future<void> fetchForPath(String path) async {
      try {
        final res = await call('dsh/sessionList', {'path': path, 'backend': backend, 'limit': 100});
        anySucceeded = true;
        final items = res is Map ? res['items'] : (res is List ? res : null);
        if (items is List) {
          for (final raw in items) {
            if (raw is! Map) continue;
            final id = _str(raw['conversationId']) ?? _str(raw['sessionId']) ?? _str(raw['id']);
            if (id == null || id.isEmpty) continue;
            final title = _str(raw['title'])?.trim();
            final preview = _str(raw['preview'])?.trim();
            final itemCwd = _str(raw['cwd']) ?? _str(raw['path']) ?? (path.isNotEmpty ? path : null);
            final existing = conversationsById[id];
            if (existing != null) {
              if ((existing.cwd == null || existing.cwd!.isEmpty) && itemCwd != null && itemCwd.isNotEmpty) {
                conversationsById[id] = RemoteAgentConversation(
                  id: existing.id,
                  kind: existing.kind,
                  title: existing.title,
                  cwd: itemCwd,
                  preview: existing.preview,
                  model: existing.model,
                  status: existing.status,
                  updatedAtMs: existing.updatedAtMs,
                );
              }
              continue;
            }
            conversationsById[id] = RemoteAgentConversation(
              id: id,
              kind: RemoteAgentKind.antigravity,
              title: (title != null && title.isNotEmpty)
                  ? title
                  : (preview != null && preview.isNotEmpty ? preview : 'Antigravity 对话'),
              cwd: itemCwd,
              preview: preview,
              model: _str(raw['model']),
              status: raw['running'] == true ? 'running' : (_str(raw['status']) ?? 'idle'),
              updatedAtMs: _ts(raw['updatedAt']) > 0 ? _ts(raw['updatedAt']) : _ts(raw['createdAt']),
            );
          }
        }
      } catch (e) {
        lastError = e;
      }
    }

    // Fetch unfiltered catalog (`path: ""`) plus up to the first 12 workspaces so
    // both native ACP sessions and legacy workspace-scoped sessions are discovered.
    final targets = workspaces.take(12).toList();
    await Future.wait([
      fetchForPath(''),
      for (final w in targets) fetchForPath(w.path),
    ]);

    if (!anySucceeded && lastError != null) {
      throw lastError!;
    }

    final conversations = conversationsById.values.toList()
      ..sort((a, b) => b.updatedAtMs.compareTo(a.updatedAtMs));
    workspaces.sort((a, b) => b.updatedAtMs.compareTo(a.updatedAtMs));
    return (workspaces: workspaces, conversations: conversations);
  }

  /// Loads persisted history for an Antigravity ACP session (`dsh/sessionHistory`).
  Future<({List<RemoteChatEntry> entries, bool running})> loadHistory(String sessionId) async {
    final result = await call(
      'dsh/sessionHistory',
      {'sessionId': sessionId, 'backend': backend},
      useTransfer: true,
      timeout: const Duration(seconds: 120),
    );
    if (result is! Map) {
      return (entries: const <RemoteChatEntry>[], running: false);
    }
    final running = result['running'] == true;
    final rawEvents = result['events'];
    if (rawEvents is! List) {
      return (entries: const <RemoteChatEntry>[], running: running);
    }
    return (entries: projectHistoryEvents(sessionId, rawEvents), running: running);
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
      title: '新 Antigravity 对话',
      cwd: cwd,
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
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

  /// Sends a text prompt to an Antigravity session (`session/prompt`).
  /// Note: `ds-harness-remote` automatically runs `session/load` before prompting
  /// and returns immediately with `{ accepted: true, stopReason: "in_progress", turnId }`
  /// while streaming live `agent.acp.frame` updates until `prompt_completed` / `prompt_failed`.
  Future<({bool inProgress, String? turnId, String? stopReason})> sendPrompt(
    String sessionId,
    String text,
  ) async {
    final result = await call(
      'session/prompt',
      {
        'sessionId': sessionId,
        'backend': backend,
        'prompt': [
          {'type': 'text', 'text': text},
        ],
      },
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
  /// Handles both wrapped `{ type: "event", event: { type, seq, time, data } }` (standard
  /// host format from `AcpHistoryAccumulator` and `hydrateTranscriptRecords`) and unwrapped events.
  static List<RemoteChatEntry> projectHistoryEvents(String sessionId, List rawEvents) {
    final entries = <RemoteChatEntry>[];
    final toolIndexByCallId = <String, ({int entryIdx, int toolIdx})>{};

    int ensureAssistantEntry(String idHint) {
      if (entries.isNotEmpty && entries.last.role == RemoteMessageRole.assistant) {
        return entries.length - 1;
      }
      entries.add(RemoteChatEntry(id: 'agy:$sessionId:a:$idHint', role: RemoteMessageRole.assistant));
      return entries.length - 1;
    }

    for (var i = 0; i < rawEvents.length; i++) {
      final raw = rawEvents[i];
      if (raw is! Map) continue;
      // Unwrap `{ type: "event", event: { type, seq, time, data } }`.
      final ev = raw['event'] is Map ? (raw['event'] as Map) : raw;
      final type = _str(ev['type']) ?? '';
      final payload = ev['data'] is Map ? (ev['data'] as Map) : ev;

      if (type == 'message' || type == 'user/message' || type == 'assistant/message') {
        final msg = payload['message'] is Map ? (payload['message'] as Map) : payload;
        final role = _str(msg['role']) ?? (type.startsWith('user') ? 'user' : 'assistant');
        final content = msg['content'];
        final extracted = _extractContentParts(content);
        if (role == 'user') {
          if (extracted.text.isNotEmpty) {
            entries.add(
              RemoteChatEntry(
                id: 'agy:$sessionId:u:${_str(msg['id']) ?? i}',
                role: RemoteMessageRole.user,
                text: extracted.text,
              ),
            );
          }
        } else {
          if (extracted.text.isNotEmpty || extracted.reasoning.isNotEmpty) {
            final idx = ensureAssistantEntry('${_str(msg['id']) ?? i}');
            final cur = entries[idx];
            entries[idx] = cur.copyWith(
              text: _joinBlocks(cur.text, extracted.text),
              reasoning: _joinBlocks(cur.reasoning, extracted.reasoning),
            );
          }
        }
      } else if (type == 'tool/call') {
        final callId = _str(payload['callId']) ?? _str(payload['toolCallId']) ?? 'tool-$i';
        final name = _str(payload['name']) ?? _str(payload['toolName']) ?? '工具调用';
        final args = _str(payload['arguments']);
        final rawStatus = _str(payload['status']);
        final status = rawStatus == 'failed' ? 'failed' : 'completed';
        final idx = ensureAssistantEntry('t$i');
        final cur = entries[idx];
        final tools = [...cur.tools, RemoteToolStep(id: callId, name: name, inputSummary: args, status: status)];
        entries[idx] = cur.copyWith(tools: tools);
        toolIndexByCallId[callId] = (entryIdx: idx, toolIdx: tools.length - 1);
      } else if (type == 'tool/result') {
        final msg = payload['message'] is Map ? (payload['message'] as Map) : payload;
        final content = msg['content'];
        if (content is List) {
          for (final block in content) {
            if (block is! Map) continue;
            final callId = _str(block['toolCallId']) ?? _str(payload['callId']);
            final loc = callId == null ? null : toolIndexByCallId[callId];
            if (loc == null) continue;
            final outText = _extractContentParts(block['content']).text;
            final isErr = block['isError'] == true;
            final cur = entries[loc.entryIdx];
            final updatedTools = [...cur.tools];
            updatedTools[loc.toolIdx] = updatedTools[loc.toolIdx].copyWith(
              output: outText.isNotEmpty ? outText : updatedTools[loc.toolIdx].output,
              status: isErr ? 'failed' : 'completed',
            );
            entries[loc.entryIdx] = cur.copyWith(tools: updatedTools);
          }
        }
      } else if (type == 'error' || type == 'turn/error') {
        final msg = _str(payload['message']) ?? _str(payload['error']) ?? '执行出错';
        entries.add(RemoteChatEntry(id: 'agy:$sessionId:err:$i', role: RemoteMessageRole.error, text: msg));
      }
    }
    return entries;
  }

  static ({String text, String reasoning}) _extractContentParts(Object? content) {
    if (content is String) return (text: content, reasoning: '');
    if (content is! List) return (text: '', reasoning: '');
    final textBuf = StringBuffer();
    final reasonBuf = StringBuffer();
    for (final item in content) {
      if (item is String) {
        if (textBuf.isNotEmpty) textBuf.writeln();
        textBuf.write(item);
      } else if (item is Map) {
        final t = _str(item['type']);
        final txt = _str(item['text']);
        if (txt == null || txt.isEmpty) continue;
        if (t == 'reasoning' || t == 'thinking') {
          if (reasonBuf.isNotEmpty) reasonBuf.writeln();
          reasonBuf.write(txt);
        } else if (t == 'text' || t == null) {
          if (textBuf.isNotEmpty) textBuf.writeln();
          textBuf.write(txt);
        }
      }
    }
    return (text: textBuf.toString().trim(), reasoning: reasonBuf.toString().trim());
  }

  static String _joinBlocks(String a, String b) {
    if (a.isEmpty) return b;
    if (b.isEmpty) return a;
    return '$a\n\n$b';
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
}

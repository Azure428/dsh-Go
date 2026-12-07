// [custom:remote-agents]
// Riverpod state management for remote Codex & Antigravity (ACP) agents.
// Reads the live RemoteTunnelCarrier from dsh-Go's existing activeConnectionProvider
// without modifying any upstream state providers.

import 'dart:async';

import 'package:dsh_remote/dsh_remote.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../state/connection_state.dart';
import '../state/hosts_state.dart';
import 'agy_acp_adapter.dart';
import 'codex_remote_adapter.dart';
import 'remote_agent_models.dart';

/// Current [RemoteTunnelCarrier] when connected to a ds-harness-remote host, else null.
final remoteAgentCarrierProvider = Provider<RemoteTunnelCarrier?>((ref) {
  final conn = ref.watch(activeConnectionProvider).value;
  if (conn == null || conn.kind != HostKind.relay) return null;
  final carrier = conn.client.remoteCarrier;
  if (carrier == null || carrier.isClosed) return null;
  return carrier;
});

/// Live [RemoteHostSession] stream from the active [RemoteTunnelCarrier].
final remoteAgentHostSessionProvider = StreamProvider<RemoteHostSession?>((ref) {
  final carrier = ref.watch(remoteAgentCarrierProvider);
  if (carrier == null) return Stream<RemoteHostSession?>.value(null);
  return Stream<RemoteHostSession?>.multi((controller) {
    controller.add(carrier.session);
    final sub = carrier.sessions.listen(controller.add);
    controller.onCancel = sub.cancel;
  });
});

/// Active [RemoteRpcClient] for the connected ds-harness-remote host, else null.
final remoteAgentRpcProvider = Provider<RemoteRpcClient?>((ref) {
  final carrier = ref.watch(remoteAgentCarrierProvider);
  final session = ref.watch(remoteAgentHostSessionProvider).value ?? carrier?.session;
  if (session == null || session.isClosed) return null;
  return session.rpc;
});

/// Capabilities (Codex / Antigravity) advertised by the current remote host.
final remoteAgentCapabilitiesProvider = Provider<RemoteAgentCapabilities>((ref) {
  final carrier = ref.watch(remoteAgentCarrierProvider);
  if (carrier == null) return const RemoteAgentCapabilities();
  final session = ref.watch(remoteAgentHostSessionProvider).value ?? carrier.session;
  final caps = session != null && !session.isClosed ? session.capabilities : carrier.capabilities;
  return RemoteAgentCapabilities.fromHostSession(
    capabilities: caps,
    workspaceTypes: session?.workspaceTypes,
  );
});

/// Active backend selected in the sessions drawer (DSH / Codex / Antigravity).
class RemoteAgentBackendController extends Notifier<RemoteAgentKind> {
  @override
  RemoteAgentKind build() {
    ref.listen<RemoteAgentCapabilities>(remoteAgentCapabilitiesProvider, (_, next) {
      if (state != RemoteAgentKind.dsh && !next.supports(state)) {
        state = RemoteAgentKind.dsh;
      }
    });
    ref.listen<HostRef>(activeHostProvider, (prev, next) {
      if (prev != next && state != RemoteAgentKind.dsh) {
        state = RemoteAgentKind.dsh;
      }
    });
    return RemoteAgentKind.dsh;
  }

  void select(RemoteAgentKind kind) {
    if (kind == RemoteAgentKind.dsh) {
      state = RemoteAgentKind.dsh;
      return;
    }
    final caps = ref.read(remoteAgentCapabilitiesProvider);
    if (caps.supports(kind)) {
      state = kind;
    }
  }
}

final remoteAgentBackendProvider = NotifierProvider<RemoteAgentBackendController, RemoteAgentKind>(
  RemoteAgentBackendController.new,
);

/// True when the main shell should display [RemoteAgentChatScreen] instead of DSH [ChatScreen].
final isCustomRemoteAgentActiveProvider = Provider<bool>((ref) {
  final backend = ref.watch(remoteAgentBackendProvider);
  if (backend == RemoteAgentKind.dsh) return false;
  return ref.watch(remoteAgentCapabilitiesProvider).supports(backend);
});

// ---------------------------------------------------------------------------
// Workspace & conversation catalog state
// ---------------------------------------------------------------------------

@immutable
class RemoteAgentCatalogState {
  const RemoteAgentCatalogState({
    this.kind = RemoteAgentKind.dsh,
    this.workspaces = const [],
    this.conversations = const [],
    this.selectedWorkspacePath,
    this.loading = false,
    this.error,
  });

  final RemoteAgentKind kind;
  final List<RemoteAgentWorkspace> workspaces;
  final List<RemoteAgentConversation> conversations;
  final String? selectedWorkspacePath;
  final bool loading;
  final String? error;

  List<RemoteAgentConversation> get filteredConversations {
    final filter = selectedWorkspacePath;
    if (filter == null || filter.isEmpty) return conversations;
    final normFilter = _norm(filter);
    return conversations.where((c) => c.cwd != null && _norm(c.cwd!) == normFilter).toList();
  }

  RemoteAgentCatalogState copyWith({
    RemoteAgentKind? kind,
    List<RemoteAgentWorkspace>? workspaces,
    List<RemoteAgentConversation>? conversations,
    Object? selectedWorkspacePath = _sentinel,
    bool? loading,
    Object? error = _sentinel,
  }) {
    return RemoteAgentCatalogState(
      kind: kind ?? this.kind,
      workspaces: workspaces ?? this.workspaces,
      conversations: conversations ?? this.conversations,
      selectedWorkspacePath: identical(selectedWorkspacePath, _sentinel)
          ? this.selectedWorkspacePath
          : selectedWorkspacePath as String?,
      loading: loading ?? this.loading,
      error: identical(error, _sentinel) ? this.error : error as String?,
    );
  }

  static String _norm(String p) => p.replaceAll('\\', '/').replaceAll(RegExp(r'/+$'), '').toLowerCase();
}

const Object _sentinel = Object();

class RemoteAgentCatalogController extends Notifier<RemoteAgentCatalogState> {
  int _generation = 0;

  @override
  RemoteAgentCatalogState build() {
    final backend = ref.watch(remoteAgentBackendProvider);
    final session = ref.watch(remoteAgentHostSessionProvider).value;
    if (backend == RemoteAgentKind.dsh || session == null || session.isClosed) {
      return RemoteAgentCatalogState(kind: backend);
    }
    Future<void>.microtask(refresh);
    return RemoteAgentCatalogState(kind: backend, loading: true);
  }

  void selectWorkspace(String? path) {
    state = state.copyWith(selectedWorkspacePath: path);
  }

  Future<void> refresh() async {
    final backend = ref.read(remoteAgentBackendProvider);
    final carrier = ref.read(remoteAgentCarrierProvider);
    final session = ref.read(remoteAgentHostSessionProvider).value ?? carrier?.session;
    if (backend == RemoteAgentKind.dsh || session == null || session.isClosed) return;

    final gen = ++_generation;
    state = state.copyWith(kind: backend, loading: true, error: null);
    try {
      final result = switch (backend) {
        RemoteAgentKind.codex => await CodexRemoteAdapter(session.rpc).loadCatalog(),
        RemoteAgentKind.antigravity => await AgyAcpAdapter(session.rpc).loadCatalog(),
        RemoteAgentKind.dsh => (workspaces: const <RemoteAgentWorkspace>[], conversations: const <RemoteAgentConversation>[]),
      };
      if (!ref.mounted || gen != _generation) return;
      state = state.copyWith(
        kind: backend,
        workspaces: result.workspaces,
        conversations: result.conversations,
        loading: false,
        error: null,
      );
    } catch (e) {
      if (!ref.mounted || gen != _generation) return;
      state = state.copyWith(loading: false, error: _friendlyError(e));
    }
  }

  Future<RemoteAgentConversation?> createConversation(String cwd) async {
    final backend = ref.read(remoteAgentBackendProvider);
    final carrier = ref.read(remoteAgentCarrierProvider);
    final session = ref.read(remoteAgentHostSessionProvider).value ?? carrier?.session;
    if (backend == RemoteAgentKind.dsh || session == null || session.isClosed) return null;

    final created = switch (backend) {
      RemoteAgentKind.codex => await CodexRemoteAdapter(session.rpc).createThread(cwd),
      RemoteAgentKind.antigravity => await AgyAcpAdapter(session.rpc).createSession(cwd),
      RemoteAgentKind.dsh => null,
    };
    if (created == null || !ref.mounted) return null;
    final nextConvs = [created, ...state.conversations.where((c) => c.id != created.id)];
    state = state.copyWith(conversations: nextConvs);
    return created;
  }

  void upsertConversation(RemoteAgentConversation conv) {
    if (conv.kind != state.kind) return;
    final next = [conv, ...state.conversations.where((c) => c.id != conv.id)];
    state = state.copyWith(conversations: next);
  }
}

final remoteAgentCatalogProvider = NotifierProvider<RemoteAgentCatalogController, RemoteAgentCatalogState>(
  RemoteAgentCatalogController.new,
);

// ---------------------------------------------------------------------------
// Active conversation chat & streaming state
// ---------------------------------------------------------------------------

@immutable
class RemoteAgentChatState {
  const RemoteAgentChatState({
    this.conversation,
    this.entries = const [],
    this.loading = false,
    this.streaming = false,
    this.activeTurnId,
    this.pendingApprovals = const [],
    this.error,
  });

  final RemoteAgentConversation? conversation;
  final List<RemoteChatEntry> entries;
  final bool loading;
  final bool streaming;
  final String? activeTurnId;
  final List<RemoteApprovalRequest> pendingApprovals;
  final String? error;

  RemoteAgentChatState copyWith({
    Object? conversation = _sentinel,
    List<RemoteChatEntry>? entries,
    bool? loading,
    bool? streaming,
    Object? activeTurnId = _sentinel,
    List<RemoteApprovalRequest>? pendingApprovals,
    Object? error = _sentinel,
  }) {
    return RemoteAgentChatState(
      conversation: identical(conversation, _sentinel) ? this.conversation : conversation as RemoteAgentConversation?,
      entries: entries ?? this.entries,
      loading: loading ?? this.loading,
      streaming: streaming ?? this.streaming,
      activeTurnId: identical(activeTurnId, _sentinel) ? this.activeTurnId : activeTurnId as String?,
      pendingApprovals: pendingApprovals ?? this.pendingApprovals,
      error: identical(error, _sentinel) ? this.error : error as String?,
    );
  }
}

class RemoteAgentChatController extends Notifier<RemoteAgentChatState> {
  CodexStreamHandle? _codexStream;
  AgyStreamHandle? _agyStream;
  int _openSeq = 0;

  @override
  RemoteAgentChatState build() {
    ref.onDispose(() => unawaited(_closeStreams()));
    ref.listen<RemoteAgentKind>(remoteAgentBackendProvider, (prev, next) {
      if (prev != next) {
        unawaited(_closeStreams());
        state = const RemoteAgentChatState();
      }
    });
    ref.listen<AsyncValue<RemoteHostSession?>>(remoteAgentHostSessionProvider, (prev, next) {
      final prevSess = prev?.value;
      final nextSess = next.value;
      if (prevSess != nextSess && nextSess != null && !nextSess.isClosed) {
        final conv = state.conversation;
        if (conv != null && ref.read(remoteAgentBackendProvider) == conv.kind) {
          unawaited(openConversation(conv));
        }
      }
    });
    return const RemoteAgentChatState();
  }

  RemoteRpcClient? _rpc() => ref.read(remoteAgentRpcProvider);

  Future<void> _closeStreams() async {
    final c = _codexStream;
    final a = _agyStream;
    _codexStream = null;
    _agyStream = null;
    if (c != null) await c.close();
    if (a != null) await a.close();
  }

  void clearSelection() {
    _openSeq++;
    unawaited(_closeStreams());
    state = const RemoteAgentChatState();
  }

  Future<void> openConversation(RemoteAgentConversation conv) async {
    final rpc = _rpc();
    if (rpc == null) {
      state = RemoteAgentChatState(conversation: conv, error: '远程主机未连接');
      return;
    }

    final seq = ++_openSeq;
    await _closeStreams();
    state = RemoteAgentChatState(conversation: conv, loading: true);

    try {
      if (conv.kind == RemoteAgentKind.codex) {
        final adapter = CodexRemoteAdapter(rpc);
        final history = await adapter.loadHistory(conv.id);
        if (!ref.mounted || seq != _openSeq) return;
        final updatedConv = history.conversation ?? conv;
        state = RemoteAgentChatState(
          conversation: updatedConv,
          entries: history.entries,
          loading: false,
          streaming: updatedConv.isRunning || history.activeTurnId != null,
          activeTurnId: history.activeTurnId,
        );
        _codexStream = await adapter.subscribe(
          conv.id,
          onFrame: (frame) {
            if (!ref.mounted || seq != _openSeq) return;
            _handleCodexFrame(frame);
          },
          onClosed: (_) {
            if (!ref.mounted || seq != _openSeq) return;
            _finishStreaming();
          },
        );
      } else if (conv.kind == RemoteAgentKind.antigravity) {
        final adapter = AgyAcpAdapter(rpc);
        final history = await adapter.loadHistory(conv.id);
        if (!ref.mounted || seq != _openSeq) return;
        state = RemoteAgentChatState(
          conversation: conv,
          entries: history.entries,
          loading: false,
          streaming: history.running,
        );
        _agyStream = await adapter.subscribe(
          conv.id,
          onFrame: (data) {
            if (!ref.mounted || seq != _openSeq) return;
            _handleAgyFrame(data);
          },
          onClosed: (_) {
            if (!ref.mounted || seq != _openSeq) return;
            _finishStreaming();
          },
        );
      }
    } catch (e) {
      if (!ref.mounted || seq != _openSeq) return;
      state = state.copyWith(loading: false, error: _friendlyError(e));
    }
  }

  Future<void> sendMessage(String rawText) async {
    final text = rawText.trim();
    if (text.isEmpty) return;
    final rpc = _rpc();
    if (rpc == null) {
      state = state.copyWith(error: '远程主机未连接');
      return;
    }

    var conv = state.conversation;
    if (conv == null) {
      // Auto-create a conversation in the selected or first available workspace.
      final catalog = ref.read(remoteAgentCatalogProvider);
      final cwd = catalog.selectedWorkspacePath ?? (catalog.workspaces.isNotEmpty ? catalog.workspaces.first.path : null);
      if (cwd == null || cwd.isEmpty) {
        state = state.copyWith(error: '请先在左侧抽屉选择一个工作区或已有对话');
        return;
      }
      final created = await ref.read(remoteAgentCatalogProvider.notifier).createConversation(cwd);
      if (created == null || !ref.mounted) return;
      await openConversation(created);
      if (!ref.mounted) return;
      conv = state.conversation ?? created;
    }

    final userEntry = RemoteChatEntry(
      id: 'local-u-${DateTime.now().microsecondsSinceEpoch}',
      role: RemoteMessageRole.user,
      text: text,
    );
    final assistantPlaceholder = RemoteChatEntry(
      id: 'local-a-${DateTime.now().microsecondsSinceEpoch}',
      role: RemoteMessageRole.assistant,
      streaming: true,
    );
    state = state.copyWith(
      entries: [...state.entries, userEntry, assistantPlaceholder],
      streaming: true,
      error: null,
    );

    try {
      if (conv.kind == RemoteAgentKind.codex) {
        final turnId = await CodexRemoteAdapter(rpc).sendPrompt(conv.id, text);
        if (!ref.mounted) return;
        if (turnId != null) {
          state = state.copyWith(activeTurnId: turnId);
        }
      } else if (conv.kind == RemoteAgentKind.antigravity) {
        final res = await AgyAcpAdapter(rpc).sendPrompt(conv.id, text);
        if (!ref.mounted) return;
        if (res.turnId != null) {
          state = state.copyWith(activeTurnId: res.turnId);
        }
        // `session/prompt` returns `{ accepted: true, stopReason: "in_progress" }`
        // immediately while streaming chunks over `agent.acp.frame`; only finish now
        // if the host reported a terminal non-in-progress outcome.
        if (!res.inProgress) {
          _finishStreaming();
        }
      }
      final updated = conv.copyWith(updatedAtMs: DateTime.now().millisecondsSinceEpoch);
      ref.read(remoteAgentCatalogProvider.notifier).upsertConversation(updated);
    } catch (e) {
      if (!ref.mounted) return;
      _finishStreaming();
      state = state.copyWith(error: _friendlyError(e));
    }
  }

  Future<void> interrupt() async {
    final rpc = _rpc();
    final conv = state.conversation;
    if (rpc == null || conv == null) return;
    try {
      if (conv.kind == RemoteAgentKind.codex) {
        await CodexRemoteAdapter(rpc).interrupt(conv.id, turnId: state.activeTurnId);
      } else if (conv.kind == RemoteAgentKind.antigravity) {
        await AgyAcpAdapter(rpc).cancel(conv.id);
      }
      if (!ref.mounted) return;
      _finishStreaming();
    } catch (e) {
      if (!ref.mounted) return;
      state = state.copyWith(error: _friendlyError(e));
    }
  }

  Future<void> respondApproval(RemoteApprovalRequest req, {required bool allow}) async {
    final rpc = _rpc();
    if (rpc == null) return;
    state = state.copyWith(
      pendingApprovals: state.pendingApprovals.where((a) => a.requestHandle != req.requestHandle).toList(),
    );
    try {
      if (req.kind == RemoteAgentKind.codex) {
        await CodexRemoteAdapter(rpc).respondApproval(req.requestHandle, accept: allow);
      } else if (req.kind == RemoteAgentKind.antigravity) {
        await AgyAcpAdapter(rpc).respondApproval(req.requestHandle, allow: allow);
      }
    } catch (e) {
      if (!ref.mounted) return;
      state = state.copyWith(error: _friendlyError(e));
    }
  }

  // -------------------------------------------------------------------------
  // Live stream reducers
  // -------------------------------------------------------------------------

  void _handleCodexFrame(Map<String, Object?> frame) {
    final method = frame['method'] as String? ?? '';
    final params = frame['params'] is Map ? Map<String, Object?>.from(frame['params'] as Map) : const <String, Object?>{};

    if (method == 'turn/started') {
      final turn = params['turn'];
      final turnId = turn is Map ? turn['id'] as String? : null;
      _ensureStreamingAssistant();
      state = state.copyWith(streaming: true, activeTurnId: turnId);
      return;
    }

    if (method == 'item/agentMessage/delta') {
      final delta = params['delta'] as String? ?? '';
      if (delta.isEmpty) return;
      _updateStreamingAssistant((cur) => cur.copyWith(text: '${cur.text}$delta', streaming: true));
      return;
    }

    if (method == 'item/reasoning/summaryTextDelta' ||
        method == 'item/reasoning/textDelta' ||
        method == 'item/plan/delta') {
      final delta = params['delta'] as String? ?? '';
      if (delta.isEmpty) return;
      _updateStreamingAssistant((cur) => cur.copyWith(reasoning: '${cur.reasoning}$delta', streaming: true));
      return;
    }

    if (method == 'item/started' || method == 'item/completed') {
      final item = params['item'];
      if (item is! Map) return;
      final type = item['type'] as String? ?? '';
      final itemId = item['id'] as String? ?? 'tool-${DateTime.now().microsecondsSinceEpoch}';
      if (type == 'agentMessage') {
        if (method == 'item/started') {
          // Separate consecutive agentMessage blocks within a single multi-step turn.
          _updateStreamingAssistant(
            (cur) => cur.text.isNotEmpty && !cur.text.endsWith('\n\n')
                ? cur.copyWith(text: '${cur.text}\n\n', streaming: true)
                : cur,
          );
          return;
        }
        if (method == 'item/completed') {
          final fullText = _extractAnyText(item);
          if (fullText.isNotEmpty) {
            _updateStreamingAssistant((cur) {
              // Avoid overwriting earlier paragraphs in multi-item turns.
              if (cur.text.isEmpty || fullText.startsWith(cur.text)) {
                return cur.copyWith(text: fullText);
              }
              if (cur.text.endsWith(fullText)) return cur;
              return cur.copyWith(text: '${cur.text}\n\n$fullText');
            });
          }
          return;
        }
      }
      if (type == 'commandExecution' || type == 'fileChange' || type.contains('Tool') || type.contains('tool')) {
        final name = type == 'commandExecution'
            ? '命令: ${_extractCommandText(item['command'])}'
            : (type == 'fileChange' ? '文件变更' : (item['toolName'] as String? ?? item['name'] as String? ?? type));
        final out = item['aggregatedOutput'] as String? ?? item['output'] as String? ?? _extractAnyText(item);
        final status = method == 'item/completed'
            ? (item['status'] == 'failed' ? 'failed' : 'completed')
            : 'running';
        _upsertToolStep(itemId, name: name, output: out.isNotEmpty ? out : null, status: status);
      }
      return;
    }

    if (method == 'item/commandExecution/outputDelta' ||
        method == 'item/fileChange/outputDelta' ||
        method == 'item/mcpToolCall/progress') {
      final itemId = params['itemId'] as String?;
      final delta = (method == 'item/mcpToolCall/progress' ? params['message'] : params['delta']) as String? ?? '';
      if (itemId == null || delta.isEmpty) return;
      _appendToolOutput(itemId, delta, fallbackName: method.contains('fileChange') ? '文件变更' : '执行命令');
      return;
    }

    if (method == 'item/commandExecution/requestApproval' || method == 'item/fileChange/requestApproval') {
      final handle = params['requestHandle'] as String?;
      if (handle == null || handle.isEmpty) return;
      final isFile = method.contains('fileChange');
      final detail = isFile
          ? (params['reason'] as String? ?? '请求修改工作区文件')
          : (_extractCommandText(params['command']).isNotEmpty
                ? _extractCommandText(params['command'])
                : (params['reason'] as String? ?? '请求执行命令'));
      _addApproval(
        RemoteApprovalRequest(
          requestHandle: handle,
          kind: RemoteAgentKind.codex,
          toolName: isFile ? 'Codex 文件修改审批' : 'Codex 命令执行审批',
          detail: detail,
          method: method,
        ),
      );
      return;
    }

    if (method == 'thread/name/updated') {
      final name = (params['threadName'] as String?)?.trim();
      final conv = state.conversation;
      if (name != null && name.isNotEmpty && conv != null) {
        final updated = conv.copyWith(title: name);
        state = state.copyWith(conversation: updated);
        ref.read(remoteAgentCatalogProvider.notifier).upsertConversation(updated);
      }
      return;
    }

    if (method == 'turn/completed') {
      _finishStreaming();
      return;
    }

    if (method == 'thread/status/changed') {
      final status = params['status'];
      if (status is Map && (status['type'] == 'idle' || status['type'] == 'systemError')) {
        _finishStreaming();
      }
    }
  }

  void _handleAgyFrame(Map<String, Object?> data) {
    final frameObj = data['frame'];
    if (frameObj is! Map) return;
    final method = frameObj['method'] as String? ?? '';
    final params = frameObj['params'] is Map ? Map<String, Object?>.from(frameObj['params'] as Map) : const <String, Object?>{};

    if (method == 'session/request_permission' || method == 'cursor/create_plan' || method == 'cursor/ask_question') {
      final handle = params['requestHandle'] as String?;
      if (handle == null || handle.isEmpty) return;
      final toolCall = params['toolCall'] is Map ? params['toolCall'] as Map : null;
      final toolName = (params['toolName'] as String?) ??
          (toolCall?['title'] as String?) ??
          (params['title'] as String?) ??
          'Antigravity 权限审批';
      final rawInput = toolCall?['rawInput'];
      final detail = (params['reason'] as String?) ??
          (rawInput is Map ? rawInput['message'] as String? : null) ??
          rawInput?.toString();
      _addApproval(
        RemoteApprovalRequest(
          requestHandle: handle,
          kind: RemoteAgentKind.antigravity,
          toolName: toolName,
          detail: detail,
          method: method,
        ),
      );
      return;
    }

    if (method != 'session/update') return;
    final update = params['update'] is Map ? Map<String, Object?>.from(params['update'] as Map) : params;
    final kind = (update['sessionUpdate'] as String?) ?? (update['type'] as String?) ?? '';

    if (kind == 'session_info_update') {
      final title = (update['title'] as String?)?.trim();
      final conv = state.conversation;
      if (title != null && title.isNotEmpty && conv != null) {
        final updated = conv.copyWith(title: title);
        state = state.copyWith(conversation: updated);
        ref.read(remoteAgentCatalogProvider.notifier).upsertConversation(updated);
      }
      return;
    }

    if (kind == 'agent_message_chunk' || kind == 'agent_message') {
      final text = _extractAcpUpdateText(update);
      if (text.isEmpty) return;
      _updateStreamingAssistant((cur) => cur.copyWith(text: '${cur.text}$text', streaming: true));
      return;
    }

    if (kind == 'agent_thought_chunk' || kind == 'agent_thought') {
      final text = _extractAcpUpdateText(update);
      if (text.isEmpty) return;
      _updateStreamingAssistant((cur) => cur.copyWith(reasoning: '${cur.reasoning}$text', streaming: true));
      return;
    }

    if (kind == 'tool_call' || kind == 'tool_call_update') {
      final callId = (update['toolCallId'] as String?) ?? (update['callId'] as String?) ?? 'acp-tool';
      final name = (update['title'] as String?) ?? (update['toolName'] as String?) ?? (update['name'] as String?) ?? '工具调用';
      final rawStatus = update['status'] as String?;
      final status = rawStatus == 'completed'
          ? 'completed'
          : (rawStatus == 'failed' ? 'failed' : 'running');
      final rawOut = update['rawOutput'];
      final meta = update['_meta'] is Map ? update['_meta'] as Map : null;
      final termOut = meta != null && meta['terminal_output'] is Map ? (meta['terminal_output'] as Map)['data'] as String? : null;
      if (termOut != null && termOut.isNotEmpty) {
        _appendToolOutput(callId, termOut, fallbackName: name);
      } else {
        final contentText = _extractAcpToolContent(update['content']);
        final outStr = contentText.isNotEmpty
            ? contentText
            : (rawOut is String ? rawOut : rawOut?.toString());
        _upsertToolStep(callId, name: name, output: outStr, status: status);
      }
      return;
    }

    if (kind == 'prompt_completed' || kind == 'prompt_failed') {
      // If streaming was lossy, replay missed catchUp frames before closing the turn.
      final catchUp = update['catchUp'];
      if (catchUp is List && catchUp.isNotEmpty) {
        final hasStreamedContent =
            state.entries.isNotEmpty &&
            state.entries.last.streaming &&
            (state.entries.last.text.isNotEmpty ||
                state.entries.last.reasoning.isNotEmpty ||
                state.entries.last.tools.isNotEmpty);
        if (!hasStreamedContent) {
          for (final item in catchUp) {
            if (item is Map) {
              _handleAgyFrame(<String, Object?>{'frame': Map<String, Object?>.from(item)});
            }
          }
        }
      }
      if (kind == 'prompt_failed') {
        final msg = (update['error'] as String?) ??
            (update['message'] as String?) ??
            (update['code'] as String?) ??
            'Antigravity 执行失败';
        state = state.copyWith(error: msg);
      }
      _finishStreaming();
    }
  }

  void _ensureStreamingAssistant() {
    if (state.entries.isNotEmpty && state.entries.last.role == RemoteMessageRole.assistant && state.entries.last.streaming) {
      return;
    }
    state = state.copyWith(
      entries: [
        ...state.entries,
        RemoteChatEntry(
          id: 'stream-a-${DateTime.now().microsecondsSinceEpoch}',
          role: RemoteMessageRole.assistant,
          streaming: true,
        ),
      ],
    );
  }

  void _updateStreamingAssistant(RemoteChatEntry Function(RemoteChatEntry) transform) {
    _ensureStreamingAssistant();
    final list = [...state.entries];
    list[list.length - 1] = transform(list.last);
    state = state.copyWith(entries: list, streaming: true);
  }

  void _upsertToolStep(String id, {required String name, String? output, required String status}) {
    _updateStreamingAssistant((cur) {
      final tools = [...cur.tools];
      final idx = tools.indexWhere((t) => t.id == id);
      if (idx >= 0) {
        tools[idx] = tools[idx].copyWith(name: name, output: output ?? tools[idx].output, status: status);
      } else {
        tools.add(RemoteToolStep(id: id, name: name, output: output, status: status));
      }
      return cur.copyWith(tools: tools);
    });
  }

  void _appendToolOutput(String id, String delta, {required String fallbackName}) {
    _updateStreamingAssistant((cur) {
      final tools = [...cur.tools];
      final idx = tools.indexWhere((t) => t.id == id);
      if (idx >= 0) {
        final prev = tools[idx].output ?? '';
        tools[idx] = tools[idx].copyWith(output: '$prev$delta');
      } else {
        tools.add(RemoteToolStep(id: id, name: fallbackName, output: delta, status: 'running'));
      }
      return cur.copyWith(tools: tools);
    });
  }

  void _addApproval(RemoteApprovalRequest req) {
    if (state.pendingApprovals.any((a) => a.requestHandle == req.requestHandle)) return;
    state = state.copyWith(pendingApprovals: [...state.pendingApprovals, req]);
  }

  void _finishStreaming() {
    if (state.entries.isNotEmpty && state.entries.last.streaming) {
      final list = [...state.entries];
      final last = list.last;
      if (last.text.isEmpty && last.reasoning.isEmpty && last.tools.isEmpty) {
        list.removeLast();
      } else {
        list[list.length - 1] = last.copyWith(streaming: false);
      }
      state = state.copyWith(entries: list, streaming: false, activeTurnId: null);
    } else if (state.streaming || state.activeTurnId != null) {
      state = state.copyWith(streaming: false, activeTurnId: null);
    }
  }

  static String _extractAnyText(Map item) {
    if (item['text'] is String) return item['text'] as String;
    if (item['content'] is String) return item['content'] as String;
    final list = item['content'];
    if (list is List) {
      return list
          .map((e) => e is String ? e : (e is Map ? (e['text'] as String? ?? '') : ''))
          .where((s) => s.isNotEmpty)
          .join('\n');
    }
    return '';
  }

  static String _extractAcpUpdateText(Map<String, Object?> update) {
    final content = update['content'];
    if (content is Map && content['text'] is String) return content['text'] as String;
    if (content is String) return content;
    if (update['text'] is String) return update['text'] as String;
    if (update['delta'] is String) return update['delta'] as String;
    return '';
  }

  static String _extractAcpToolContent(Object? content) {
    if (content is String) return content;
    if (content is Map) {
      if (content['text'] is String) return content['text'] as String;
      final inner = content['content'];
      if (inner is Map && inner['text'] is String) return inner['text'] as String;
    }
    if (content is List) {
      final parts = <String>[];
      for (final item in content) {
        final txt = _extractAcpToolContent(item);
        if (txt.isNotEmpty) parts.add(txt);
      }
      return parts.join('\n');
    }
    return '';
  }

  static String _extractCommandText(Object? cmd) {
    if (cmd is String) return cmd;
    if (cmd is List) return cmd.whereType<String>().join(' ');
    return '';
  }
}

final remoteAgentChatProvider = NotifierProvider<RemoteAgentChatController, RemoteAgentChatState>(
  RemoteAgentChatController.new,
);

String _friendlyError(Object e) {
  if (e is RemoteRpcException) return '${e.code}: ${e.message}';
  return '$e';
}

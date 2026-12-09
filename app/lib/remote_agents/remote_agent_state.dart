// [custom:remote-agents]
// Riverpod state management for remote Codex & Antigravity (ACP) agents.
// Includes LRU session snapshot cache (instant switching like native DSH),
// stale-while-revalidate catalog cache, multi-tier file preview fallback
// (resolving out-of-workspace files via the same host's native DshClient),
// and chunked workspace file upload + inline image prompts.

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data' show BytesBuilder;

import 'package:dsh_remote/dsh_remote.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../state/attachments.dart' show DraftAttachment;
import '../state/connection_state.dart';
import '../state/hosts_state.dart';
import '../state/sessions_state.dart' show currentSessionProvider, sessionsProvider;
import 'agy_acp_adapter.dart';
import 'codex_remote_adapter.dart';
import 'local_codex_bridge.dart';
import 'remote_agent_cache.dart';
import 'remote_agent_models.dart';

String _stableHostKey(HostRef host) => '${host.kind.name}:${host.id}';

const String _kSelectedAgyBackendPref = 'remote_agents.selected_agy_backend';
const String _kHiddenAgySessionsPref = 'remote_agents.hidden_agy_sessions';
const int _kMaxCachedSessions = 20;
const int _kAcpMaxInlineImageBytes = 7500 * 1024; // Host ACP cap is 8 MiB per image.
const int _kAcpMaxInlineImagesPerPrompt = 4;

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

/// True when the active host is `本机` and Codex is selected (on-device PRoot Codex).
final isLocalCodexModeProvider = Provider<bool>((ref) {
  return ref.watch(activeHostProvider).isLocal && ref.watch(remoteAgentBackendProvider) == RemoteAgentKind.codex;
});

/// Active [RemoteRpcClient]: remote ds-harness-remote RPC when on a relay host,
/// or on-device PRoot [LocalCodexRpcClient] when on `本机`.
final remoteAgentRpcProvider = Provider<RemoteRpcClient?>((ref) {
  final host = ref.watch(activeHostProvider);
  if (host.isLocal) {
    final running = ref.watch(localCodexProvider.select((s) => s.running));
    if (!running) return null;
    return ref.read(localCodexProvider.notifier).rpcClient;
  }
  final carrier = ref.watch(remoteAgentCarrierProvider);
  final session = ref.watch(remoteAgentHostSessionProvider).value ?? carrier?.session;
  if (session == null || session.isClosed) return null;
  return session.rpc;
});

/// Capabilities (Codex / Antigravity backends) advertised by the current host (remote or local PRoot).
final remoteAgentCapabilitiesProvider = Provider<RemoteAgentCapabilities>((ref) {
  final host = ref.watch(activeHostProvider);
  if (host.isLocal) {
    final supported = ref.watch(localCodexProvider.select((s) => s.supported));
    return RemoteAgentCapabilities(codex: supported);
  }
  final carrier = ref.watch(remoteAgentCarrierProvider);
  if (carrier == null) return const RemoteAgentCapabilities();
  final session = ref.watch(remoteAgentHostSessionProvider).value ?? carrier.session;
  final caps = session != null && !session.isClosed ? session.capabilities : carrier.capabilities;
  return RemoteAgentCapabilities.fromHostSession(
    capabilities: caps,
    workspaceTypes: session?.workspaceTypes,
  );
});

/// Live link status for the currently selected host (`HostLinkStatus.idle` for local host).
final remoteHostLinkStatusProvider = Provider<HostLinkStatus>((ref) {
  final host = ref.watch(activeHostProvider);
  if (host.isLocal) return HostLinkStatus.idle;
  return ref.watch(hostLinkStatusProvider(host)).value ?? HostLinkStatus.idle;
});

/// Reconnects a dropped remote host, starts local PRoot Codex on `本机`, or refreshes live data.
Future<void> reconnectRemoteHost(WidgetRef ref, {bool forceReconnect = false}) async {
  final host = ref.read(activeHostProvider);
  if (host.isLocal) {
    final localStatus = ref.read(localCodexProvider);
    if (!localStatus.supported) return;
    if (forceReconnect) {
      await ref.read(localCodexProvider.notifier).stop();
      await ref.read(localCodexProvider.notifier).start();
      return;
    }
    if (!localStatus.running) {
      if (localStatus.installed && localStatus.hasAuth) {
        await ref.read(localCodexProvider.notifier).start();
      } else {
        await ref.read(localCodexProvider.notifier).refreshStatus();
      }
      return;
    }
    await Future.wait<void>([
      ref.read(remoteAgentCatalogProvider.notifier).refresh(),
      ref.read(remoteAgentQuotaProvider.notifier).refresh(force: true),
      () async {
        final conv = ref.read(remoteAgentChatProvider).conversation;
        if (conv != null) {
          await ref.read(remoteAgentChatProvider.notifier).openConversation(conv, forceRefresh: true);
        } else {
          await ref.read(remoteAgentChatProvider.notifier).refreshModelsForNewChat();
        }
      }(),
    ]);
    return;
  }
  final rpc = ref.read(remoteAgentRpcProvider);
  final linkStatus = ref.read(remoteHostLinkStatusProvider);
  if (forceReconnect) {
    ref.invalidate(remoteConnectionProvider(host));
    return;
  }
  if (rpc == null || linkStatus.phase != HostLinkPhase.connected) {
    ref.read(remoteConnectionProvider(host).notifier).retry();
    return;
  }
  // Connected: refresh catalog, quota, and active conversation history/stream.
  await Future.wait<void>([
    ref.read(remoteAgentCatalogProvider.notifier).refresh(),
    ref.read(remoteAgentQuotaProvider.notifier).refresh(force: true),
    () async {
      final conv = ref.read(remoteAgentChatProvider).conversation;
      if (conv != null) {
        await ref.read(remoteAgentChatProvider.notifier).openConversation(conv, forceRefresh: true);
      } else {
        await ref.read(remoteAgentChatProvider.notifier).refreshModelsForNewChat();
      }
    }(),
  ]);
}

/// Active backend family selected in the sessions drawer (DSH / Codex / Antigravity).
class RemoteAgentBackendController extends Notifier<RemoteAgentKind> {
  @override
  RemoteAgentKind build() {
    ref.listen<RemoteAgentCapabilities>(remoteAgentCapabilitiesProvider, (_, next) {
      // Only bounce back to DSH when connected to a host that explicitly does not support
      // the active backend; preserve selection across temporary host disconnects.
      if (state != RemoteAgentKind.dsh && ref.read(remoteAgentRpcProvider) != null && !next.supports(state)) {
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
    final host = ref.read(activeHostProvider);
    final caps = ref.read(remoteAgentCapabilitiesProvider);
    if (caps.supports(kind) || (host.kind == HostKind.relay && ref.read(remoteAgentRpcProvider) == null)) {
      state = kind;
      // Auto-start local PRoot Codex when installed & authenticated.
      if (host.isLocal && kind == RemoteAgentKind.codex) {
        final local = ref.read(localCodexProvider);
        if (local.installed && local.hasAuth && !local.running) {
          unawaited(ref.read(localCodexProvider.notifier).start());
        } else {
          unawaited(ref.read(localCodexProvider.notifier).refreshStatus());
        }
      }
    }
  }
}

final remoteAgentBackendProvider = NotifierProvider<RemoteAgentBackendController, RemoteAgentKind>(
  RemoteAgentBackendController.new,
);

/// Selected Antigravity / AGY ACP backend profile (e.g. `antigravity` Desktop, `agy-cli`, `agy-acc2`).
class RemoteAgentAgyBackendController extends Notifier<String> {
  bool _hydrated = false;

  @override
  String build() {
    final caps = ref.watch(remoteAgentCapabilitiesProvider);
    final defaultId = caps.defaultAgyBackendId;
    if (!_hydrated) {
      _hydrated = true;
      unawaited(_restoreSavedBackend());
    }
    return defaultId;
  }

  Future<void> _restoreSavedBackend() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(_kSelectedAgyBackendPref);
      if (!ref.mounted || saved == null || saved.isEmpty) return;
      final caps = ref.read(remoteAgentCapabilitiesProvider);
      if (caps.supportsAgyBackend(saved) && state != saved) {
        state = saved;
      }
    } catch (_) {}
  }

  void select(String backendId) {
    final caps = ref.read(remoteAgentCapabilitiesProvider);
    if (!caps.supportsAgyBackend(backendId) || state == backendId) return;
    state = backendId;
    unawaited(_saveBackend(backendId));
  }

  Future<void> _saveBackend(String backendId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kSelectedAgyBackendPref, backendId);
    } catch (_) {}
  }
}

final remoteAgentAgyBackendProvider = NotifierProvider<RemoteAgentAgyBackendController, String>(
  RemoteAgentAgyBackendController.new,
);

/// True when the main shell should display [RemoteAgentChatScreen] instead of DSH [ChatScreen].
final isCustomRemoteAgentActiveProvider = Provider<bool>((ref) {
  final backend = ref.watch(remoteAgentBackendProvider);
  if (backend == RemoteAgentKind.dsh) return false;
  final host = ref.watch(activeHostProvider);
  if (host.isLocal) {
    return backend == RemoteAgentKind.codex && ref.watch(localCodexProvider.select((s) => s.supported));
  }
  if (host.kind != HostKind.relay) return false;
  // Keep RemoteAgentChatScreen mounted during transient disconnects so the user can
  // read cached messages and tap "重连主机" instead of being bounced back to DSH.
  if (ref.watch(remoteAgentRpcProvider) == null) return true;
  return ref.watch(remoteAgentCapabilitiesProvider).supports(backend);
});

/// Matches DSH's native `DrawerFilter` (全部 / 运行中 / 待确认 / 未读) so the drawer
/// filter row stays 1:1 aligned across DSH, Codex, Antigravity, and Local Codex.
enum RemoteDrawerFilter {
  all('全部'),
  running('运行中'),
  pending('待确认'),
  unread('未读');

  const RemoteDrawerFilter(this.label);
  final String label;
}

class RemoteDrawerFilterController extends Notifier<RemoteDrawerFilter> {
  @override
  RemoteDrawerFilter build() {
    ref.watch(remoteAgentBackendProvider);
    ref.watch(activeHostProvider);
    return RemoteDrawerFilter.all;
  }

  void set(RemoteDrawerFilter filter) => state = filter;
}

final remoteDrawerFilterProvider = NotifierProvider<RemoteDrawerFilterController, RemoteDrawerFilter>(
  RemoteDrawerFilterController.new,
);

/// Tracks remote conversation IDs with completed replies that haven't been opened yet.
class RemoteUnreadIdsController extends Notifier<Set<String>> {
  @override
  Set<String> build() {
    ref.watch(activeHostProvider);
    return const {};
  }

  void markUnread(String id) {
    if (state.contains(id)) return;
    state = {...state, id};
  }

  void markRead(String id) {
    if (!state.contains(id)) return;
    state = {...state}..remove(id);
  }
}

final remoteUnreadIdsProvider = NotifierProvider<RemoteUnreadIdsController, Set<String>>(
  RemoteUnreadIdsController.new,
);

// ---------------------------------------------------------------------------
// Live 5-hour & weekly quota state (Codex + Antigravity)
// ---------------------------------------------------------------------------

@immutable
class RemoteQuotaState {
  const RemoteQuotaState({
    this.snapshot,
    this.loading = false,
    this.error,
  });

  final RemoteQuotaSnapshot? snapshot;
  final bool loading;
  final String? error;

  RemoteQuotaState copyWith({
    Object? snapshot = _sentinel,
    bool? loading,
    Object? error = _sentinel,
  }) {
    return RemoteQuotaState(
      snapshot: identical(snapshot, _sentinel) ? this.snapshot : snapshot as RemoteQuotaSnapshot?,
      loading: loading ?? this.loading,
      error: identical(error, _sentinel) ? this.error : error as String?,
    );
  }
}

class RemoteAgentQuotaController extends Notifier<RemoteQuotaState> {
  final Map<String, RemoteQuotaSnapshot> _cache = {};
  Timer? _pollTimer;
  int _gen = 0;

  @override
  RemoteQuotaState build() {
    ref.onDispose(() {
      _pollTimer?.cancel();
      _pollTimer = null;
    });
    final backend = ref.watch(remoteAgentBackendProvider);
    final agyBackend = ref.watch(remoteAgentAgyBackendProvider);
    final host = ref.watch(activeHostProvider);
    final rpc = ref.watch(remoteAgentRpcProvider);

    _pollTimer?.cancel();
    _pollTimer = null;

    if (backend == RemoteAgentKind.dsh) {
      return const RemoteQuotaState();
    }
    final key = _key(host, backend, agyBackend);
    final cached = _cache[key];
    if (cached == null) {
      unawaited(_hydrateDiskQuota(key));
    }
    if (rpc == null) {
      return RemoteQuotaState(snapshot: cached);
    }

    _pollTimer = Timer.periodic(const Duration(seconds: 60), (_) {
      if (ref.mounted) {
        unawaited(refresh(force: false));
      }
    });
    Future<void>.microtask(() => refresh(force: false));
    return RemoteQuotaState(snapshot: cached, loading: cached == null);
  }

  String _key(HostRef host, RemoteAgentKind backend, String agyBackend) =>
      '${_stableHostKey(host)}|${backend.name}|${backend == RemoteAgentKind.antigravity ? agyBackend : ''}';

  Future<void> _hydrateDiskQuota(String key) async {
    final disk = await RemoteAgentDiskCache.readQuota(key);
    if (!ref.mounted || disk == null) return;
    _cache.putIfAbsent(key, () => disk);
    final curKey = _key(
      ref.read(activeHostProvider),
      ref.read(remoteAgentBackendProvider),
      ref.read(remoteAgentAgyBackendProvider),
    );
    if (curKey == key && state.snapshot == null) {
      state = state.copyWith(snapshot: disk);
    }
  }

  Future<void> refresh({bool force = false}) async {
    final backend = ref.read(remoteAgentBackendProvider);
    final agyBackend = ref.read(remoteAgentAgyBackendProvider);
    final host = ref.read(activeHostProvider);
    final rpc = ref.read(remoteAgentRpcProvider);
    if (backend == RemoteAgentKind.dsh || rpc == null) return;

    final gen = ++_gen;
    if (force || state.snapshot == null) {
      state = state.copyWith(loading: true, error: null);
    }
    try {
      final snap = switch (backend) {
        RemoteAgentKind.codex => await CodexRemoteAdapter(rpc).readRateLimits(),
        RemoteAgentKind.antigravity => await AgyAcpAdapter(rpc, backend: agyBackend).readQuota(refresh: force),
        RemoteAgentKind.dsh => null,
      };
      if (!ref.mounted || gen != _gen || snap == null) return;
      final key = _key(host, backend, agyBackend);
      _cache[key] = snap;
      unawaited(RemoteAgentDiskCache.writeQuota(key, snap));
      state = RemoteQuotaState(snapshot: snap, loading: false, error: null);
    } catch (e) {
      if (!ref.mounted || gen != _gen) return;
      state = state.copyWith(loading: false, error: _friendlyError(e));
    }
  }
}

final remoteAgentQuotaProvider = NotifierProvider<RemoteAgentQuotaController, RemoteQuotaState>(
  RemoteAgentQuotaController.new,
);

// ---------------------------------------------------------------------------
// Workspace & conversation catalog state (with stale-while-revalidate cache)
// ---------------------------------------------------------------------------

class _CachedCatalog {
  const _CachedCatalog({required this.workspaces, required this.conversations});

  final List<RemoteAgentWorkspace> workspaces;
  final List<RemoteAgentConversation> conversations;
}

@immutable
class RemoteAgentCatalogState {
  const RemoteAgentCatalogState({
    this.kind = RemoteAgentKind.dsh,
    this.agyBackendId = 'antigravity',
    this.workspaces = const [],
    this.conversations = const [],
    this.hiddenSessionIds = const {},
    this.selectedWorkspacePath,
    this.loading = false,
    this.error,
  });

  final RemoteAgentKind kind;
  final String agyBackendId;
  final List<RemoteAgentWorkspace> workspaces;
  final List<RemoteAgentConversation> conversations;
  final Set<String> hiddenSessionIds;
  final String? selectedWorkspacePath;
  final bool loading;
  final String? error;

  List<RemoteAgentConversation> get visibleConversations {
    if (kind != RemoteAgentKind.antigravity || hiddenSessionIds.isEmpty) return conversations;
    return conversations.where((c) => !hiddenSessionIds.contains(_hiddenKey(c.backendId ?? agyBackendId, c.id))).toList();
  }

  int get hiddenCountInCurrentBackend {
    if (kind != RemoteAgentKind.antigravity || hiddenSessionIds.isEmpty) return 0;
    return conversations.where((c) => hiddenSessionIds.contains(_hiddenKey(c.backendId ?? agyBackendId, c.id))).length;
  }

  List<RemoteAgentConversation> get filteredConversations {
    final visible = visibleConversations;
    final filter = selectedWorkspacePath;
    if (filter == null || filter.isEmpty) return visible;
    final normFilter = _norm(filter);
    return visible.where((c) => c.cwd != null && _norm(c.cwd!) == normFilter).toList();
  }

  RemoteAgentCatalogState copyWith({
    RemoteAgentKind? kind,
    String? agyBackendId,
    List<RemoteAgentWorkspace>? workspaces,
    List<RemoteAgentConversation>? conversations,
    Set<String>? hiddenSessionIds,
    Object? selectedWorkspacePath = _sentinel,
    bool? loading,
    Object? error = _sentinel,
  }) {
    return RemoteAgentCatalogState(
      kind: kind ?? this.kind,
      agyBackendId: agyBackendId ?? this.agyBackendId,
      workspaces: workspaces ?? this.workspaces,
      conversations: conversations ?? this.conversations,
      hiddenSessionIds: hiddenSessionIds ?? this.hiddenSessionIds,
      selectedWorkspacePath: identical(selectedWorkspacePath, _sentinel)
          ? this.selectedWorkspacePath
          : selectedWorkspacePath as String?,
      loading: loading ?? this.loading,
      error: identical(error, _sentinel) ? this.error : error as String?,
    );
  }

  static String _norm(String p) => p.replaceAll('\\', '/').replaceAll(RegExp(r'/+$'), '').toLowerCase();
  static String _hiddenKey(String backendId, String id) => '$backendId:$id';
}

const Object _sentinel = Object();

class RemoteAgentCatalogController extends Notifier<RemoteAgentCatalogState> {
  int _generation = 0;
  final Map<String, _CachedCatalog> _cache = {};
  Set<String> _hiddenAgyIds = const {};
  bool _hiddenHydrated = false;

  @override
  RemoteAgentCatalogState build() {
    final backend = ref.watch(remoteAgentBackendProvider);
    final agyBackendId = ref.watch(remoteAgentAgyBackendProvider);
    final hostRef = ref.watch(activeHostProvider);
    final rpc = ref.watch(remoteAgentRpcProvider);

    if (!_hiddenHydrated) {
      _hiddenHydrated = true;
      unawaited(_loadHiddenSessions());
    }

    if (backend == RemoteAgentKind.dsh) {
      return RemoteAgentCatalogState(
        kind: backend,
        agyBackendId: agyBackendId,
        hiddenSessionIds: _hiddenAgyIds,
      );
    }

    final key = _cacheKey(hostRef, backend, agyBackendId);
    final cached = _cache[key];
    if (cached == null) {
      unawaited(_hydrateDiskCatalog(key, backend, agyBackendId));
    }

    if (rpc == null || rpc.isClosed) {
      return RemoteAgentCatalogState(
        kind: backend,
        agyBackendId: agyBackendId,
        workspaces: cached?.workspaces ?? const [],
        conversations: cached?.conversations ?? const [],
        hiddenSessionIds: _hiddenAgyIds,
      );
    }

    Future<void>.microtask(refresh);
    return RemoteAgentCatalogState(
      kind: backend,
      agyBackendId: agyBackendId,
      workspaces: cached?.workspaces ?? const [],
      conversations: cached?.conversations ?? const [],
      hiddenSessionIds: _hiddenAgyIds,
      loading: true,
    );
  }

  String _cacheKey(HostRef host, RemoteAgentKind backend, String agyBackendId) =>
      '${_stableHostKey(host)}|${backend.name}|${backend == RemoteAgentKind.antigravity ? agyBackendId : ''}';

  Future<void> _hydrateDiskCatalog(String key, RemoteAgentKind backend, String agyBackendId) async {
    final disk = await RemoteAgentDiskCache.readCatalog(key);
    if (!ref.mounted || disk == null) return;
    _cache.putIfAbsent(
      key,
      () => _CachedCatalog(workspaces: disk.workspaces, conversations: disk.conversations),
    );
    final curKey = _cacheKey(
      ref.read(activeHostProvider),
      ref.read(remoteAgentBackendProvider),
      ref.read(remoteAgentAgyBackendProvider),
    );
    if (curKey == key && state.conversations.isEmpty && state.workspaces.isEmpty) {
      state = state.copyWith(
        kind: backend,
        agyBackendId: agyBackendId,
        workspaces: disk.workspaces,
        conversations: disk.conversations,
      );
    }
  }

  Future<void> _loadHiddenSessions() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final list = prefs.getStringList(_kHiddenAgySessionsPref) ?? const <String>[];
      _hiddenAgyIds = list.toSet();
      if (ref.mounted) {
        state = state.copyWith(hiddenSessionIds: _hiddenAgyIds);
      }
    } catch (_) {}
  }

  Future<void> _saveHiddenSessions() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(_kHiddenAgySessionsPref, _hiddenAgyIds.toList());
    } catch (_) {}
  }

  void selectWorkspace(String? path) {
    state = state.copyWith(selectedWorkspacePath: path);
  }

  Future<void> refresh() async {
    final backend = ref.read(remoteAgentBackendProvider);
    final agyBackendId = ref.read(remoteAgentAgyBackendProvider);
    final hostRef = ref.read(activeHostProvider);
    final rpc = ref.read(remoteAgentRpcProvider);
    if (backend == RemoteAgentKind.dsh || rpc == null || rpc.isClosed) return;

    final gen = ++_generation;
    state = state.copyWith(kind: backend, agyBackendId: agyBackendId, loading: true, error: null);
    try {
      final result = switch (backend) {
        RemoteAgentKind.codex => await CodexRemoteAdapter(rpc).loadCatalog(),
        RemoteAgentKind.antigravity => await AgyAcpAdapter(rpc, backend: agyBackendId).loadCatalog(),
        RemoteAgentKind.dsh => (
          workspaces: const <RemoteAgentWorkspace>[],
          conversations: const <RemoteAgentConversation>[],
        ),
      };
      if (!ref.mounted || gen != _generation) return;
      final key = _cacheKey(hostRef, backend, agyBackendId);
      _cache[key] = _CachedCatalog(
        workspaces: result.workspaces,
        conversations: result.conversations,
      );
      unawaited(
        RemoteAgentDiskCache.writeCatalog(
          key,
          workspaces: result.workspaces,
          conversations: result.conversations,
        ),
      );
      state = state.copyWith(
        kind: backend,
        agyBackendId: agyBackendId,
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
    final agyBackendId = ref.read(remoteAgentAgyBackendProvider);
    final hostRef = ref.read(activeHostProvider);
    final rpc = ref.read(remoteAgentRpcProvider);
    if (backend == RemoteAgentKind.dsh || rpc == null || rpc.isClosed) return null;

    final created = switch (backend) {
      RemoteAgentKind.codex => await CodexRemoteAdapter(rpc).createThread(cwd),
      RemoteAgentKind.antigravity => await AgyAcpAdapter(rpc, backend: agyBackendId).createSession(cwd),
      RemoteAgentKind.dsh => null,
    };
    if (created == null || !ref.mounted) return null;
    final nextConvs = [created, ...state.conversations.where((c) => c.id != created.id)];
    _cache[_cacheKey(hostRef, backend, agyBackendId)] = _CachedCatalog(
      workspaces: state.workspaces,
      conversations: nextConvs,
    );
    state = state.copyWith(conversations: nextConvs);
    return created;
  }

  Future<void> renameConversation(RemoteAgentConversation conv, String newTitle) async {
    final trimmed = newTitle.trim();
    if (trimmed.isEmpty) return;
    final rpc = ref.read(remoteAgentRpcProvider);
    if (rpc == null) throw const RemoteRpcException('DISCONNECTED', '远程主机未连接', isLocal: true);

    if (conv.kind == RemoteAgentKind.codex) {
      await CodexRemoteAdapter(rpc).renameThread(conv.id, trimmed);
    } else if (conv.kind == RemoteAgentKind.antigravity) {
      final String agyBackend = conv.backendId ?? ref.read(remoteAgentAgyBackendProvider);
      await AgyAcpAdapter(rpc, backend: agyBackend).renameSession(conv.id, trimmed);
    }
    if (!ref.mounted) return;
    final updated = conv.copyWith(title: trimmed);
    upsertConversation(updated);
    final chat = ref.read(remoteAgentChatProvider);
    if (chat.conversation?.id == conv.id) {
      ref.read(remoteAgentChatProvider.notifier).updateConversationMeta(updated);
    }
  }

  Future<void> togglePinConversation(RemoteAgentConversation conv) async {
    if (conv.kind != RemoteAgentKind.antigravity) return;
    final rpc = ref.read(remoteAgentRpcProvider);
    if (rpc == null) throw const RemoteRpcException('DISCONNECTED', '远程主机未连接', isLocal: true);
    final String agyBackend = conv.backendId ?? ref.read(remoteAgentAgyBackendProvider);
    final nextPinned = !conv.pinned;
    await AgyAcpAdapter(rpc, backend: agyBackend).setSessionPinned(conv.id, pinned: nextPinned);
    if (!ref.mounted) return;
    final updated = conv.copyWith(pinned: nextPinned);
    final next = [
      for (final c in state.conversations) c.id == conv.id ? updated : c,
    ]..sort((a, b) {
        if (a.pinned != b.pinned) return a.pinned ? -1 : 1;
        return b.updatedAtMs.compareTo(a.updatedAtMs);
      });
    state = state.copyWith(conversations: next);
    _updateCacheFromState();
  }

  /// Archives a Codex thread on the host (`thread/archive`), or locally hides an Antigravity session.
  Future<void> deleteOrHideConversation(RemoteAgentConversation conv) async {
    if (conv.kind == RemoteAgentKind.codex) {
      final rpc = ref.read(remoteAgentRpcProvider);
      if (rpc == null) throw const RemoteRpcException('DISCONNECTED', '远程主机未连接', isLocal: true);
      await CodexRemoteAdapter(rpc).archiveThread(conv.id);
      if (!ref.mounted) return;
      final next = state.conversations.where((c) => c.id != conv.id).toList();
      state = state.copyWith(conversations: next);
      _updateCacheFromState();
    } else if (conv.kind == RemoteAgentKind.antigravity) {
      final String agyBackend = conv.backendId ?? ref.read(remoteAgentAgyBackendProvider);
      _hiddenAgyIds = {..._hiddenAgyIds, RemoteAgentCatalogState._hiddenKey(agyBackend, conv.id)};
      state = state.copyWith(hiddenSessionIds: _hiddenAgyIds);
      unawaited(_saveHiddenSessions());
    }
    if (ref.read(remoteAgentChatProvider).conversation?.id == conv.id) {
      ref.read(remoteAgentChatProvider.notifier).clearSelection();
    }
  }

  void unhideAllAgyConversations() {
    final agyBackend = ref.read(remoteAgentAgyBackendProvider);
    final prefix = '$agyBackend:';
    _hiddenAgyIds = _hiddenAgyIds.where((k) => !k.startsWith(prefix)).toSet();
    state = state.copyWith(hiddenSessionIds: _hiddenAgyIds);
    unawaited(_saveHiddenSessions());
  }

  void upsertConversation(RemoteAgentConversation conv) {
    if (conv.kind != state.kind) return;
    if (conv.kind == RemoteAgentKind.antigravity &&
        conv.backendId != null &&
        conv.backendId != state.agyBackendId) {
      return;
    }
    final next = [conv, ...state.conversations.where((c) => c.id != conv.id)]
      ..sort((a, b) {
        if (a.pinned != b.pinned) return a.pinned ? -1 : 1;
        return b.updatedAtMs.compareTo(a.updatedAtMs);
      });
    state = state.copyWith(conversations: next);
    _updateCacheFromState();
  }

  void _updateCacheFromState() {
    if (state.kind == RemoteAgentKind.dsh) return;
    final hostRef = ref.read(activeHostProvider);
    final key = _cacheKey(hostRef, state.kind, state.agyBackendId);
    _cache[key] = _CachedCatalog(
      workspaces: state.workspaces,
      conversations: state.conversations,
    );
    unawaited(
      RemoteAgentDiskCache.writeCatalog(
        key,
        workspaces: state.workspaces,
        conversations: state.conversations,
      ),
    );
  }
}

final remoteAgentCatalogProvider = NotifierProvider<RemoteAgentCatalogController, RemoteAgentCatalogState>(
  RemoteAgentCatalogController.new,
);

// ---------------------------------------------------------------------------
// Active conversation chat, LRU snapshot cache, models, modes, files & uploads
// ---------------------------------------------------------------------------

class _CachedChatSnapshot {
  const _CachedChatSnapshot({
    required this.conversation,
    required this.entries,
    required this.hasMoreHistory,
    required this.oldestSeq,
    required this.models,
    required this.selectedModel,
    required this.modes,
    required this.currentModeId,
    required this.permissionPreset,
  });

  final RemoteAgentConversation conversation;
  final List<RemoteChatEntry> entries;
  final bool hasMoreHistory;
  final int? oldestSeq;
  final List<RemoteModelOption> models;
  final RemoteModelSelection? selectedModel;
  final List<RemoteModeOption> modes;
  final String? currentModeId;
  final String? permissionPreset;
}

@immutable
class RemoteAgentChatState {
  const RemoteAgentChatState({
    this.conversation,
    this.entries = const [],
    this.loading = false,
    this.syncing = false,
    this.loadingOlder = false,
    this.hasMoreHistory = false,
    this.oldestSeq,
    this.streaming = false,
    this.turnStartedAtMs,
    this.uploading = false,
    this.uploadStatus,
    this.activeTurnId,
    this.pendingApprovals = const [],
    this.models = const [],
    this.selectedModel,
    this.loadingModels = false,
    this.modelsError,
    this.modes = const [],
    this.currentModeId,
    this.permissionPreset,
    this.error,
  });

  final RemoteAgentConversation? conversation;
  final List<RemoteChatEntry> entries;
  final bool loading;

  /// True while silently syncing a cached conversation in the background.
  final bool syncing;
  final bool loadingOlder;
  final bool hasMoreHistory;
  final int? oldestSeq;
  final bool streaming;
  final int? turnStartedAtMs;
  final bool uploading;
  final String? uploadStatus;
  final String? activeTurnId;
  final List<RemoteApprovalRequest> pendingApprovals;
  final List<RemoteModelOption> models;
  final RemoteModelSelection? selectedModel;
  final bool loadingModels;
  final String? modelsError;
  final List<RemoteModeOption> modes;
  final String? currentModeId;
  final String? permissionPreset;
  final String? error;

  RemoteModeOption? get currentMode {
    final id = currentModeId;
    if (id == null) return null;
    for (final m in modes) {
      if (m.id == id) return m;
    }
    return null;
  }

  RemoteAgentChatState copyWith({
    Object? conversation = _sentinel,
    List<RemoteChatEntry>? entries,
    bool? loading,
    bool? syncing,
    bool? loadingOlder,
    bool? hasMoreHistory,
    Object? oldestSeq = _sentinel,
    bool? streaming,
    Object? turnStartedAtMs = _sentinel,
    bool? uploading,
    Object? uploadStatus = _sentinel,
    Object? activeTurnId = _sentinel,
    List<RemoteApprovalRequest>? pendingApprovals,
    List<RemoteModelOption>? models,
    Object? selectedModel = _sentinel,
    bool? loadingModels,
    Object? modelsError = _sentinel,
    List<RemoteModeOption>? modes,
    Object? currentModeId = _sentinel,
    Object? permissionPreset = _sentinel,
    Object? error = _sentinel,
  }) {
    return RemoteAgentChatState(
      conversation: identical(conversation, _sentinel) ? this.conversation : conversation as RemoteAgentConversation?,
      entries: entries ?? this.entries,
      loading: loading ?? this.loading,
      syncing: syncing ?? this.syncing,
      loadingOlder: loadingOlder ?? this.loadingOlder,
      hasMoreHistory: hasMoreHistory ?? this.hasMoreHistory,
      oldestSeq: identical(oldestSeq, _sentinel) ? this.oldestSeq : oldestSeq as int?,
      streaming: streaming ?? this.streaming,
      turnStartedAtMs: identical(turnStartedAtMs, _sentinel) ? this.turnStartedAtMs : turnStartedAtMs as int?,
      uploading: uploading ?? this.uploading,
      uploadStatus: identical(uploadStatus, _sentinel) ? this.uploadStatus : uploadStatus as String?,
      activeTurnId: identical(activeTurnId, _sentinel) ? this.activeTurnId : activeTurnId as String?,
      pendingApprovals: pendingApprovals ?? this.pendingApprovals,
      models: models ?? this.models,
      selectedModel: identical(selectedModel, _sentinel) ? this.selectedModel : selectedModel as RemoteModelSelection?,
      loadingModels: loadingModels ?? this.loadingModels,
      modelsError: identical(modelsError, _sentinel) ? this.modelsError : modelsError as String?,
      modes: modes ?? this.modes,
      currentModeId: identical(currentModeId, _sentinel) ? this.currentModeId : currentModeId as String?,
      permissionPreset: identical(permissionPreset, _sentinel) ? this.permissionPreset : permissionPreset as String?,
      error: identical(error, _sentinel) ? this.error : error as String?,
    );
  }
}

class RemoteAgentChatController extends Notifier<RemoteAgentChatState> {
  CodexStreamHandle? _codexStream;
  AgyStreamHandle? _agyStream;
  int _openSeq = 0;

  // LRU cache of recently viewed conversations for 0ms instant switching (mirrors DSH keepAlive).
  final LinkedHashMap<String, _CachedChatSnapshot> _sessionCache = LinkedHashMap<String, _CachedChatSnapshot>();

  // Per-connection caches to make model & tool loading snappy.
  List<RemoteModelOption> _cachedCodexModels = const [];
  final Map<String, List<RemoteModelOption>> _cachedAgyModelsByBackend = {};
  final Set<String> _loadedAcpSessions = <String>{};
  final Set<String> _resumedCodexThreads = <String>{};

  @override
  RemoteAgentChatState build() {
    ref.onDispose(() => unawaited(_closeStreams()));
    ref.listen<HostRef>(activeHostProvider, (prev, next) {
      if (prev != next) {
        _sessionCache.clear();
        _cachedCodexModels = const [];
        _cachedAgyModelsByBackend.clear();
        _loadedAcpSessions.clear();
        _resumedCodexThreads.clear();
      }
    });
    ref.listen<RemoteAgentKind>(remoteAgentBackendProvider, (prev, next) {
      if (prev != next) {
        _saveCurrentSnapshot();
        unawaited(_closeStreams());
        state = _buildInitialNewChatState(next, ref.read(remoteAgentAgyBackendProvider));
        if (next != RemoteAgentKind.dsh) {
          Future<void>.microtask(refreshModelsForNewChat);
        }
      }
    });
    ref.listen<String>(remoteAgentAgyBackendProvider, (prev, next) {
      if (prev != next && ref.read(remoteAgentBackendProvider) == RemoteAgentKind.antigravity) {
        _saveCurrentSnapshot();
        unawaited(_closeStreams());
        state = _buildInitialNewChatState(RemoteAgentKind.antigravity, next);
        Future<void>.microtask(refreshModelsForNewChat);
      }
    });
    ref.listen<RemoteRpcClient?>(remoteAgentRpcProvider, (prev, next) {
      if (prev != next) {
        _cachedCodexModels = const [];
        _cachedAgyModelsByBackend.clear();
        _loadedAcpSessions.clear();
        _resumedCodexThreads.clear();
        if (next != null && !next.isClosed) {
          final conv = state.conversation;
          if (conv != null && ref.read(remoteAgentBackendProvider) == conv.kind) {
            unawaited(openConversation(conv));
          } else if (conv == null && ref.read(remoteAgentBackendProvider) != RemoteAgentKind.dsh) {
            Future<void>.microtask(refreshModelsForNewChat);
          }
        }
      }
    });
    return const RemoteAgentChatState();
  }

  RemoteAgentChatState _buildInitialNewChatState(RemoteAgentKind backend, String agyBackend) {
    if (backend == RemoteAgentKind.codex) {
      return RemoteAgentChatState(
        models: _cachedCodexModels,
        selectedModel: _resolveCodexSelection(null, null, _cachedCodexModels),
      );
    }
    if (backend == RemoteAgentKind.antigravity) {
      final models = _cachedAgyModelsByBackend[agyBackend] ?? const [];
      return RemoteAgentChatState(
        models: models,
        selectedModel: models.isNotEmpty
            ? RemoteModelSelection(
                modelId: models.first.id,
                modelName: models.first.name,
                reasoningEffort: models.first.defaultEffort,
              )
            : null,
      );
    }
    return const RemoteAgentChatState();
  }

  /// Switches to a clean New Chat view (`conversation == null`) matching native DSH,
  /// preloading available models so the top-right model chip works immediately.
  void startNewChat() {
    _saveCurrentSnapshot();
    _openSeq++;
    unawaited(_closeStreams());
    final backend = ref.read(remoteAgentBackendProvider);
    final agyBackend = ref.read(remoteAgentAgyBackendProvider);
    state = _buildInitialNewChatState(backend, agyBackend);
    unawaited(refreshModelsForNewChat());
  }

  /// Loads models while on the New Chat screen (`conversation == null`).
  Future<void> refreshModelsForNewChat() async {
    final rpc = _rpc();
    final backend = ref.read(remoteAgentBackendProvider);
    if (rpc == null || state.conversation != null || backend == RemoteAgentKind.dsh) return;
    final seq = _openSeq;
    if (backend == RemoteAgentKind.codex) {
      await _loadCodexModels(CodexRemoteAdapter(rpc), seq);
      return;
    }
    if (backend == RemoteAgentKind.antigravity) {
      final agyBackend = ref.read(remoteAgentAgyBackendProvider);
      var cached = _cachedAgyModelsByBackend[agyBackend] ?? const <RemoteModelOption>[];
      if (cached.isEmpty) {
        final disk = await RemoteAgentDiskCache.readModels(_modelsCacheKey(RemoteAgentKind.antigravity, agyBackend));
        if (!ref.mounted || seq != _openSeq || state.conversation != null) return;
        if (disk.isNotEmpty) {
          _cachedAgyModelsByBackend[agyBackend] = disk;
          cached = disk;
        }
      }
      if (cached.isNotEmpty && state.models.isEmpty) {
        state = state.copyWith(
          models: cached,
          selectedModel: state.selectedModel ??
              RemoteModelSelection(
                modelId: cached.first.id,
                modelName: cached.first.name,
                reasoningEffort: cached.first.defaultEffort,
              ),
          modelsError: null,
        );
      }
      // `dsh/sessionModels` reads the global AGY model list; pass any existing session ID
      // from the catalog (or a placeholder ID) to populate the New Chat model picker.
      final catalog = ref.read(remoteAgentCatalogProvider);
      final probeSessionId = catalog.conversations.isNotEmpty ? catalog.conversations.first.id : 'new-chat';
      state = state.copyWith(loadingModels: state.models.isEmpty, modelsError: null);
      try {
        final adapter = AgyAcpAdapter(rpc, backend: agyBackend);
        var res = await adapter.loadSessionModels(probeSessionId);
        if (res.models.isEmpty && probeSessionId != 'new-chat') {
          res = await adapter.loadSessionModels('new-chat').catchError((Object _) => res);
        }
        if (!ref.mounted || seq != _openSeq || state.conversation != null) return;
        if (res.models.isNotEmpty) {
          _cachedAgyModelsByBackend[agyBackend] = res.models;
          unawaited(
            RemoteAgentDiskCache.writeModels(_modelsCacheKey(RemoteAgentKind.antigravity, agyBackend), res.models),
          );
        }
        final effectiveModels = res.models.isNotEmpty ? res.models : state.models;
        final fallbackSel = res.current ??
            (effectiveModels.isNotEmpty
                ? RemoteModelSelection(
                    modelId: effectiveModels.first.id,
                    modelName: effectiveModels.first.name,
                    reasoningEffort: effectiveModels.first.defaultEffort,
                  )
                : null);
        state = state.copyWith(
          models: effectiveModels,
          selectedModel: state.selectedModel ?? fallbackSel,
          loadingModels: false,
          modelsError: null,
        );
      } catch (e) {
        if (!ref.mounted || seq != _openSeq) return;
        state = state.copyWith(
          loadingModels: false,
          modelsError: state.models.isEmpty ? _friendlyError(e) : null,
        );
      }
    }
  }

  RemoteRpcClient? _rpc() => ref.read(remoteAgentRpcProvider);

  String _activeAgyBackend([RemoteAgentConversation? conv]) =>
      conv?.backendId ?? ref.read(remoteAgentAgyBackendProvider);

  String _sessionKey(RemoteAgentConversation conv) =>
      '${_stableHostKey(ref.read(activeHostProvider))}|${conv.kind.name}|${conv.kind == RemoteAgentKind.antigravity ? _activeAgyBackend(conv) : ''}|${conv.id}';

  String _modelsCacheKey(RemoteAgentKind kind, [String? agyBackend]) =>
      '${_stableHostKey(ref.read(activeHostProvider))}|${kind.name}|${kind == RemoteAgentKind.antigravity ? (agyBackend ?? ref.read(remoteAgentAgyBackendProvider)) : ''}';

  void _saveCurrentSnapshot({bool persistToDisk = false}) {
    final conv = state.conversation;
    if (conv == null || state.loading) return;
    final key = _sessionKey(conv);
    _sessionCache.remove(key);
    _sessionCache[key] = _CachedChatSnapshot(
      conversation: conv,
      entries: state.entries,
      hasMoreHistory: state.hasMoreHistory,
      oldestSeq: state.oldestSeq,
      models: state.models,
      selectedModel: state.selectedModel,
      modes: state.modes,
      currentModeId: state.currentModeId,
      permissionPreset: state.permissionPreset,
    );
    while (_sessionCache.length > _kMaxCachedSessions) {
      _sessionCache.remove(_sessionCache.keys.first);
    }
    if (persistToDisk && !state.streaming && state.entries.isNotEmpty) {
      unawaited(
        RemoteAgentDiskCache.writeChat(
          key,
          DiskCachedChat(
            conversation: conv,
            entries: state.entries,
            hasMoreHistory: state.hasMoreHistory,
            oldestSeq: state.oldestSeq,
            selectedModel: state.selectedModel,
            permissionPreset: state.permissionPreset,
            currentModeId: state.currentModeId,
          ),
        ),
      );
    }
  }

  void _setStateAndCache(RemoteAgentChatState next, {bool persistToDisk = false}) {
    state = next;
    _saveCurrentSnapshot(persistToDisk: persistToDisk);
  }

  Future<void> _closeStreams() async {
    final c = _codexStream;
    final a = _agyStream;
    _codexStream = null;
    _agyStream = null;
    if (c != null) await c.close();
    if (a != null) await a.close();
  }

  void clearSelection() {
    _saveCurrentSnapshot();
    _openSeq++;
    unawaited(_closeStreams());
    state = const RemoteAgentChatState();
  }

  void updateConversationMeta(RemoteAgentConversation updated) {
    if (state.conversation?.id != updated.id) return;
    _setStateAndCache(state.copyWith(conversation: updated));
  }

  Future<void> openConversation(RemoteAgentConversation conv, {bool forceRefresh = false}) async {
    ref.read(remoteUnreadIdsProvider.notifier).markRead(conv.id);
    final rpc = _rpc();
    if (rpc == null) {
      state = RemoteAgentChatState(conversation: conv, error: '远程主机未连接');
      return;
    }

    // Save outgoing conversation to LRU cache before switching.
    _saveCurrentSnapshot();

    final seq = ++_openSeq;
    await _closeStreams();

    // Fast path 1: freshly created blank thread skips history fetch completely.
    if (conv.isBlank) {
      if (conv.kind == RemoteAgentKind.antigravity) {
        _loadedAcpSessions.add('${_activeAgyBackend(conv)}:${conv.id}');
      } else if (conv.kind == RemoteAgentKind.codex) {
        _resumedCodexThreads.add(conv.id);
      }
      _setStateAndCache(
        RemoteAgentChatState(
          conversation: conv,
          entries: const [],
          loading: false,
          models: conv.kind == RemoteAgentKind.codex ? _cachedCodexModels : const [],
          selectedModel: _defaultCodexSelectionIfReady(conv),
        ),
      );
      await _ensureStreamSubscribed(rpc, conv, seq);
      unawaited(_loadMetaOnly(rpc, conv, seq));
      return;
    }

    // Fast path 2: In-memory LRU cache hit renders instantaneously (0ms) and syncs quietly in background!
    final cacheKey = _sessionKey(conv);
    final cached = forceRefresh ? null : _sessionCache[cacheKey];
    if (cached != null) {
      // Refresh LRU recency.
      _sessionCache.remove(cacheKey);
      _sessionCache[cacheKey] = cached;
      final restoredConv = cached.conversation.copyWith(
        title: conv.title.isNotEmpty ? conv.title : cached.conversation.title,
        status: conv.status,
        updatedAtMs: max(conv.updatedAtMs, cached.conversation.updatedAtMs),
      );
      state = RemoteAgentChatState(
        conversation: restoredConv,
        entries: cached.entries,
        loading: false,
        syncing: true,
        hasMoreHistory: cached.hasMoreHistory,
        oldestSeq: cached.oldestSeq,
        streaming: restoredConv.isRunning,
        turnStartedAtMs: restoredConv.isRunning ? DateTime.now().millisecondsSinceEpoch : null,
        models: cached.models.isNotEmpty
            ? cached.models
            : (conv.kind == RemoteAgentKind.codex ? _cachedCodexModels : const []),
        selectedModel: cached.selectedModel,
        modes: cached.modes,
        currentModeId: cached.currentModeId,
        permissionPreset: cached.permissionPreset,
      );
      unawaited(
        Future.wait<void>([
          _subscribeAndLoadMeta(rpc, restoredConv, seq),
          _backgroundSyncHistory(rpc, restoredConv, seq),
        ]),
      );
      return;
    }

    // Fast path 3: Disk SWR cache hit (survives cold restarts) — render immediately while syncing live.
    final diskCached = forceRefresh ? null : await RemoteAgentDiskCache.readChat(cacheKey);
    if (!ref.mounted || seq != _openSeq) return;
    if (diskCached != null && diskCached.entries.isNotEmpty) {
      final restoredConv = diskCached.conversation.copyWith(
        title: conv.title.isNotEmpty ? conv.title : diskCached.conversation.title,
        status: conv.status,
        updatedAtMs: max(conv.updatedAtMs, diskCached.conversation.updatedAtMs),
      );
      state = RemoteAgentChatState(
        conversation: restoredConv,
        entries: diskCached.entries,
        loading: false,
        syncing: true,
        hasMoreHistory: diskCached.hasMoreHistory,
        oldestSeq: diskCached.oldestSeq,
        streaming: restoredConv.isRunning,
        turnStartedAtMs: restoredConv.isRunning ? DateTime.now().millisecondsSinceEpoch : null,
        models: conv.kind == RemoteAgentKind.codex
            ? _cachedCodexModels
            : (_cachedAgyModelsByBackend[_activeAgyBackend(conv)] ?? const []),
        selectedModel: diskCached.selectedModel,
        currentModeId: diskCached.currentModeId,
        permissionPreset: diskCached.permissionPreset,
      );
      unawaited(
        Future.wait<void>([
          _subscribeAndLoadMeta(rpc, restoredConv, seq),
          _backgroundSyncHistory(rpc, restoredConv, seq),
        ]),
      );
      return;
    }

    state = RemoteAgentChatState(
      conversation: conv,
      loading: true,
      models: conv.kind == RemoteAgentKind.codex
          ? _cachedCodexModels
          : (_cachedAgyModelsByBackend[_activeAgyBackend(conv)] ?? const []),
    );

    // Cold open: run history fetch, stream subscription, and model metadata IN PARALLEL
    // so total time equals max(history, meta) instead of sum(history + stream + meta).
    unawaited(_subscribeAndLoadMeta(rpc, conv, seq));
    try {
      await _fetchAndApplyLatestHistory(rpc, conv, seq, background: false);
    } catch (e) {
      if (!ref.mounted || seq != _openSeq) return;
      state = state.copyWith(loading: false, syncing: false, error: _friendlyError(e));
    }
  }

  /// Self-heals an open/streaming conversation after the phone wakes from lock/background.
  Future<void> resumeActiveConversation() async {
    final rpc = _rpc();
    final conv = state.conversation;
    if (rpc == null || rpc.isClosed || conv == null || state.loading) return;
    final seq = _openSeq;
    await _ensureStreamSubscribed(rpc, conv, seq);
    if (!ref.mounted || seq != _openSeq) return;
    // Sync latest page from host; if the turn finished while phone slept, settle cleanly.
    if (conv.kind == RemoteAgentKind.codex) {
      try {
        final history = await CodexRemoteAdapter(rpc).loadHistory(conv.id, maxMessages: 30);
        if (!ref.mounted || seq != _openSeq) return;
        final stillRunning = (history.conversation?.isRunning ?? false) || history.activeTurnId != null;
        if (!stillRunning && state.streaming) {
          _setStateAndCache(
            state.copyWith(
              conversation: history.conversation ?? state.conversation,
              entries: history.entries.isNotEmpty ? history.entries : state.entries,
              streaming: false,
              turnStartedAtMs: null,
              activeTurnId: null,
              syncing: false,
            ),
            persistToDisk: true,
          );
          unawaited(ref.read(remoteAgentQuotaProvider.notifier).refresh(force: true));
        } else if (!state.streaming && history.entries.isNotEmpty) {
          _setStateAndCache(
            state.copyWith(
              entries: _mergeLatestPage(state.entries, history.entries, keepStreaming: false),
              syncing: false,
            ),
            persistToDisk: true,
          );
        }
      } catch (_) {}
    } else if (conv.kind == RemoteAgentKind.antigravity) {
      try {
        final history = await AgyAcpAdapter(rpc, backend: _activeAgyBackend(conv)).loadHistory(conv.id, maxMessages: 30);
        if (!ref.mounted || seq != _openSeq) return;
        if (!history.running && state.streaming) {
          _setStateAndCache(
            state.copyWith(
              entries: history.entries.isNotEmpty ? history.entries : state.entries,
              streaming: false,
              turnStartedAtMs: null,
              activeTurnId: null,
              syncing: false,
            ),
            persistToDisk: true,
          );
          unawaited(ref.read(remoteAgentQuotaProvider.notifier).refresh(force: true));
        } else if (!state.streaming && history.entries.isNotEmpty) {
          _setStateAndCache(
            state.copyWith(
              entries: _mergeLatestPage(state.entries, history.entries, keepStreaming: false),
              syncing: false,
            ),
            persistToDisk: true,
          );
        }
      } catch (_) {}
    }
  }

  Future<void> _backgroundSyncHistory(RemoteRpcClient rpc, RemoteAgentConversation conv, int seq) async {
    try {
      await _fetchAndApplyLatestHistory(rpc, conv, seq, background: true);
    } catch (_) {
      if (!ref.mounted || seq != _openSeq) return;
      state = state.copyWith(syncing: false);
    }
  }

  Future<void> _fetchAndApplyLatestHistory(
    RemoteRpcClient rpc,
    RemoteAgentConversation conv,
    int seq, {
    required bool background,
  }) async {
    if (conv.kind == RemoteAgentKind.codex) {
      final adapter = CodexRemoteAdapter(rpc);
      final history = await adapter.loadHistory(conv.id, maxMessages: 30);
      if (!ref.mounted || seq != _openSeq) return;
      final updatedConv = history.conversation ??
          (history.model != null && history.model!.isNotEmpty ? conv.copyWith(model: history.model) : conv);
      final models = state.models.isNotEmpty ? state.models : _cachedCodexModels;
      final selectedModel = state.selectedModel ??
          _resolveCodexSelection(history.model ?? updatedConv.model, history.reasoningEffort, models);

      // Avoid clobbering locally streaming turn or previously paginated older messages on silent sync.
      final nextEntries = background
          ? _mergeLatestPage(state.entries, history.entries, keepStreaming: state.streaming)
          : history.entries;
      final nextHasMore = background ? (state.hasMoreHistory || history.hasMore) : history.hasMore;
      final nextOldestSeq = background
          ? _minSeq(state.oldestSeq, history.oldestSeq)
          : history.oldestSeq;

      final nowStreaming = state.streaming || updatedConv.isRunning || history.activeTurnId != null;
      _setStateAndCache(
        state.copyWith(
          conversation: updatedConv,
          entries: nextEntries,
          loading: false,
          syncing: false,
          hasMoreHistory: nextHasMore,
          oldestSeq: nextOldestSeq,
          streaming: nowStreaming,
          turnStartedAtMs: nowStreaming ? (state.turnStartedAtMs ?? DateTime.now().millisecondsSinceEpoch) : null,
          activeTurnId: history.activeTurnId ?? state.activeTurnId,
          models: models,
          selectedModel: selectedModel,
          permissionPreset: history.permissionPreset ?? state.permissionPreset,
          error: null,
        ),
        persistToDisk: !nowStreaming,
      );
    } else if (conv.kind == RemoteAgentKind.antigravity) {
      final backendId = _activeAgyBackend(conv);
      final adapter = AgyAcpAdapter(rpc, backend: backendId);
      final history = await adapter.loadHistory(conv.id, maxMessages: 30);
      if (!ref.mounted || seq != _openSeq) return;
      final updatedConv = conv.copyWith(backendId: backendId);
      final nextEntries = background
          ? _mergeLatestPage(state.entries, history.entries, keepStreaming: state.streaming)
          : history.entries;
      final nextHasMore = background ? (state.hasMoreHistory || history.hasMore) : history.hasMore;
      final nextOldestSeq = background
          ? _minSeq(state.oldestSeq, history.oldestSeq)
          : history.oldestSeq;

      final nowStreaming = state.streaming || history.running;
      _setStateAndCache(
        state.copyWith(
          conversation: updatedConv,
          entries: nextEntries,
          loading: false,
          syncing: false,
          hasMoreHistory: nextHasMore,
          oldestSeq: nextOldestSeq,
          streaming: nowStreaming,
          turnStartedAtMs: nowStreaming ? (state.turnStartedAtMs ?? DateTime.now().millisecondsSinceEpoch) : null,
          permissionPreset: history.permissionPreset ?? state.permissionPreset,
          modes: history.availableModes.isNotEmpty ? history.availableModes : state.modes,
          currentModeId: history.currentModeId ?? state.currentModeId,
          error: null,
        ),
        persistToDisk: !nowStreaming,
      );
    }
  }

  /// Merges a fresh latest-page fetch onto cached entries without losing earlier paginated messages
  /// or an in-flight local streaming bubble.
  static List<RemoteChatEntry> _mergeLatestPage(
    List<RemoteChatEntry> existing,
    List<RemoteChatEntry> latest, {
    required bool keepStreaming,
  }) {
    if (keepStreaming) return existing;
    if (existing.isEmpty) return latest;
    if (latest.isEmpty) return existing;
    final latestFirstSeq = latest.first.seq;
    if (latestFirstSeq != null) {
      final olderPrefix = existing.where((e) => e.seq != null && e.seq! < latestFirstSeq).toList();
      if (olderPrefix.isNotEmpty) {
        final latestIds = {for (final e in latest) e.id};
        return [...olderPrefix.where((e) => !latestIds.contains(e.id)), ...latest];
      }
    }
    return latest;
  }

  static int? _minSeq(int? a, int? b) {
    if (a == null) return b;
    if (b == null) return a;
    return min(a, b);
  }

  Future<void> _ensureStreamSubscribed(RemoteRpcClient rpc, RemoteAgentConversation conv, int seq) async {
    try {
      if (conv.kind == RemoteAgentKind.codex) {
        if (_codexStream != null) return;
        final adapter = CodexRemoteAdapter(rpc);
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
        if (_agyStream != null) return;
        final backendId = _activeAgyBackend(conv);
        final adapter = AgyAcpAdapter(rpc, backend: backendId);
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
    } catch (_) {
      // Stream subscription errors are surfaced on next RPC send if connection is down.
    }
  }

  Future<void> _loadMetaOnly(RemoteRpcClient rpc, RemoteAgentConversation conv, int seq) async {
    try {
      if (!ref.mounted || seq != _openSeq) return;
      if (conv.kind == RemoteAgentKind.codex) {
        await _loadCodexModels(CodexRemoteAdapter(rpc), seq);
      } else if (conv.kind == RemoteAgentKind.antigravity) {
        final adapter = AgyAcpAdapter(rpc, backend: _activeAgyBackend(conv));
        await _loadAgyModelsAndModes(adapter, conv.id, seq);
      }
    } catch (_) {}
  }

  Future<void> _subscribeAndLoadMeta(RemoteRpcClient rpc, RemoteAgentConversation conv, int seq) async {
    await _ensureStreamSubscribed(rpc, conv, seq);
    await _loadMetaOnly(rpc, conv, seq);
  }

  Future<void> _loadCodexModels(CodexRemoteAdapter adapter, int seq) async {
    if (_cachedCodexModels.isEmpty) {
      final disk = await RemoteAgentDiskCache.readModels(_modelsCacheKey(RemoteAgentKind.codex));
      if (ref.mounted && seq == _openSeq && disk.isNotEmpty && _cachedCodexModels.isEmpty) {
        _cachedCodexModels = disk;
        final sel = _resolveCodexSelection(
          state.selectedModel?.modelId ?? state.conversation?.model,
          state.selectedModel?.reasoningEffort,
          disk,
        );
        state = state.copyWith(models: disk, selectedModel: state.selectedModel ?? sel);
      }
    } else {
      if (state.models.isEmpty || state.selectedModel == null) {
        final sel = _resolveCodexSelection(
          state.selectedModel?.modelId ?? state.conversation?.model,
          state.selectedModel?.reasoningEffort,
          _cachedCodexModels,
        );
        _setStateAndCache(state.copyWith(models: _cachedCodexModels, selectedModel: sel, loadingModels: false));
      }
      return;
    }
    state = state.copyWith(loadingModels: state.models.isEmpty, modelsError: null);
    try {
      final models = await adapter.listModels();
      if (!ref.mounted || seq != _openSeq) return;
      _cachedCodexModels = models;
      unawaited(RemoteAgentDiskCache.writeModels(_modelsCacheKey(RemoteAgentKind.codex), models));
      final sel = _resolveCodexSelection(
        state.selectedModel?.modelId ?? state.conversation?.model,
        state.selectedModel?.reasoningEffort,
        models,
      );
      _setStateAndCache(
        state.copyWith(
          models: models.isNotEmpty ? models : state.models,
          selectedModel: sel,
          loadingModels: false,
          modelsError: null,
        ),
      );
    } catch (e) {
      if (!ref.mounted || seq != _openSeq) return;
      state = state.copyWith(
        loadingModels: false,
        modelsError: state.models.isEmpty ? _friendlyError(e) : null,
      );
    }
  }

  Future<void> _ensureAcpLoaded(AgyAcpAdapter adapter, String sessionId) async {
    final key = '${adapter.backend}:$sessionId';
    if (_loadedAcpSessions.contains(key)) return;
    await adapter.loadSession(sessionId);
    _loadedAcpSessions.add(key);
  }

  Future<void> _loadAgyModelsAndModes(AgyAcpAdapter adapter, String sessionId, int seq) async {
    // 1. Instant SWR hydration from RAM or disk so model switching is never empty during reconnects.
    var hydrated = _cachedAgyModelsByBackend[adapter.backend] ?? const <RemoteModelOption>[];
    if (hydrated.isEmpty) {
      final disk = await RemoteAgentDiskCache.readModels(_modelsCacheKey(RemoteAgentKind.antigravity, adapter.backend));
      if (!ref.mounted || seq != _openSeq) return;
      if (disk.isNotEmpty) {
        _cachedAgyModelsByBackend[adapter.backend] = disk;
        hydrated = disk;
      }
    }
    if (hydrated.isNotEmpty && state.models.isEmpty) {
      state = state.copyWith(models: hydrated, modelsError: null);
    }
    state = state.copyWith(loadingModels: state.models.isEmpty, modelsError: null);

    // 2. Query `dsh/sessionModels` DIRECTLY without gating on `session/load`:
    //    `AntigravityAcpClient` serves `dsh/sessionModels` immediately without spawning a worker,
    //    whereas calling `session/load` first fails when a prompt is in progress, after a host
    //    reconnect (`CURSOR_SESSION_OWNED`), or when the session has no trusted workspace.
    //    Only fall back to `_ensureAcpLoaded` if the backend explicitly replies `ACP_SESSION_NOT_LOADED`.
    Object? modelsFailure;
    Future<AgyModelCatalog> fetchModels() async {
      try {
        final direct = await adapter.loadSessionModels(sessionId);
        if (direct.models.isNotEmpty) return direct;
        // Fallback probe with placeholder ID in case session-scoped lookup was empty.
        final probe = await adapter.loadSessionModels('new-chat').catchError((Object _) => direct);
        return probe.models.isNotEmpty ? probe : direct;
      } on RemoteRpcException catch (e) {
        if (e.code == 'ACP_SESSION_NOT_LOADED') {
          try {
            await _ensureAcpLoaded(adapter, sessionId);
            return await adapter.loadSessionModels(sessionId);
          } catch (retryErr) {
            modelsFailure = retryErr;
            return const AgyModelCatalog();
          }
        }
        // Fallback probe if session-scoped call failed (e.g. session owned by old connection).
        try {
          final probe = await adapter.loadSessionModels('new-chat');
          if (probe.models.isNotEmpty) return probe;
        } catch (_) {}
        modelsFailure = e;
        return const AgyModelCatalog();
      } catch (e) {
        modelsFailure = e;
        return const AgyModelCatalog();
      }
    }

    try {
      final results = await Future.wait<Object?>([
        fetchModels(),
        adapter
            .loadSessionModes(sessionId)
            .catchError((Object _) => (currentModeId: null, availableModes: const <RemoteModeOption>[])),
      ]);
      if (!ref.mounted || seq != _openSeq) return;
      final catalog = results[0] as AgyModelCatalog;
      final modes = results[1] as ({String? currentModeId, List<RemoteModeOption> availableModes});
      if (catalog.models.isNotEmpty) {
        _cachedAgyModelsByBackend[adapter.backend] = catalog.models;
        unawaited(
          RemoteAgentDiskCache.writeModels(_modelsCacheKey(RemoteAgentKind.antigravity, adapter.backend), catalog.models),
        );
      }
      final effectiveModels = catalog.models.isNotEmpty ? catalog.models : state.models;
      _setStateAndCache(
        state.copyWith(
          models: effectiveModels,
          selectedModel: catalog.current ?? state.selectedModel,
          modes: modes.availableModes.isNotEmpty ? modes.availableModes : state.modes,
          currentModeId: modes.currentModeId ?? state.currentModeId,
          loadingModels: false,
          modelsError: effectiveModels.isEmpty && modelsFailure != null ? _friendlyError(modelsFailure!) : null,
        ),
      );
    } catch (e) {
      if (!ref.mounted || seq != _openSeq) return;
      state = state.copyWith(
        loadingModels: false,
        modelsError: state.models.isEmpty ? _friendlyError(e) : null,
      );
    }
  }

  /// Refreshes available models and modes (e.g. right when opening the model sheet).
  Future<void> refreshModelsAndModes() async {
    final rpc = _rpc();
    final conv = state.conversation;
    if (rpc == null) return;
    if (conv == null) {
      await refreshModelsForNewChat();
      return;
    }
    final seq = _openSeq;
    if (conv.kind == RemoteAgentKind.codex) {
      _cachedCodexModels = const [];
      await _loadCodexModels(CodexRemoteAdapter(rpc), seq);
    } else if (conv.kind == RemoteAgentKind.antigravity) {
      await _loadAgyModelsAndModes(AgyAcpAdapter(rpc, backend: _activeAgyBackend(conv)), conv.id, seq);
    }
  }

  /// Loads an earlier page of messages (`beforeSeq: oldestSeq`) and prepends them cleanly.
  Future<void> loadOlderHistory() async {
    final rpc = _rpc();
    final conv = state.conversation;
    final beforeSeq = state.oldestSeq;
    if (rpc == null ||
        conv == null ||
        !state.hasMoreHistory ||
        state.loadingOlder ||
        beforeSeq == null ||
        beforeSeq <= 0) {
      return;
    }
    final seq = _openSeq;
    state = state.copyWith(loadingOlder: true, error: null);
    try {
      if (conv.kind == RemoteAgentKind.codex) {
        final page = await CodexRemoteAdapter(rpc).loadHistory(conv.id, beforeSeq: beforeSeq, maxMessages: 30);
        if (!ref.mounted || seq != _openSeq) return;
        final existingIds = {for (final e in state.entries) e.id};
        final prepended = page.entries.where((e) => !existingIds.contains(e.id)).toList();
        _setStateAndCache(
          state.copyWith(
            entries: [...prepended, ...state.entries],
            hasMoreHistory: page.hasMore && prepended.isNotEmpty,
            oldestSeq: page.oldestSeq ?? state.oldestSeq,
            loadingOlder: false,
          ),
        );
      } else if (conv.kind == RemoteAgentKind.antigravity) {
        final page = await AgyAcpAdapter(
          rpc,
          backend: _activeAgyBackend(conv),
        ).loadHistory(conv.id, beforeSeq: beforeSeq, maxMessages: 30);
        if (!ref.mounted || seq != _openSeq) return;
        final existingIds = {for (final e in state.entries) e.id};
        final prepended = page.entries.where((e) => !existingIds.contains(e.id)).toList();
        _setStateAndCache(
          state.copyWith(
            entries: [...prepended, ...state.entries],
            hasMoreHistory: page.hasMore && prepended.isNotEmpty,
            oldestSeq: page.oldestSeq ?? state.oldestSeq,
            loadingOlder: false,
          ),
        );
      }
    } catch (e) {
      if (!ref.mounted || seq != _openSeq) return;
      state = state.copyWith(loadingOlder: false, error: _friendlyError(e));
    }
  }

  /// Switches model and/or reasoning effort for the active conversation.
  Future<void> selectModel(String modelId, {String? reasoningEffort}) async {
    final rpc = _rpc();
    final conv = state.conversation;
    if (rpc == null) return;

    String? resolvedName;
    String? resolvedEffort = reasoningEffort;
    for (final m in state.models) {
      if (m.id == modelId) {
        resolvedName = m.name;
        if (resolvedEffort != null && m.efforts.isNotEmpty && !m.efforts.any((e) => e.id == resolvedEffort)) {
          resolvedEffort = m.defaultEffort ?? m.efforts.first.id;
        }
        resolvedEffort ??= m.defaultEffort;
        break;
      }
    }

    if (conv == null || conv.kind == RemoteAgentKind.codex) {
      _setStateAndCache(
        state.copyWith(
          selectedModel: RemoteModelSelection(
            modelId: modelId,
            modelName: resolvedName ?? modelId,
            reasoningEffort: resolvedEffort,
          ),
          error: null,
        ),
      );
      return;
    }

    if (conv.kind == RemoteAgentKind.antigravity) {
      final adapter = AgyAcpAdapter(rpc, backend: _activeAgyBackend(conv));
      try {
        await _ensureAcpLoaded(adapter, conv.id);
        final prevModelId = state.selectedModel?.modelId;
        final updated = await adapter.selectModel(
          conv.id,
          modelId: modelId,
          currentModelId: prevModelId,
          reasoningEffort: reasoningEffort,
        );
        if (!ref.mounted) return;
        final nextSelection =
            updated?.copyWith(modelName: resolvedName ?? modelId) ??
            RemoteModelSelection(
              modelId: modelId,
              modelName: resolvedName ?? modelId,
              reasoningEffort: resolvedEffort,
            );
        _setStateAndCache(
          state.copyWith(
            selectedModel: nextSelection,
            error: null,
          ),
        );
        // Reconcile full catalog quietly in the background instead of blocking the tap.
        unawaited(
          adapter.loadSessionModels(conv.id).then((catalog) {
            if (!ref.mounted || state.conversation?.id != conv.id) return;
            if (catalog.models.isNotEmpty) {
              _cachedAgyModelsByBackend[adapter.backend] = catalog.models;
              unawaited(
                RemoteAgentDiskCache.writeModels(_modelsCacheKey(RemoteAgentKind.antigravity, adapter.backend), catalog.models),
              );
            }
            _setStateAndCache(
              state.copyWith(
                models: catalog.models.isNotEmpty ? catalog.models : state.models,
                selectedModel: catalog.current ?? state.selectedModel,
              ),
            );
          }).catchError((Object _) {}),
        );
      } catch (e) {
        if (!ref.mounted) return;
        state = state.copyWith(error: _friendlyError(e));
      }
    }
  }

  /// Switches the operating mode on Antigravity ACP (`session/set_mode`).
  Future<void> selectMode(String modeId) async {
    final rpc = _rpc();
    final conv = state.conversation;
    if (rpc == null || conv == null || conv.kind != RemoteAgentKind.antigravity) return;
    final adapter = AgyAcpAdapter(rpc, backend: _activeAgyBackend(conv));
    try {
      await _ensureAcpLoaded(adapter, conv.id);
      await adapter.setMode(conv.id, modeId);
      if (!ref.mounted) return;
      _setStateAndCache(state.copyWith(currentModeId: modeId, error: null));
    } catch (e) {
      if (!ref.mounted) return;
      state = state.copyWith(error: _friendlyError(e));
    }
  }

  /// Switches the permission preset (`workspace-write` | `danger-full-access`).
  Future<void> selectPermission(String preset) async {
    final rpc = _rpc();
    final conv = state.conversation;
    if (rpc == null) return;
    if (conv == null || conv.kind == RemoteAgentKind.codex) {
      _setStateAndCache(state.copyWith(permissionPreset: preset, error: null));
      return;
    }
    if (conv.kind == RemoteAgentKind.antigravity) {
      final adapter = AgyAcpAdapter(rpc, backend: _activeAgyBackend(conv));
      try {
        await _ensureAcpLoaded(adapter, conv.id);
        await adapter.selectPermission(conv.id, preset);
        if (!ref.mounted) return;
        _setStateAndCache(state.copyWith(permissionPreset: preset, error: null));
      } catch (e) {
        if (!ref.mounted) return;
        state = state.copyWith(error: _friendlyError(e));
      }
    }
  }

  /// Expands a preview-collapsed Codex tool output (`dsh/historyDetail`).
  Future<void> expandToolDetail(String entryId, String toolId, String detailId) async {
    final rpc = _rpc();
    final conv = state.conversation;
    if (rpc == null || conv == null || conv.kind != RemoteAgentKind.codex) return;
    try {
      final fullOutput = await CodexRemoteAdapter(rpc).loadHistoryDetail(conv.id, detailId);
      if (!ref.mounted || fullOutput == null) return;
      final nextEntries = [
        for (final entry in state.entries)
          if (entry.id == entryId)
            entry.copyWith(
              tools: [
                for (final tool in entry.tools)
                  if (tool.id == toolId) tool.copyWith(output: fullOutput, remoteDetailId: null) else tool,
              ],
            )
          else
            entry,
      ];
      _setStateAndCache(state.copyWith(entries: nextEntries));
    } catch (e) {
      if (!ref.mounted) return;
      state = state.copyWith(error: _friendlyError(e));
    }
  }

  // -------------------------------------------------------------------------
  // Workspace browsing, multi-tier file preview (including out-of-workspace)
  // and chunked workspace file uploads
  // -------------------------------------------------------------------------

  /// Lists workspace files for the currently open conversation.
  Future<({String path, List<RemoteFileEntry> entries, bool truncated})> listWorkspaceFiles({String path = '.'}) async {
    final rpc = _rpc();
    final conv = state.conversation;
    if (rpc == null || conv == null) {
      throw const RemoteRpcException('DISCONNECTED', '请先打开一个对话再浏览工作区文件', isLocal: true);
    }
    if (conv.kind == RemoteAgentKind.codex) {
      return CodexRemoteAdapter(rpc).listWorkspaceFiles(conv.id, path: path);
    }
    final adapter = AgyAcpAdapter(rpc, backend: _activeAgyBackend(conv));
    await _ensureAcpLoaded(adapter, conv.id);
    return adapter.listWorkspaceFiles(conv.id, path: path);
  }

  /// Reads UTF-8 text from [rawPath].
  ///
  /// Tier 1: Active Codex/ACP conversation workspace (`codex:<id>` or `acp:<id>`).
  /// Tier 2 (on `*_WORKSPACE_PATH_DENIED` or `not-found`): Same host's native [DshClient]
  /// `workspaceFiles/read` (which permits absolute paths outside a single session's cwd),
  /// resolving relative paths against known workspace roots when needed.
  Future<RemoteFileContent> readWorkspaceFileText(
    String rawPath, {
    int offset = 0,
    int limit = 200000,
    bool forceNativeDsh = false,
  }) async {
    final path = normalizeRemoteFilePath(rawPath);
    final rpc = _rpc();
    final conv = state.conversation;

    if (!forceNativeDsh && rpc != null && conv != null) {
      try {
        if (conv.kind == RemoteAgentKind.codex) {
          return await CodexRemoteAdapter(rpc).readWorkspaceFileText(conv.id, path, offset: offset, limit: limit);
        }
        final adapter = AgyAcpAdapter(rpc, backend: _activeAgyBackend(conv));
        await _ensureAcpLoaded(adapter, conv.id);
        return await adapter.readWorkspaceFileText(conv.id, path, offset: offset, limit: limit);
      } on RemoteRpcException catch (e) {
        if (!_isWorkspaceBoundaryOrMissing(e)) rethrow;
      }
    }

    // Tier 2: Read via same host's native DshClient (supports files outside ACP/Codex cwd).
    final fallback = await _readTextViaNativeDshFallback(path, offset: offset);
    if (fallback != null) return fallback;

    throw RemoteRpcException(
      'WORKSPACE_PATH_DENIED',
      _friendlyOutsideWorkspaceMessage(path, conv?.cwd),
      isLocal: true,
    );
  }

  /// Reads raw bytes (e.g. images) from [rawPath], with native DSH fallback for out-of-workspace files.
  Future<RemoteFileContent> readWorkspaceFileBytes(
    String rawPath, {
    int maxBytes = 6 * 1024 * 1024,
  }) async {
    final path = normalizeRemoteFilePath(rawPath);
    final rpc = _rpc();
    final conv = state.conversation;

    if (rpc != null && conv != null) {
      try {
        if (conv.kind == RemoteAgentKind.codex) {
          return await CodexRemoteAdapter(rpc).readWorkspaceFileBytes(conv.id, path, maxBytes: maxBytes);
        }
        final adapter = AgyAcpAdapter(rpc, backend: _activeAgyBackend(conv));
        await _ensureAcpLoaded(adapter, conv.id);
        return await adapter.readWorkspaceFileBytes(conv.id, path, maxBytes: maxBytes);
      } on RemoteRpcException catch (e) {
        if (!_isWorkspaceBoundaryOrMissing(e)) rethrow;
      }
    }

    final fallback = await _readBytesViaNativeDshFallback(path, maxBytes: maxBytes);
    if (fallback != null) return fallback;

    throw RemoteRpcException(
      'WORKSPACE_PATH_DENIED',
      _friendlyOutsideWorkspaceMessage(path, conv?.cwd),
      isLocal: true,
    );
  }

  bool _isWorkspaceBoundaryOrMissing(RemoteRpcException e) {
    final code = e.code.toUpperCase();
    return code.contains('WORKSPACE_PATH_DENIED') ||
        code.contains('WORKSPACE_UNAVAILABLE') ||
        code.contains('NOT_FOUND') ||
        code.contains('OUTSIDE');
  }

  ({DshClient client, String sessionId})? _nativeDshFileChannel() {
    try {
      final client = ref.read(activeConnectionProvider).value?.client;
      if (client == null) return null;
      final current = ref.read(currentSessionProvider);
      if (current != null && current.isNotEmpty) {
        return (client: client, sessionId: current);
      }
      final sessions = ref.read(sessionsProvider).value;
      if (sessions != null && sessions.isNotEmpty) {
        return (client: client, sessionId: sessions.first.sessionId);
      }
    } catch (_) {}
    return null;
  }

  List<String> _candidatePathsForFallback(String normalizedPath) {
    if (isAbsoluteRemotePath(normalizedPath)) {
      return [normalizedPath];
    }
    final candidates = <String>[];
    final seen = <String>{};
    void addRoot(String? root) {
      if (root == null || root.isEmpty) return;
      final joined = joinRemotePath(root, normalizedPath);
      if (seen.add(joined.toLowerCase())) candidates.add(joined);
    }

    addRoot(state.conversation?.cwd);
    try {
      final catalog = ref.read(remoteAgentCatalogProvider);
      for (final ws in catalog.workspaces) {
        addRoot(ws.path);
      }
    } catch (_) {}
    return candidates;
  }

  Future<RemoteFileContent?> _readTextViaNativeDshFallback(String normalizedPath, {int offset = 0}) async {
    final channel = _nativeDshFileChannel();
    if (channel == null) return null;
    final lineOffset = offset <= 0 ? 1 : offset;
    final candidates = _candidatePathsForFallback(normalizedPath);
    for (final candidate in candidates) {
      try {
        final page = await channel.client.readWorkspaceText(
          channel.sessionId,
          candidate,
          offset: lineOffset,
          limit: 1200,
        );
        return RemoteFileContent(
          absolutePath: page.absolutePath.isNotEmpty ? page.absolutePath : candidate,
          text: page.text,
          version: page.version,
          offset: page.offset,
          lines: page.lines,
          usesLinePagination: true,
          eof: page.eof,
          totalBytes: page.bytes,
        );
      } catch (_) {
        // Try next candidate path.
      }
    }
    return null;
  }

  Future<RemoteFileContent?> _readBytesViaNativeDshFallback(String normalizedPath, {int maxBytes = 6 * 1024 * 1024}) async {
    final channel = _nativeDshFileChannel();
    if (channel == null) return null;
    final candidates = _candidatePathsForFallback(normalizedPath);
    for (final candidate in candidates) {
      try {
        final builder = BytesBuilder(copy: false);
        var offset = 0;
        var eof = false;
        var absolutePath = candidate;
        var version = '';
        int? totalBytes;
        while (!eof && offset < maxBytes) {
          final win = await channel.client.readWorkspaceWindow(
            channel.sessionId,
            candidate,
            offset: offset,
            length: min(512 * 1024, maxBytes - offset),
          );
          absolutePath = win.absolutePath.isNotEmpty ? win.absolutePath : absolutePath;
          version = win.version.isNotEmpty ? win.version : version;
          totalBytes = win.bytes ?? totalBytes;
          if (win.data.isEmpty) break;
          builder.add(win.data);
          offset += win.data.length;
          eof = win.eof;
        }
        return RemoteFileContent(
          absolutePath: absolutePath,
          bytes: builder.takeBytes(),
          version: version,
          offset: 0,
          eof: eof,
          totalBytes: totalBytes,
        );
      } catch (_) {
        // Try next candidate path.
      }
    }
    return null;
  }

  String _friendlyOutsideWorkspaceMessage(String path, String? cwd) {
    final cwdText = (cwd != null && cwd.isNotEmpty) ? '\n当前会话工作区：$cwd' : '';
    return '无法直接预览该文件：目标路径不在当前会话工作区内，且主机侧 DSH 兜底读取不可用。$cwdText\n文件路径：$path';
  }

  /// Loads a Codex inline image attachment (`dsh/sessionAttachment`).
  Future<Uint8List?> readCodexAttachment(String attachmentId) async {
    final rpc = _rpc();
    final conv = state.conversation;
    if (rpc == null || conv == null || conv.kind != RemoteAgentKind.codex) return null;
    final res = await CodexRemoteAdapter(rpc).readAttachment(conv.id, attachmentId);
    return res?.bytes;
  }

  /// Uploads a file directly to the active Codex or Antigravity conversation's workspace root.
  Future<RemoteUploadedFile> uploadWorkspaceFile({
    required String name,
    required Uint8List bytes,
    void Function(int sent, int total)? onProgress,
  }) async {
    final rpc = _rpc();
    final conv = state.conversation;
    if (rpc == null || conv == null) {
      throw const RemoteRpcException('DISCONNECTED', '请先打开一个对话再上传文件', isLocal: true);
    }
    if (conv.kind == RemoteAgentKind.codex) {
      return CodexRemoteAdapter(rpc).uploadWorkspaceFile(
        conv.id,
        name: name,
        bytes: bytes,
        onProgress: onProgress,
      );
    }
    final adapter = AgyAcpAdapter(rpc, backend: _activeAgyBackend(conv));
    await _ensureAcpLoaded(adapter, conv.id);
    return adapter.uploadWorkspaceFile(
      conv.id,
      name: name,
      bytes: bytes,
      onProgress: onProgress,
    );
  }

  /// Sends text and/or picked [attachments] (images inline + general files uploaded to workspace).
  /// Returns true once accepted by the backend; returns false on pre-send/upload/RPC failure so
  /// the caller can losslessly restore the user's draft (mirroring native DSH `_giveBack`).
  Future<bool> sendMessage(
    String rawText, {
    List<DraftAttachment> attachments = const [],
  }) async {
    final trimmedText = rawText.trim();
    if (trimmedText.isEmpty && attachments.isEmpty) return false;
    final rpc = _rpc();
    if (rpc == null) {
      state = state.copyWith(error: '远程主机未连接');
      return false;
    }

    var conv = state.conversation;
    if (conv == null) {
      final pendingModel = state.selectedModel;
      final pendingPermission = state.permissionPreset;
      final pendingModels = state.models;
      final catalog = ref.read(remoteAgentCatalogProvider);
      final isLocalCodex = ref.read(isLocalCodexModeProvider);
      final cwd = catalog.selectedWorkspacePath ??
          (catalog.workspaces.isNotEmpty
              ? catalog.workspaces.first.path
              : (isLocalCodex ? ref.read(localCodexProvider).defaultWorkspace : null));
      if (cwd == null || cwd.isEmpty) {
        state = state.copyWith(error: '请先在左侧抽屉或上方工作区胶囊选择一个工作区');
        return false;
      }
      RemoteAgentConversation? created;
      try {
        created = await ref.read(remoteAgentCatalogProvider.notifier).createConversation(cwd);
      } catch (e) {
        if (ref.mounted) state = state.copyWith(error: _friendlyError(e));
        return false;
      }
      if (created == null || !ref.mounted) return false;
      await openConversation(created);
      if (!ref.mounted) return false;
      conv = state.conversation ?? created;
      // Preserve the model & permission picked on the New Chat screen.
      if (pendingModel != null || pendingPermission != 'workspace-write') {
        _setStateAndCache(
          state.copyWith(
            models: state.models.isNotEmpty ? state.models : pendingModels,
            selectedModel: pendingModel ?? state.selectedModel,
            permissionPreset: pendingPermission,
          ),
        );
        if (conv.kind == RemoteAgentKind.antigravity &&
            pendingModel != null &&
            pendingModel.modelId != 'host-settings') {
          await selectModel(pendingModel.modelId, reasoningEffort: pendingModel.reasoningEffort);
          if (!ref.mounted) return false;
        }
        if (conv.kind == RemoteAgentKind.antigravity &&
            pendingPermission != null &&
            pendingPermission != 'workspace-write') {
          await selectPermission(pendingPermission);
          if (!ref.mounted) return false;
        }
      }
    }

    // Partition attachments into inline images vs workspace-uploaded files.
    final inlineImages = <DraftAttachment>[];
    final filesToUpload = <DraftAttachment>[];
    for (final a in attachments) {
      final canInlineAcp = conv.kind != RemoteAgentKind.antigravity ||
          (a.size <= _kAcpMaxInlineImageBytes && inlineImages.length < _kAcpMaxInlineImagesPerPrompt);
      if (a.isImage && canInlineAcp) {
        inlineImages.add(a);
      } else {
        filesToUpload.add(a);
      }
    }

    // Upload non-inline files directly into the conversation workspace via `workspace.upload.*`.
    final uploadedFiles = <RemoteUploadedFile>[];
    if (filesToUpload.isNotEmpty) {
      state = state.copyWith(uploading: true, uploadStatus: '正在上传文件…', error: null);
      try {
        for (var i = 0; i < filesToUpload.length; i++) {
          final file = filesToUpload[i];
          if (!ref.mounted) return false;
          state = state.copyWith(
            uploading: true,
            uploadStatus: '正在上传 (${i + 1}/${filesToUpload.length}): ${file.name}',
          );
          final receipt = await uploadWorkspaceFile(name: file.name, bytes: file.bytes);
          uploadedFiles.add(receipt);
        }
      } catch (e) {
        if (!ref.mounted) return false;
        state = state.copyWith(uploading: false, uploadStatus: null, error: '文件上传失败: ${_friendlyError(e)}');
        return false;
      }
      if (!ref.mounted) return false;
      state = state.copyWith(uploading: false, uploadStatus: null);
    }

    // Compose final prompt text with uploaded file workspace paths so the agent can read them immediately.
    final promptBuffer = StringBuffer();
    if (uploadedFiles.isNotEmpty) {
      for (final f in uploadedFiles) {
        promptBuffer.writeln('[已上传文件到工作区: ${f.path}]');
      }
      if (trimmedText.isNotEmpty) promptBuffer.writeln();
    }
    if (trimmedText.isNotEmpty) {
      promptBuffer.write(trimmedText);
    } else if (uploadedFiles.isNotEmpty && inlineImages.isEmpty) {
      promptBuffer.write('请查看我刚刚上传到工作区的文件。');
    }
    final finalText = promptBuffer.toString().trim();

    final optimisticImages = [
      for (final img in inlineImages)
        RemoteChatImage(
          mimeType: img.mediaType,
          base64Data: base64Encode(img.bytes),
          path: img.name,
        ),
    ];
    final optimisticPaths = [
      for (final f in uploadedFiles) f.path,
      ...extractRemoteFilePaths(trimmedText),
    ];

    final previousEntries = state.entries;
    final userEntry = RemoteChatEntry(
      id: 'local-u-${DateTime.now().microsecondsSinceEpoch}',
      role: RemoteMessageRole.user,
      text: finalText,
      images: optimisticImages,
      filePaths: optimisticPaths,
    );
    final assistantPlaceholder = RemoteChatEntry(
      id: 'local-a-${DateTime.now().microsecondsSinceEpoch}',
      role: RemoteMessageRole.assistant,
      streaming: true,
    );
    final nonBlankConv = conv.isBlank ? conv.copyWith(isBlank: false) : conv;
    _setStateAndCache(
      state.copyWith(
        conversation: nonBlankConv,
        entries: [...previousEntries, userEntry, assistantPlaceholder],
        streaming: true,
        turnStartedAtMs: DateTime.now().millisecondsSinceEpoch,
        error: null,
      ),
    );

    try {
      // Always ensure the live event stream is open BEFORE starting a turn so
      // fast local/LAN streaming frames and turn/completed are never dropped.
      await _ensureStreamSubscribed(rpc, nonBlankConv, _openSeq);
      if (!ref.mounted) return false;
      if (nonBlankConv.kind == RemoteAgentKind.codex) {
        final sel = state.selectedModel;
        final skipResume = _resumedCodexThreads.contains(nonBlankConv.id);
        final turnId = await CodexRemoteAdapter(rpc).sendPrompt(
          nonBlankConv.id,
          finalText,
          images: [
            for (final img in inlineImages) (mediaType: img.mediaType!, bytes: img.bytes),
          ],
          model: sel?.modelId,
          effort: sel?.reasoningEffort,
          permissionPreset: state.permissionPreset,
          skipResume: skipResume,
        );
        _resumedCodexThreads.add(nonBlankConv.id);
        if (!ref.mounted) return true;
        if (turnId != null) {
          state = state.copyWith(activeTurnId: turnId);
        }
      } else if (nonBlankConv.kind == RemoteAgentKind.antigravity) {
        final adapter = AgyAcpAdapter(rpc, backend: _activeAgyBackend(nonBlankConv));
        final res = await adapter.sendPrompt(
          nonBlankConv.id,
          finalText,
          images: [
            for (final img in inlineImages) (mimeType: img.mediaType!, bytes: img.bytes),
          ],
        );
        _loadedAcpSessions.add('${adapter.backend}:${nonBlankConv.id}');
        if (!ref.mounted) return true;
        if (res.turnId != null) {
          state = state.copyWith(activeTurnId: res.turnId);
        }
        if (!res.inProgress) {
          _finishStreaming();
        }
      }
      final updated = nonBlankConv.copyWith(updatedAtMs: DateTime.now().millisecondsSinceEpoch);
      ref.read(remoteAgentCatalogProvider.notifier).upsertConversation(updated);
      return true;
    } catch (e) {
      if (!ref.mounted) return false;
      // Roll back optimistic entries if nothing streamed yet so draft give-back is lossless.
      final lastEntry = state.entries.isNotEmpty ? state.entries.last : null;
      final streamedAnything =
          lastEntry != null &&
          lastEntry.id == assistantPlaceholder.id &&
          (lastEntry.text.isNotEmpty || lastEntry.reasoning.isNotEmpty || lastEntry.tools.isNotEmpty);
      if (!streamedAnything) {
        _setStateAndCache(
          state.copyWith(
            entries: previousEntries,
            streaming: false,
            turnStartedAtMs: null,
            activeTurnId: null,
            error: _friendlyError(e),
          ),
        );
        return false;
      }
      _finishStreaming();
      state = state.copyWith(error: _friendlyError(e));
      return true;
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
        await AgyAcpAdapter(rpc, backend: _activeAgyBackend(conv)).cancel(conv.id);
      }
      if (!ref.mounted) return;
      _finishStreaming();
    } catch (e) {
      if (!ref.mounted) return;
      state = state.copyWith(error: _friendlyError(e));
    }
  }

  /// Forks the open Codex (`thread/fork`) or Antigravity (`session/fork`) conversation
  /// into a new branch and opens it immediately, matching DSH's branch action.
  Future<RemoteAgentConversation?> forkConversation({String? lastTurnId}) async {
    final rpc = _rpc();
    final conv = state.conversation;
    if (rpc == null || conv == null) return null;
    try {
      RemoteAgentConversation? forked;
      if (conv.kind == RemoteAgentKind.codex) {
        forked = await CodexRemoteAdapter(rpc).forkThread(
          conv.id,
          lastTurnId: lastTurnId,
          permissionPreset: state.permissionPreset,
          fallbackCwd: conv.cwd,
          fallbackTitle: conv.title,
        );
      } else if (conv.kind == RemoteAgentKind.antigravity) {
        final adapter = AgyAcpAdapter(rpc, backend: _activeAgyBackend(conv));
        await _ensureAcpLoaded(adapter, conv.id);
        forked = await adapter.forkSession(conv.id, cwd: conv.cwd, title: conv.title);
      }
      if (forked == null || !ref.mounted) return null;
      ref.read(remoteAgentCatalogProvider.notifier).upsertConversation(forked);
      await openConversation(forked);
      return forked;
    } catch (e) {
      if (!ref.mounted) return null;
      state = state.copyWith(error: '分叉对话失败: ${_friendlyError(e)}');
      return null;
    }
  }

  /// Regenerates the last assistant reply by re-sending the last user prompt
  /// (forking cleanly before it on Codex when a prior turn ID is available).
  Future<void> regenerateLastReply() async {
    if (state.streaming) return;
    final entries = state.entries;
    RemoteChatEntry? lastUser;
    for (var i = entries.length - 1; i >= 0; i--) {
      if (entries[i].role == RemoteMessageRole.user && entries[i].text.trim().isNotEmpty) {
        lastUser = entries[i];
        break;
      }
    }
    if (lastUser == null) return;
    await sendMessage(lastUser.text);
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
        await AgyAcpAdapter(rpc, backend: _activeAgyBackend()).respondApproval(req.requestHandle, allow: allow);
      }
    } catch (e) {
      if (!ref.mounted) return;
      state = state.copyWith(error: _friendlyError(e));
    }
  }

  RemoteModelSelection? _defaultCodexSelectionIfReady(RemoteAgentConversation conv) {
    if (conv.kind != RemoteAgentKind.codex) return null;
    return _resolveCodexSelection(conv.model, null, _cachedCodexModels);
  }

  static RemoteModelSelection? _resolveCodexSelection(
    String? modelId,
    String? effort,
    List<RemoteModelOption> models,
  ) {
    if (modelId != null && modelId.isNotEmpty) {
      for (final m in models) {
        if (m.id == modelId) {
          return RemoteModelSelection(
            modelId: m.id,
            modelName: m.name,
            reasoningEffort: effort ?? m.defaultEffort,
          );
        }
      }
      return RemoteModelSelection(modelId: modelId, modelName: modelId, reasoningEffort: effort);
    }
    for (final m in models) {
      if (m.isDefault) {
        return RemoteModelSelection(modelId: m.id, modelName: m.name, reasoningEffort: effort ?? m.defaultEffort);
      }
    }
    if (models.isNotEmpty) {
      final first = models.first;
      return RemoteModelSelection(
        modelId: first.id,
        modelName: first.name,
        reasoningEffort: effort ?? first.defaultEffort,
      );
    }
    return null;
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
              final nextText = (cur.text.isEmpty || fullText.startsWith(cur.text))
                  ? fullText
                  : (cur.text.endsWith(fullText) ? cur.text : '${cur.text}\n\n$fullText');
              return cur.copyWith(text: nextText, filePaths: extractRemoteFilePaths(nextText));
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
        final paths = <String>[];
        final changes = item['changes'];
        if (changes is List) {
          for (final c in changes) {
            if (c is Map && c['path'] is String) paths.add(c['path'] as String);
          }
        }
        _upsertToolStep(itemId, name: name, output: out.isNotEmpty ? out : null, status: status, filePaths: paths);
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
        _setStateAndCache(state.copyWith(conversation: updated));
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
        _setStateAndCache(state.copyWith(conversation: updated));
        ref.read(remoteAgentCatalogProvider.notifier).upsertConversation(updated);
      }
      return;
    }

    if (kind == 'current_mode_update') {
      final modeId = update['currentModeId'] as String?;
      if (modeId != null && modeId.isNotEmpty) {
        _setStateAndCache(state.copyWith(currentModeId: modeId));
      }
      return;
    }

    if (kind == 'model_selection' || kind == 'config_option_update') {
      final sel = update['selected'] is Map ? update['selected'] as Map : update;
      final modelId = sel['model'] as String?;
      if (modelId != null && modelId.isNotEmpty) {
        String? name;
        for (final m in state.models) {
          if (m.id == modelId) {
            name = m.name;
            break;
          }
        }
        _setStateAndCache(
          state.copyWith(
            selectedModel: RemoteModelSelection(
              modelId: modelId,
              modelName: name ?? modelId,
              reasoningEffort: sel['reasoningEffort'] as String?,
            ),
          ),
        );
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

  void _upsertToolStep(
    String id, {
    required String name,
    String? output,
    required String status,
    List<String> filePaths = const [],
  }) {
    _updateStreamingAssistant((cur) {
      final tools = [...cur.tools];
      final idx = tools.indexWhere((t) => t.id == id);
      if (idx >= 0) {
        tools[idx] = tools[idx].copyWith(
          name: name,
          output: output ?? tools[idx].output,
          status: status,
          filePaths: filePaths.isNotEmpty ? filePaths : tools[idx].filePaths,
        );
      } else {
        tools.add(RemoteToolStep(id: id, name: name, output: output, status: status, filePaths: filePaths));
      }
      final mergedPaths = filePaths.isEmpty
          ? cur.filePaths
          : {...cur.filePaths, ...filePaths}.toList();
      return cur.copyWith(tools: tools, filePaths: mergedPaths);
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
    var completed = false;
    if (state.entries.isNotEmpty && state.entries.last.streaming) {
      final list = [...state.entries];
      final last = list.last;
      if (last.text.isEmpty && last.reasoning.isEmpty && last.tools.isEmpty) {
        list.removeLast();
      } else {
        final paths = {...last.filePaths, ...extractRemoteFilePaths(last.text)}.toList();
        list[list.length - 1] = last.copyWith(streaming: false, filePaths: paths);
      }
      _setStateAndCache(
        state.copyWith(entries: list, streaming: false, turnStartedAtMs: null, activeTurnId: null),
        persistToDisk: true,
      );
      completed = true;
    } else if (state.streaming || state.activeTurnId != null) {
      _setStateAndCache(
        state.copyWith(streaming: false, turnStartedAtMs: null, activeTurnId: null),
        persistToDisk: true,
      );
      completed = true;
    }
    if (completed) {
      // Refresh live 5-hour & weekly quotas right after each completed turn.
      unawaited(ref.read(remoteAgentQuotaProvider.notifier).refresh(force: true));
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

  static String _extractCommandText(Object? cmd) {
    if (cmd is String) return cmd;
    if (cmd is List) return cmd.whereType<String>().join(' ');
    return '';
  }

  static String _extractAcpUpdateText(Map update) {
    if (update['text'] is String) return update['text'] as String;
    final content = update['content'];
    if (content is String) return content;
    if (content is Map && content['text'] is String) return content['text'] as String;
    if (content is List) {
      return content
          .map((e) => e is String ? e : (e is Map ? (e['text'] as String? ?? '') : ''))
          .where((s) => s.isNotEmpty)
          .join();
    }
    return '';
  }

  static String _extractAcpToolContent(Object? content) {
    if (content is String) return content;
    if (content is! List) return '';
    final parts = <String>[];
    for (final item in content) {
      if (item is String) {
        parts.add(item);
      } else if (item is Map) {
        if (item['text'] is String) {
          parts.add(item['text'] as String);
        } else if (item['content'] is Map && (item['content'] as Map)['text'] is String) {
          parts.add((item['content'] as Map)['text'] as String);
        }
      }
    }
    return parts.join('\n');
  }
}

final remoteAgentChatProvider = NotifierProvider<RemoteAgentChatController, RemoteAgentChatState>(
  RemoteAgentChatController.new,
);

String _friendlyError(Object e) {
  if (e is RemoteRpcException) {
    final code = e.code.toUpperCase();
    final msg = e.message.trim();
    if (code == 'RPC_TIMEOUT' || code.contains('TIMEOUT')) {
      return '请求超时，请检查主机或代理网络状态后重试';
    }
    if (code == 'TRANSPORT_CLOSED' || code == 'DISCONNECTED') {
      return '连接已断开，请点击重连恢复';
    }
    if (msg.contains('User location is not supported') || code == 'FAILED_PRECONDITION') {
      return '当前网络地区不受 API 支持（FAILED_PRECONDITION），请切换可用节点后重试';
    }
    if (code.contains('AUTH') || code == 'UNAUTHORIZED' || msg.toLowerCase().contains('invalid api key')) {
      return '认证已失效或凭据无效，请重新登录或检查 API Key';
    }
    if (code.contains('RATE_LIMIT') || code.contains('QUOTA')) {
      return '当前额度或速率已达上限，请稍后再试或切换模型';
    }
    return msg.isNotEmpty ? '$msg ($code)' : code;
  }
  return e.toString();
}

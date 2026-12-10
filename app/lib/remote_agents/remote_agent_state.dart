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

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dsh_remote/dsh_remote.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../remote/link_status.dart' show NetworkInspectableHostLink, RelayPath;
import '../remote/relay/dsh_remote_backend.dart' show DshRemoteRelayBackend;
import '../state/attachments.dart' show DraftAttachment;
import '../state/connection_state.dart';
import '../state/hosts_state.dart';
import '../state/notify_state.dart' show appForegroundProvider;
import '../state/sessions_state.dart' show currentSessionProvider, sessionsProvider;
import 'agy_acp_adapter.dart';
import 'codex_remote_adapter.dart';
import 'local_codex_bridge.dart';
import 'remote_agent_cache.dart';
import 'remote_agent_models.dart';

String _stableHostKey(HostRef host) => '${host.kind.name}:${host.id}';

const String _kSelectedAgyBackendPref = 'remote_agents.selected_agy_backend';
const String _kHiddenAgySessionsPref = 'remote_agents.hidden_agy_sessions';
const String _kCustomWorkspacesPrefPrefix = 'remote_agents.custom_workspaces.';
const String _kForceRelayOnlyPref = 'remote_agents.force_relay_only';
const int _kMaxCachedSessions = 20;
const int _kMaxBackgroundStreams = 6; // Host AcpPeerBridge supports up to 16 concurrent streams.
// Aligned with RemoteTunnelCarrier.healthInterval (25s) so carrier.probe() deduplicates cleanly
// and dead half-open sockets are actually closed instead of masked by raw RPC calls.
const Duration _kRemoteKeepaliveInterval = Duration(seconds: 25);
const Duration _kRemoteKeepaliveIdleThreshold = Duration(seconds: 22);
const Duration _kQuotaPollInterval = Duration(seconds: 180);
const Duration _kQuickResumeSkipThreshold = Duration(seconds: 5);
const int _kAcpMaxInlineImageBytes = 7500 * 1024; // Host ACP cap is 8 MiB per image.
const int _kAcpMaxInlineImagesPerPrompt = 4;

/// Returns true when [rawPath] is a clear absolute path outside [rawCwd].
/// Relative paths or missing [rawCwd] return false so Tier-1 workspace RPC handles them normally.
@visibleForTesting
bool isPathOutsideWorkspace(String rawPath, String? rawCwd) {
  if (rawCwd == null || rawCwd.trim().isEmpty) return false;
  String clean(String input) {
    var s = input.trim().replaceAll('\\', '/');
    while (s.length > 1 && s.endsWith('/') && !RegExp(r'^[a-zA-Z]:/$').hasMatch(s)) {
      s = s.substring(0, s.length - 1);
    }
    return s;
  }

  bool isAbsolutePath(String p) =>
      p.startsWith('/') || p.startsWith('//') || RegExp(r'^[a-zA-Z]:(/|$)').hasMatch(p);

  final path = clean(rawPath);
  final cwd = clean(rawCwd);
  if (path.isEmpty || cwd.isEmpty) return false;
  if (!isAbsolutePath(path) || !isAbsolutePath(cwd)) return false;

  final isWindowsStyle =
      RegExp(r'^[a-zA-Z]:(/|$)').hasMatch(path) ||
      RegExp(r'^[a-zA-Z]:(/|$)').hasMatch(cwd) ||
      path.startsWith('//') ||
      cwd.startsWith('//');
  final cmpPath = isWindowsStyle ? path.toLowerCase() : path;
  final cmpCwd = isWindowsStyle ? cwd.toLowerCase() : cwd;

  if (cmpPath == cmpCwd) return false;
  if (cmpCwd.endsWith('/')) {
    return !cmpPath.startsWith(cmpCwd);
  }
  return !cmpPath.startsWith('$cmpCwd/');
}

/// Persisted preference: force DSH Remote to skip WebRTC P2P/TURN probing and go
/// straight through the encrypted Relay server (recommended under VPN / strict NAT).
class RemoteRelayForceOnlyController extends Notifier<bool> {
  bool _loaded = false;
  bool _userTouched = false;

  @override
  bool build() {
    if (!_loaded) {
      _loaded = true;
      unawaited(_restore());
    }
    return false;
  }

  Future<void> _restore() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getBool(_kForceRelayOnlyPref) ?? false;
      if (!ref.mounted || _userTouched) return;
      state = saved;
      syncToActiveBackend();
    } catch (_) {}
  }

  void syncToActiveBackend() {
    try {
      if (!ref.mounted) return;
      final host = ref.read(activeHostProvider);
      if (host.kind != HostKind.relay && !state) return;
      final backend = ref.read(relayBackendProvider);
      if (backend is DshRemoteRelayBackend) {
        backend.direct = !state;
      }
    } catch (_) {
      // Pure unit tests may not register platform secure storage for relayBackendProvider.
    }
  }

  Future<void> setForceRelayOnly(bool enabled) async {
    _userTouched = true;
    state = enabled;
    try {
      final backend = ref.read(relayBackendProvider);
      if (backend is DshRemoteRelayBackend) {
        backend.direct = !enabled;
      }
    } catch (_) {}
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_kForceRelayOnlyPref, enabled);
    } catch (_) {}
  }
}

final remoteRelayForceOnlyProvider = NotifierProvider<RemoteRelayForceOnlyController, bool>(
  RemoteRelayForceOnlyController.new,
);

enum RemoteSelfCheckStatus { ok, warn, fail }

@immutable
class RemoteSelfCheckStep {
  const RemoteSelfCheckStep({
    required this.title,
    required this.status,
    required this.summary,
    this.detail,
    this.latencyMs,
  });

  final String title;
  final RemoteSelfCheckStatus status;
  final String summary;
  final String? detail;
  final int? latencyMs;
}

@immutable
class RemoteConnectionSelfCheckReport {
  const RemoteConnectionSelfCheckReport({
    required this.checkedAt,
    required this.steps,
    this.vpnDetected = false,
  });

  final DateTime checkedAt;
  final List<RemoteSelfCheckStep> steps;
  final bool vpnDetected;

  bool get allHealthy => steps.every((s) => s.status == RemoteSelfCheckStatus.ok);
}

/// Runs a 4-stage end-to-end reliability check for the active remote host:
/// 1) Phone network & VPN / transport policy
/// 2) Relay link status & actual transport path / RTT
/// 3) PC `ds-harness-remote` daemon live `carrier.probe()` RTT & version
/// 4) Active Codex / Antigravity backend capabilities
Future<RemoteConnectionSelfCheckReport> runRemoteConnectionSelfCheck(WidgetRef ref) async {
  final steps = <RemoteSelfCheckStep>[];
  var vpnDetected = false;
  final forceRelayOnly = ref.read(remoteRelayForceOnlyProvider);
  final host = ref.read(activeHostProvider);

  // Stage 1: Phone network & VPN detection
  try {
    final sw = Stopwatch()..start();
    final results = await Connectivity().checkConnectivity().timeout(const Duration(seconds: 3));
    sw.stop();
    vpnDetected = results.contains(ConnectivityResult.vpn);
    final names = <String>[
      if (results.contains(ConnectivityResult.wifi)) 'Wi-Fi',
      if (results.contains(ConnectivityResult.mobile)) '蜂窝网络',
      if (results.contains(ConnectivityResult.ethernet)) '以太网',
      if (vpnDetected) 'VPN',
    ];
    final hasNet = names.isNotEmpty && !results.every((r) => r == ConnectivityResult.none);
    if (!hasNet) {
      steps.add(
        RemoteSelfCheckStep(
          title: '1. 手机网络',
          status: RemoteSelfCheckStatus.fail,
          summary: '当前无可用网络连接',
          detail: '请检查手机 Wi-Fi 或移动数据开关。',
          latencyMs: sw.elapsedMilliseconds,
        ),
      );
    } else if (vpnDetected && !forceRelayOnly) {
      steps.add(
        RemoteSelfCheckStep(
          title: '1. 手机网络',
          status: RemoteSelfCheckStatus.warn,
          summary: '${names.join(' + ')} · 自动直连优先',
          detail: '检测到 VPN 已开启：WebRTC P2P 打洞可能耗时 8-15 秒，建议开启下方「仅 Relay 中继」。',
          latencyMs: sw.elapsedMilliseconds,
        ),
      );
    } else {
      steps.add(
        RemoteSelfCheckStep(
          title: '1. 手机网络',
          status: RemoteSelfCheckStatus.ok,
          summary: '${names.join(' + ')} · ${forceRelayOnly ? '仅 Relay 中继' : '自动直连优先'}',
          latencyMs: sw.elapsedMilliseconds,
        ),
      );
    }
  } catch (_) {
    steps.add(
      RemoteSelfCheckStep(
        title: '1. 手机网络',
        status: RemoteSelfCheckStatus.warn,
        summary: forceRelayOnly ? '仅 Relay 中继（网络类型读取受限）' : '自动直连优先（网络类型读取受限）',
      ),
    );
  }

  // Stage 2: Relay link & transport path
  if (!ref.context.mounted) {
    return RemoteConnectionSelfCheckReport(checkedAt: DateTime.now(), steps: steps, vpnDetected: vpnDetected);
  }
  final linkStatus = ref.read(remoteHostLinkStatusProvider);
  final link = host.kind == HostKind.relay ? ref.read(hostLinkProvider(host)) : null;
  if (host.isLocal) {
    steps.add(
      const RemoteSelfCheckStep(
        title: '2. 远程通道',
        status: RemoteSelfCheckStatus.ok,
        summary: '当前为本机模式（无需远程中继）',
      ),
    );
  } else if (linkStatus.phase != HostLinkPhase.connected) {
    steps.add(
      RemoteSelfCheckStep(
        title: '2. 远程通道',
        status: linkStatus.phase == HostLinkPhase.connecting || linkStatus.phase == HostLinkPhase.reconnecting
            ? RemoteSelfCheckStatus.warn
            : RemoteSelfCheckStatus.fail,
        summary: linkStatus.summary,
        detail: linkStatus.error?.message ?? '请确认电脑未休眠且 `dsh` / `ds-harness-remote` 正在运行。',
      ),
    );
  } else {
    var path = linkStatus.network?.path ?? linkStatus.path;
    var rtt = linkStatus.network?.roundTripTime;
    var fallback = linkStatus.network?.safeFallbackReason;
    if (link is NetworkInspectableHostLink) {
      try {
        final inspected = await (link as NetworkInspectableHostLink).inspectNetwork().timeout(
          const Duration(seconds: 4),
        );
        if (inspected != null) {
          path = inspected.path ?? path;
          rtt = inspected.roundTripTime ?? rtt;
          fallback = inspected.safeFallbackReason ?? fallback;
        }
      } catch (_) {}
    }
    final pathLabel = path?.label ?? '已连接';
    final rttLabel = rtt != null ? '${rtt.inMilliseconds}ms' : '未测得 RTT';
    final warnFallback = fallback != null && path == RelayPath.relay && !forceRelayOnly;
    steps.add(
      RemoteSelfCheckStep(
        title: '2. 远程通道',
        status: warnFallback ? RemoteSelfCheckStatus.warn : RemoteSelfCheckStatus.ok,
        summary: '$pathLabel · $rttLabel',
        detail: warnFallback ? '直连自动回落至中继 ($fallback)，可开启「仅 Relay 中继」避免每次重连等待打洞。' : null,
        latencyMs: rtt?.inMilliseconds,
      ),
    );
  }

  // Stage 3: PC ds-harness-remote daemon probe
  if (!ref.context.mounted) {
    return RemoteConnectionSelfCheckReport(checkedAt: DateTime.now(), steps: steps, vpnDetected: vpnDetected);
  }
  final carrier = ref.read(remoteAgentCarrierProvider);
  final liveSession = carrier?.session;
  if (host.isLocal) {
    final local = ref.read(localCodexProvider);
    steps.add(
      RemoteSelfCheckStep(
        title: '3. 本机 Codex 运行时',
        status: local.running ? RemoteSelfCheckStatus.ok : RemoteSelfCheckStatus.fail,
        summary: local.running ? '${local.version ?? 'Codex'} 运行中' : '未启动',
      ),
    );
  } else if (carrier == null || carrier.isClosed || liveSession == null || liveSession.isClosed) {
    steps.add(
      const RemoteSelfCheckStep(
        title: '3. 电脑端守护进程',
        status: RemoteSelfCheckStatus.fail,
        summary: '未建立加密会话（Session 为空）',
        detail: '点击下方「重连」或检查电脑端是否息屏休眠 / 断网。',
      ),
    );
  } else {
    final sw = Stopwatch()..start();
    bool ok = false;
    try {
      ok = await carrier.probe(timeout: const Duration(seconds: 6));
    } catch (_) {
      ok = false;
    }
    sw.stop();
    final ver = liveSession.harnessVersion ?? carrier.hostVersion;
    if (ok) {
      steps.add(
        RemoteSelfCheckStep(
          title: '3. 电脑端守护进程',
          status: sw.elapsedMilliseconds > 2500 ? RemoteSelfCheckStatus.warn : RemoteSelfCheckStatus.ok,
          summary: '心跳响应正常 (${sw.elapsedMilliseconds}ms)${ver != null ? ' · v$ver' : ''}',
          detail: sw.elapsedMilliseconds > 2500 ? '当前链路延迟偏高，建议切换网络或改用 Relay 中继。' : null,
          latencyMs: sw.elapsedMilliseconds,
        ),
      );
    } else {
      steps.add(
        RemoteSelfCheckStep(
          title: '3. 电脑端守护进程',
          status: RemoteSelfCheckStatus.fail,
          summary: '通道探活超时（已自动关闭僵尸连接）',
          detail: '系统已清理半开连接，正在准备重新握手；若持续失败请检查电脑是否休眠。',
          latencyMs: sw.elapsedMilliseconds,
        ),
      );
      if (host.kind == HostKind.relay && ref.context.mounted) {
        ref.read(remoteConnectionProvider(host).notifier).retry();
      }
    }
  }

  // Stage 4: Codex / Antigravity backend capabilities
  if (!ref.context.mounted) {
    return RemoteConnectionSelfCheckReport(checkedAt: DateTime.now(), steps: steps, vpnDetected: vpnDetected);
  }
  final caps = ref.read(remoteAgentCapabilitiesProvider);
  final rpc = ref.read(remoteAgentRpcProvider);
  if (rpc == null || rpc.isClosed) {
    steps.add(
      const RemoteSelfCheckStep(
        title: '4. Agent 后端能力',
        status: RemoteSelfCheckStatus.fail,
        summary: 'RPC 通道不可用，无法检测 Codex / Antigravity',
      ),
    );
  } else {
    final parts = <String>[
      if (caps.codex) 'Codex 就绪',
      if (caps.antigravity) 'Antigravity (${caps.agyBackends.length} 个来源)',
    ];
    steps.add(
      RemoteSelfCheckStep(
        title: '4. Agent 后端能力',
        status: parts.isNotEmpty ? RemoteSelfCheckStatus.ok : RemoteSelfCheckStatus.warn,
        summary: parts.isNotEmpty ? parts.join(' · ') : '主机未广播 Codex/Antigravity 能力',
        detail: parts.isEmpty ? '请确认电脑端 ds-harness-remote 插件版本支持 Codex / ACP。' : null,
      ),
    );
  }

  return RemoteConnectionSelfCheckReport(
    checkedAt: DateTime.now(),
    steps: steps,
    vpnDetected: vpnDetected,
  );
}

/// Current [RemoteTunnelCarrier] when connected to a ds-harness-remote host, else null.
final remoteAgentCarrierProvider = Provider<RemoteTunnelCarrier?>((ref) {
  final conn = ref.watch(activeConnectionProvider).value;
  if (conn == null || conn.kind != HostKind.relay) return null;
  final carrier = conn.client.remoteCarrier;
  if (carrier == null || carrier.isClosed) return null;
  return carrier;
});

/// Live [RemoteHostSession] stream from the active [RemoteTunnelCarrier].
/// Also watches `session.rpc.done` and `carrier.failures` so a sudden transport
/// drop immediately emits `null` instead of leaving a stale closed RPC in state.
final remoteAgentHostSessionProvider = StreamProvider<RemoteHostSession?>((ref) {
  final carrier = ref.watch(remoteAgentCarrierProvider);
  if (carrier == null) return Stream<RemoteHostSession?>.value(null);
  return Stream<RemoteHostSession?>.multi((controller) {
    RemoteHostSession? current;

    void watchSession(RemoteHostSession? next) {
      current = next;
      if (!controller.isClosed) controller.add(next);
      if (next != null) {
        unawaited(
          next.rpc.done
              .then((_) {
                if (!controller.isClosed && identical(current, next)) {
                  current = null;
                  controller.add(null);
                }
              })
              .catchError((Object _) {}),
        );
      }
    }

    watchSession(carrier.session);
    final sub = carrier.sessions.listen(watchSession);
    final failSub = carrier.failures.listen((_) {
      final live = carrier.session;
      if (!controller.isClosed && (live == null || live.isClosed) && current != null) {
        current = null;
        controller.add(null);
      }
    });
    controller.onCancel = () async {
      await sub.cancel();
      await failSub.cancel();
    };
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
  final sessionAsync = ref.watch(remoteAgentHostSessionProvider);
  final session = sessionAsync.hasValue ? sessionAsync.value : carrier?.session;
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
// Live background task snapshots & completion / approval notification events
// ---------------------------------------------------------------------------

@immutable
class RemoteBackgroundTask {
  const RemoteBackgroundTask({
    required this.key,
    required this.conversation,
    required this.startedAtMs,
    required this.phaseLabel,
    this.detail,
    this.pendingApprovalCount = 0,
    this.toolCount = 0,
    this.charCount = 0,
  });

  final String key;
  final RemoteAgentConversation conversation;
  final int startedAtMs;
  final String phaseLabel;
  final String? detail;
  final int pendingApprovalCount;
  final int toolCount;
  final int charCount;

  bool get needsApproval => pendingApprovalCount > 0;

  String get backendTag => switch (conversation.kind) {
    RemoteAgentKind.codex => 'Codex',
    RemoteAgentKind.antigravity => 'Antigravity',
    RemoteAgentKind.dsh => 'DSH',
  };
}

class RemoteBackgroundTasksController extends Notifier<List<RemoteBackgroundTask>> {
  @override
  List<RemoteBackgroundTask> build() {
    ref.watch(activeHostProvider);
    return const [];
  }

  void setTasks(List<RemoteBackgroundTask> next) {
    state = List<RemoteBackgroundTask>.unmodifiable(next);
  }
}

final remoteBackgroundTasksProvider =
    NotifierProvider<RemoteBackgroundTasksController, List<RemoteBackgroundTask>>(
      RemoteBackgroundTasksController.new,
    );

enum RemoteBackgroundEventKind { completed, failed, needsApproval }

@immutable
class RemoteBackgroundEvent {
  const RemoteBackgroundEvent({
    required this.id,
    required this.kind,
    required this.conversation,
    required this.title,
    required this.subtitle,
    required this.atMs,
  });

  final int id;
  final RemoteBackgroundEventKind kind;
  final RemoteAgentConversation conversation;
  final String title;
  final String subtitle;
  final int atMs;
}

class RemoteBackgroundEventController extends Notifier<RemoteBackgroundEvent?> {
  int _nextId = 1;

  @override
  RemoteBackgroundEvent? build() {
    ref.watch(activeHostProvider);
    return null;
  }

  void publish({
    required RemoteBackgroundEventKind kind,
    required RemoteAgentConversation conversation,
    required String title,
    required String subtitle,
  }) {
    state = RemoteBackgroundEvent(
      id: _nextId++,
      kind: kind,
      conversation: conversation,
      title: title,
      subtitle: subtitle,
      atMs: DateTime.now().millisecondsSinceEpoch,
    );
  }

  void dismiss([int? id]) {
    if (id != null && state?.id != id) return;
    if (state != null) state = null;
  }
}

final remoteBackgroundEventProvider = NotifierProvider<RemoteBackgroundEventController, RemoteBackgroundEvent?>(
  RemoteBackgroundEventController.new,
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
  DateTime? _lastFetchedAt;
  int _gen = 0;

  @override
  RemoteQuotaState build() {
    ref.onDispose(() {
      _pollTimer?.cancel();
      _pollTimer = null;
    });
    // Pause periodic quota polls while phone is locked / in background, and
    // refresh once upon returning to foreground if cached data is >= 3 min old.
    ref.listen<bool>(appForegroundProvider, (prev, foreground) {
      if (prev == false && foreground) {
        final last = _lastFetchedAt;
        final stale = last == null || DateTime.now().difference(last) >= _kQuotaPollInterval;
        if (stale && !ref.read(remoteAgentChatProvider).streaming) {
          unawaited(refresh(force: false));
        }
      }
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

    // Poll quotas every 3 minutes when foreground & idle (turns still refresh immediately on completion),
    // avoiding 7-second `dsh/quotaStatus` RPCs waking the tunnel while the phone is locked overnight.
    _pollTimer = Timer.periodic(_kQuotaPollInterval, (_) {
      if (ref.mounted &&
          ref.read(appForegroundProvider) &&
          !ref.read(remoteAgentChatProvider).streaming) {
        unawaited(refresh(force: false));
      }
    });
    if (ref.read(appForegroundProvider)) {
      Future<void>.microtask(() => refresh(force: false));
    }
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
      _lastFetchedAt = DateTime.now();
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
  final Map<String, List<RemoteAgentWorkspace>> _customWorkspacesByKey = {};
  final Set<String> _customWorkspacesLoaded = {};
  Set<String> _hiddenAgyIds = const {};
  bool _hiddenHydrated = false;

  static List<RemoteAgentWorkspace> mergeWorkspaces(
    List<RemoteAgentWorkspace> remote,
    List<RemoteAgentWorkspace> custom,
  ) {
    if (custom.isEmpty) return remote;
    final seen = <String>{};
    final merged = <RemoteAgentWorkspace>[];
    for (final ws in remote) {
      final norm = RemoteAgentCatalogState._norm(ws.path);
      if (seen.add(norm)) merged.add(ws);
    }
    for (final ws in custom) {
      final norm = RemoteAgentCatalogState._norm(ws.path);
      if (seen.add(norm)) merged.add(ws);
    }
    return merged;
  }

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
    if (_customWorkspacesLoaded.add(key)) {
      unawaited(_loadCustomWorkspaces(key));
    }
    final cached = _cache[key];
    if (cached == null) {
      unawaited(_hydrateDiskCatalog(key, backend, agyBackendId));
    }
    final initialWorkspaces = mergeWorkspaces(
      cached?.workspaces ?? const [],
      _customWorkspacesByKey[key] ?? const [],
    );

    if (rpc == null || rpc.isClosed) {
      return RemoteAgentCatalogState(
        kind: backend,
        agyBackendId: agyBackendId,
        workspaces: initialWorkspaces,
        conversations: cached?.conversations ?? const [],
        hiddenSessionIds: _hiddenAgyIds,
      );
    }

    Future<void>.microtask(refresh);
    return RemoteAgentCatalogState(
      kind: backend,
      agyBackendId: agyBackendId,
      workspaces: initialWorkspaces,
      conversations: cached?.conversations ?? const [],
      hiddenSessionIds: _hiddenAgyIds,
      loading: true,
    );
  }

  String _cacheKey(HostRef host, RemoteAgentKind backend, String agyBackendId) =>
      '${_stableHostKey(host)}|${backend.name}|${backend == RemoteAgentKind.antigravity ? agyBackendId : ''}';

  String _currentKey() => _cacheKey(
    ref.read(activeHostProvider),
    ref.read(remoteAgentBackendProvider),
    ref.read(remoteAgentAgyBackendProvider),
  );

  Future<void> _loadCustomWorkspaces(String key) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final paths = prefs.getStringList('$_kCustomWorkspacesPrefPrefix$key') ?? const <String>[];
      if (!ref.mounted) return;
      final loaded = [
        for (final p in paths)
          if (p.trim().isNotEmpty)
            RemoteAgentWorkspace(path: p.trim(), name: remoteWorkspaceBasename(p.trim())),
      ];
      _customWorkspacesByKey[key] = loaded;
      if (loaded.isNotEmpty && _currentKey() == key) {
        final merged = mergeWorkspaces(state.workspaces, loaded);
        state = state.copyWith(workspaces: merged);
      }
    } catch (_) {}
  }

  Future<void> _saveCustomWorkspaces(String key) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final paths = [for (final ws in _customWorkspacesByKey[key] ?? const <RemoteAgentWorkspace>[]) ws.path];
      await prefs.setStringList('$_kCustomWorkspacesPrefPrefix$key', paths);
    } catch (_) {}
  }

  bool isCustomWorkspace(String path) {
    final norm = RemoteAgentCatalogState._norm(path);
    final list = _customWorkspacesByKey[_currentKey()] ?? const <RemoteAgentWorkspace>[];
    return list.any((w) => RemoteAgentCatalogState._norm(w.path) == norm);
  }

  /// Adds a user-picked workspace directory for the active host + backend, persists it
  /// across refreshes & restarts, and selects it immediately (matching native DSH).
  Future<RemoteAgentWorkspace?> addWorkspace(String rawPath, {bool select = true}) async {
    final path = rawPath.trim();
    if (path.isEmpty) return null;
    final key = _currentKey();
    final norm = RemoteAgentCatalogState._norm(path);
    RemoteAgentWorkspace? existing;
    for (final ws in state.workspaces) {
      if (RemoteAgentCatalogState._norm(ws.path) == norm) {
        existing = ws;
        break;
      }
    }
    final ws =
        existing ??
        RemoteAgentWorkspace(
          path: path,
          name: remoteWorkspaceBasename(path),
          updatedAtMs: DateTime.now().millisecondsSinceEpoch,
        );
    final custom = [...(_customWorkspacesByKey[key] ?? const <RemoteAgentWorkspace>[])];
    if (!custom.any((w) => RemoteAgentCatalogState._norm(w.path) == norm)) {
      custom.add(ws);
      _customWorkspacesByKey[key] = custom;
      await _saveCustomWorkspaces(key);
    }
    if (!ref.mounted) return ws;
    final merged = mergeWorkspaces(state.workspaces, _customWorkspacesByKey[key] ?? const []);
    _cache[key] = _CachedCatalog(workspaces: merged, conversations: state.conversations);
    state = state.copyWith(
      workspaces: merged,
      selectedWorkspacePath: select ? ws.path : state.selectedWorkspacePath,
    );
    return ws;
  }

  /// Removes a manually added custom workspace for the active host + backend.
  Future<void> removeCustomWorkspace(String rawPath) async {
    final key = _currentKey();
    final norm = RemoteAgentCatalogState._norm(rawPath);
    final custom = [
      for (final ws in _customWorkspacesByKey[key] ?? const <RemoteAgentWorkspace>[])
        if (RemoteAgentCatalogState._norm(ws.path) != norm) ws,
    ];
    _customWorkspacesByKey[key] = custom;
    await _saveCustomWorkspaces(key);
    if (!ref.mounted) return;
    final remaining = [
      for (final ws in state.workspaces)
        if (RemoteAgentCatalogState._norm(ws.path) != norm) ws,
    ];
    final selectedCleared =
        state.selectedWorkspacePath != null && RemoteAgentCatalogState._norm(state.selectedWorkspacePath!) == norm;
    _cache[key] = _CachedCatalog(workspaces: remaining, conversations: state.conversations);
    state = state.copyWith(
      workspaces: remaining,
      selectedWorkspacePath: selectedCleared ? null : state.selectedWorkspacePath,
    );
  }

  Future<void> _hydrateDiskCatalog(String key, RemoteAgentKind backend, String agyBackendId) async {
    final disk = await RemoteAgentDiskCache.readCatalog(key);
    if (!ref.mounted || disk == null) return;
    final mergedWs = mergeWorkspaces(disk.workspaces, _customWorkspacesByKey[key] ?? const []);
    _cache.putIfAbsent(
      key,
      () => _CachedCatalog(workspaces: mergedWs, conversations: disk.conversations),
    );
    if (_currentKey() == key && state.conversations.isEmpty) {
      state = state.copyWith(
        kind: backend,
        agyBackendId: agyBackendId,
        workspaces: mergeWorkspaces(mergedWs, state.workspaces),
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
      final mergedWorkspaces = mergeWorkspaces(result.workspaces, _customWorkspacesByKey[key] ?? const []);
      _cache[key] = _CachedCatalog(
        workspaces: mergedWorkspaces,
        conversations: result.conversations,
      );
      unawaited(
        RemoteAgentDiskCache.writeCatalog(
          key,
          workspaces: mergedWorkspaces,
          conversations: result.conversations,
        ),
      );
      state = state.copyWith(
        kind: backend,
        agyBackendId: agyBackendId,
        workspaces: mergedWorkspaces,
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
    ref.read(remoteAgentChatProvider.notifier).forgetConversation(conv);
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

  /// Updates a conversation's live status (`running` / `pending` / `idle` / `error`) in both
  /// the visible drawer list and cached catalogs (including when viewing another backend).
  void updateConversationStatus(RemoteAgentConversation conv, String status, {int? updatedAtMs}) {
    final hostRef = ref.read(activeHostProvider);
    final String agyBackendId = conv.backendId ?? ref.read(remoteAgentAgyBackendProvider);
    final key = _cacheKey(hostRef, conv.kind, agyBackendId);
    final cached = _cache[key];
    if (cached != null) {
      final idx = cached.conversations.indexWhere((c) => c.id == conv.id);
      if (idx >= 0) {
        final updated = cached.conversations[idx].copyWith(
          status: status,
          updatedAtMs: updatedAtMs ?? cached.conversations[idx].updatedAtMs,
        );
        final nextList = [...cached.conversations]..[idx] = updated;
        _cache[key] = _CachedCatalog(workspaces: cached.workspaces, conversations: nextList);
      }
    }
    if (conv.kind != state.kind) return;
    if (conv.kind == RemoteAgentKind.antigravity &&
        conv.backendId != null &&
        conv.backendId != state.agyBackendId) {
      return;
    }
    final idx = state.conversations.indexWhere((c) => c.id == conv.id);
    if (idx < 0) return;
    final updated = state.conversations[idx].copyWith(
      status: status,
      updatedAtMs: updatedAtMs ?? state.conversations[idx].updatedAtMs,
    );
    final next = [...state.conversations]..[idx] = updated;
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
    this.pendingApprovals = const [],
    this.streaming = false,
    this.turnStartedAtMs,
    this.activeTurnId,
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
  final List<RemoteApprovalRequest> pendingApprovals;
  final bool streaming;
  final int? turnStartedAtMs;
  final String? activeTurnId;
}

/// Live stream detached into the background when the user switches away from a running
/// Codex/Antigravity conversation (to another conversation or back to DSH).
class _BackgroundTurnStream {
  _BackgroundTurnStream({
    required this.key,
    required this.conversation,
    required this.rpc,
    required this.streamToken,
    this.codexStream,
    this.agyStream,
    required this.entries,
    required this.pendingApprovals,
    this.activeTurnId,
    this.turnStartedAtMs,
    this.hasMoreHistory = false,
    this.oldestSeq,
    this.models = const [],
    this.selectedModel,
    this.modes = const [],
    this.currentModeId,
    this.permissionPreset,
  });

  final String key;
  RemoteAgentConversation conversation;
  final RemoteRpcClient rpc;
  final int streamToken;
  CodexStreamHandle? codexStream;
  AgyStreamHandle? agyStream;
  List<RemoteChatEntry> entries;
  List<RemoteApprovalRequest> pendingApprovals;
  String? activeTurnId;
  int? turnStartedAtMs;
  bool hasMoreHistory;
  int? oldestSeq;
  List<RemoteModelOption> models;
  RemoteModelSelection? selectedModel;
  List<RemoteModeOption> modes;
  String? currentModeId;
  String? permissionPreset;
  String? error;

  Future<void> close() async {
    final c = codexStream;
    final a = agyStream;
    codexStream = null;
    agyStream = null;
    if (c != null) await c.close().catchError((Object _) {});
    if (a != null) await a.close().catchError((Object _) {});
  }
}

@immutable
class RemoteAgentChatState {
  const RemoteAgentChatState({
    this.conversation,
    this.entries = const [],
    this.historyVersion = 0,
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

  /// Monotonically incremented whenever [entries] is authoritatively replaced by a fresh
  /// latest-page history load (as opposed to incremental live appends or older prepends).
  final int historyVersion;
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
    int? historyVersion,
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
      historyVersion: historyVersion ?? this.historyVersion,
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
  RemoteRpcClient? _streamRpc;
  int _openSeq = 0;
  int _streamTokenSeq = 0;
  int? _activeStreamToken;

  // Guards against parallel `stream.open` replay frames mutating state before
  // `dsh/sessionHistory` finishes, against stale `dsh/sessionHistory` calls started
  // before `sendMessage` overwriting a newly sent turn, and against stale
  // `loadOlderHistory` responses landing after a fresh history epoch replaced `entries`.
  int _historyEpoch = 0;
  int _syncSeq = 0;
  bool _historySyncInFlight = false;
  final List<Map<String, Object?>> _deferredCodexFrames = [];
  final List<Map<String, Object?>> _deferredAgyFrames = [];

  // LRU cache of recently viewed conversations for 0ms instant switching (mirrors DSH keepAlive).
  final LinkedHashMap<String, _CachedChatSnapshot> _sessionCache = LinkedHashMap<String, _CachedChatSnapshot>();

  // Multi-session background stream pool: keeps running Codex/Antigravity conversations alive
  // when the user switches to another chat or back to DSH, up to [_kMaxBackgroundStreams].
  final LinkedHashMap<String, _BackgroundTurnStream> _runningStreams = LinkedHashMap<String, _BackgroundTurnStream>();
  final Map<String, RemoteAgentConversation> _recoverOnReconnect = {};

  // Remembers the last active conversation per (host, backend, agyProfile) so switching
  // DSH <-> Codex <-> Antigravity returns right back to the open conversation.
  final Map<String, RemoteAgentConversation> _lastConvByBackend = {};

  // Lightweight keepalive + silent-streaming reconciliation timer.
  Timer? _keepaliveTimer;
  bool _keepaliveInFlight = false;
  Timer? _bgPublishTimer;
  int _lastStreamActivityAtMs = 0;
  int _lastLocalSendAtMs = 0;

  /// Number of running Codex/Antigravity conversations currently streaming in background.
  int get backgroundStreamCount => _runningStreams.length;

  // Per-connection caches to make model & tool loading snappy.
  List<RemoteModelOption> _cachedCodexModels = const [];
  final Map<String, List<RemoteModelOption>> _cachedAgyModelsByBackend = {};
  // ACP advertises `reasoning.efforts` ONLY for the currently selected model on a session.
  // Remember discovered efforts per (backend:modelId) so switching models preserves & displays
  // every model's thinking effort options across switches and disk cache writes.
  final Map<String, ({List<RemoteEffortOption> efforts, String? defaultEffort})> _knownAgyModelEfforts = {};
  final Set<String> _loadedAcpSessions = <String>{};
  final Set<String> _resumedCodexThreads = <String>{};

  @override
  RemoteAgentChatState build() {
    _ensureKeepaliveTimer();
    if (ref.read(activeHostProvider).kind == HostKind.relay) {
      ref.read(remoteRelayForceOnlyProvider.notifier).syncToActiveBackend();
    }
    ref.onDispose(() {
      _keepaliveTimer?.cancel();
      _keepaliveTimer = null;
      _bgPublishTimer?.cancel();
      _bgPublishTimer = null;
      unawaited(_closeStreams());
      unawaited(_closeAllBackgroundStreams(notify: false));
    });
    ref.listen<HostRef>(activeHostProvider, (prev, next) {
      if (prev != next) {
        _sessionCache.clear();
        _cachedCodexModels = const [];
        _cachedAgyModelsByBackend.clear();
        _loadedAcpSessions.clear();
        _resumedCodexThreads.clear();
        _recoverOnReconnect.clear();
        _closeStreamsSync();
        unawaited(_closeAllBackgroundStreams());
        if (next.kind == HostKind.relay) {
          ref.read(remoteRelayForceOnlyProvider.notifier).syncToActiveBackend();
        }
      }
    });
    ref.listen<RemoteAgentKind>(remoteAgentBackendProvider, (prev, next) {
      if (prev != next) {
        _saveCurrentSnapshot();
        _detachOrCloseCurrentStreamSync();
        if (next == RemoteAgentKind.dsh) {
          _openSeq++;
          state = const RemoteAgentChatState();
          return;
        }
        final agyBackend = ref.read(remoteAgentAgyBackendProvider);
        final remembered = _rememberedConversationFor(next, agyBackend);
        if (remembered != null) {
          unawaited(openConversation(remembered));
          return;
        }
        _openSeq++;
        state = _buildInitialNewChatState(next, agyBackend);
        Future<void>.microtask(refreshModelsForNewChat);
      }
    });
    ref.listen<String>(remoteAgentAgyBackendProvider, (prev, next) {
      if (prev != next && ref.read(remoteAgentBackendProvider) == RemoteAgentKind.antigravity) {
        _saveCurrentSnapshot();
        _detachOrCloseCurrentStreamSync();
        final remembered = _rememberedConversationFor(RemoteAgentKind.antigravity, next);
        if (remembered != null) {
          unawaited(openConversation(remembered));
          return;
        }
        _openSeq++;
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
        // Drop stale stream handles tied to the closed RPC without wiping displayed messages,
        // and queue any background streaming turns for automatic recovery once the link returns.
        if (prev != null) {
          _closeStreamsSync();
          _suspendBackgroundStreamsForReconnect(prev);
        }
        if (next != null && !next.isClosed) {
          final conv = state.conversation;
          if (conv != null && ref.read(remoteAgentBackendProvider) == conv.kind) {
            if (state.entries.isNotEmpty) {
              // Seamless in-place recovery: re-open stream & safely reconcile without blowing
              // away the visible conversation or any in-flight optimistic turn.
              unawaited(resumeActiveConversation(forceResubscribe: true));
            } else {
              unawaited(openConversation(conv));
            }
          } else if (conv == null && ref.read(remoteAgentBackendProvider) != RemoteAgentKind.dsh) {
            Future<void>.microtask(refreshModelsForNewChat);
          }
          if (_recoverOnReconnect.isNotEmpty) {
            unawaited(_recoverBackgroundConversations(next));
          }
        }
      }
    });
    return const RemoteAgentChatState();
  }

  void _ensureKeepaliveTimer() {
    _keepaliveTimer ??= Timer.periodic(_kRemoteKeepaliveInterval, (_) {
      unawaited(_sendKeepaliveTick());
    });
  }

  Future<void> _sendKeepaliveTick() async {
    if (!ref.mounted || _keepaliveInFlight) return;
    final host = ref.read(activeHostProvider);
    final backend = ref.read(remoteAgentBackendProvider);

    // Safety-net self-healing: if the foreground UI still thinks a turn is streaming
    // with no incoming frames for >= 25s (e.g., a dropped prompt_completed / turn/completed
    // frame), quietly ask the host via `resumeActiveConversation`. If the host confirms
    // `running: true`, streaming continues undisturbed; if `running: false`, Composer
    // immediately settles back to idle!
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final silentSince = _lastStreamActivityAtMs > 0 ? _lastStreamActivityAtMs : (state.turnStartedAtMs ?? nowMs);
    if (state.streaming &&
        !state.uploading &&
        !_historySyncInFlight &&
        state.pendingApprovals.isEmpty &&
        state.conversation != null &&
        backend == state.conversation!.kind &&
        nowMs - silentSince >= 25000) {
      _lastStreamActivityAtMs = nowMs;
      unawaited(resumeActiveConversation(forceResubscribe: false));
    }

    if (host.kind != HostKind.relay) return;
    if (backend == RemoteAgentKind.dsh && _runningStreams.isEmpty) return;
    if (state.uploading) return;
    final carrier = ref.read(remoteAgentCarrierProvider);
    if (carrier == null || carrier.isClosed) return;
    final liveSession = carrier.session;
    if (liveSession == null || liveSession.isClosed) {
      final phase = ref.read(remoteHostLinkStatusProvider).phase;
      if (phase != HostLinkPhase.connecting) {
        ref.read(remoteConnectionProvider(host).notifier).retry();
      }
      return;
    }
    if (liveSession.rpc.sinceInbound < _kRemoteKeepaliveIdleThreshold) return;
    _keepaliveInFlight = true;
    try {
      // Delegate to RemoteTunnelCarrier.probe() so we share its deduplicated
      // health probe, run `checkControlHealth()`, and actually tear down half-open
      // dead sockets instead of masking timeouts with raw RPC calls.
      final alive = await carrier.probe(timeout: const Duration(seconds: 8));
      if (!alive && ref.mounted) {
        ref.read(remoteConnectionProvider(host).notifier).retry();
      }
    } catch (_) {
      // carrier.probe() already handles local transport failures & session teardown cleanly.
    } finally {
      _keepaliveInFlight = false;
    }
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
  /// detaching any running turn into the background pool so it keeps executing uninterrupted.
  void startNewChat() {
    _saveCurrentSnapshot();
    _detachOrCloseCurrentStreamSync();
    final backend = ref.read(remoteAgentBackendProvider);
    final agyBackend = ref.read(remoteAgentAgyBackendProvider);
    _lastConvByBackend.remove(_backendMemoryKey(ref.read(activeHostProvider), backend, agyBackend));
    _openSeq++;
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
          final enriched = _enrichAgyModels(agyBackend, res.models);
          _cachedAgyModelsByBackend[agyBackend] = enriched;
          unawaited(
            RemoteAgentDiskCache.writeModels(_modelsCacheKey(RemoteAgentKind.antigravity, agyBackend), enriched),
          );
        }
        final effectiveModels = res.models.isNotEmpty
            ? _enrichAgyModels(agyBackend, res.models)
            : _enrichAgyModels(agyBackend, state.models);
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

  String _backendMemoryKey(HostRef host, RemoteAgentKind kind, String agyBackend) =>
      '${_stableHostKey(host)}|${kind.name}|${kind == RemoteAgentKind.antigravity ? agyBackend : ''}';

  String _modelsCacheKey(RemoteAgentKind kind, [String? agyBackend]) =>
      '${_stableHostKey(ref.read(activeHostProvider))}|${kind.name}|${kind == RemoteAgentKind.antigravity ? (agyBackend ?? ref.read(remoteAgentAgyBackendProvider)) : ''}';

  void _rememberConversation(RemoteAgentConversation conv) {
    final key = _backendMemoryKey(ref.read(activeHostProvider), conv.kind, _activeAgyBackend(conv));
    _lastConvByBackend[key] = conv;
  }

  RemoteAgentConversation? _rememberedConversationFor(RemoteAgentKind kind, String agyBackend) {
    final key = _backendMemoryKey(ref.read(activeHostProvider), kind, agyBackend);
    final conv = _lastConvByBackend[key];
    if (conv == null) return null;
    if (kind == RemoteAgentKind.antigravity) {
      final catalog = ref.read(remoteAgentCatalogProvider);
      final hiddenKey = '${conv.backendId ?? agyBackend}:${conv.id}';
      if (catalog.hiddenSessionIds.contains(hiddenKey)) {
        _lastConvByBackend.remove(key);
        return null;
      }
    }
    return conv;
  }

  bool _isForegroundSession(String sessionKey) {
    final conv = state.conversation;
    return conv != null && _sessionKey(conv) == sessionKey;
  }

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
      pendingApprovals: state.pendingApprovals,
      streaming: state.streaming,
      turnStartedAtMs: state.turnStartedAtMs,
      activeTurnId: state.activeTurnId,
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

  void _syncBackgroundSnapshotToCache(_BackgroundTurnStream bg, {bool streaming = true, bool persistToDisk = false}) {
    _sessionCache.remove(bg.key);
    _sessionCache[bg.key] = _CachedChatSnapshot(
      conversation: bg.conversation,
      entries: List<RemoteChatEntry>.unmodifiable(bg.entries),
      hasMoreHistory: bg.hasMoreHistory,
      oldestSeq: bg.oldestSeq,
      models: bg.models,
      selectedModel: bg.selectedModel,
      modes: bg.modes,
      currentModeId: bg.currentModeId,
      permissionPreset: bg.permissionPreset,
      pendingApprovals: List<RemoteApprovalRequest>.unmodifiable(bg.pendingApprovals),
      streaming: streaming,
      turnStartedAtMs: streaming ? bg.turnStartedAtMs : null,
      activeTurnId: streaming ? bg.activeTurnId : null,
    );
    while (_sessionCache.length > _kMaxCachedSessions) {
      _sessionCache.remove(_sessionCache.keys.first);
    }
    if (persistToDisk && !streaming && bg.entries.isNotEmpty) {
      unawaited(
        RemoteAgentDiskCache.writeChat(
          bg.key,
          DiskCachedChat(
            conversation: bg.conversation,
            entries: bg.entries,
            hasMoreHistory: bg.hasMoreHistory,
            oldestSeq: bg.oldestSeq,
            selectedModel: bg.selectedModel,
            permissionPreset: bg.permissionPreset,
            currentModeId: bg.currentModeId,
          ),
        ),
      );
    }
    if (streaming && _runningStreams.containsKey(bg.key)) {
      _publishBackgroundTasks(immediate: false);
    }
  }

  void _publishBackgroundTasks({required bool immediate}) {
    if (!ref.mounted) return;
    void flush() {
      _bgPublishTimer?.cancel();
      _bgPublishTimer = null;
      if (!ref.mounted) return;
      final list = <RemoteBackgroundTask>[
        for (final bg in _runningStreams.values) _snapshotBackgroundTask(bg),
      ];
      ref.read(remoteBackgroundTasksProvider.notifier).setTasks(list);
    }

    if (immediate) {
      flush();
      return;
    }
    _bgPublishTimer ??= Timer(const Duration(milliseconds: 350), flush);
  }

  static RemoteBackgroundTask _snapshotBackgroundTask(_BackgroundTurnStream bg) {
    final last = bg.entries.lastOrNull;
    final assistant = (last != null && last.role == RemoteMessageRole.assistant) ? last : null;
    final tools = assistant?.tools ?? const <RemoteToolStep>[];
    final runningTool = tools.cast<RemoteToolStep?>().lastWhere((t) => t!.isRunning, orElse: () => null);
    final charCount = assistant?.text.trim().length ?? 0;
    final reasoningChars = assistant?.reasoning.trim().length ?? 0;

    String phaseLabel;
    String? detail;
    if (bg.pendingApprovals.isNotEmpty) {
      phaseLabel = '等待审批';
      detail = bg.pendingApprovals.first.toolName;
    } else if (runningTool != null) {
      phaseLabel = '执行工具';
      detail = runningTool.name;
    } else if (charCount > 0) {
      phaseLabel = '生成中 · $charCount 字';
      final trimmed = assistant!.text.trim();
      final lastLine = trimmed.split('\n').lastWhere((l) => l.trim().isNotEmpty, orElse: () => trimmed).trim();
      detail = lastLine.length > 48 ? '${lastLine.substring(0, 48)}…' : lastLine;
    } else if (reasoningChars > 0) {
      phaseLabel = '思考中…';
      final trimmed = assistant!.reasoning.trim();
      final lastLine = trimmed.split('\n').lastWhere((l) => l.trim().isNotEmpty, orElse: () => trimmed).trim();
      detail = lastLine.length > 48 ? '${lastLine.substring(0, 48)}…' : lastLine;
    } else if (tools.isNotEmpty) {
      phaseLabel = '已完成 ${tools.length} 步工具';
      detail = tools.last.name;
    } else {
      phaseLabel = '处理中…';
    }

    return RemoteBackgroundTask(
      key: bg.key,
      conversation: bg.conversation,
      startedAtMs: bg.turnStartedAtMs ?? DateTime.now().millisecondsSinceEpoch,
      phaseLabel: phaseLabel,
      detail: detail,
      pendingApprovalCount: bg.pendingApprovals.length,
      toolCount: tools.length,
      charCount: charCount,
    );
  }

  /// Switches to [conv]'s backend (if needed) and opens [conv] immediately (0ms if running in background).
  Future<void> openConversationAcrossBackends(RemoteAgentConversation conv) async {
    ref.read(remoteBackgroundEventProvider.notifier).dismiss();
    if (conv.kind == RemoteAgentKind.antigravity && conv.backendId != null && conv.backendId!.isNotEmpty) {
      if (ref.read(remoteAgentAgyBackendProvider) != conv.backendId) {
        ref.read(remoteAgentAgyBackendProvider.notifier).select(conv.backendId!);
      }
    }
    if (ref.read(remoteAgentBackendProvider) != conv.kind) {
      ref.read(remoteAgentBackendProvider.notifier).select(conv.kind);
    }
    await openConversation(conv);
  }

  void _setStateAndCache(RemoteAgentChatState next, {bool persistToDisk = false}) {
    state = next;
    _saveCurrentSnapshot(persistToDisk: persistToDisk);
  }

  List<RemoteModelOption> _enrichAgyModels(String backendId, List<RemoteModelOption> models) {
    if (models.isEmpty) return models;
    for (final m in models) {
      if (m.efforts.isNotEmpty) {
        _knownAgyModelEfforts['$backendId:${m.id}'] = (efforts: m.efforts, defaultEffort: m.defaultEffort);
      }
    }
    return [
      for (final m in models)
        if (m.efforts.isNotEmpty)
          m
        else if (_knownAgyModelEfforts['$backendId:${m.id}'] case final known?)
          RemoteModelOption(
            id: m.id,
            name: m.name,
            description: m.description,
            isDefault: m.isDefault,
            efforts: known.efforts,
            defaultEffort: m.defaultEffort ?? known.defaultEffort,
          )
        else
          m,
    ];
  }

  void _closeStreamsSync() {
    _historySyncInFlight = false;
    _deferredCodexFrames.clear();
    _deferredAgyFrames.clear();
    _streamRpc = null;
    _activeStreamToken = null;
    final c = _codexStream;
    final a = _agyStream;
    _codexStream = null;
    _agyStream = null;
    if (c != null) unawaited(c.close().catchError((Object _) {}));
    if (a != null) unawaited(a.close().catchError((Object _) {}));
  }

  Future<void> _closeStreams() async {
    _historySyncInFlight = false;
    _deferredCodexFrames.clear();
    _deferredAgyFrames.clear();
    _streamRpc = null;
    _activeStreamToken = null;
    final c = _codexStream;
    final a = _agyStream;
    _codexStream = null;
    _agyStream = null;
    if (c != null) await c.close().catchError((Object _) {});
    if (a != null) await a.close().catchError((Object _) {});
  }

  /// Detaches the active streaming conversation into [_runningStreams] so switching away
  /// never interrupts live token/tool/approval delivery; closes idle streams immediately.
  void _detachOrCloseCurrentStreamSync() {
    final conv = state.conversation;
    final rpc = _streamRpc;
    final token = _activeStreamToken;
    final hasLiveHandle = _codexStream != null || _agyStream != null;
    if (state.streaming && conv != null && hasLiveHandle && rpc != null && !rpc.isClosed && token != null) {
      final key = _sessionKey(conv);
      final existing = _runningStreams.remove(key);
      if (existing != null) unawaited(existing.close());
      final bg = _BackgroundTurnStream(
        key: key,
        conversation: conv.copyWith(status: 'running'),
        rpc: rpc,
        streamToken: token,
        codexStream: _codexStream,
        agyStream: _agyStream,
        entries: [...state.entries],
        pendingApprovals: [...state.pendingApprovals],
        activeTurnId: state.activeTurnId,
        turnStartedAtMs: state.turnStartedAtMs,
        hasMoreHistory: state.hasMoreHistory,
        oldestSeq: state.oldestSeq,
        models: state.models,
        selectedModel: state.selectedModel,
        modes: state.modes,
        currentModeId: state.currentModeId,
        permissionPreset: state.permissionPreset,
      );
      _codexStream = null;
      _agyStream = null;
      _streamRpc = null;
      _activeStreamToken = null;
      _historySyncInFlight = false;
      _deferredCodexFrames.clear();
      _deferredAgyFrames.clear();
      _runningStreams[key] = bg;
      while (_runningStreams.length > _kMaxBackgroundStreams) {
        final oldestKey = _runningStreams.keys.first;
        final evicted = _runningStreams.remove(oldestKey);
        if (evicted != null) unawaited(evicted.close());
      }
      _syncBackgroundSnapshotToCache(bg, streaming: true);
      _publishBackgroundTasks(immediate: true);
      ref.read(remoteAgentCatalogProvider.notifier).updateConversationStatus(bg.conversation, 'running');
      return;
    }
    _closeStreamsSync();
  }

  Future<void> _closeAllBackgroundStreams({bool notify = true}) async {
    if (_runningStreams.isEmpty) return;
    final list = _runningStreams.values.toList();
    _runningStreams.clear();
    if (notify) _publishBackgroundTasks(immediate: true);
    for (final bg in list) {
      await bg.close();
    }
  }

  void _suspendBackgroundStreamsForReconnect(RemoteRpcClient closedRpc) {
    final staleKeys = [
      for (final entry in _runningStreams.entries)
        if (identical(entry.value.rpc, closedRpc) || entry.value.rpc.isClosed) entry.key,
    ];
    for (final key in staleKeys) {
      final bg = _runningStreams.remove(key);
      if (bg == null) continue;
      _syncBackgroundSnapshotToCache(bg, streaming: true);
      _recoverOnReconnect[key] = bg.conversation;
      unawaited(bg.close());
    }
    if (staleKeys.isNotEmpty) _publishBackgroundTasks(immediate: true);
  }

  Future<void> _recoverBackgroundConversations(RemoteRpcClient rpc) async {
    if (_recoverOnReconnect.isEmpty) return;
    final pending = Map<String, RemoteAgentConversation>.of(_recoverOnReconnect);
    _recoverOnReconnect.clear();
    final activeKey = state.conversation == null ? null : _sessionKey(state.conversation!);
    for (final entry in pending.entries) {
      if (!ref.mounted || rpc.isClosed) return;
      if (entry.key == activeKey || _runningStreams.containsKey(entry.key)) continue;
      final conv = entry.value;
      try {
        if (conv.kind == RemoteAgentKind.codex) {
          final history = await CodexRemoteAdapter(rpc).loadHistory(conv.id, maxMessages: 30);
          if (!ref.mounted || rpc.isClosed) return;
          final stillRunning = (history.conversation?.isRunning ?? false) || history.activeTurnId != null;
          final updatedConv = (history.conversation ?? conv).copyWith(status: stillRunning ? 'running' : 'idle');
          final prevSnap = _sessionCache[entry.key];
          final merged = reconcileLatestPage(prevSnap?.entries ?? const [], history.entries, keepStreaming: false);
          if (stillRunning) {
            await _openBackgroundStream(rpc, entry.key, updatedConv, merged.entries, activeTurnId: history.activeTurnId, hasMoreHistory: history.hasMore, oldestSeq: history.oldestSeq);
          } else {
            _saveRecoveredFinishedSnapshot(entry.key, updatedConv, merged.entries, hasMore: history.hasMore, oldestSeq: history.oldestSeq);
          }
        } else if (conv.kind == RemoteAgentKind.antigravity) {
          final history = await AgyAcpAdapter(rpc, backend: _activeAgyBackend(conv)).loadHistory(conv.id, maxMessages: 30);
          if (!ref.mounted || rpc.isClosed) return;
          final updatedConv = conv.copyWith(status: history.running ? 'running' : 'idle');
          final prevSnap = _sessionCache[entry.key];
          final merged = reconcileLatestPage(prevSnap?.entries ?? const [], history.entries, keepStreaming: false);
          if (history.running) {
            await _openBackgroundStream(rpc, entry.key, updatedConv, merged.entries, hasMoreHistory: history.hasMore, oldestSeq: history.oldestSeq);
          } else {
            _saveRecoveredFinishedSnapshot(entry.key, updatedConv, merged.entries, hasMore: history.hasMore, oldestSeq: history.oldestSeq);
          }
        }
      } catch (_) {
        // Best-effort recovery; user opening the chat later will always sync fresh history.
      }
    }
  }

  Future<void> _openBackgroundStream(
    RemoteRpcClient rpc,
    String sessionKey,
    RemoteAgentConversation conv,
    List<RemoteChatEntry> entries, {
    String? activeTurnId,
    required bool hasMoreHistory,
    required int? oldestSeq,
  }) async {
    if (!ref.mounted || rpc.isClosed || _isForegroundSession(sessionKey)) return;
    final token = ++_streamTokenSeq;
    final prevSnap = _sessionCache[sessionKey];
    final bg = _BackgroundTurnStream(
      key: sessionKey,
      conversation: conv,
      rpc: rpc,
      streamToken: token,
      entries: [...entries],
      pendingApprovals: prevSnap?.pendingApprovals ?? const [],
      activeTurnId: activeTurnId,
      turnStartedAtMs: prevSnap?.turnStartedAtMs ?? DateTime.now().millisecondsSinceEpoch,
      hasMoreHistory: hasMoreHistory,
      oldestSeq: oldestSeq,
      models: prevSnap?.models ?? const [],
      selectedModel: prevSnap?.selectedModel,
      modes: prevSnap?.modes ?? const [],
      currentModeId: prevSnap?.currentModeId,
      permissionPreset: prevSnap?.permissionPreset,
    );
    _runningStreams[sessionKey] = bg;
    try {
      if (conv.kind == RemoteAgentKind.codex) {
        final handle = await CodexRemoteAdapter(rpc).subscribe(
          conv.id,
          onFrame: (frame) => _routeCodexFrame(sessionKey, token, frame),
          onClosed: (_) => _routeStreamClosed(sessionKey, token, RemoteAgentKind.codex),
        );
        if (!ref.mounted || _runningStreams[sessionKey] != bg) {
          unawaited(handle.close().catchError((Object _) {}));
          return;
        }
        bg.codexStream = handle;
      } else if (conv.kind == RemoteAgentKind.antigravity) {
        final handle = await AgyAcpAdapter(rpc, backend: _activeAgyBackend(conv)).subscribe(
          conv.id,
          onFrame: (data) => _routeAgyFrame(sessionKey, token, data),
          onClosed: (_) => _routeStreamClosed(sessionKey, token, RemoteAgentKind.antigravity),
        );
        if (!ref.mounted || _runningStreams[sessionKey] != bg) {
          unawaited(handle.close().catchError((Object _) {}));
          return;
        }
        bg.agyStream = handle;
      }
      _syncBackgroundSnapshotToCache(bg, streaming: true);
      _publishBackgroundTasks(immediate: true);
    } catch (_) {
      _runningStreams.remove(sessionKey);
      _publishBackgroundTasks(immediate: true);
    }
  }

  void _saveRecoveredFinishedSnapshot(
    String sessionKey,
    RemoteAgentConversation conv,
    List<RemoteChatEntry> entries, {
    required bool hasMore,
    required int? oldestSeq,
  }) {
    final prevSnap = _sessionCache[sessionKey];
    final finalized = _entriesFinishStreaming(entries);
    _sessionCache.remove(sessionKey);
    _sessionCache[sessionKey] = _CachedChatSnapshot(
      conversation: conv,
      entries: finalized,
      hasMoreHistory: hasMore,
      oldestSeq: oldestSeq,
      models: prevSnap?.models ?? const [],
      selectedModel: prevSnap?.selectedModel,
      modes: prevSnap?.modes ?? const [],
      currentModeId: prevSnap?.currentModeId,
      permissionPreset: prevSnap?.permissionPreset,
      streaming: false,
    );
    if (finalized.isNotEmpty) {
      unawaited(
        RemoteAgentDiskCache.writeChat(
          sessionKey,
          DiskCachedChat(
            conversation: conv,
            entries: finalized,
            hasMoreHistory: hasMore,
            oldestSeq: oldestSeq,
            selectedModel: prevSnap?.selectedModel,
            permissionPreset: prevSnap?.permissionPreset,
            currentModeId: prevSnap?.currentModeId,
          ),
        ),
      );
    }
    if (!_isForegroundSession(sessionKey)) {
      ref.read(remoteUnreadIdsProvider.notifier).markUnread(conv.id);
      ref.read(remoteBackgroundEventProvider.notifier).publish(
            kind: RemoteBackgroundEventKind.completed,
            conversation: conv,
            title: conv.title.isNotEmpty ? conv.title : '后台任务已完成',
            subtitle: '已在后台完成回复，点击查看',
          );
    }
    ref
        .read(remoteAgentCatalogProvider.notifier)
        .updateConversationStatus(conv, 'idle', updatedAtMs: DateTime.now().millisecondsSinceEpoch);
  }

  void forgetConversation(RemoteAgentConversation conv) {
    final key = _sessionKey(conv);
    _sessionCache.remove(key);
    _recoverOnReconnect.remove(key);
    final bg = _runningStreams.remove(key);
    if (bg != null) {
      unawaited(bg.close());
      _publishBackgroundTasks(immediate: true);
    }
    final memKey = _backendMemoryKey(ref.read(activeHostProvider), conv.kind, _activeAgyBackend(conv));
    if (_lastConvByBackend[memKey]?.id == conv.id) {
      _lastConvByBackend.remove(memKey);
    }
    if (state.conversation?.id == conv.id) {
      clearSelection();
    }
  }

  void clearSelection() {
    final conv = state.conversation;
    if (conv != null) {
      _lastConvByBackend.remove(_backendMemoryKey(ref.read(activeHostProvider), conv.kind, _activeAgyBackend(conv)));
    }
    _saveCurrentSnapshot();
    _openSeq++;
    _closeStreamsSync();
    state = const RemoteAgentChatState();
  }

  void updateConversationMeta(RemoteAgentConversation updated) {
    final memKey = _backendMemoryKey(ref.read(activeHostProvider), updated.kind, _activeAgyBackend(updated));
    if (_lastConvByBackend[memKey]?.id == updated.id) {
      _lastConvByBackend[memKey] = updated;
    }
    if (state.conversation?.id != updated.id) return;
    _setStateAndCache(state.copyWith(conversation: updated));
  }

  Future<void> openConversation(RemoteAgentConversation conv, {bool forceRefresh = false}) async {
    ref.read(remoteUnreadIdsProvider.notifier).markRead(conv.id);
    _rememberConversation(conv);
    final cacheKey = _sessionKey(conv);
    final rpc = _rpc();
    if (rpc == null) {
      final offlineCached = _sessionCache[cacheKey];
      if (offlineCached != null) {
        state = RemoteAgentChatState(
          conversation: conv,
          entries: offlineCached.entries,
          historyVersion: state.historyVersion + 1,
          hasMoreHistory: offlineCached.hasMoreHistory,
          oldestSeq: offlineCached.oldestSeq,
          models: offlineCached.models,
          selectedModel: offlineCached.selectedModel,
          modes: offlineCached.modes,
          currentModeId: offlineCached.currentModeId,
          permissionPreset: offlineCached.permissionPreset,
          pendingApprovals: offlineCached.pendingApprovals,
          error: '远程主机未连接',
        );
      } else {
        state = RemoteAgentChatState(conversation: conv, error: '远程主机未连接');
      }
      return;
    }

    // Re-tapping the currently open streaming conversation: keep live stream untouched (0ms).
    if (!forceRefresh && _isForegroundSession(cacheKey) && state.streaming && (_codexStream != null || _agyStream != null)) {
      return;
    }

    // Save outgoing conversation to LRU cache and detach any running turn into background pool.
    _saveCurrentSnapshot();
    _detachOrCloseCurrentStreamSync();

    final seq = ++_openSeq;
    _lastLocalSendAtMs = 0;

    // Fast path 0: Live background stream hit — re-attach instantaneously (0ms, zero dropped frames)!
    final bg = forceRefresh ? null : _runningStreams.remove(cacheKey);
    if (bg != null) {
      _publishBackgroundTasks(immediate: true);
      if (identical(bg.rpc, rpc) && !rpc.isClosed && (bg.codexStream != null || bg.agyStream != null)) {
        final restoredConv = bg.conversation.copyWith(
          title: conv.title.isNotEmpty ? conv.title : bg.conversation.title,
          status: 'running',
          updatedAtMs: max(conv.updatedAtMs, bg.conversation.updatedAtMs),
        );
        _codexStream = bg.codexStream;
        _agyStream = bg.agyStream;
        _streamRpc = bg.rpc;
        _activeStreamToken = bg.streamToken;
        _historyEpoch++;
        _historySyncInFlight = false;
        _deferredCodexFrames.clear();
        _deferredAgyFrames.clear();
        _setStateAndCache(
          RemoteAgentChatState(
            conversation: restoredConv,
            entries: List<RemoteChatEntry>.of(bg.entries),
            historyVersion: state.historyVersion + 1,
            loading: false,
            syncing: false,
            hasMoreHistory: bg.hasMoreHistory,
            oldestSeq: bg.oldestSeq,
            streaming: true,
            turnStartedAtMs: bg.turnStartedAtMs ?? DateTime.now().millisecondsSinceEpoch,
            activeTurnId: bg.activeTurnId,
            pendingApprovals: List<RemoteApprovalRequest>.of(bg.pendingApprovals),
            models: bg.models.isNotEmpty
                ? bg.models
                : (conv.kind == RemoteAgentKind.codex
                      ? _cachedCodexModels
                      : (_cachedAgyModelsByBackend[_activeAgyBackend(conv)] ?? const [])),
            selectedModel: bg.selectedModel,
            modes: bg.modes,
            currentModeId: bg.currentModeId,
            permissionPreset: bg.permissionPreset,
            error: bg.error,
          ),
        );
        if (bg.models.isEmpty) {
          unawaited(_loadMetaOnly(rpc, restoredConv, seq));
        }
        return;
      }
      unawaited(bg.close());
    }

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
      _historyEpoch++;
      _historySyncInFlight = true;
      _deferredCodexFrames.clear();
      _deferredAgyFrames.clear();
      state = RemoteAgentChatState(
        conversation: restoredConv,
        entries: cached.entries,
        historyVersion: state.historyVersion + 1,
        loading: false,
        syncing: true,
        hasMoreHistory: cached.hasMoreHistory,
        oldestSeq: cached.oldestSeq,
        streaming: restoredConv.isRunning || cached.streaming,
        turnStartedAtMs: (restoredConv.isRunning || cached.streaming)
            ? (cached.turnStartedAtMs ?? DateTime.now().millisecondsSinceEpoch)
            : null,
        activeTurnId: cached.activeTurnId,
        pendingApprovals: cached.pendingApprovals,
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
      _historyEpoch++;
      _historySyncInFlight = true;
      _deferredCodexFrames.clear();
      _deferredAgyFrames.clear();
      state = RemoteAgentChatState(
        conversation: restoredConv,
        entries: diskCached.entries,
        historyVersion: state.historyVersion + 1,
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

    _historyEpoch++;
    _historySyncInFlight = true;
    _deferredCodexFrames.clear();
    _deferredAgyFrames.clear();
    state = RemoteAgentChatState(
      conversation: conv,
      historyVersion: state.historyVersion + 1,
      loading: true,
      models: conv.kind == RemoteAgentKind.codex
          ? _cachedCodexModels
          : (_cachedAgyModelsByBackend[_activeAgyBackend(conv)] ?? const []),
    );

    // Cold open: run history fetch, stream subscription, and model metadata IN PARALLEL
    // so total time equals max(history, meta) instead of sum(history + stream + meta).
    // Incoming stream replay frames are buffered until history finishes so buffered replay
    // frames from a completed turn never race ahead of `dsh/sessionHistory`.
    unawaited(_subscribeAndLoadMeta(rpc, conv, seq));
    try {
      await _fetchAndApplyLatestHistory(rpc, conv, seq, background: false);
    } catch (e) {
      if (!ref.mounted || seq != _openSeq) return;
      _historySyncInFlight = false;
      _deferredCodexFrames.clear();
      _deferredAgyFrames.clear();
      state = state.copyWith(loading: false, syncing: false, error: _friendlyError(e));
    }
  }

  bool _hasLiveStreamFor(RemoteAgentConversation conv, RemoteRpcClient rpc) {
    if (!identical(_streamRpc, rpc)) return false;
    return switch (conv.kind) {
      RemoteAgentKind.codex => _codexStream != null,
      RemoteAgentKind.antigravity => _agyStream != null,
      RemoteAgentKind.dsh => false,
    };
  }

  /// Self-heals an open/streaming conversation after the phone wakes from lock/background
  /// or recovers from a transient WebRTC disconnect.
  ///
  /// When [awayDuration] is short (< 5s) and the tunnel + live stream are still healthy,
  /// this skips redundant `stream.close`/`open` + 5s history refetches completely.
  Future<void> resumeActiveConversation({
    bool forceResubscribe = false,
    Duration? awayDuration,
  }) async {
    final host = ref.read(activeHostProvider);
    final rpc = _rpc();
    final conv = state.conversation;
    if (host.kind == HostKind.relay) {
      final linkStatus = ref.read(remoteHostLinkStatusProvider);
      if (rpc == null || rpc.isClosed || linkStatus.phase != HostLinkPhase.connected) {
        // Immediately skip RelayHostLink's exponential backoff on foreground resume
        // (matching native DSH LocalConnectionController). Once the link recovers,
        // `remoteAgentRpcProvider` triggers `resumeActiveConversation(forceResubscribe: true)`.
        if (linkStatus.phase != HostLinkPhase.connecting) {
          ref.read(remoteConnectionProvider(host).notifier).retry();
        }
        return;
      }
    }
    if (rpc == null || rpc.isClosed || conv == null || state.loading || _historySyncInFlight) return;

    // Fast path: brief app switch (< 5s) with live stream & recent inbound traffic -> 0ms no-op.
    if (!forceResubscribe &&
        awayDuration != null &&
        awayDuration < _kQuickResumeSkipThreshold &&
        rpc.sinceInbound < const Duration(seconds: 15) &&
        _hasLiveStreamFor(conv, rpc)) {
      return;
    }

    // For longer background returns on a relay host, verify the tunnel is actually
    // responsive before kicking off heavy history/stream RPCs. If dead, carrier.probe()
    // tears down the zombie session and `remoteAgentRpcProvider` handles recovery once.
    final preSeq = _openSeq;
    if (host.kind == HostKind.relay &&
        awayDuration != null &&
        awayDuration >= _kQuickResumeSkipThreshold &&
        rpc.sinceInbound >= const Duration(seconds: 4)) {
      final carrier = ref.read(remoteAgentCarrierProvider);
      if (carrier != null && !carrier.isClosed && carrier.session != null) {
        final alive = await carrier.probe(timeout: const Duration(seconds: 6));
        if (!ref.mounted || preSeq != _openSeq) return;
        if (!alive) {
          ref.read(remoteConnectionProvider(host).notifier).retry();
          return;
        }
      }
    }

    final latestRpc = _rpc();
    if (latestRpc == null || latestRpc.isClosed || _historySyncInFlight) return;
    final seq = _openSeq;
    final syncId = ++_syncSeq;
    _historySyncInFlight = true;
    _deferredCodexFrames.clear();
    _deferredAgyFrames.clear();
    await _ensureStreamSubscribed(latestRpc, conv, seq, force: forceResubscribe);
    if (!ref.mounted || seq != _openSeq || syncId != _syncSeq) return;
    // Sync latest page from host; if the turn finished while phone slept, settle cleanly.
    try {
      if (conv.kind == RemoteAgentKind.codex) {
        final history = await CodexRemoteAdapter(latestRpc).loadHistory(conv.id, maxMessages: 30);
        if (!ref.mounted || seq != _openSeq || syncId != _syncSeq) return;
        final stillRunning = (history.conversation?.isRunning ?? false) || history.activeTurnId != null;
        final localSendAgeMs = _lastLocalSendAtMs == 0
            ? 999999
            : DateTime.now().millisecondsSinceEpoch - _lastLocalSendAtMs;
        final historyHasReply =
            history.entries.isNotEmpty &&
            history.entries.last.role == RemoteMessageRole.assistant &&
            (state.entries.isEmpty ||
                state.entries.last.role != RemoteMessageRole.assistant ||
                state.entries.last.text.trim().isEmpty);
        final recentlySent = state.streaming && localSendAgeMs < 4000 && !historyHasReply;
        if (!stillRunning && state.streaming && !recentlySent) {
          _historyEpoch++;
          final reconciled = reconcileLatestPage(state.entries, history.entries, keepStreaming: false);
          final settledEntries = _entriesFinishStreaming(
            reconciled.entries.isNotEmpty ? reconciled.entries : state.entries,
          );
          _setStateAndCache(
            state.copyWith(
              conversation: history.conversation ?? state.conversation,
              entries: settledEntries,
              historyVersion: state.historyVersion + 1,
              hasMoreHistory: history.hasMore,
              oldestSeq: history.oldestSeq,
              streaming: false,
              pendingApprovals: const [],
              turnStartedAtMs: null,
              activeTurnId: null,
              syncing: false,
            ),
            persistToDisk: true,
          );
          ref.read(remoteAgentCatalogProvider.notifier).updateConversationStatus(conv, 'idle');
          unawaited(ref.read(remoteAgentQuotaProvider.notifier).refresh(force: true));
        } else if (!state.streaming && history.entries.isNotEmpty) {
          final merged = reconcileLatestPage(state.entries, history.entries, keepStreaming: false);
          if (merged.replaced) {
            _historyEpoch++;
            _setStateAndCache(
              state.copyWith(
                entries: merged.entries,
                historyVersion: state.historyVersion + 1,
                hasMoreHistory: history.hasMore,
                oldestSeq: history.oldestSeq,
                syncing: false,
              ),
              persistToDisk: true,
            );
          } else {
            state = state.copyWith(syncing: false);
          }
        }
        _drainDeferredFrames(kind: RemoteAgentKind.codex, keepLive: stillRunning || state.streaming);
      } else if (conv.kind == RemoteAgentKind.antigravity) {
        final history = await AgyAcpAdapter(latestRpc, backend: _activeAgyBackend(conv)).loadHistory(conv.id, maxMessages: 30);
        if (!ref.mounted || seq != _openSeq || syncId != _syncSeq) return;
        final localSendAgeMs = _lastLocalSendAtMs == 0
            ? 999999
            : DateTime.now().millisecondsSinceEpoch - _lastLocalSendAtMs;
        final historyHasReply =
            history.entries.isNotEmpty &&
            history.entries.last.role == RemoteMessageRole.assistant &&
            (state.entries.isEmpty ||
                state.entries.last.role != RemoteMessageRole.assistant ||
                state.entries.last.text.trim().isEmpty);
        final recentlySent = state.streaming && localSendAgeMs < 4000 && !historyHasReply;
        if (!history.running && state.streaming && !recentlySent) {
          _historyEpoch++;
          final reconciled = reconcileLatestPage(state.entries, history.entries, keepStreaming: false);
          final settledEntries = _entriesFinishStreaming(
            reconciled.entries.isNotEmpty ? reconciled.entries : state.entries,
          );
          _setStateAndCache(
            state.copyWith(
              entries: settledEntries,
              historyVersion: state.historyVersion + 1,
              hasMoreHistory: history.hasMore,
              oldestSeq: history.oldestSeq,
              streaming: false,
              pendingApprovals: const [],
              turnStartedAtMs: null,
              activeTurnId: null,
              syncing: false,
            ),
            persistToDisk: true,
          );
          ref.read(remoteAgentCatalogProvider.notifier).updateConversationStatus(conv, 'idle');
          unawaited(ref.read(remoteAgentQuotaProvider.notifier).refresh(force: true));
        } else if (!state.streaming && history.entries.isNotEmpty) {
          final merged = reconcileLatestPage(state.entries, history.entries, keepStreaming: false);
          if (merged.replaced) {
            _historyEpoch++;
            _setStateAndCache(
              state.copyWith(
                entries: merged.entries,
                historyVersion: state.historyVersion + 1,
                hasMoreHistory: history.hasMore,
                oldestSeq: history.oldestSeq,
                syncing: false,
              ),
              persistToDisk: true,
            );
          } else {
            state = state.copyWith(syncing: false);
          }
        }
        _drainDeferredFrames(kind: RemoteAgentKind.antigravity, keepLive: history.running || state.streaming);
      }
    } catch (_) {
      if (ref.mounted && seq == _openSeq && syncId == _syncSeq) {
        _deferredCodexFrames.clear();
        _deferredAgyFrames.clear();
      }
    } finally {
      if (ref.mounted && seq == _openSeq && syncId == _syncSeq) {
        _historySyncInFlight = false;
      }
    }
  }

  Future<void> _backgroundSyncHistory(RemoteRpcClient rpc, RemoteAgentConversation conv, int seq) async {
    try {
      await _fetchAndApplyLatestHistory(rpc, conv, seq, background: true);
    } catch (_) {
      if (!ref.mounted || seq != _openSeq) return;
      _historySyncInFlight = false;
      _deferredCodexFrames.clear();
      _deferredAgyFrames.clear();
      state = state.copyWith(syncing: false);
    }
  }

  void _drainDeferredFrames({required RemoteAgentKind kind, required bool keepLive}) {
    _historySyncInFlight = false;
    final codexFrames = List<Map<String, Object?>>.of(_deferredCodexFrames);
    final agyFrames = List<Map<String, Object?>>.of(_deferredAgyFrames);
    _deferredCodexFrames.clear();
    _deferredAgyFrames.clear();
    if (!keepLive) return;
    if (kind == RemoteAgentKind.codex) {
      for (final f in codexFrames) {
        _handleCodexFrame(f);
      }
    } else if (kind == RemoteAgentKind.antigravity) {
      for (final f in agyFrames) {
        _handleAgyFrame(f);
      }
    }
  }

  Future<void> _fetchAndApplyLatestHistory(
    RemoteRpcClient rpc,
    RemoteAgentConversation conv,
    int seq, {
    required bool background,
  }) async {
    final syncId = ++_syncSeq;
    if (conv.kind == RemoteAgentKind.codex) {
      final adapter = CodexRemoteAdapter(rpc);
      final history = await adapter.loadHistory(conv.id, maxMessages: 30);
      if (!ref.mounted || seq != _openSeq || syncId != _syncSeq) return;
      final updatedConv = history.conversation ??
          (history.model != null && history.model!.isNotEmpty ? conv.copyWith(model: history.model) : conv);
      final models = state.models.isNotEmpty ? state.models : _cachedCodexModels;
      final selectedModel = state.selectedModel ??
          _resolveCodexSelection(history.model ?? updatedConv.model, history.reasoningEffort, models);

      final hostRunning = updatedConv.isRunning || history.activeTurnId != null;
      final localSendAgeMs = _lastLocalSendAtMs == 0
          ? 999999
          : DateTime.now().millisecondsSinceEpoch - _lastLocalSendAtMs;
      final recentlySent = state.streaming && localSendAgeMs < 4000;
      final nowStreaming = hostRunning || recentlySent;
      final reconciled = background
          ? reconcileLatestPage(state.entries, history.entries, keepStreaming: nowStreaming)
          : (entries: history.entries, replaced: true);
      final replaced = reconciled.replaced;
      if (replaced) _historyEpoch++;
      final settledEntries = nowStreaming ? reconciled.entries : _entriesFinishStreaming(reconciled.entries);
      final settledFromStreaming = state.streaming && !nowStreaming;

      _setStateAndCache(
        state.copyWith(
          conversation: updatedConv,
          entries: settledEntries,
          historyVersion: (replaced || settledFromStreaming) ? state.historyVersion + 1 : state.historyVersion,
          loading: false,
          syncing: false,
          hasMoreHistory: replaced ? history.hasMore : state.hasMoreHistory,
          oldestSeq: replaced ? history.oldestSeq : state.oldestSeq,
          streaming: nowStreaming,
          pendingApprovals: nowStreaming ? state.pendingApprovals : const [],
          turnStartedAtMs: nowStreaming ? (state.turnStartedAtMs ?? DateTime.now().millisecondsSinceEpoch) : null,
          activeTurnId: hostRunning ? (history.activeTurnId ?? state.activeTurnId) : null,
          models: models,
          selectedModel: selectedModel,
          permissionPreset: history.permissionPreset ?? state.permissionPreset,
          error: null,
        ),
        persistToDisk: !nowStreaming,
      );
      if (settledFromStreaming) {
        ref.read(remoteAgentCatalogProvider.notifier).updateConversationStatus(updatedConv, 'idle');
      }
      _drainDeferredFrames(kind: RemoteAgentKind.codex, keepLive: nowStreaming);
    } else if (conv.kind == RemoteAgentKind.antigravity) {
      final backendId = _activeAgyBackend(conv);
      final adapter = AgyAcpAdapter(rpc, backend: backendId);
      final history = await adapter.loadHistory(conv.id, maxMessages: 30);
      if (!ref.mounted || seq != _openSeq || syncId != _syncSeq) return;
      final updatedConv = conv.copyWith(
        backendId: backendId,
        status: history.running ? 'running' : 'idle',
      );

      // Antigravity's AcpHistoryAccumulator truncates >8MB sessions and re-numbers `seq`
      // from 0..N-1 on every load. Always adopt the fresh authoritative latest page instead
      // of splicing old cached seq prefixes onto a shifted seq space.
      final localSendAgeMs = _lastLocalSendAtMs == 0
          ? 999999
          : DateTime.now().millisecondsSinceEpoch - _lastLocalSendAtMs;
      final recentlySent = state.streaming && localSendAgeMs < 4000;
      final nowStreaming = history.running || recentlySent;
      final reconciled = background
          ? reconcileLatestPage(state.entries, history.entries, keepStreaming: nowStreaming)
          : (entries: history.entries, replaced: true);
      final replaced = reconciled.replaced;
      if (replaced) _historyEpoch++;
      final settledEntries = nowStreaming ? reconciled.entries : _entriesFinishStreaming(reconciled.entries);
      final settledFromStreaming = state.streaming && !nowStreaming;

      _setStateAndCache(
        state.copyWith(
          conversation: updatedConv,
          entries: settledEntries,
          historyVersion: (replaced || settledFromStreaming) ? state.historyVersion + 1 : state.historyVersion,
          loading: false,
          syncing: false,
          hasMoreHistory: replaced ? history.hasMore : state.hasMoreHistory,
          oldestSeq: replaced ? history.oldestSeq : state.oldestSeq,
          streaming: nowStreaming,
          pendingApprovals: nowStreaming ? state.pendingApprovals : const [],
          turnStartedAtMs: nowStreaming ? (state.turnStartedAtMs ?? DateTime.now().millisecondsSinceEpoch) : null,
          activeTurnId: nowStreaming ? state.activeTurnId : null,
          permissionPreset: history.permissionPreset ?? state.permissionPreset,
          modes: history.availableModes.isNotEmpty ? history.availableModes : state.modes,
          currentModeId: history.currentModeId ?? state.currentModeId,
          error: null,
        ),
        persistToDisk: !nowStreaming,
      );
      if (settledFromStreaming) {
        ref.read(remoteAgentCatalogProvider.notifier).updateConversationStatus(updatedConv, 'idle');
      }
      _drainDeferredFrames(kind: RemoteAgentKind.antigravity, keepLive: nowStreaming);
    }
  }

  /// Reconciles a fresh authoritative latest page (`beforeSeq == null`) against currently
  /// displayed entries without splicing stale cached `seq` prefixes across re-numbered
  /// Antigravity history epochs.
  static ({List<RemoteChatEntry> entries, bool replaced}) reconcileLatestPage(
    List<RemoteChatEntry> existing,
    List<RemoteChatEntry> latest, {
    required bool keepStreaming,
  }) {
    if (keepStreaming) return (entries: existing, replaced: false);
    if (latest.isEmpty) return (entries: existing, replaced: false);
    if (existing.isEmpty) return (entries: latest, replaced: true);

    // If the displayed tail already matches the authoritative host tail (same role + text
    // on the last entries), keep existing pagination intact so background sync/resume never
    // jolts the user while scrolling older history.
    if (entriesTailMatches(existing, latest)) {
      return (entries: existing, replaced: false);
    }

    // Preserve an unpersisted local optimistic user turn at the very end if the host's
    // history snapshot hasn't written it to disk yet.
    final optimisticTail = <RemoteChatEntry>[];
    for (var i = existing.length - 1; i >= 0; i--) {
      final e = existing[i];
      if (e.seq != null || (!e.id.startsWith('local-u-') && !e.id.startsWith('local-a-'))) {
        break;
      }
      optimisticTail.insert(0, e);
    }
    if (optimisticTail.isNotEmpty) {
      final optUser = optimisticTail.firstWhere(
        (e) => e.role == RemoteMessageRole.user,
        orElse: () => optimisticTail.first,
      );
      final alreadyInLatest = latest.any(
        (e) => e.role == optUser.role && e.text.trim() == optUser.text.trim(),
      );
      if (!alreadyInLatest) {
        return (entries: [...latest, ...optimisticTail], replaced: true);
      }
    }

    return (entries: latest, replaced: true);
  }

  /// Checks whether [existing]'s suffix matches [latest] by content fingerprint
  /// (tolerant to Antigravity re-numbering `seq` and `id` on truncated sessions).
  static bool entriesTailMatches(List<RemoteChatEntry> existing, List<RemoteChatEntry> latest) {
    if (existing.length < latest.length) return false;
    final offset = existing.length - latest.length;
    for (var i = 0; i < latest.length; i++) {
      final a = existing[offset + i];
      final b = latest[i];
      if (a.role != b.role) return false;
      if (a.text.trim() != b.text.trim()) return false;
      if (a.tools.length != b.tools.length) return false;
    }
    return true;
  }

  /// Trims any overlapping/duplicate entries from a paginated [olderPage] before prepending
  /// onto [current], guarding against both `id` collisions and re-numbered `seq` shifts.
  static List<RemoteChatEntry> filterPrependedOlderEntries(
    List<RemoteChatEntry> olderPage,
    List<RemoteChatEntry> current, {
    required int beforeSeq,
  }) {
    final existingIds = {for (final e in current) e.id};
    final filtered = olderPage
        .where((e) => !existingIds.contains(e.id) && (e.seq == null || e.seq! < beforeSeq))
        .toList();
    if (filtered.isEmpty || current.isEmpty) return filtered;

    // Trim any suffix of [filtered] that duplicates the prefix of [current] by content
    // (protects against host pagedHistoryCache expiry re-numbering Antigravity IDs/seqs).
    final maxOverlap = min(filtered.length, current.length);
    for (var k = maxOverlap; k >= 1; k--) {
      var matches = true;
      for (var i = 0; i < k; i++) {
        final a = filtered[filtered.length - k + i];
        final b = current[i];
        if (a.role != b.role || a.text.trim() != b.text.trim() || a.tools.length != b.tools.length) {
          matches = false;
          break;
        }
      }
      if (matches) {
        return filtered.sublist(0, filtered.length - k);
      }
    }
    return filtered;
  }

  Future<void> _ensureStreamSubscribed(
    RemoteRpcClient rpc,
    RemoteAgentConversation conv,
    int seq, {
    bool force = false,
  }) async {
    try {
      final sessionKey = _sessionKey(conv);
      final rpcChanged = !identical(_streamRpc, rpc);
      if (conv.kind == RemoteAgentKind.codex) {
        if (_codexStream != null && !force && !rpcChanged) return;
        final old = _codexStream;
        _codexStream = null;
        _activeStreamToken = null;
        if (old != null) unawaited(old.close().catchError((Object _) {}));
        final handleToken = ++_streamTokenSeq;
        final adapter = CodexRemoteAdapter(rpc);
        final handle = await adapter.subscribe(
          conv.id,
          onFrame: (frame) => _routeCodexFrame(sessionKey, handleToken, frame),
          onClosed: (_) => _routeStreamClosed(sessionKey, handleToken, RemoteAgentKind.codex),
        );
        if (!ref.mounted || seq != _openSeq) {
          unawaited(handle.close().catchError((Object _) {}));
          return;
        }
        _codexStream = handle;
        _streamRpc = rpc;
        _activeStreamToken = handleToken;
      } else if (conv.kind == RemoteAgentKind.antigravity) {
        if (_agyStream != null && !force && !rpcChanged) return;
        final old = _agyStream;
        _agyStream = null;
        _activeStreamToken = null;
        if (old != null) unawaited(old.close().catchError((Object _) {}));
        final handleToken = ++_streamTokenSeq;
        final backendId = _activeAgyBackend(conv);
        final adapter = AgyAcpAdapter(rpc, backend: backendId);
        final handle = await adapter.subscribe(
          conv.id,
          onFrame: (data) => _routeAgyFrame(sessionKey, handleToken, data),
          onClosed: (_) => _routeStreamClosed(sessionKey, handleToken, RemoteAgentKind.antigravity),
        );
        if (!ref.mounted || seq != _openSeq) {
          unawaited(handle.close().catchError((Object _) {}));
          return;
        }
        _agyStream = handle;
        _streamRpc = rpc;
        _activeStreamToken = handleToken;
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
        final enriched = _enrichAgyModels(adapter.backend, catalog.models);
        _cachedAgyModelsByBackend[adapter.backend] = enriched;
        unawaited(
          RemoteAgentDiskCache.writeModels(_modelsCacheKey(RemoteAgentKind.antigravity, adapter.backend), enriched),
        );
      }
      final effectiveModels = catalog.models.isNotEmpty
          ? _enrichAgyModels(adapter.backend, catalog.models)
          : state.models;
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
        state.loading ||
        _historySyncInFlight ||
        beforeSeq == null ||
        beforeSeq <= 0) {
      return;
    }
    final seq = _openSeq;
    final epoch = _historyEpoch;
    state = state.copyWith(loadingOlder: true, error: null);
    try {
      if (conv.kind == RemoteAgentKind.codex) {
        final page = await CodexRemoteAdapter(rpc).loadHistory(conv.id, beforeSeq: beforeSeq, maxMessages: 30);
        if (!ref.mounted || seq != _openSeq || epoch != _historyEpoch) return;
        final prepended = filterPrependedOlderEntries(page.entries, state.entries, beforeSeq: beforeSeq);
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
        if (!ref.mounted || seq != _openSeq || epoch != _historyEpoch) return;
        final prepended = filterPrependedOlderEntries(page.entries, state.entries, beforeSeq: beforeSeq);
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
      if (!ref.mounted || seq != _openSeq || epoch != _historyEpoch) return;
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
        // ACP advertises `reasoning.efforts` ONLY for the currently active model; fetch
        // `dsh/sessionModels` (~1-3ms on host) BEFORE returning so the model sheet
        // immediately reveals the newly selected model's thinking effort chips!
        AgyModelCatalog? refreshed;
        try {
          refreshed = await adapter.loadSessionModels(conv.id);
        } catch (_) {}
        if (!ref.mounted || state.conversation?.id != conv.id) return;

        final enrichedModels = (refreshed != null && refreshed.models.isNotEmpty)
            ? _enrichAgyModels(adapter.backend, refreshed.models)
            : _enrichAgyModels(adapter.backend, state.models);
        if (enrichedModels.isNotEmpty) {
          _cachedAgyModelsByBackend[adapter.backend] = enrichedModels;
          unawaited(
            RemoteAgentDiskCache.writeModels(
              _modelsCacheKey(RemoteAgentKind.antigravity, adapter.backend),
              enrichedModels,
            ),
          );
        }
        final nextSelection =
            refreshed?.current ??
            updated?.copyWith(modelName: resolvedName ?? modelId) ??
            RemoteModelSelection(
              modelId: modelId,
              modelName: resolvedName ?? modelId,
              reasoningEffort: resolvedEffort,
            );
        _setStateAndCache(
          state.copyWith(
            models: enrichedModels,
            selectedModel: nextSelection,
            error: null,
          ),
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
    var triedNativeDsh = false;

    // Fast path: if the absolute path is clearly outside the active ACP/Codex cwd,
    // read via the same host's native DshClient FIRST to avoid a guaranteed
    // WORKSPACE_PATH_DENIED round-trip and host-side warning.
    if (!forceNativeDsh &&
        conv != null &&
        isPathOutsideWorkspace(path, conv.cwd) &&
        _nativeDshFileChannel() != null) {
      triedNativeDsh = true;
      final fastFallback = await _readTextViaNativeDshFallback(path, offset: offset);
      if (fastFallback != null) return fastFallback;
    }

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
    if (!triedNativeDsh) {
      final fallback = await _readTextViaNativeDshFallback(path, offset: offset);
      if (fallback != null) return fallback;
    }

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
    var triedNativeDsh = false;

    if (conv != null && isPathOutsideWorkspace(path, conv.cwd) && _nativeDshFileChannel() != null) {
      triedNativeDsh = true;
      final fastFallback = await _readBytesViaNativeDshFallback(path, maxBytes: maxBytes);
      if (fastFallback != null) return fastFallback;
    }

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

    if (!triedNativeDsh) {
      final fallback = await _readBytesViaNativeDshFallback(path, maxBytes: maxBytes);
      if (fallback != null) return fallback;
    }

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
    // Cancel any older in-flight background `dsh/sessionHistory` sync so it can NEVER
    // finish seconds later and overwrite the user's newly sent message or streaming reply.
    _syncSeq++;
    _historySyncInFlight = false;
    _deferredCodexFrames.clear();
    _deferredAgyFrames.clear();
    final sendNowMs = DateTime.now().millisecondsSinceEpoch;
    _lastStreamActivityAtMs = sendNowMs;
    _lastLocalSendAtMs = sendNowMs;
    _setStateAndCache(
      state.copyWith(
        conversation: nonBlankConv,
        entries: [...previousEntries, userEntry, assistantPlaceholder],
        streaming: true,
        syncing: false,
        turnStartedAtMs: sendNowMs,
        error: null,
      ),
    );

    final sendSessionKey = _sessionKey(nonBlankConv);
    final sendOpenSeq = _openSeq;
    try {
      // Always ensure the live event stream is open BEFORE starting a turn so
      // fast local/LAN streaming frames and turn/completed are never dropped.
      await _ensureStreamSubscribed(rpc, nonBlankConv, sendOpenSeq);
      if (!ref.mounted) return false;
      ref.read(remoteAgentCatalogProvider.notifier).updateConversationStatus(nonBlankConv, 'running');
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
          if (_isForegroundSession(sendSessionKey)) {
            state = state.copyWith(activeTurnId: turnId);
          } else if (_runningStreams[sendSessionKey] case final bg?) {
            bg.activeTurnId = turnId;
          }
        }
      } else if (nonBlankConv.kind == RemoteAgentKind.antigravity) {
        final adapter = AgyAcpAdapter(rpc, backend: _activeAgyBackend(nonBlankConv));
        final imageArgs = [
          for (final img in inlineImages) (mimeType: img.mediaType!, bytes: img.bytes),
        ];
        ({bool inProgress, String? turnId, String? stopReason}) res;
        try {
          res = await adapter.sendPrompt(nonBlankConv.id, finalText, images: imageArgs);
        } on RemoteRpcException catch (e) {
          if (e.code == 'ACP_SESSION_NOT_LOADED') {
            _loadedAcpSessions.remove('${adapter.backend}:${nonBlankConv.id}');
            await _ensureAcpLoaded(adapter, nonBlankConv.id);
            res = await adapter.sendPrompt(nonBlankConv.id, finalText, images: imageArgs);
          } else {
            rethrow;
          }
        }
        _loadedAcpSessions.add('${adapter.backend}:${nonBlankConv.id}');
        if (!ref.mounted) return true;
        if (_isForegroundSession(sendSessionKey)) {
          if (res.turnId != null) {
            state = state.copyWith(activeTurnId: res.turnId);
          }
          if (!res.inProgress) {
            _finishStreaming();
          }
        } else if (_runningStreams[sendSessionKey] case final bg?) {
          if (res.turnId != null) {
            bg.activeTurnId = res.turnId;
          }
          if (!res.inProgress) {
            _finishBackgroundStream(bg, closeHandle: true);
          }
        }
      }
      final updated = nonBlankConv.copyWith(updatedAtMs: DateTime.now().millisecondsSinceEpoch);
      ref.read(remoteAgentCatalogProvider.notifier).upsertConversation(updated);
      return true;
    } catch (e) {
      if (!ref.mounted) return false;
      if (e is RemoteRpcException && (e.code == 'TRANSPORT_CLOSED' || e.code == 'DISCONNECTED')) {
        final host = ref.read(activeHostProvider);
        if (host.kind == HostKind.relay) {
          ref.read(remoteConnectionProvider(host).notifier).retry();
        }
      }
      // If user already switched to another conversation while sendPrompt failed, settle the
      // detached background entry without touching the newly visible conversation's state.
      if (!_isForegroundSession(sendSessionKey)) {
        if (_runningStreams[sendSessionKey] case final bg?) {
          bg.error = _friendlyError(e);
          _finishBackgroundStream(bg, closeHandle: true, failed: true);
        }
        return false;
      }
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
        ref.read(remoteAgentCatalogProvider.notifier).updateConversationStatus(nonBlankConv, 'idle');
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
  // Live stream routing & reducers (foreground + background stream pool)
  // -------------------------------------------------------------------------

  void _routeCodexFrame(String sessionKey, int handleToken, Map<String, Object?> frame) {
    if (!ref.mounted) return;
    if (_isForegroundSession(sessionKey) && _activeStreamToken == handleToken) {
      _lastStreamActivityAtMs = DateTime.now().millisecondsSinceEpoch;
      if (_historySyncInFlight) {
        _deferredCodexFrames.add(frame);
        return;
      }
      _handleCodexFrame(frame);
      return;
    }
    final bg = _runningStreams[sessionKey];
    if (bg != null && bg.streamToken == handleToken) {
      _handleBackgroundCodexFrame(bg, frame);
    }
  }

  void _routeAgyFrame(String sessionKey, int handleToken, Map<String, Object?> data) {
    if (!ref.mounted) return;
    if (_isForegroundSession(sessionKey) && _activeStreamToken == handleToken) {
      _lastStreamActivityAtMs = DateTime.now().millisecondsSinceEpoch;
      if (_historySyncInFlight) {
        _deferredAgyFrames.add(data);
        return;
      }
      _handleAgyFrame(data);
      return;
    }
    final bg = _runningStreams[sessionKey];
    if (bg != null && bg.streamToken == handleToken) {
      _handleBackgroundAgyFrame(bg, data);
    }
  }

  void _routeStreamClosed(String sessionKey, int handleToken, RemoteAgentKind kind) {
    if (!ref.mounted) return;
    if (_isForegroundSession(sessionKey) && _activeStreamToken == handleToken) {
      if (kind == RemoteAgentKind.codex) {
        _codexStream = null;
      } else if (kind == RemoteAgentKind.antigravity) {
        _agyStream = null;
      }
      _activeStreamToken = null;
      _finishStreaming();
      return;
    }
    final bg = _runningStreams[sessionKey];
    if (bg != null && bg.streamToken == handleToken) {
      if (kind == RemoteAgentKind.codex) {
        bg.codexStream = null;
      } else if (kind == RemoteAgentKind.antigravity) {
        bg.agyStream = null;
      }
      _finishBackgroundStream(bg, closeHandle: false);
    }
  }

  void _handleBackgroundCodexFrame(_BackgroundTurnStream bg, Map<String, Object?> frame) {
    final method = frame['method'] as String? ?? '';
    final params = frame['params'] is Map ? Map<String, Object?>.from(frame['params'] as Map) : const <String, Object?>{};

    if (method == 'turn/started') {
      final turn = params['turn'];
      final turnId = turn is Map ? turn['id'] as String? : null;
      bg.entries = _entriesEnsureStreamingAssistant(bg.entries);
      bg.activeTurnId = turnId ?? bg.activeTurnId;
      _syncBackgroundSnapshotToCache(bg, streaming: true);
      return;
    }

    if (method == 'item/agentMessage/delta') {
      final delta = params['delta'] as String? ?? '';
      if (delta.isEmpty) return;
      bg.entries = _entriesUpdateStreamingAssistant(bg.entries, (cur) => cur.copyWith(text: '${cur.text}$delta', streaming: true));
      _syncBackgroundSnapshotToCache(bg, streaming: true);
      return;
    }

    if (method == 'item/reasoning/summaryTextDelta' ||
        method == 'item/reasoning/textDelta' ||
        method == 'item/plan/delta') {
      final delta = params['delta'] as String? ?? '';
      if (delta.isEmpty) return;
      bg.entries = _entriesUpdateStreamingAssistant(bg.entries, (cur) => cur.copyWith(reasoning: '${cur.reasoning}$delta', streaming: true));
      _syncBackgroundSnapshotToCache(bg, streaming: true);
      return;
    }

    if (method == 'item/started' || method == 'item/completed') {
      final item = params['item'];
      if (item is! Map) return;
      final type = item['type'] as String? ?? '';
      final itemId = item['id'] as String? ?? 'tool-${DateTime.now().microsecondsSinceEpoch}';
      if (type == 'agentMessage') {
        if (method == 'item/started') {
          bg.entries = _entriesUpdateStreamingAssistant(
            bg.entries,
            (cur) => cur.text.isNotEmpty && !cur.text.endsWith('\n\n')
                ? cur.copyWith(text: '${cur.text}\n\n', streaming: true)
                : cur,
          );
          _syncBackgroundSnapshotToCache(bg, streaming: true);
          return;
        }
        if (method == 'item/completed') {
          final fullText = _extractAnyText(item);
          if (fullText.isNotEmpty) {
            bg.entries = _entriesUpdateStreamingAssistant(bg.entries, (cur) {
              final nextText = (cur.text.isEmpty || fullText.startsWith(cur.text))
                  ? fullText
                  : (cur.text.endsWith(fullText) ? cur.text : '${cur.text}\n\n$fullText');
              return cur.copyWith(text: nextText, filePaths: extractRemoteFilePaths(nextText));
            });
            _syncBackgroundSnapshotToCache(bg, streaming: true);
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
        bg.entries = _entriesUpsertToolStep(bg.entries, itemId, name: name, output: out.isNotEmpty ? out : null, status: status, filePaths: paths);
        _syncBackgroundSnapshotToCache(bg, streaming: true);
      }
      return;
    }

    if (method == 'item/commandExecution/outputDelta' ||
        method == 'item/fileChange/outputDelta' ||
        method == 'item/mcpToolCall/progress') {
      final itemId = params['itemId'] as String?;
      final delta = (method == 'item/mcpToolCall/progress' ? params['message'] : params['delta']) as String? ?? '';
      if (itemId == null || delta.isEmpty) return;
      bg.entries = _entriesAppendToolOutput(
        bg.entries,
        itemId,
        delta,
        fallbackName: method.contains('fileChange') ? '文件变更' : '执行命令',
      );
      _syncBackgroundSnapshotToCache(bg, streaming: true);
      return;
    }

    if (method == 'item/commandExecution/requestApproval' || method == 'item/fileChange/requestApproval') {
      final handle = params['requestHandle'] as String?;
      if (handle == null || handle.isEmpty) return;
      if (bg.pendingApprovals.any((a) => a.requestHandle == handle)) return;
      final isFile = method.contains('fileChange');
      final detail = isFile
          ? (params['reason'] as String? ?? '请求修改工作区文件')
          : (_extractCommandText(params['command']).isNotEmpty
                ? _extractCommandText(params['command'])
                : (params['reason'] as String? ?? '请求执行命令'));
      bg.pendingApprovals = [
        ...bg.pendingApprovals,
        RemoteApprovalRequest(
          requestHandle: handle,
          kind: RemoteAgentKind.codex,
          toolName: isFile ? 'Codex 文件修改审批' : 'Codex 命令执行审批',
          detail: detail,
          method: method,
        ),
      ];
      bg.conversation = bg.conversation.copyWith(status: 'pending');
      _syncBackgroundSnapshotToCache(bg, streaming: true);
      _publishBackgroundTasks(immediate: true);
      ref.read(remoteAgentCatalogProvider.notifier).updateConversationStatus(bg.conversation, 'pending');
      ref.read(remoteBackgroundEventProvider.notifier).publish(
            kind: RemoteBackgroundEventKind.needsApproval,
            conversation: bg.conversation,
            title: bg.conversation.title.isNotEmpty ? bg.conversation.title : 'Codex 等待审批',
            subtitle: detail,
          );
      return;
    }

    if (method == 'thread/name/updated') {
      final name = ((params['threadName'] as String?) ?? (params['name'] as String?))?.trim();
      if (name != null && name.isNotEmpty) {
        bg.conversation = bg.conversation.copyWith(title: name);
        _syncBackgroundSnapshotToCache(bg, streaming: true);
        ref.read(remoteAgentCatalogProvider.notifier).upsertConversation(bg.conversation);
      }
      return;
    }

    if (method == 'error') {
      final errObj = params['error'];
      final msg = (errObj is Map ? errObj['message'] as String? : null) ?? (params['message'] as String?);
      if (msg != null && msg.trim().isNotEmpty) {
        bg.error = msg.trim();
        _syncBackgroundSnapshotToCache(bg, streaming: true);
      }
      if (params['willRetry'] == false) {
        _finishBackgroundStream(bg, closeHandle: true, failed: true);
      }
      return;
    }

    if (method == 'turn/completed') {
      final turn = params['turn'];
      final failed = turn is Map && turn['status'] == 'failed';
      if (failed) {
        final err = turn['error'];
        final msg = err is Map ? (err['message'] as String?)?.trim() : null;
        if (msg != null && msg.isNotEmpty) bg.error = msg;
      }
      _finishBackgroundStream(bg, closeHandle: true, failed: failed);
      return;
    }

    if (method == 'thread/status/changed') {
      final status = params['status'];
      if (status is Map && (status['type'] == 'idle' || status['type'] == 'systemError')) {
        _finishBackgroundStream(bg, closeHandle: true, failed: status['type'] == 'systemError');
      }
    }
  }

  void _handleBackgroundAgyFrame(_BackgroundTurnStream bg, Map<String, Object?> data) {
    final frameObj = data['frame'];
    if (frameObj is! Map) return;
    final method = frameObj['method'] as String? ?? '';
    final params = frameObj['params'] is Map ? Map<String, Object?>.from(frameObj['params'] as Map) : const <String, Object?>{};

    if (method == 'session/request_permission' || method == 'cursor/create_plan' || method == 'cursor/ask_question') {
      final handle = params['requestHandle'] as String?;
      if (handle == null || handle.isEmpty) return;
      if (bg.pendingApprovals.any((a) => a.requestHandle == handle)) return;
      final toolCall = params['toolCall'] is Map ? params['toolCall'] as Map : null;
      final toolName = (params['toolName'] as String?) ??
          (toolCall?['title'] as String?) ??
          (params['title'] as String?) ??
          'Antigravity 权限审批';
      final rawInput = toolCall?['rawInput'];
      final detail = (params['reason'] as String?) ??
          (rawInput is Map ? rawInput['message'] as String? : null) ??
          rawInput?.toString();
      bg.pendingApprovals = [
        ...bg.pendingApprovals,
        RemoteApprovalRequest(
          requestHandle: handle,
          kind: RemoteAgentKind.antigravity,
          toolName: toolName,
          detail: detail,
          method: method,
        ),
      ];
      bg.conversation = bg.conversation.copyWith(status: 'pending');
      _syncBackgroundSnapshotToCache(bg, streaming: true);
      _publishBackgroundTasks(immediate: true);
      ref.read(remoteAgentCatalogProvider.notifier).updateConversationStatus(bg.conversation, 'pending');
      ref.read(remoteBackgroundEventProvider.notifier).publish(
            kind: RemoteBackgroundEventKind.needsApproval,
            conversation: bg.conversation,
            title: bg.conversation.title.isNotEmpty ? bg.conversation.title : 'Antigravity 等待审批',
            subtitle: detail?.trim().isNotEmpty == true ? detail!.trim() : toolName,
          );
      return;
    }

    if (method != 'session/update') return;
    final update = params['update'] is Map ? Map<String, Object?>.from(params['update'] as Map) : params;
    final kind = (update['sessionUpdate'] as String?) ?? (update['type'] as String?) ?? '';

    if (kind == 'session_info_update') {
      final title = (update['title'] as String?)?.trim();
      if (title != null && title.isNotEmpty) {
        bg.conversation = bg.conversation.copyWith(title: title);
        _syncBackgroundSnapshotToCache(bg, streaming: true);
        ref.read(remoteAgentCatalogProvider.notifier).upsertConversation(bg.conversation);
      }
      return;
    }

    if (kind == 'current_mode_update') {
      final modeId = update['currentModeId'] as String?;
      if (modeId != null && modeId.isNotEmpty) {
        bg.currentModeId = modeId;
        _syncBackgroundSnapshotToCache(bg, streaming: true);
      }
      return;
    }

    if (kind == 'model_selection' || kind == 'config_option_update') {
      final sel = update['selected'] is Map ? update['selected'] as Map : update;
      final modelId = sel['model'] as String?;
      if (modelId != null && modelId.isNotEmpty) {
        String? name;
        for (final m in bg.models) {
          if (m.id == modelId) {
            name = m.name;
            break;
          }
        }
        bg.selectedModel = RemoteModelSelection(
          modelId: modelId,
          modelName: name ?? modelId,
          reasoningEffort: sel['reasoningEffort'] as String?,
        );
        _syncBackgroundSnapshotToCache(bg, streaming: true);
      }
      return;
    }

    if (kind == 'user_message_chunk' || kind == 'user_message') {
      final text = _extractAcpUpdateText(update);
      if (text.isEmpty) return;
      bg.entries = _entriesAppendStreamedUserChunk(bg.entries, text);
      _syncBackgroundSnapshotToCache(bg, streaming: true);
      return;
    }

    if (kind == 'agent_message_chunk' || kind == 'agent_message') {
      final text = _extractAcpUpdateText(update);
      if (text.isEmpty) return;
      bg.entries = _entriesUpdateStreamingAssistant(bg.entries, (cur) => cur.copyWith(text: '${cur.text}$text', streaming: true));
      _syncBackgroundSnapshotToCache(bg, streaming: true);
      return;
    }

    if (kind == 'agent_thought_chunk' || kind == 'agent_thought') {
      final text = _extractAcpUpdateText(update);
      if (text.isEmpty) return;
      bg.entries = _entriesUpdateStreamingAssistant(bg.entries, (cur) => cur.copyWith(reasoning: '${cur.reasoning}$text', streaming: true));
      _syncBackgroundSnapshotToCache(bg, streaming: true);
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
        bg.entries = _entriesAppendToolOutput(bg.entries, callId, termOut, fallbackName: name);
      } else {
        final contentText = _extractAcpToolContent(update['content']);
        final outStr = contentText.isNotEmpty
            ? contentText
            : (rawOut is String ? rawOut : rawOut?.toString());
        bg.entries = _entriesUpsertToolStep(bg.entries, callId, name: name, output: outStr, status: status);
      }
      _syncBackgroundSnapshotToCache(bg, streaming: true);
      return;
    }

    if (kind == 'prompt_completed' ||
        kind == 'prompt_failed' ||
        kind == 'prompt_cancelled' ||
        kind == 'turn_completed' ||
        kind == 'turn_failed' ||
        kind == 'cancelled' ||
        (kind == 'session_status_update' && update['status'] == 'idle')) {
      final catchUp = update['catchUp'];
      if (catchUp is List && catchUp.isNotEmpty) {
        final hasStreamedContent =
            bg.entries.isNotEmpty &&
            bg.entries.last.streaming &&
            (bg.entries.last.text.isNotEmpty ||
                bg.entries.last.reasoning.isNotEmpty ||
                bg.entries.last.tools.isNotEmpty);
        if (!hasStreamedContent) {
          for (final item in catchUp) {
            if (item is Map) {
              _handleBackgroundAgyFrame(bg, <String, Object?>{'frame': Map<String, Object?>.from(item)});
            }
          }
        }
      }
      final failed = kind == 'prompt_failed' || kind == 'turn_failed';
      if (failed) {
        bg.error = (update['error'] as String?) ??
            (update['message'] as String?) ??
            (update['code'] as String?) ??
            'Antigravity 执行失败';
      }
      _finishBackgroundStream(bg, closeHandle: true, failed: failed);
    }
  }

  void _finishBackgroundStream(_BackgroundTurnStream bg, {required bool closeHandle, bool failed = false}) {
    final removed = _runningStreams.remove(bg.key);
    final target = removed ?? bg;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    target.entries = _entriesFinishStreaming(target.entries);
    target.conversation = target.conversation.copyWith(
      status: failed ? 'error' : 'idle',
      updatedAtMs: nowMs,
    );
    target.activeTurnId = null;
    target.turnStartedAtMs = null;
    _syncBackgroundSnapshotToCache(target, streaming: false, persistToDisk: true);
    _publishBackgroundTasks(immediate: true);
    if (!_isForegroundSession(target.key)) {
      ref.read(remoteUnreadIdsProvider.notifier).markUnread(target.conversation.id);
      final lastReply = target.entries.lastOrNull?.role == RemoteMessageRole.assistant
          ? target.entries.last.text.trim()
          : '';
      final preview = lastReply.isNotEmpty
          ? lastReply.replaceAll(RegExp(r'\s+'), ' ')
          : (failed ? (target.error ?? '执行失败，点击查看详情') : '已在后台完成回复，点击查看');
      ref.read(remoteBackgroundEventProvider.notifier).publish(
            kind: failed ? RemoteBackgroundEventKind.failed : RemoteBackgroundEventKind.completed,
            conversation: target.conversation,
            title: target.conversation.title.isNotEmpty ? target.conversation.title : '后台任务',
            subtitle: preview.length > 64 ? '${preview.substring(0, 64)}…' : preview,
          );
    }
    ref
        .read(remoteAgentCatalogProvider.notifier)
        .updateConversationStatus(target.conversation, failed ? 'error' : 'idle', updatedAtMs: nowMs);
    unawaited(ref.read(remoteAgentQuotaProvider.notifier).refresh(force: true));
    if (closeHandle) {
      unawaited(target.close());
    }
  }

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
            // If `turn/completed` already settled this turn, merge the final text into
            // the completed assistant entry WITHOUT flipping `streaming` back to true!
            if (!state.streaming &&
                state.entries.isNotEmpty &&
                state.entries.last.role == RemoteMessageRole.assistant) {
              final list = [...state.entries];
              final cur = list.last;
              final nextText = (cur.text.isEmpty || fullText.startsWith(cur.text))
                  ? fullText
                  : (cur.text.endsWith(fullText) ? cur.text : '${cur.text}\n\n$fullText');
              list[list.length - 1] = cur.copyWith(
                text: nextText,
                filePaths: {...cur.filePaths, ...extractRemoteFilePaths(nextText)}.toList(),
                streaming: false,
              );
              _setStateAndCache(state.copyWith(entries: list), persistToDisk: true);
              return;
            }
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
      final name = ((params['threadName'] as String?) ?? (params['name'] as String?))?.trim();
      final conv = state.conversation;
      if (name != null && name.isNotEmpty && conv != null) {
        final updated = conv.copyWith(title: name);
        _setStateAndCache(state.copyWith(conversation: updated));
        ref.read(remoteAgentCatalogProvider.notifier).upsertConversation(updated);
      }
      return;
    }

    if (method == 'error') {
      final errObj = params['error'];
      final msg = (errObj is Map ? errObj['message'] as String? : null) ?? (params['message'] as String?);
      if (msg != null && msg.trim().isNotEmpty) {
        state = state.copyWith(error: msg.trim());
      }
      if (params['willRetry'] == false) {
        _finishStreaming();
      }
      return;
    }

    if (method == 'turn/completed') {
      final turn = params['turn'];
      if (turn is Map && turn['status'] == 'failed') {
        final err = turn['error'];
        final msg = err is Map ? (err['message'] as String?)?.trim() : null;
        if (msg != null && msg.isNotEmpty) {
          state = state.copyWith(error: msg);
        }
      }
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

    if (kind == 'user_message_chunk' || kind == 'user_message') {
      final text = _extractAcpUpdateText(update);
      if (text.isEmpty) return;
      _appendStreamedUserChunk(text);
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

    if (kind == 'prompt_completed' ||
        kind == 'prompt_failed' ||
        kind == 'prompt_cancelled' ||
        kind == 'turn_completed' ||
        kind == 'turn_failed' ||
        kind == 'cancelled' ||
        (kind == 'session_status_update' && update['status'] == 'idle')) {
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
      if (kind == 'prompt_failed' || kind == 'turn_failed') {
        final msg = (update['error'] as String?) ??
            (update['message'] as String?) ??
            (update['code'] as String?) ??
            'Antigravity 执行失败';
        state = state.copyWith(error: msg);
      }
      _finishStreaming();
    }
  }

  static List<RemoteChatEntry> _entriesAppendStreamedUserChunk(List<RemoteChatEntry> entries, String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return entries;
    final list = [...entries];
    // Skip if our own optimistic user entry at the tail already carries this prompt.
    for (var i = list.length - 1; i >= max(0, list.length - 2); i--) {
      final e = list[i];
      if (e.role == RemoteMessageRole.user && e.id.startsWith('local-u-')) {
        if (e.text.trim() == trimmed || e.text.trim().contains(trimmed)) return entries;
      }
    }
    // Close any prior streaming assistant bubble before starting a new user turn.
    if (list.isNotEmpty && list.last.role == RemoteMessageRole.assistant && list.last.streaming) {
      final last = list.last;
      if (last.text.isEmpty && last.reasoning.isEmpty && last.tools.isEmpty) {
        list.removeLast();
      } else {
        list[list.length - 1] = last.copyWith(streaming: false);
      }
    }
    if (list.isNotEmpty && list.last.role == RemoteMessageRole.user && list.last.id.startsWith('stream-u-')) {
      final prev = list.last;
      final nextText = '${prev.text}$text';
      list[list.length - 1] = prev.copyWith(text: nextText, filePaths: extractRemoteFilePaths(nextText));
    } else {
      list.add(
        RemoteChatEntry(
          id: 'stream-u-${DateTime.now().microsecondsSinceEpoch}',
          role: RemoteMessageRole.user,
          text: text,
          filePaths: extractRemoteFilePaths(text),
        ),
      );
    }
    return list;
  }

  static List<RemoteChatEntry> _entriesEnsureStreamingAssistant(List<RemoteChatEntry> entries) {
    if (entries.isNotEmpty && entries.last.role == RemoteMessageRole.assistant && entries.last.streaming) {
      return entries;
    }
    return [
      ...entries,
      RemoteChatEntry(
        id: 'stream-a-${DateTime.now().microsecondsSinceEpoch}',
        role: RemoteMessageRole.assistant,
        streaming: true,
      ),
    ];
  }

  static List<RemoteChatEntry> _entriesUpdateStreamingAssistant(
    List<RemoteChatEntry> entries,
    RemoteChatEntry Function(RemoteChatEntry) transform,
  ) {
    final ensured = _entriesEnsureStreamingAssistant(entries);
    final list = [...ensured];
    list[list.length - 1] = transform(list.last);
    return list;
  }

  static List<RemoteChatEntry> _entriesUpsertToolStep(
    List<RemoteChatEntry> entries,
    String id, {
    required String name,
    String? output,
    required String status,
    List<String> filePaths = const [],
  }) {
    return _entriesUpdateStreamingAssistant(entries, (cur) {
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

  static List<RemoteChatEntry> _entriesAppendToolOutput(
    List<RemoteChatEntry> entries,
    String id,
    String delta, {
    required String fallbackName,
  }) {
    return _entriesUpdateStreamingAssistant(entries, (cur) {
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

  static List<RemoteChatEntry> _entriesFinishStreaming(List<RemoteChatEntry> entries) {
    if (entries.isEmpty) return entries;
    var changed = false;
    final list = <RemoteChatEntry>[];
    for (var i = 0; i < entries.length; i++) {
      final e = entries[i];
      final isLast = i == entries.length - 1;
      if (isLast && e.streaming && e.text.isEmpty && e.reasoning.isEmpty && e.tools.isEmpty) {
        changed = true;
        continue;
      }
      final hasRunningTool = e.tools.any((t) => t.isRunning);
      if (e.streaming || hasRunningTool) {
        changed = true;
        final settledTools = hasRunningTool
            ? [for (final t in e.tools) t.isRunning ? t.copyWith(status: 'completed') : t]
            : e.tools;
        final paths = {...e.filePaths, ...extractRemoteFilePaths(e.text)}.toList();
        list.add(e.copyWith(streaming: false, tools: settledTools, filePaths: paths));
      } else {
        list.add(e);
      }
    }
    return changed ? list : entries;
  }

  /// Handles live `user_message_chunk` frames from PC-side turns on a shared ACP session
  /// without duplicating the mobile client's own optimistic `local-u-*` entry.
  void _appendStreamedUserChunk(String text) {
    final next = _entriesAppendStreamedUserChunk(state.entries, text);
    if (!identical(next, state.entries)) {
      state = state.copyWith(entries: next);
    }
  }

  void _ensureStreamingAssistant() {
    final next = _entriesEnsureStreamingAssistant(state.entries);
    if (!identical(next, state.entries)) {
      state = state.copyWith(entries: next);
    }
  }

  void _updateStreamingAssistant(RemoteChatEntry Function(RemoteChatEntry) transform) {
    final next = _entriesUpdateStreamingAssistant(state.entries, transform);
    state = state.copyWith(entries: next, streaming: true);
  }

  void _upsertToolStep(
    String id, {
    required String name,
    String? output,
    required String status,
    List<String> filePaths = const [],
  }) {
    // Never resurrect a completed turn back into `streaming: true` when a trailing
    // terminal `tool_call_update(completed|failed)` or `item/completed` arrives late.
    if (status != 'running' && !state.streaming) {
      if (state.entries.isNotEmpty && state.entries.last.role == RemoteMessageRole.assistant) {
        final list = [...state.entries];
        final cur = list.last;
        final tools = [...cur.tools];
        final idx = tools.indexWhere((t) => t.id == id);
        if (idx >= 0) {
          tools[idx] = tools[idx].copyWith(
            name: name,
            output: output ?? tools[idx].output,
            status: status,
            filePaths: filePaths.isNotEmpty ? filePaths : tools[idx].filePaths,
          );
          final mergedPaths = filePaths.isEmpty ? cur.filePaths : {...cur.filePaths, ...filePaths}.toList();
          list[list.length - 1] = cur.copyWith(tools: tools, filePaths: mergedPaths, streaming: false);
          _setStateAndCache(state.copyWith(entries: list), persistToDisk: true);
        }
      }
      return;
    }
    final next = _entriesUpsertToolStep(
      state.entries,
      id,
      name: name,
      output: output,
      status: status,
      filePaths: filePaths,
    );
    state = state.copyWith(entries: next, streaming: true);
  }

  void _appendToolOutput(String id, String delta, {required String fallbackName}) {
    if (!state.streaming) return;
    final next = _entriesAppendToolOutput(state.entries, id, delta, fallbackName: fallbackName);
    state = state.copyWith(entries: next, streaming: true);
  }

  void _addApproval(RemoteApprovalRequest req) {
    if (state.pendingApprovals.any((a) => a.requestHandle == req.requestHandle)) return;
    state = state.copyWith(pendingApprovals: [...state.pendingApprovals, req]);
    final conv = state.conversation;
    if (conv != null) {
      ref.read(remoteAgentCatalogProvider.notifier).updateConversationStatus(conv, 'pending');
    }
  }

  void _finishStreaming() {
    _lastLocalSendAtMs = 0;
    var completed = false;
    final conv = state.conversation;
    final settled = _entriesFinishStreaming(state.entries);
    if (!identical(settled, state.entries) ||
        state.streaming ||
        state.activeTurnId != null ||
        state.pendingApprovals.isNotEmpty) {
      _setStateAndCache(
        state.copyWith(
          entries: settled,
          streaming: false,
          pendingApprovals: const [],
          turnStartedAtMs: null,
          activeTurnId: null,
        ),
        persistToDisk: true,
      );
      completed = true;
    }
    if (completed) {
      if (conv != null) {
        ref
            .read(remoteAgentCatalogProvider.notifier)
            .updateConversationStatus(conv, 'idle', updatedAtMs: DateTime.now().millisecondsSinceEpoch);
      }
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

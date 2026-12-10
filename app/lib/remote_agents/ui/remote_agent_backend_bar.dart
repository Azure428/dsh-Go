// [custom:remote-agents]
// Native DSH SegmentedPill backend switcher bar shown in SessionsDrawer when
// the connected host exposes Codex / Antigravity or on-device PRoot Codex.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../feel/feel.dart';
import '../../remote/link_status.dart' show HostLinkPhase;
import '../../state/hosts_state.dart' show HostKind, activeHostProvider;
import '../../ui/common/fluid_bits.dart';
import '../../ui/common/segmented_pill.dart';
import '../../ui/theme/theme.dart';
import '../local_codex_bridge.dart';
import '../remote_agent_models.dart';
import '../remote_agent_state.dart';
import 'local_codex_setup_sheet.dart';

/// Native `SegmentedPill` switcher (`DSH` | `Codex` | `Antigravity`, or `DSH` | `本机 Codex`)
/// with a 1-tap host refresh/reconnect key on relay hosts and local Codex manage key on `本机`.
class RemoteAgentBackendBar extends ConsumerWidget {
  const RemoteAgentBackendBar({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final host = ref.watch(activeHostProvider);
    final caps = ref.watch(remoteAgentCapabilitiesProvider);
    final selected = ref.watch(remoteAgentBackendProvider);
    final connected = ref.watch(remoteAgentRpcProvider) != null;
    final linkStatus = ref.watch(remoteHostLinkStatusProvider);
    final localCodex = ref.watch(localCodexProvider);
    final bgTasks = ref.watch(remoteBackgroundTasksProvider);
    final isRelay = host.kind == HostKind.relay;
    final isLocalCodexCapable = host.isLocal && localCodex.supported;

    if (!caps.hasAnyExtraAgent && !isRelay && !isLocalCodexCapable) return const SizedBox.shrink();

    final kinds = caps.hasAnyExtraAgent
        ? caps.availableKinds
        : <RemoteAgentKind>[
            RemoteAgentKind.dsh,
            if (selected != RemoteAgentKind.dsh) selected,
          ];
    final scheme = Theme.of(context).colorScheme;
    final reconnecting =
        linkStatus.phase == HostLinkPhase.connecting || linkStatus.phase == HostLinkPhase.reconnecting;

    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
      child: Row(
        children: [
          if (kinds.length >= 2)
            Expanded(
              child: SegmentedPill<RemoteAgentKind>(
                height: 36,
                segments: [
                  for (final kind in kinds)
                    () {
                      final base = host.isLocal && kind == RemoteAgentKind.codex ? '本机 Codex' : kind.label;
                      final bgCount = bgTasks.where((t) => t.conversation.kind == kind).length;
                      return PillSegment(kind, bgCount > 0 ? '$base · $bgCount' : base);
                    }(),
                ],
                selected: kinds.contains(selected) ? selected : kinds.first,
                onChanged: (kind) => ref.read(remoteAgentBackendProvider.notifier).select(kind),
              ),
            )
          else
            Expanded(
              child: GlassSurface(
                tier: GlassTier.pill,
                stadium: true,
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                onTap: () {
                  unawaited(reconnectRemoteHost(ref));
                },
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      connected ? Icons.cloud_done_outlined : Icons.cloud_off_rounded,
                      size: 15,
                      color: connected ? scheme.primary : scheme.error,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        connected
                            ? '远程主机已连接'
                            : (reconnecting ? '正在重连远程主机…' : '主机连接已断开，点击重连'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          color: connected ? scheme.onSurfaceVariant : scheme.error,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          if (isRelay) ...[
            const SizedBox(width: 6),
            Tooltip(
              message: connected ? '刷新远程主机连接与数据（长按强制重连）' : '重连远程主机',
              child: GestureDetector(
                onLongPress: () {
                  Feel.press();
                  unawaited(reconnectRemoteHost(ref, forceReconnect: true));
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('正在强制重新连接主机…')),
                  );
                },
                child: SizedBox.square(
                  dimension: 36,
                  child: GlassSurface(
                    tier: GlassTier.pill,
                    circle: true,
                    onTap: () {
                      unawaited(reconnectRemoteHost(ref));
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(content: Text(connected ? '正在刷新主机列表与额度…' : '正在重连远程主机…')),
                      );
                    },
                    child: Center(
                      child: reconnecting
                          ? QuietArc(size: 14, color: scheme.primary)
                          : Icon(
                              connected ? Icons.refresh_rounded : Icons.sync_problem_rounded,
                              size: 17,
                              color: connected ? scheme.onSurfaceVariant : scheme.error,
                            ),
                    ),
                  ),
                ),
              ),
            ),
          ] else if (isLocalCodexCapable && selected == RemoteAgentKind.codex) ...[
            const SizedBox(width: 6),
            Tooltip(
              message: '本机 Codex 运行时与登录管理',
              child: SizedBox.square(
                dimension: 36,
                child: GlassSurface(
                  tier: GlassTier.pill,
                  circle: true,
                  onTap: () {
                    unawaited(showLocalCodexSetupSheet(context, ref));
                  },
                  child: Center(
                    child: localCodex.installing || localCodex.starting
                        ? QuietArc(size: 14, color: scheme.primary)
                        : Icon(
                            localCodex.running ? Icons.tune_rounded : Icons.power_settings_new_rounded,
                            size: 17,
                            color: localCodex.running ? scheme.primary : scheme.onSurfaceVariant,
                          ),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

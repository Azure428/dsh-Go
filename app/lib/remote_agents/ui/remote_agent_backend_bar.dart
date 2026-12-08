// [custom:remote-agents]
// Segmented backend switcher bar shown in SessionsDrawer when the connected
// ds-harness-remote host exposes Codex and/or Antigravity (ACP).

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../remote/link_status.dart' show HostLinkPhase;
import '../../state/hosts_state.dart' show HostKind, activeHostProvider;
import '../../ui/theme/theme.dart';
import '../local_codex_bridge.dart';
import '../remote_agent_models.dart';
import '../remote_agent_state.dart';
import 'local_codex_setup_sheet.dart';

/// Compact glass pill switcher (`DSH` | `Codex` | `Antigravity`) with a 1-tap host
/// reconnect / refresh key on remote relay hosts and local Codex setup key on `本机`.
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
    final isRelay = host.kind == HostKind.relay;
    final isLocalCodexCapable = host.isLocal && localCodex.supported;

    if (!caps.hasAnyExtraAgent && !isRelay && !isLocalCodexCapable) return const SizedBox.shrink();

    final kinds = caps.hasAnyExtraAgent
        ? caps.availableKinds
        : <RemoteAgentKind>[
            RemoteAgentKind.dsh,
            if (selected != RemoteAgentKind.dsh) selected,
          ];
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final reconnecting =
        linkStatus.phase == HostLinkPhase.connecting || linkStatus.phase == HostLinkPhase.reconnecting;

    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
      child: Row(
        children: [
          if (kinds.length > 1)
            Expanded(
              child: GlassSurface(
                tier: GlassTier.pill,
                stadium: true,
                padding: const EdgeInsets.all(3),
                child: Row(
                  children: [
                    for (final kind in kinds)
                      Expanded(
                        child: _BackendPill(
                          label: host.isLocal && kind == RemoteAgentKind.codex ? '本机 Codex' : kind.label,
                          selected: kind == selected,
                          accentColor: _accentFor(kind, scheme),
                          onTap: () => ref.read(remoteAgentBackendProvider.notifier).select(kind),
                        ),
                      ),
                  ],
                ),
              ),
            )
          else
            Expanded(
              child: GlassSurface(
                tier: GlassTier.pill,
                stadium: true,
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                onTap: () => unawaited(reconnectRemoteHost(ref)),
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
                  unawaited(reconnectRemoteHost(ref, forceReconnect: true));
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('正在强制重新连接主机…')),
                  );
                },
                child: SizedBox.square(
                  dimension: 34,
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
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 1.8),
                            )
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
                dimension: 34,
                child: GlassSurface(
                  tier: GlassTier.pill,
                  circle: true,
                  onTap: () => unawaited(showLocalCodexSetupSheet(context, ref)),
                  child: Center(
                    child: localCodex.installing
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 1.8),
                          )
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

  static Color _accentFor(RemoteAgentKind kind, ColorScheme scheme) => switch (kind) {
    RemoteAgentKind.dsh => scheme.primary,
    RemoteAgentKind.codex => const Color(0xFF3B82F6),
    RemoteAgentKind.antigravity => const Color(0xFF8B5CF6),
  };
}

class _BackendPill extends StatelessWidget {
  const _BackendPill({
    required this.label,
    required this.selected,
    required this.accentColor,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final Color accentColor;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = scheme.brightness == Brightness.dark;
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(999),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          curve: Curves.easeOutCubic,
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          decoration: BoxDecoration(
            color: selected ? accentColor.withValues(alpha: isDark ? 0.28 : 0.14) : Colors.transparent,
            borderRadius: BorderRadius.circular(999),
            border: selected ? Border.all(color: accentColor.withValues(alpha: 0.45), width: 0.8) : null,
          ),
          alignment: Alignment.center,
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
              color: selected ? (isDark ? Colors.white : accentColor) : scheme.onSurfaceVariant,
            ),
          ),
        ),
      ),
    );
  }
}

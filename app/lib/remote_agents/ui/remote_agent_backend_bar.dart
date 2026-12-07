// [custom:remote-agents]
// Segmented backend switcher bar shown in SessionsDrawer when the connected
// ds-harness-remote host exposes Codex and/or Antigravity (ACP).

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../ui/theme/theme.dart';
import '../remote_agent_models.dart';
import '../remote_agent_state.dart';

/// Compact glass pill switcher (`DSH` | `Codex` | `Antigravity`).
/// Renders nothing when connected to local engine, SSH, or a host with DSH only.
class RemoteAgentBackendBar extends ConsumerWidget {
  const RemoteAgentBackendBar({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final caps = ref.watch(remoteAgentCapabilitiesProvider);
    if (!caps.hasAnyExtraAgent) return const SizedBox.shrink();

    final selected = ref.watch(remoteAgentBackendProvider);
    final kinds = caps.availableKinds;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;

    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
      child: GlassSurface(
        tier: GlassTier.pill,
        stadium: true,
        padding: const EdgeInsets.all(3),
        child: Row(
          children: [
            for (final kind in kinds)
              Expanded(
                child: _BackendPill(
                  label: kind.label,
                  selected: kind == selected,
                  accentColor: _accentFor(kind, scheme),
                  onTap: () => ref.read(remoteAgentBackendProvider.notifier).select(kind),
                ),
              ),
          ],
        ),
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

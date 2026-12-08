// [custom:remote-agents]
// Live 5-hour & weekly quota capsule (for ChatHeader beside `+`), detail bottom sheet,
// and QuickPanel summary card for Codex and Antigravity.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../ui/common/app_sheet.dart';
import '../../ui/common/status_dot.dart';
import '../../ui/theme/theme.dart';
import '../remote_agent_models.dart';
import '../remote_agent_state.dart';

/// Clickable header glass capsule placed directly to the left of the `+` New Chat button.
class RemoteQuotaCapsule extends ConsumerWidget {
  const RemoteQuotaCapsule({
    super.key,
    required this.selectedModelName,
    this.compact = false,
  });

  final String? selectedModelName;
  final bool compact;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final quotaState = ref.watch(remoteAgentQuotaProvider);
    final connected = ref.watch(remoteAgentRpcProvider) != null;
    final snap = quotaState.snapshot;
    final group = snap?.primaryGroupForModel(selectedModelName);

    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dsh = DshColors.of(context);
    final headerGlass = DshThemeStyle.of(context).headerGlass(colors);

    final fiveH = group?.fiveHour;
    final weekly = group?.weekly;

    final StatusTone tone = () {
      if (!connected) return StatusTone.idle;
      if (quotaState.loading && snap == null) return StatusTone.busy;
      if ((fiveH?.isExhausted ?? false) || (weekly?.isExhausted ?? false)) return StatusTone.error;
      if ((fiveH?.isLow ?? false) || (weekly?.isLow ?? false)) return StatusTone.warn;
      if (snap?.hasQuota ?? false) return StatusTone.ok;
      return StatusTone.idle;
    }();

    String buildLabel() {
      if (!connected && snap == null) return '离线';
      if (quotaState.loading && snap == null) return '额度…';
      if (group != null && group.hasAnyWindow) {
        final parts = <String>[];
        if (fiveH != null && !fiveH.disabled && fiveH.remainingPercent != null) {
          parts.add(compact ? '${fiveH.remainingPercent}%' : '5h ${fiveH.remainingPercent}%');
        }
        if (weekly != null && !weekly.disabled && weekly.remainingPercent != null) {
          parts.add(compact ? '${weekly.remainingPercent}%' : '周 ${weekly.remainingPercent}%');
        }
        if (parts.isNotEmpty) return parts.join('·');
      }
      if (snap?.planType != null && snap!.planType!.isNotEmpty) {
        return snap.planType!.toUpperCase();
      }
      return '额度';
    }

    final label = buildLabel();
    final textColor = tone == StatusTone.error
        ? colors.error
        : (tone == StatusTone.warn ? dsh.warning : colors.onSurface);

    return GlassSurface(
      tier: GlassTier.chrome,
      style: headerGlass,
      stadium: true,
      grouped: true,
      onTap: () => unawaited(showRemoteQuotaSheet(context, ref)),
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: 44, maxWidth: compact ? 104 : 144),
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: compact ? 10 : 11),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (quotaState.loading && snap == null)
                const SizedBox(
                  width: 11,
                  height: 11,
                  child: CircularProgressIndicator(strokeWidth: 1.8),
                )
              else
                StatusDot(tone: tone, size: 7),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelMedium?.copyWith(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: textColor,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Bottom sheet displaying full 5-hour & weekly quotas, reset countdowns, and live refresh.
Future<void> showRemoteQuotaSheet(BuildContext context, WidgetRef ref) async {
  // Trigger a background refresh on open if connected.
  if (ref.read(remoteAgentRpcProvider) != null) {
    unawaited(ref.read(remoteAgentQuotaProvider.notifier).refresh(force: true));
  }
  await showAppSheet<void>(
    context,
    glass: true,
    builder: (sheetCtx) => const _RemoteQuotaSheetBody(),
  );
}

class _RemoteQuotaSheetBody extends ConsumerWidget {
  const _RemoteQuotaSheetBody();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final backend = ref.watch(remoteAgentBackendProvider);
    final quotaState = ref.watch(remoteAgentQuotaProvider);
    final connected = ref.watch(remoteAgentRpcProvider) != null;
    final snap = quotaState.snapshot;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dsh = DshColors.of(context);
    final isDark = colors.brightness == Brightness.dark;
    final cardFill = isDark
        ? Colors.white.withValues(alpha: 0.06)
        : colors.surfaceContainerHighest.withValues(alpha: 0.55);

    final title = backend == RemoteAgentKind.codex ? 'Codex 额度' : 'Antigravity 额度';

    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.speed_rounded, size: 20, color: colors.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Row(
                    children: [
                      Flexible(
                        child: Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
                        ),
                      ),
                      if (snap?.planType != null && snap!.planType!.isNotEmpty) ...[
                        const SizedBox(width: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                          decoration: ShapeDecoration(
                            color: colors.primary.withValues(alpha: 0.12),
                            shape: const StadiumBorder(),
                          ),
                          child: Text(
                            snap.planType!.toUpperCase(),
                            style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: colors.primary),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (!connected)
                  TextButton.icon(
                    onPressed: () {
                      Navigator.of(context).pop();
                      unawaited(reconnectRemoteHost(ref));
                    },
                    icon: const Icon(Icons.refresh_rounded, size: 16),
                    label: const Text('重连主机'),
                  )
                else
                  IconButton(
                    tooltip: '立即刷新',
                    onPressed: quotaState.loading
                        ? null
                        : () => unawaited(ref.read(remoteAgentQuotaProvider.notifier).refresh(force: true)),
                    icon: quotaState.loading
                        ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.refresh_rounded, size: 20),
                  ),
              ],
            ),
            const SizedBox(height: 10),
            if (quotaState.error != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Material(
                  color: colors.errorContainer.withValues(alpha: 0.45),
                  shape: AppShape.card,
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Text(
                      quotaState.error!,
                      style: TextStyle(fontSize: 12.5, color: colors.error),
                    ),
                  ),
                ),
              ),
            if (snap != null && snap.hasQuota) ...[
              for (final group in snap.groups) ...[
                _QuotaGroupCard(group: group, fill: cardFill),
                const SizedBox(height: 10),
              ],
            ] else if (snap?.unsupported ?? false) ...[
              Material(
                color: cardFill,
                shape: AppShape.card,
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '主机端尚未启用实时额度接口',
                        style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        '请在电脑端重启 DSH 桌面端以加载已应用的额度扩展补丁，随后点击右上角刷新即可实时查看 5 小时与周额度。',
                        style: TextStyle(fontSize: 12.5, color: colors.onSurfaceVariant, height: 1.45),
                      ),
                    ],
                  ),
                ),
              ),
            ] else if (quotaState.loading) ...[
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 28),
                child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
              ),
            ] else ...[
              Material(
                color: cardFill,
                shape: AppShape.card,
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(
                    connected ? '暂未获取到额度数据，请点击右上角刷新重试。' : '当前未连接到远程主机，请先重连主机。',
                    style: TextStyle(fontSize: 13, color: colors.onSurfaceVariant),
                  ),
                ),
              ),
            ],
            if (snap?.fetchedAt != null) ...[
              const SizedBox(height: 4),
              Text(
                '上次更新：${_formatUpdatedAt(snap!.fetchedAt!)}（每次对话完成后自动同步）',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 11.5, color: dsh.textTertiary),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Compact quota summary card for embedding inside [RemoteAgentQuickPanel].
class RemoteQuotaSummaryCard extends ConsumerWidget {
  const RemoteQuotaSummaryCard({super.key, this.selectedModelName});

  final String? selectedModelName;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final quotaState = ref.watch(remoteAgentQuotaProvider);
    final snap = quotaState.snapshot;
    final group = snap?.primaryGroupForModel(selectedModelName);
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dsh = DshColors.of(context);
    final isDark = colors.brightness == Brightness.dark;
    final cardFill = isDark
        ? Colors.white.withValues(alpha: 0.06)
        : colors.surfaceContainerHighest.withValues(alpha: 0.55);

    return Material(
      color: cardFill,
      shape: AppShape.card,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => unawaited(showRemoteQuotaSheet(context, ref)),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.speed_rounded, size: 16, color: colors.primary),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      group != null ? '额度 · ${group.name}' : '账号额度',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w600),
                    ),
                  ),
                  if (quotaState.loading)
                    const SizedBox(width: 13, height: 13, child: CircularProgressIndicator(strokeWidth: 1.8))
                  else
                    Icon(Icons.chevron_right_rounded, size: 18, color: dsh.textTertiary),
                ],
              ),
              const SizedBox(height: 10),
              if (group != null && group.hasAnyWindow) ...[
                if (group.fiveHour != null) _QuotaProgressRow(window: group.fiveHour!, compact: true),
                if (group.fiveHour != null && group.weekly != null) const SizedBox(height: 8),
                if (group.weekly != null) _QuotaProgressRow(window: group.weekly!, compact: true),
              ] else
                Text(
                  snap?.unsupported == true ? '需重启电脑端 DSH 以启用实时额度' : '点击查看或刷新 5 小时与周额度',
                  style: TextStyle(fontSize: 12, color: dsh.textTertiary),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _QuotaGroupCard extends StatelessWidget {
  const _QuotaGroupCard({required this.group, required this.fill});

  final RemoteQuotaGroup group;
  final Color fill;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    return Material(
      color: fill,
      shape: AppShape.card,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              group.name,
              style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
            ),
            if (group.description != null && group.description!.isNotEmpty) ...[
              const SizedBox(height: 3),
              Text(
                group.description!,
                style: TextStyle(fontSize: 11.5, color: dsh.textTertiary, height: 1.35),
              ),
            ],
            const SizedBox(height: 12),
            if (group.fiveHour != null) _QuotaProgressRow(window: group.fiveHour!),
            if (group.fiveHour != null && group.weekly != null) const SizedBox(height: 12),
            if (group.weekly != null) _QuotaProgressRow(window: group.weekly!),
          ],
        ),
      ),
    );
  }
}

class _QuotaProgressRow extends StatelessWidget {
  const _QuotaProgressRow({required this.window, this.compact = false});

  final RemoteQuotaWindow window;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dsh = DshColors.of(context);
    final pct = window.remainingPercent;
    final frac = pct == null ? 0.0 : (pct / 100.0).clamp(0.0, 1.0);
    final Color barColor = window.disabled
        ? dsh.textTertiary
        : window.isExhausted
        ? colors.error
        : window.isLow
        ? dsh.warning
        : colors.primary;
    final resetText = formatQuotaResetCountdown(window.resetsAt);
    final valueText = window.disabled
        ? '已停用'
        : (pct != null ? '剩余 $pct%' : '未知');

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(
              window.label,
              style: TextStyle(
                fontSize: compact ? 12 : 13,
                fontWeight: FontWeight.w500,
                color: colors.onSurface,
              ),
            ),
            const Spacer(),
            Text(
              valueText,
              style: TextStyle(
                fontSize: compact ? 12 : 13,
                fontWeight: FontWeight.w600,
                color: barColor,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
        const SizedBox(height: 5),
        ClipRRect(
          borderRadius: BorderRadius.circular(999),
          child: LinearProgressIndicator(
            value: window.disabled ? 0 : frac,
            minHeight: compact ? 5 : 7,
            backgroundColor: colors.onSurface.withValues(alpha: 0.09),
            valueColor: AlwaysStoppedAnimation<Color>(barColor),
          ),
        ),
        if (resetText.isNotEmpty) ...[
          const SizedBox(height: 4),
          Text(
            resetText,
            style: TextStyle(fontSize: 11, color: dsh.textTertiary),
          ),
        ],
      ],
    );
  }
}

String _formatUpdatedAt(DateTime dt) {
  final diff = DateTime.now().difference(dt);
  if (diff.inSeconds < 15) return '刚刚';
  if (diff.inMinutes < 1) return '${diff.inSeconds} 秒前';
  if (diff.inHours < 1) return '${diff.inMinutes} 分钟前';
  return '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';
}

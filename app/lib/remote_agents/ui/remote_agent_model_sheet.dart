// [custom:remote-agents]
// Native DSH-Go-styled glass bottom sheets for selecting remote Codex / Antigravity
// models, reasoning effort levels, operating modes, and permission presets.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../ui/common/app_sheet.dart';
import '../../ui/theme/theme.dart';
import '../remote_agent_models.dart';
import '../remote_agent_state.dart';

/// Opens a glass bottom sheet to choose the active model & reasoning effort.
Future<void> showRemoteModelSheet(BuildContext context, WidgetRef ref) {
  final chat = ref.read(remoteAgentChatProvider);
  if (chat.models.isEmpty && !chat.loadingModels) {
    unawaited(ref.read(remoteAgentChatProvider.notifier).refreshModelsAndModes());
  }
  return showAppSheet<void>(
    context,
    glass: true,
    isScrollControlled: true,
    builder: (ctx) => const _RemoteModelSheetBody(),
  );
}

/// Opens a glass bottom sheet to choose Antigravity operating mode & permission preset.
Future<void> showRemoteModeAndPermissionSheet(BuildContext context, WidgetRef ref) {
  return showAppSheet<void>(
    context,
    glass: true,
    builder: (ctx) => const _RemoteModePermissionSheetBody(),
  );
}

class _RemoteModelSheetBody extends ConsumerStatefulWidget {
  const _RemoteModelSheetBody();

  @override
  ConsumerState<_RemoteModelSheetBody> createState() => _RemoteModelSheetBodyState();
}

class _RemoteModelSheetBodyState extends ConsumerState<_RemoteModelSheetBody> {
  bool _applying = false;

  Future<void> _select(String modelId, {String? effort}) async {
    if (_applying) return;
    setState(() => _applying = true);
    try {
      await ref.read(remoteAgentChatProvider.notifier).selectModel(modelId, reasoningEffort: effort);
    } finally {
      if (mounted) setState(() => _applying = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final backend = ref.watch(remoteAgentBackendProvider);
    final chat = ref.watch(remoteAgentChatProvider);
    final scheme = Theme.of(context).colorScheme;
    final isDark = scheme.brightness == Brightness.dark;
    final selected = chat.selectedModel;

    RemoteModelOption? activeModel;
    if (selected != null) {
      for (final m in chat.models) {
        if (m.id == selected.modelId) {
          activeModel = m;
          break;
        }
      }
    }

    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.78),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(kSheetGutter, 4, 12, 10),
              child: Row(
                children: [
                  Icon(Icons.auto_awesome_rounded, size: 19, color: scheme.primary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '${backend.label} 模型与思考深度',
                      style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
                    ),
                  ),
                  if (_applying || chat.loadingModels)
                    const Padding(
                      padding: EdgeInsets.symmetric(horizontal: 10),
                      child: SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                    )
                  else
                    IconButton(
                      tooltip: '刷新模型列表',
                      iconSize: 19,
                      onPressed: () => ref.read(remoteAgentChatProvider.notifier).refreshModelsAndModes(),
                      icon: const Icon(Icons.refresh_rounded),
                    ),
                ],
              ),
            ),

            // Reasoning effort selector strip for the currently active model
            if (activeModel != null && activeModel.efforts.isNotEmpty) ...[
              Padding(
                padding: const EdgeInsets.fromLTRB(kSheetGutter, 0, kSheetGutter, 6),
                child: Text('思考深度', style: groupTitleStyle(context)),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(kSheetGutter, 0, kSheetGutter, 12),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final eff in activeModel.efforts)
                      _EffortCapsule(
                        label: eff.label,
                        selected: (selected?.reasoningEffort ?? activeModel.defaultEffort) == eff.id,
                        onTap: () => _select(activeModel!.id, effort: eff.id),
                      ),
                  ],
                ),
              ),
            ],

            if (chat.loadingModels && chat.models.isEmpty)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 36),
                child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
              )
            else if (chat.models.isEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(kSheetGutter, 12, kSheetGutter, 28),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      chat.conversation == null
                          ? '请先打开或新建一个对话后再切换模型'
                          : '当前后端暂未返回可切换的模型列表（将使用主机默认设置）',
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 13.5, color: scheme.onSurfaceVariant),
                    ),
                    const SizedBox(height: 12),
                    FilledButton.tonal(
                      onPressed: () => ref.read(remoteAgentChatProvider.notifier).refreshModelsAndModes(),
                      child: const Text('重试加载'),
                    ),
                  ],
                ),
              )
            else
              Flexible(
                child: ListView.separated(
                  shrinkWrap: true,
                  padding: const EdgeInsets.fromLTRB(kSheetGutter, 2, kSheetGutter, 20),
                  itemCount: chat.models.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 8),
                  itemBuilder: (context, index) {
                    final model = chat.models[index];
                    final isCurrent = selected?.modelId == model.id;
                    return Material(
                      color: isCurrent
                          ? scheme.primary.withValues(alpha: isDark ? 0.22 : 0.1)
                          : scheme.surfaceContainerHighest.withValues(alpha: isDark ? 0.35 : 0.5),
                      shape: isCurrent
                          ? AppShape.outlined(scheme.primary.withValues(alpha: 0.55), radius: AppShape.md)
                          : AppShape.card,
                      child: InkWell(
                        borderRadius: AppShape.radiusMd,
                        onTap: () async {
                          await _select(model.id, effort: model.defaultEffort);
                          if (context.mounted && model.efforts.isEmpty) {
                            Navigator.of(context).pop();
                          }
                        },
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                          child: Row(
                            children: [
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(
                                      children: [
                                        Flexible(
                                          child: Text(
                                            model.name,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 14.5,
                                              fontWeight: isCurrent ? FontWeight.w600 : FontWeight.w500,
                                              color: scheme.onSurface,
                                            ),
                                          ),
                                        ),
                                        if (model.isDefault) ...[
                                          const SizedBox(width: 6),
                                          Container(
                                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                                            decoration: BoxDecoration(
                                              color: scheme.primary.withValues(alpha: 0.14),
                                              borderRadius: BorderRadius.circular(999),
                                            ),
                                            child: Text(
                                              '默认',
                                              style: TextStyle(fontSize: 10.5, color: scheme.primary, fontWeight: FontWeight.w600),
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                    if (model.description != null && model.description!.trim().isNotEmpty) ...[
                                      const SizedBox(height: 3),
                                      Text(
                                        model.description!.trim(),
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
                                      ),
                                    ],
                                    if (model.efforts.isNotEmpty) ...[
                                      const SizedBox(height: 4),
                                      Text(
                                        '支持思考深度：${model.efforts.map((e) => e.label).join(' / ')}',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant.withValues(alpha: 0.85)),
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                              const SizedBox(width: 10),
                              Icon(
                                isCurrent ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded,
                                size: 20,
                                color: isCurrent ? scheme.primary : scheme.onSurfaceVariant.withValues(alpha: 0.5),
                              ),
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _EffortCapsule extends StatelessWidget {
  const _EffortCapsule({required this.label, required this.selected, required this.onTap});

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = scheme.brightness == Brightness.dark;
    return Material(
      color: selected
          ? scheme.primary.withValues(alpha: isDark ? 0.3 : 0.14)
          : scheme.surfaceContainerHighest.withValues(alpha: 0.5),
      shape: StadiumBorder(
        side: selected ? BorderSide(color: scheme.primary.withValues(alpha: 0.55), width: 1) : BorderSide.none,
      ),
      child: InkWell(
        customBorder: const StadiumBorder(),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 7),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
              color: selected ? scheme.primary : scheme.onSurfaceVariant,
            ),
          ),
        ),
      ),
    );
  }
}

class _RemoteModePermissionSheetBody extends ConsumerWidget {
  const _RemoteModePermissionSheetBody();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final chat = ref.watch(remoteAgentChatProvider);
    final scheme = Theme.of(context).colorScheme;
    final isDark = scheme.brightness == Brightness.dark;
    final preset = chat.permissionPreset ?? 'workspace-write';

    Widget optionTile({
      required IconData icon,
      required String title,
      required String subtitle,
      required bool selected,
      required VoidCallback onTap,
      Color? accent,
    }) {
      final color = accent ?? scheme.primary;
      return Material(
        color: selected
            ? color.withValues(alpha: isDark ? 0.22 : 0.1)
            : scheme.surfaceContainerHighest.withValues(alpha: isDark ? 0.35 : 0.5),
        shape: selected ? AppShape.outlined(color.withValues(alpha: 0.55), radius: AppShape.md) : AppShape.card,
        child: InkWell(
          borderRadius: AppShape.radiusMd,
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
            child: Row(
              children: [
                Icon(icon, size: 19, color: selected ? color : scheme.onSurfaceVariant),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                          color: scheme.onSurface,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        subtitle,
                        style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
                if (selected) Icon(Icons.check_rounded, size: 19, color: color),
              ],
            ),
          ),
        ),
      );
    }

    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(kSheetGutter, 4, kSheetGutter, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '执行模式与权限',
              style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
            ),
            if (chat.modes.isNotEmpty) ...[
              const SizedBox(height: 14),
              Text('对话模式', style: groupTitleStyle(context)),
              const SizedBox(height: 8),
              for (final mode in chat.modes) ...[
                optionTile(
                  icon: Icons.tune_rounded,
                  title: mode.name,
                  subtitle: mode.description?.trim().isNotEmpty == true ? mode.description!.trim() : mode.id,
                  selected: chat.currentModeId == mode.id,
                  onTap: () {
                    unawaited(ref.read(remoteAgentChatProvider.notifier).selectMode(mode.id));
                    Navigator.of(context).pop();
                  },
                ),
                const SizedBox(height: 8),
              ],
            ],
            const SizedBox(height: 10),
            Text('权限策略', style: groupTitleStyle(context)),
            const SizedBox(height: 8),
            optionTile(
              icon: Icons.shield_outlined,
              title: '工作区读写 (workspace-write)',
              subtitle: '推荐：限制在当前项目目录内读写，危险操作前请求确认',
              selected: preset == 'workspace-write',
              onTap: () {
                unawaited(ref.read(remoteAgentChatProvider.notifier).selectPermission('workspace-write'));
                Navigator.of(context).pop();
              },
            ),
            const SizedBox(height: 8),
            optionTile(
              icon: Icons.bolt_rounded,
              title: '完全权限 (danger-full-access)',
              subtitle: '允许直接执行命令与修改文件，减少中断审批提示',
              selected: preset == 'danger-full-access',
              accent: const Color(0xFFF59E0B),
              onTap: () {
                unawaited(ref.read(remoteAgentChatProvider.notifier).selectPermission('danger-full-access'));
                Navigator.of(context).pop();
              },
            ),
          ],
        ),
      ),
    );
  }
}

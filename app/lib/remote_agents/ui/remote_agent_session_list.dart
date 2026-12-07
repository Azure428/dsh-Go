// [custom:remote-agents]
// Workspace filter chips + conversation list rendered inside SessionsDrawer
// when Codex or Antigravity is selected.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../ui/theme/theme.dart';
import '../remote_agent_models.dart';
import '../remote_agent_state.dart';

class RemoteAgentSessionList extends ConsumerWidget {
  const RemoteAgentSessionList({super.key, required this.onClose});

  final VoidCallback onClose;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final backend = ref.watch(remoteAgentBackendProvider);
    final catalog = ref.watch(remoteAgentCatalogProvider);
    final activeId = ref.watch(remoteAgentChatProvider.select((s) => s.conversation?.id));
    final scheme = Theme.of(context).colorScheme;
    final isDark = scheme.brightness == Brightness.dark;
    final selectFill = scheme.primary.withValues(alpha: isDark ? 0.18 : 0.09);

    Future<void> startNewConversation() async {
      final workspaces = catalog.workspaces;
      String? targetCwd = catalog.selectedWorkspacePath;
      if (targetCwd == null || targetCwd.isEmpty) {
        if (workspaces.isEmpty) {
          if (context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text('当前电脑上还没有可用的 ${backend.label} 工作区目录')),
            );
          }
          return;
        }
        if (workspaces.length == 1) {
          targetCwd = workspaces.first.path;
        } else {
          targetCwd = await _pickWorkspace(context, backend, workspaces);
        }
      }
      if (targetCwd == null || targetCwd.isEmpty) return;
      try {
        final created = await ref.read(remoteAgentCatalogProvider.notifier).createConversation(targetCwd);
        if (created == null) return;
        unawaited(ref.read(remoteAgentChatProvider.notifier).openConversation(created));
        onClose();
      } catch (e) {
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('新建对话失败: $e')));
        }
      }
    }

    final conversations = catalog.filteredConversations;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Workspace chips + actions
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 0, 10, 6),
          child: Row(
            children: [
              Expanded(
                child: SizedBox(
                  height: 32,
                  child: ListView(
                    scrollDirection: Axis.horizontal,
                    children: [
                      _WorkspaceChip(
                        label: '全部 (${catalog.conversations.length})',
                        selected: catalog.selectedWorkspacePath == null,
                        onTap: () => ref.read(remoteAgentCatalogProvider.notifier).selectWorkspace(null),
                      ),
                      for (final ws in catalog.workspaces)
                        Padding(
                          padding: const EdgeInsets.only(left: 6),
                          child: _WorkspaceChip(
                            label: ws.name,
                            selected: catalog.selectedWorkspacePath == ws.path,
                            onTap: () => ref.read(remoteAgentCatalogProvider.notifier).selectWorkspace(ws.path),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 4),
              IconButton(
                tooltip: '刷新',
                visualDensity: VisualDensity.compact,
                iconSize: 18,
                onPressed: catalog.loading ? null : () => ref.read(remoteAgentCatalogProvider.notifier).refresh(),
                icon: const Icon(Icons.refresh_rounded),
              ),
              IconButton(
                tooltip: '新建 ${backend.label} 对话',
                visualDensity: VisualDensity.compact,
                iconSize: 19,
                onPressed: startNewConversation,
                icon: const Icon(Icons.add_comment_outlined),
              ),
            ],
          ),
        ),
        if (catalog.error != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 4, 14, 8),
            child: GlassSurface(
              tier: GlassTier.card,
              padding: const EdgeInsets.all(10),
              child: Row(
                children: [
                  Icon(Icons.error_outline_rounded, size: 16, color: scheme.error),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      catalog.error!,
                      style: TextStyle(fontSize: 12, color: scheme.error),
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
          ),
        Expanded(
          child: catalog.loading && conversations.isEmpty
              ? const Center(child: SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2)))
              : conversations.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          '暂无 ${backend.label} 对话',
                          style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 13.5),
                        ),
                        const SizedBox(height: 10),
                        FilledButton.tonalIcon(
                          onPressed: startNewConversation,
                          icon: const Icon(Icons.add_rounded, size: 18),
                          label: const Text('新建对话'),
                        ),
                      ],
                    ),
                  ),
                )
              : RefreshIndicator(
                  onRefresh: () => ref.read(remoteAgentCatalogProvider.notifier).refresh(),
                  child: ListView.builder(
                    padding: const EdgeInsets.fromLTRB(10, 2, 10, 16),
                    itemCount: conversations.length,
                    itemBuilder: (context, index) {
                      final conv = conversations[index];
                      final isSelected = conv.id == activeId;
                      final wsName = conv.cwd != null && conv.cwd!.isNotEmpty
                          ? remoteWorkspaceBasename(conv.cwd!)
                          : null;
                      return Padding(
                        padding: const EdgeInsets.only(bottom: 2),
                        child: Material(
                          color: isSelected ? selectFill : Colors.transparent,
                          borderRadius: AppShape.radiusMd,
                          child: InkWell(
                            borderRadius: AppShape.radiusMd,
                            onTap: () {
                              unawaited(ref.read(remoteAgentChatProvider.notifier).openConversation(conv));
                              onClose();
                            },
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      if (conv.isRunning) ...[
                                        Container(
                                          width: 7,
                                          height: 7,
                                          margin: const EdgeInsets.only(right: 6),
                                          decoration: const BoxDecoration(
                                            color: Color(0xFF22C55E),
                                            shape: BoxShape.circle,
                                          ),
                                        ),
                                      ],
                                      Expanded(
                                        child: Text(
                                          conv.title,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 14,
                                            fontWeight: isSelected ? FontWeight.w600 : FontWeight.w500,
                                            color: scheme.onSurface,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                  if (wsName != null || conv.updatedAtMs > 0) ...[
                                    const SizedBox(height: 3),
                                    Row(
                                      children: [
                                        if (wsName != null)
                                          Flexible(
                                            child: Text(
                                              wsName,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant),
                                            ),
                                          ),
                                        if (wsName != null && conv.updatedAtMs > 0)
                                          Text(' · ', style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant)),
                                        if (conv.updatedAtMs > 0)
                                          Text(
                                            _formatRelative(conv.updatedAtMs),
                                            style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant),
                                          ),
                                      ],
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
        ),
      ],
    );
  }

  static Future<String?> _pickWorkspace(
    BuildContext context,
    RemoteAgentKind backend,
    List<RemoteAgentWorkspace> workspaces,
  ) {
    return showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 12),
              child: Text(
                '选择 ${backend.label} 工作区',
                style: Theme.of(ctx).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
              ),
            ),
            Flexible(
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: workspaces.length,
                itemBuilder: (ctx, i) {
                  final ws = workspaces[i];
                  return ListTile(
                    leading: const Icon(Icons.folder_outlined),
                    title: Text(ws.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                    subtitle: Text(ws.path, maxLines: 1, overflow: TextOverflow.ellipsis),
                    onTap: () => Navigator.of(ctx).pop(ws.path),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  static String _formatRelative(int epochMs) {
    final diff = DateTime.now().difference(DateTime.fromMillisecondsSinceEpoch(epochMs));
    if (diff.inMinutes < 1) return '刚刚';
    if (diff.inHours < 1) return '${diff.inMinutes}分钟前';
    if (diff.inDays < 1) return '${diff.inHours}小时前';
    if (diff.inDays < 30) return '${diff.inDays}天前';
    final d = DateTime.fromMillisecondsSinceEpoch(epochMs);
    return '${d.month}/${d.day}';
  }
}

class _WorkspaceChip extends StatelessWidget {
  const _WorkspaceChip({required this.label, required this.selected, required this.onTap});

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = scheme.brightness == Brightness.dark;
    return Material(
      color: selected
          ? scheme.primary.withValues(alpha: isDark ? 0.28 : 0.14)
          : scheme.surfaceContainerHighest.withValues(alpha: 0.45),
      borderRadius: BorderRadius.circular(999),
      child: InkWell(
        borderRadius: BorderRadius.circular(999),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
              color: selected ? scheme.primary : scheme.onSurfaceVariant,
            ),
          ),
        ),
      ),
    );
  }
}

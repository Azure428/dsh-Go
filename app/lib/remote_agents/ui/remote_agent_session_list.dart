// [custom:remote-agents]
// Workspace filter chips, Antigravity Desktop/CLI/account switcher, and
// conversation list with long-press actions rendered inside SessionsDrawer.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../ui/common/app_dialog.dart';
import '../../ui/common/app_sheet.dart';
import '../../ui/theme/theme.dart';
import '../remote_agent_models.dart';
import '../remote_agent_state.dart';

class RemoteAgentSessionList extends ConsumerWidget {
  const RemoteAgentSessionList({super.key, required this.onClose});

  final VoidCallback onClose;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final backend = ref.watch(remoteAgentBackendProvider);
    final caps = ref.watch(remoteAgentCapabilitiesProvider);
    final activeAgyBackend = ref.watch(remoteAgentAgyBackendProvider);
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

    Future<void> showConversationMenu(RemoteAgentConversation conv) async {
      await showAppSheet<void>(
        context,
        glass: true,
        builder: (sheetCtx) => SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 2, 12, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        conv.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(sheetCtx).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                      ),
                      if (conv.cwd != null && conv.cwd!.isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(
                          conv.cwd!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant),
                        ),
                      ],
                    ],
                  ),
                ),
                ListTile(
                  leading: const Icon(Icons.edit_outlined, size: 20),
                  title: const Text('重命名对话'),
                  shape: RoundedRectangleBorder(borderRadius: AppShape.radiusMd),
                  onTap: () {
                    Navigator.of(sheetCtx).pop();
                    unawaited(_promptRename(context, ref, conv));
                  },
                ),
                if (conv.kind == RemoteAgentKind.antigravity)
                  ListTile(
                    leading: Icon(conv.pinned ? Icons.push_pin_outlined : Icons.push_pin_rounded, size: 20),
                    title: Text(conv.pinned ? '取消置顶' : '置顶对话'),
                    shape: RoundedRectangleBorder(borderRadius: AppShape.radiusMd),
                    onTap: () async {
                      Navigator.of(sheetCtx).pop();
                      try {
                        await ref.read(remoteAgentCatalogProvider.notifier).togglePinConversation(conv);
                      } catch (e) {
                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('操作失败: $e')));
                        }
                      }
                    },
                  ),
                if (conv.cwd != null && conv.cwd!.isNotEmpty)
                  ListTile(
                    leading: const Icon(Icons.folder_copy_outlined, size: 20),
                    title: const Text('复制工作区路径'),
                    shape: RoundedRectangleBorder(borderRadius: AppShape.radiusMd),
                    onTap: () {
                      Navigator.of(sheetCtx).pop();
                      unawaited(Clipboard.setData(ClipboardData(text: conv.cwd!)));
                      if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('已复制工作区路径')));
                      }
                    },
                  ),
                ListTile(
                  leading: Icon(
                    conv.kind == RemoteAgentKind.codex ? Icons.delete_outline_rounded : Icons.visibility_off_outlined,
                    size: 20,
                    color: scheme.error,
                  ),
                  title: Text(
                    conv.kind == RemoteAgentKind.codex ? '归档 / 删除对话' : '从手机列表隐藏',
                    style: TextStyle(color: scheme.error),
                  ),
                  subtitle: conv.kind == RemoteAgentKind.antigravity
                      ? const Text('仅在手机端隐藏，可在底部恢复', style: TextStyle(fontSize: 11.5))
                      : null,
                  shape: RoundedRectangleBorder(borderRadius: AppShape.radiusMd),
                  onTap: () {
                    Navigator.of(sheetCtx).pop();
                    unawaited(_confirmDeleteOrHide(context, ref, conv));
                  },
                ),
              ],
            ),
          ),
        ),
      );
    }

    final conversations = catalog.filteredConversations;
    final hiddenCount = catalog.hiddenCountInCurrentBackend;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Antigravity Desktop / AGY CLI / multi-account switcher strip
        if (backend == RemoteAgentKind.antigravity && caps.agyBackends.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 0, 10, 6),
            child: Row(
              children: [
                Expanded(
                  child: SizedBox(
                    height: 30,
                    child: ListView(
                      scrollDirection: Axis.horizontal,
                      children: [
                        for (final option in caps.agyBackends)
                          Padding(
                            padding: const EdgeInsets.only(right: 6),
                            child: _SourcePill(
                              label: option.label,
                              selected: option.id == activeAgyBackend,
                              onTap: () => ref.read(remoteAgentAgyBackendProvider.notifier).select(option.id),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                InkWell(
                  borderRadius: BorderRadius.circular(999),
                  onTap: () => _showMultiAccountGuide(context),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.manage_accounts_outlined, size: 15, color: scheme.onSurfaceVariant),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),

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
                        label: '全部 (${catalog.visibleConversations.length})',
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
                icon: catalog.loading && conversations.isNotEmpty
                    ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 1.8))
                    : const Icon(Icons.refresh_rounded),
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
                        if (hiddenCount > 0) ...[
                          const SizedBox(height: 8),
                          TextButton(
                            onPressed: () => ref.read(remoteAgentCatalogProvider.notifier).unhideAllAgyConversations(),
                            child: Text('恢复 $hiddenCount 条已隐藏对话'),
                          ),
                        ],
                      ],
                    ),
                  ),
                )
              : RefreshIndicator(
                  onRefresh: () => ref.read(remoteAgentCatalogProvider.notifier).refresh(),
                  child: ListView.builder(
                    padding: const EdgeInsets.fromLTRB(10, 2, 10, 16),
                    itemCount: conversations.length + (hiddenCount > 0 ? 1 : 0),
                    itemBuilder: (context, index) {
                      if (index >= conversations.length) {
                        return Padding(
                          padding: const EdgeInsets.only(top: 10),
                          child: Center(
                            child: TextButton.icon(
                              onPressed: () =>
                                  ref.read(remoteAgentCatalogProvider.notifier).unhideAllAgyConversations(),
                              icon: const Icon(Icons.visibility_outlined, size: 16),
                              label: Text('恢复 $hiddenCount 条已隐藏对话', style: const TextStyle(fontSize: 12.5)),
                            ),
                          ),
                        );
                      }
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
                            onLongPress: () => unawaited(showConversationMenu(conv)),
                            child: Padding(
                              padding: const EdgeInsets.fromLTRB(10, 9, 4, 9),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Row(
                                          children: [
                                            if (conv.pinned) ...[
                                              Icon(
                                                Icons.push_pin_rounded,
                                                size: 12.5,
                                                color: scheme.primary.withValues(alpha: 0.85),
                                              ),
                                              const SizedBox(width: 4),
                                            ],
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
                                                Text(
                                                  ' · ',
                                                  style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant),
                                                ),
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
                                  IconButton(
                                    tooltip: '更多操作',
                                    visualDensity: VisualDensity.compact,
                                    iconSize: 16,
                                    color: scheme.onSurfaceVariant.withValues(alpha: 0.6),
                                    onPressed: () => unawaited(showConversationMenu(conv)),
                                    icon: const Icon(Icons.more_vert_rounded),
                                  ),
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

  static Future<void> _promptRename(BuildContext context, WidgetRef ref, RemoteAgentConversation conv) async {
    final controller = TextEditingController(text: conv.title);
    final result = await showAppDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('重命名对话'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLength: 120,
          decoration: const InputDecoration(hintText: '输入新标题'),
          onSubmitted: (v) => Navigator.of(ctx).pop(v),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.of(ctx).pop(controller.text), child: const Text('保存')),
        ],
      ),
    );
    controller.dispose();
    final trimmed = result?.trim();
    if (trimmed == null || trimmed.isEmpty || trimmed == conv.title) return;
    try {
      await ref.read(remoteAgentCatalogProvider.notifier).renameConversation(conv, trimmed);
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('重命名失败: $e')));
      }
    }
  }

  static Future<void> _confirmDeleteOrHide(BuildContext context, WidgetRef ref, RemoteAgentConversation conv) async {
    final isCodex = conv.kind == RemoteAgentKind.codex;
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(isCodex ? '归档 / 删除对话？' : '从手机列表隐藏？'),
        content: Text(
          isCodex
              ? '将归档 Codex 对话「${conv.title}」，归档后会从活跃列表移除。'
              : 'Antigravity 协议暂不支持远程硬删除；此操作会在手机端隐藏「${conv.title}」，随时可在列表底部恢复。',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('取消')),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(isCodex ? '确认归档' : '隐藏'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await ref.read(remoteAgentCatalogProvider.notifier).deleteOrHideConversation(conv);
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('操作失败: $e')));
      }
    }
  }

  static Future<void> _showMultiAccountGuide(BuildContext context) {
    return showAppSheet<void>(
      context,
      glass: true,
      builder: (ctx) => SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(kSheetGutter, 6, kSheetGutter, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Antigravity 桌面端 / CLI / 多账号切换',
                style: Theme.of(ctx).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 8),
              Text(
                '「桌面端」对应电脑上 Antigravity Desktop 的聊天记录（--app-data-dir antigravity），「AGY CLI」对应本地 agy 命令行记录。',
                style: TextStyle(fontSize: 13, color: Theme.of(ctx).colorScheme.onSurfaceVariant, height: 1.45),
              ),
              const SizedBox(height: 10),
              Text(
                '如需新增第 2 个 Antigravity 账号，只需在电脑上先用 agy --app-data-dir antigravity-acc2 登录，然后在 ~/.dsh/profiles/desktop/cordis.patch.yml 的 acp.backends 下添加 agy-acc2 项并重启电脑端 DeepSeek Harness，手机端顶部会自动出现新的账号切换胶囊。',
                style: TextStyle(fontSize: 12.5, color: Theme.of(ctx).colorScheme.onSurfaceVariant, height: 1.5),
              ),
            ],
          ),
        ),
      ),
    );
  }

  static Future<String?> _pickWorkspace(
    BuildContext context,
    RemoteAgentKind backend,
    List<RemoteAgentWorkspace> workspaces,
  ) {
    return showAppSheet<String>(
      context,
      glass: true,
      builder: (ctx) => SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(kSheetGutter, 4, kSheetGutter, 12),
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

class _SourcePill extends StatelessWidget {
  const _SourcePill({required this.label, required this.selected, required this.onTap});

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = scheme.brightness == Brightness.dark;
    const accent = Color(0xFF8B5CF6);
    return Material(
      color: selected
          ? accent.withValues(alpha: isDark ? 0.3 : 0.14)
          : scheme.surfaceContainerHighest.withValues(alpha: 0.42),
      shape: StadiumBorder(
        side: selected ? BorderSide(color: accent.withValues(alpha: 0.5), width: 0.8) : BorderSide.none,
      ),
      child: InkWell(
        customBorder: const StadiumBorder(),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                label == '桌面端' ? Icons.desktop_windows_rounded : Icons.terminal_rounded,
                size: 13,
                color: selected ? (isDark ? Colors.white : accent) : scheme.onSurfaceVariant,
              ),
              const SizedBox(width: 4),
              Text(
                label,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  color: selected ? (isDark ? Colors.white : accent) : scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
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

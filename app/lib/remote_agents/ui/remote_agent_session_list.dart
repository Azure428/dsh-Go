// [custom:remote-agents]
// DSH-aligned drawer controls (WorkspaceSwitcher + DrawerViewButton +
// CapsuleChoiceChip status filter bar) and conversation list rendered inside
// SessionsDrawer for Codex, Antigravity, and Local PRoot Codex.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../../state/connection_state.dart' show activeConnectionProvider;
import '../../state/session_attention_state.dart' show PendingKind;
import '../../state/session_search.dart' show sessionSearchProvider;
import '../../ui/common/app_dialog.dart';
import '../../ui/common/app_sheet.dart';
import '../../ui/common/capsule_chip.dart';
import '../../ui/common/empty_view.dart';
import '../../ui/common/list_page_row.dart';
import '../../ui/common/row_marks.dart';
import '../../ui/common/sheet_title_bar.dart';
import '../../ui/shell/drawer/drawer_filter_bar.dart' show DrawerViewButton;
import '../../ui/shell/drawer/session_tile.dart' show DrawerEyebrow, SessionTile;
import '../../ui/theme/app_icons.dart';
import '../../ui/theme/theme.dart';
import '../../ui/workspace/directory_picker.dart' show showDirectoryPicker;
import '../remote_agent_models.dart';
import '../remote_agent_state.dart';
import 'local_codex_setup_sheet.dart';
import 'remote_agent_chat_widgets.dart' show RemoteSkeletonList;

/// Exact visual counterpart to DSH's `WorkspaceSwitcher` + `DrawerViewButton`
/// + `DrawerFilterBar` rows in `SessionsDrawer`, sitting above `ScrollEdgeFade`
/// so switching between `DSH`, `Codex`, and `Antigravity` has zero layout jump.
class RemoteAgentDrawerControls extends ConsumerWidget {
  const RemoteAgentDrawerControls({super.key, required this.onClose});

  final VoidCallback onClose;

  static const _switcherHeight = 36.0;
  static const _filterGap = 8.0;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final backend = ref.watch(remoteAgentBackendProvider);
    final caps = ref.watch(remoteAgentCapabilitiesProvider);
    final activeAgyBackend = ref.watch(remoteAgentAgyBackendProvider);
    final catalog = ref.watch(remoteAgentCatalogProvider);
    final filter = ref.watch(remoteDrawerFilterProvider);
    final unreadIds = ref.watch(remoteUnreadIdsProvider);
    final activeConvId = ref.watch(remoteAgentChatProvider.select((s) => s.conversation?.id));
    final activeRunning = ref.watch(remoteAgentChatProvider.select((s) => s.streaming));
    final hasPendingPermission = ref.watch(remoteAgentChatProvider.select((s) => s.pendingApprovals.isNotEmpty));
    final bgTasks = ref.watch(remoteBackgroundTasksProvider);
    final isLocalCodex = ref.watch(isLocalCodexModeProvider);
    final connected = ref.watch(remoteAgentRpcProvider) != null;

    final theme = Theme.of(context);
    final tertiary = DshColors.of(context).textTertiary;

    // Resolve current workspace label (matches DSH WorkspaceSwitcher: "全部对话" or project name).
    RemoteAgentWorkspace? selectedWorkspace;
    if (catalog.selectedWorkspacePath != null) {
      for (final ws in catalog.workspaces) {
        if (ws.path == catalog.selectedWorkspacePath) {
          selectedWorkspace = ws;
          break;
        }
      }
    }
    AcpBackendOption? activeAgyOption;
    if (backend == RemoteAgentKind.antigravity && caps.agyBackends.length > 1) {
      for (final o in caps.agyBackends) {
        if (o.id == activeAgyBackend) {
          activeAgyOption = o;
          break;
        }
      }
    }
    final switcherLabel = selectedWorkspace != null
        ? selectedWorkspace.name
        : (activeAgyOption != null && activeAgyOption.id != caps.defaultAgyBackendId
              ? '全部对话 · ${activeAgyOption.label}'
              : '全部对话');

    final scoped = catalog.filteredConversations;
    final scopedIds = {for (final c in scoped) c.id};
    final bgById = <String, RemoteBackgroundTask>{
      for (final t in bgTasks)
        if (t.conversation.kind == backend) t.conversation.id: t,
    };
    final runningCount = scoped
        .where((c) => c.isRunning || (c.id == activeConvId && activeRunning) || bgById.containsKey(c.id))
        .length;
    final pendingIds = <String>{
      if (hasPendingPermission && activeConvId != null && scopedIds.contains(activeConvId)) activeConvId,
      for (final t in bgById.values)
        if (t.needsApproval && scopedIds.contains(t.conversation.id)) t.conversation.id,
    };
    final pendingCount = pendingIds.length;
    final unreadCount = unreadIds.where(scopedIds.contains).length;

    String filterLabel(RemoteDrawerFilter f) => switch (f) {
      RemoteDrawerFilter.running when runningCount > 0 => '${f.label} $runningCount',
      RemoteDrawerFilter.pending when pendingCount > 0 => '${f.label} $pendingCount',
      RemoteDrawerFilter.unread when unreadCount > 0 => '${f.label} $unreadCount',
      _ => f.label,
    };

    final showFilters = connected && (scoped.isNotEmpty || filter != RemoteDrawerFilter.all);

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Row 1: exact DSH WorkspaceSwitcher + DrawerViewButton (···)
        Row(
          children: [
            Expanded(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(10, 0, 10, 0),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: InkWell(
                    onTap: () => _showWorkspaceSheet(context, ref),
                    customBorder: Squircle.border(AppShape.md),
                    child: SizedBox(
                      height: _switcherHeight,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              selectedWorkspace == null ? AppIcons.conversations : AppIcons.workspace,
                              size: 18,
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                            const SizedBox(width: 8),
                            Flexible(
                              child: Text(
                                switcherLabel,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.titleSmall,
                              ),
                            ),
                            const SizedBox(width: 2),
                            Icon(AppIcons.expand, size: 18, color: tertiary),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(right: 10),
              child: DrawerViewButton(
                onTap: () => _showListOptionsSheet(
                  context,
                  ref,
                  isLocalCodex: isLocalCodex,
                  onClose: onClose,
                ),
              ),
            ),
          ],
        ),
        // Row 2: exact DSH DrawerFilterBar (CapsuleChoiceChip: 全部 / 运行中 / 待确认 / 未读)
        if (showFilters)
          Theme(
            data: theme.copyWith(canvasColor: Colors.transparent),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(10, 2, 10, 4),
              child: Row(
                children: [
                  for (final (i, f) in RemoteDrawerFilter.values.indexed) ...[
                    if (i > 0) const SizedBox(width: _filterGap),
                    CapsuleChoiceChip(
                      label: filterLabel(f),
                      selected: f == filter,
                      onSelected: () {
                        ref.read(remoteDrawerFilterProvider.notifier).set(f);
                      },
                    ),
                  ],
                ],
              ),
            ),
          ),
      ],
    );
  }

  /// Launches native DSH's host folder browser (`showDirectoryPicker`, with manual path
  /// fallback when no `DshClient` is active), persists the chosen workspace for the active
  /// Codex / Antigravity backend, and selects it immediately.
  static Future<RemoteAgentWorkspace?> addWorkspaceFlow(BuildContext context) async {
    final container = ProviderScope.containerOf(context, listen: false);
    final l10n = context.l10n;
    final hasDshClient = container.read(activeConnectionProvider).value != null;
    String? pickedPath;
    if (hasDshClient) {
      pickedPath = await showDirectoryPicker(
        context,
        title: l10n.remoteWorkspaceAdd,
        confirmLabel: l10n.commonAdd,
      );
    } else {
      final controller = TextEditingController();
      pickedPath = await showAppDialog<String>(
        context: context,
        builder: (dialogCtx) => AlertDialog(
          title: Text(l10n.remoteWorkspaceAdd),
          content: TextField(
            controller: controller,
            autofocus: true,
            decoration: const InputDecoration(hintText: '输入工作区目录路径（如 /workspace/project）'),
            onSubmitted: (v) => Navigator.of(dialogCtx).pop(v.trim()),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.of(dialogCtx).pop(), child: Text(l10n.commonCancel)),
            FilledButton(
              onPressed: () => Navigator.of(dialogCtx).pop(controller.text.trim()),
              child: Text(l10n.commonAdd),
            ),
          ],
        ),
      );
      controller.dispose();
    }
    if (pickedPath == null || pickedPath.trim().isEmpty) return null;
    final added = await container.read(remoteAgentCatalogProvider.notifier).addWorkspace(pickedPath, select: true);
    if (added != null && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已添加工作区「${added.name}」')),
      );
    }
    return added;
  }

  static Future<void> _showWorkspaceSheet(BuildContext context, WidgetRef ref) async {
    final container = ProviderScope.containerOf(context, listen: false);
    final backend = ref.read(remoteAgentBackendProvider);
    final caps = ref.read(remoteAgentCapabilitiesProvider);
    final activeAgyBackend = ref.read(remoteAgentAgyBackendProvider);
    final catalog = ref.read(remoteAgentCatalogProvider);
    final catalogNotifier = ref.read(remoteAgentCatalogProvider.notifier);
    final visible = catalog.visibleConversations;
    final l10n = context.l10n;

    final counts = <String, int>{};
    for (final conv in visible) {
      final cwd = conv.cwd;
      if (cwd != null && cwd.isNotEmpty) {
        counts[cwd] = (counts[cwd] ?? 0) + 1;
      }
    }

    const margin = EdgeInsets.fromLTRB(SheetTitleBar.inset, 0, SheetTitleBar.inset, 12);
    const addAction = '__add_workspace__';
    const removePrefix = '__remove_workspace__:';

    final action = await showAppSheet<String>(
      context,
      isScrollControlled: true,
      builder: (sheetCtx) => SafeArea(
        top: false,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(sheetCtx).height * 0.8),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SheetTitleBar(l10n.remoteWorkspace),
                SheetGroup(
                  margin: margin,
                  children: [
                    ListPageRow(
                      icon: AppIcons.conversations,
                      title: l10n.remoteWorkspaceAllChats,
                      meta: visible.isEmpty ? null : '${visible.length}',
                      trailing: RowCheck(visible: catalog.selectedWorkspacePath == null),
                      onTap: () {
                        container.read(remoteAgentCatalogProvider.notifier).selectWorkspace(null);
                        Navigator.of(sheetCtx).pop();
                      },
                    ),
                  ],
                ),
                if (catalog.workspaces.isNotEmpty)
                  SheetGroup(
                    title: '项目目录',
                    margin: margin,
                    children: [
                      for (final ws in catalog.workspaces)
                        GestureDetector(
                          onLongPress: catalogNotifier.isCustomWorkspace(ws.path)
                              ? () => Navigator.of(sheetCtx).pop('$removePrefix${ws.path}')
                              : null,
                          child: ListPageRow(
                            icon: AppIcons.workspace,
                            title: ws.name,
                            subtitle: ws.path,
                            meta: (counts[ws.path] ?? 0) == 0 ? null : '${counts[ws.path]}',
                            trailing: RowCheck(visible: catalog.selectedWorkspacePath == ws.path),
                            onTap: () {
                              container.read(remoteAgentCatalogProvider.notifier).selectWorkspace(ws.path);
                              Navigator.of(sheetCtx).pop();
                            },
                          ),
                        ),
                    ],
                  ),
                SheetGroup(
                  margin: margin,
                  children: [
                    ListPageRow(
                      icon: AppIcons.newFolder,
                      title: l10n.remoteWorkspaceAdd,
                      chevron: false,
                      onTap: () => Navigator.of(sheetCtx).pop(addAction),
                    ),
                  ],
                ),
                if (backend == RemoteAgentKind.antigravity && caps.agyBackends.isNotEmpty)
                  SheetGroup(
                    title: 'Antigravity 来源 / 账号',
                    margin: margin,
                    children: [
                      for (final option in caps.agyBackends)
                        ListPageRow(
                          icon: option.label == '桌面端' ? Icons.desktop_windows_outlined : Icons.terminal_rounded,
                          title: option.label,
                          subtitle: option.id,
                          trailing: RowCheck(visible: option.id == activeAgyBackend),
                          onTap: () {
                            container.read(remoteAgentAgyBackendProvider.notifier).select(option.id);
                            Navigator.of(sheetCtx).pop();
                          },
                        ),
                      ListPageRow(
                        icon: Icons.manage_accounts_outlined,
                        title: '多账号配置说明',
                        chevron: true,
                        onTap: () {
                          Navigator.of(sheetCtx).pop();
                          unawaited(RemoteAgentSessionList.showMultiAccountGuide(context));
                        },
                      ),
                    ],
                  ),
                const SizedBox(height: 4),
              ],
            ),
          ),
        ),
      ),
    );
    if (!context.mounted || action == null) return;
    if (action == addAction) {
      await addWorkspaceFlow(context);
      return;
    }
    if (action.startsWith(removePrefix)) {
      final path = action.substring(removePrefix.length);
      final ok = await showAppDialog<bool>(
        context: context,
        builder: (dialogCtx) => AlertDialog(
          title: const Text('移除工作区'),
          content: Text('确认从列表移除「${remoteWorkspaceBasename(path)}」吗？（不会删除电脑上的文件夹）'),
          actions: [
            TextButton(onPressed: () => Navigator.of(dialogCtx).pop(false), child: Text(l10n.commonCancel)),
            FilledButton(
              onPressed: () => Navigator.of(dialogCtx).pop(true),
              child: const Text('移除'),
            ),
          ],
        ),
      );
      if (ok == true) {
        await container.read(remoteAgentCatalogProvider.notifier).removeCustomWorkspace(path);
      }
    }
  }

  static Future<void> _showListOptionsSheet(
    BuildContext context,
    WidgetRef ref, {
    required bool isLocalCodex,
    required VoidCallback onClose,
  }) {
    final catalog = ref.read(remoteAgentCatalogProvider);
    final hiddenCount = catalog.hiddenCountInCurrentBackend;
    const margin = EdgeInsets.fromLTRB(SheetTitleBar.inset, 0, SheetTitleBar.inset, 12);

    return showAppSheet<void>(
      context,
      builder: (sheetCtx) => SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const SheetTitleBar('对话列表'),
            SheetGroup(
              margin: margin,
              children: [
                ListPageRow(
                  icon: Icons.edit_outlined,
                  title: '新对话',
                  chevron: false,
                  onTap: () {
                    Navigator.of(sheetCtx).pop();
                    ref.read(remoteAgentChatProvider.notifier).startNewChat();
                    onClose();
                  },
                ),
                ListPageRow(
                  icon: Icons.refresh_rounded,
                  title: isLocalCodex ? '刷新本机对话列表' : '刷新远程连接与对话列表',
                  chevron: false,
                  onTap: () {
                    Navigator.of(sheetCtx).pop();
                    unawaited(reconnectRemoteHost(ref));
                  },
                ),
                if (isLocalCodex)
                  ListPageRow(
                    icon: Icons.terminal_rounded,
                    title: '本机 Codex 运行时与登录管理',
                    chevron: true,
                    onTap: () {
                      Navigator.of(sheetCtx).pop();
                      unawaited(showLocalCodexSetupSheet(context, ref));
                    },
                  )
                else
                  ListPageRow(
                    icon: Icons.sync_rounded,
                    title: '强制重连远程主机',
                    chevron: false,
                    onTap: () {
                      Navigator.of(sheetCtx).pop();
                      unawaited(reconnectRemoteHost(ref, forceReconnect: true));
                    },
                  ),
                if (hiddenCount > 0)
                  ListPageRow(
                    icon: Icons.visibility_outlined,
                    title: '恢复 $hiddenCount 条已隐藏对话',
                    chevron: false,
                    onTap: () {
                      Navigator.of(sheetCtx).pop();
                      ref.read(remoteAgentCatalogProvider.notifier).unhideAllAgyConversations();
                    },
                  ),
              ],
            ),
            const SizedBox(height: 4),
          ],
        ),
      ),
    );
  }
}

class RemoteAgentSessionList extends ConsumerWidget {
  const RemoteAgentSessionList({super.key, required this.onClose});

  final VoidCallback onClose;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final backend = ref.watch(remoteAgentBackendProvider);
    final catalog = ref.watch(remoteAgentCatalogProvider);
    final filter = ref.watch(remoteDrawerFilterProvider);
    final unreadIds = ref.watch(remoteUnreadIdsProvider);
    final activeId = ref.watch(remoteAgentChatProvider.select((s) => s.conversation?.id));
    final activeRunning = ref.watch(remoteAgentChatProvider.select((s) => s.streaming));
    final activePending = ref.watch(remoteAgentChatProvider.select((s) => s.pendingApprovals.isNotEmpty));
    final bgTasks = ref.watch(remoteBackgroundTasksProvider);
    final bgById = <String, RemoteBackgroundTask>{
      for (final t in bgTasks)
        if (t.conversation.kind == backend) t.conversation.id: t,
    };
    final connected = ref.watch(remoteAgentRpcProvider) != null;
    final isLocalCodex = ref.watch(isLocalCodexModeProvider);
    final searchQuery = ref.watch(sessionSearchProvider.select((s) => s.text.trim().toLowerCase()));
    final scheme = Theme.of(context).colorScheme;

    void startNewConversation() {
      ref.read(remoteAgentChatProvider.notifier).startNewChat();
      onClose();
    }

    Future<void> showConversationMenu(RemoteAgentConversation conv) async {
      Feel.press();
      await showAppSheet<void>(
        context,
        isScrollControlled: true,
        builder: (sheetCtx) => SafeArea(
          top: false,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(sheetCtx).height * 0.8),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SheetHeader(conv.title),
                  SheetGroup(
                    children: [
                      if (conv.kind == RemoteAgentKind.antigravity)
                        ListTile(
                          leading: Icon(conv.pinned ? AppIcons.pinActive : AppIcons.pin),
                          title: Text(conv.pinned ? '取消置顶' : '置顶'),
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
                      ListTile(
                        leading: const Icon(AppIcons.rename),
                        title: const Text('重命名'),
                        onTap: () {
                          Navigator.of(sheetCtx).pop();
                          unawaited(_promptRename(context, ref, conv));
                        },
                      ),
                      if (conv.cwd != null && conv.cwd!.isNotEmpty)
                        ListTile(
                          leading: const Icon(AppIcons.copy),
                          title: const Text('复制工作区路径'),
                          subtitle: Text(conv.cwd!, maxLines: 1, overflow: TextOverflow.ellipsis),
                          onTap: () {
                            Feel.tick();
                            Navigator.of(sheetCtx).pop();
                            unawaited(Clipboard.setData(ClipboardData(text: conv.cwd!)));
                            if (context.mounted) {
                              ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('已复制工作区路径')));
                            }
                          },
                        ),
                      ListTile(
                        leading: Icon(
                          conv.kind == RemoteAgentKind.codex ? AppIcons.archive : Icons.visibility_off_outlined,
                          color: scheme.error,
                        ),
                        title: Text(
                          conv.kind == RemoteAgentKind.codex ? '归档 / 删除' : '从手机列表隐藏',
                          style: TextStyle(color: scheme.error),
                        ),
                        subtitle: conv.kind == RemoteAgentKind.antigravity
                            ? const Text('仅在手机端隐藏，可在右上角菜单恢复')
                            : null,
                        onTap: () {
                          Navigator.of(sheetCtx).pop();
                          unawaited(_confirmDeleteOrHide(context, ref, conv));
                        },
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                ],
              ),
            ),
          ),
        ),
      );
    }

    bool isRunningConv(RemoteAgentConversation c) =>
        c.isRunning || (c.id == activeId && activeRunning) || bgById.containsKey(c.id);
    PendingKind? pendingKindFor(RemoteAgentConversation c) =>
        ((c.id == activeId && activePending) || (bgById[c.id]?.needsApproval ?? false)) ? PendingKind.approval : null;

    var conversations = catalog.filteredConversations;
    if (searchQuery.isNotEmpty) {
      conversations = conversations.where((c) {
        final t = c.title.toLowerCase();
        final p = (c.preview ?? '').toLowerCase();
        final cwd = (c.cwd ?? '').toLowerCase();
        return t.contains(searchQuery) || p.contains(searchQuery) || cwd.contains(searchQuery);
      }).toList();
    } else if (filter != RemoteDrawerFilter.all) {
      conversations = conversations.where((c) {
        return switch (filter) {
          RemoteDrawerFilter.all => true,
          RemoteDrawerFilter.running => isRunningConv(c),
          RemoteDrawerFilter.pending => pendingKindFor(c) != null,
          RemoteDrawerFilter.unread => unreadIds.contains(c.id),
        };
      }).toList();
    }
    final hiddenCount = catalog.hiddenCountInCurrentBackend;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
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
          child: !connected && conversations.isEmpty
              ? (isLocalCodex
                    ? const Center(
                        child: SingleChildScrollView(
                          padding: EdgeInsets.all(14),
                          child: LocalCodexSetupCard(compact: true),
                        ),
                      )
                    : _RemoteDrawerCentered(
                        child: EmptyView(
                          compact: true,
                          icon: AppIcons.disconnected,
                          title: '远程主机连接已断开',
                          message: '点击下方按钮重新连接并刷新对话列表',
                          actionLabel: '重新连接',
                          onAction: () {
                            unawaited(reconnectRemoteHost(ref));
                          },
                        ),
                      ))
              : catalog.loading && conversations.isEmpty
              ? const RemoteSkeletonList()
              : conversations.isEmpty
              ? _RemoteDrawerCentered(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      EmptyView(
                        compact: true,
                        icon: filter != RemoteDrawerFilter.all ? AppIcons.search : AppIcons.chat,
                        title: searchQuery.isNotEmpty
                            ? '没有匹配「$searchQuery」的对话'
                            : filter != RemoteDrawerFilter.all
                            ? '暂无「${filter.label}」对话'
                            : '还没有 ${isLocalCodex ? "本机 Codex" : backend.label} 对话',
                        message: filter != RemoteDrawerFilter.all ? null : '点击右上角「新对话」或直接发送消息开始',
                        actionLabel: filter != RemoteDrawerFilter.all ? '查看全部对话' : '新建对话',
                        onAction: () {
                          if (filter != RemoteDrawerFilter.all) {
                            ref.read(remoteDrawerFilterProvider.notifier).set(RemoteDrawerFilter.all);
                          } else {
                            startNewConversation();
                          }
                        },
                      ),
                      if (hiddenCount > 0) ...[
                        const SizedBox(height: 6),
                        TextButton(
                          onPressed: () {
                            ref.read(remoteAgentCatalogProvider.notifier).unhideAllAgyConversations();
                          },
                          child: Text('恢复 $hiddenCount 条已隐藏对话'),
                        ),
                      ],
                    ],
                  ),
                )
              : RefreshIndicator(
                  onRefresh: () => reconnectRemoteHost(ref),
                  child: () {
                    final rows = <Widget>[];
                    if (searchQuery.isNotEmpty || filter != RemoteDrawerFilter.all) {
                      for (final conv in conversations) {
                        rows.add(
                          SessionTile(
                            key: ValueKey('remote-session-${conv.kind.name}-${conv.id}'),
                            title: conv.title,
                            running: isRunningConv(conv),
                            current: conv.id == activeId,
                            pending: pendingKindFor(conv),
                            unread: unreadIds.contains(conv.id),
                            pinned: conv.pinned,
                            onTap: () {
                              unawaited(ref.read(remoteAgentChatProvider.notifier).openConversation(conv));
                              onClose();
                            },
                            onLongPress: () => unawaited(showConversationMenu(conv)),
                          ),
                        );
                      }
                    } else {
                      final sections = groupRemoteConversationsByDay(conversations);
                      for (final section in sections) {
                        rows.add(DrawerEyebrow(section.label, key: ValueKey('remote-eyebrow-${section.label}')));
                        for (final conv in section.items) {
                          rows.add(
                            SessionTile(
                              key: ValueKey('remote-session-${conv.kind.name}-${conv.id}'),
                              title: conv.title,
                              running: isRunningConv(conv),
                              current: conv.id == activeId,
                              pending: pendingKindFor(conv),
                              unread: unreadIds.contains(conv.id),
                              pinned: section.label != '置顶' && conv.pinned,
                              onTap: () {
                                unawaited(ref.read(remoteAgentChatProvider.notifier).openConversation(conv));
                                onClose();
                              },
                              onLongPress: () => unawaited(showConversationMenu(conv)),
                            ),
                          );
                        }
                      }
                    }
                    if (hiddenCount > 0) {
                      rows.add(
                        Padding(
                          padding: const EdgeInsets.only(top: 10),
                          child: Center(
                            child: TextButton.icon(
                              onPressed: () =>
                                  ref.read(remoteAgentCatalogProvider.notifier).unhideAllAgyConversations(),
                              icon: const Icon(Icons.visibility_outlined, size: 16),
                              label: Text('恢复 $hiddenCount 条已隐藏对话', style: const TextStyle(fontSize: 12.5)),
                            ),
                          ),
                        ),
                      );
                    }
                    return ListView.builder(
                      padding: const EdgeInsets.fromLTRB(10, 4, 10, 16),
                      itemCount: rows.length,
                      itemBuilder: (context, index) => rows[index],
                    );
                  }(),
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
              : 'Antigravity 协议暂不支持远程硬删除；此操作会在手机端隐藏「${conv.title}」，随时可在列表菜单恢复。',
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
    Feel.thud();
    try {
      await ref.read(remoteAgentCatalogProvider.notifier).deleteOrHideConversation(conv);
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('操作失败: $e')));
      }
    }
  }

  static Future<void> showMultiAccountGuide(BuildContext context) {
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
                '如需新增第 2 个 Antigravity 账号，只需在电脑上先用 agy --app-data-dir antigravity-acc2 登录，然后在 ~/.dsh/profiles/desktop/cordis.patch.yml 的 acp.backends 下添加 agy-acc2 项并重启电脑端 DeepSeek Harness，手机端工作区面板里会自动出现新的账号切换项。',
                style: TextStyle(fontSize: 12.5, color: Theme.of(ctx).colorScheme.onSurfaceVariant, height: 1.5),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Keeps drawer empty views in the upper third of the list area (1:1 mirror of `SessionsDrawer._Centered`).
class _RemoteDrawerCentered extends StatelessWidget {
  const _RemoteDrawerCentered({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: constraints.maxHeight),
          child: Align(
            alignment: const Alignment(0, -0.4),
            child: Padding(padding: const EdgeInsets.symmetric(vertical: 24), child: child),
          ),
        ),
      ),
    );
  }
}

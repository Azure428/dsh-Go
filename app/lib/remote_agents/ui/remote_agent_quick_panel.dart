// [custom:remote-agents]
// Right-edge slide-out QuickPanel adapted specifically for Codex and Antigravity
// sessions, matching native DSH's SlidingGlass + SegmentedPill + Overview/Files layout.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../remote/link_status.dart' show HostLinkPhase;
import '../../state/connection_state.dart';
import '../../state/hosts_state.dart' show HostKind, activeHostProvider;
import '../../state/quick_panel_state.dart';
import '../../ui/common/app_dialog.dart';
import '../../ui/common/empty_view.dart';
import '../../ui/common/fluid_bits.dart';
import '../../ui/common/segmented_pill.dart';
import '../../ui/common/status_dot.dart';
import '../../ui/files/file_glyph.dart';
import '../../ui/remote/host_status.dart' show watchHostStatus;
import '../../ui/remote/network_details_sheet.dart' show showRemoteNetworkDetails;
import '../../ui/shell/drawer/drawer_destination.dart';
import '../../ui/shell/quick_panel.dart' show DrawerDestinationLook;
import '../../ui/theme/app_icons.dart';
import '../../ui/theme/theme.dart';
import '../local_codex_bridge.dart';
import '../remote_agent_models.dart';
import '../remote_agent_state.dart';
import 'local_codex_setup_sheet.dart';
import 'remote_agent_file_viewer.dart';
import 'remote_agent_model_sheet.dart';
import 'remote_agent_pet.dart';
import 'remote_agent_quota_sheet.dart';

class RemoteAgentQuickPanel extends ConsumerStatefulWidget {
  const RemoteAgentQuickPanel({
    super.key,
    required this.motion,
    required this.onOpen,
    this.onClose,
  });

  final Animation<double> motion;
  final ValueChanged<DrawerDestination> onOpen;
  final VoidCallback? onClose;

  static const _radius = BorderRadius.only(
    topLeft: Radius.circular(AppShape.xl),
    bottomLeft: Radius.circular(AppShape.xl),
  );

  @override
  ConsumerState<RemoteAgentQuickPanel> createState() => _RemoteAgentQuickPanelState();
}

class _RemoteAgentQuickPanelState extends ConsumerState<RemoteAgentQuickPanel> {
  String _section = 'info';

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colors = Theme.of(context).colorScheme;
    final destinations = ref.watch(quickPanelProvider.select((p) => p.items));
    final connected = ref.watch(remoteAgentRpcProvider) != null;

    final content = Material(
      type: MaterialType.transparency,
      child: SafeArea(
        left: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
              child: Row(
                children: [
                  Expanded(
                    child: SegmentedPill<String>(
                      segments: const [
                        PillSegment('info', '信息'),
                        PillSegment('files', '文件'),
                      ],
                      selected: _section,
                      onChanged: (v) => setState(() => _section = v),
                    ),
                  ),
                  const SizedBox(width: 4),
                  IconButton(
                    tooltip: connected ? '刷新远程数据（长按强制重连）' : '重连主机',
                    icon: Icon(
                      connected ? Icons.refresh_rounded : Icons.sync_problem_rounded,
                      size: 20,
                      color: connected ? colors.onSurfaceVariant : colors.error,
                    ),
                    onPressed: () {
                      unawaited(reconnectRemoteHost(ref));
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(content: Text(connected ? '正在刷新主机数据与额度…' : '正在重新连接主机…')),
                      );
                    },
                  ),
                ],
              ),
            ),
            Expanded(
              child: PrimaryScrollController.none(
                child: AnimatedSwitcher(
                  duration: AppMotion.of(context, AppMotion.quick),
                  child: _section == 'info'
                      ? _RemoteInfoPane(key: const ValueKey('remote-info'), onClose: widget.onClose)
                      : _RemoteFilesPane(key: const ValueKey('remote-files')),
                ),
              ),
            ),
            if (destinations.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 4, 8, 8),
                child: Wrap(
                  alignment: WrapAlignment.spaceEvenly,
                  children: [
                    for (final destination in destinations)
                      IconButton(
                        key: ValueKey('remote-quick-panel-${destination.name}'),
                        tooltip: destination.label(l10n),
                        icon: Icon(destination.icon, size: 20, color: colors.onSurfaceVariant),
                        onPressed: () => widget.onOpen(destination),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );

    return SlidingGlass(
      motion: widget.motion,
      tier: GlassTier.sheet,
      borderRadius: RemoteAgentQuickPanel._radius,
      child: content,
    );
  }
}

class _RemoteInfoPane extends ConsumerStatefulWidget {
  const _RemoteInfoPane({super.key, this.onClose});

  final VoidCallback? onClose;

  @override
  ConsumerState<_RemoteInfoPane> createState() => _RemoteInfoPaneState();
}

class _RemoteInfoPaneState extends ConsumerState<_RemoteInfoPane> {
  bool _checking = false;
  RemoteConnectionSelfCheckReport? _selfCheck;

  Future<void> _runSelfCheck() async {
    if (_checking) return;
    setState(() => _checking = true);
    try {
      final report = await runRemoteConnectionSelfCheck(ref);
      if (mounted) setState(() => _selfCheck = report);
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final backend = ref.watch(remoteAgentBackendProvider);
    final caps = ref.watch(remoteAgentCapabilitiesProvider);
    final activeAgyBackend = ref.watch(remoteAgentAgyBackendProvider);
    final catalog = ref.watch(remoteAgentCatalogProvider);
    final chat = ref.watch(remoteAgentChatProvider);
    final quota = ref.watch(remoteAgentQuotaProvider).snapshot;
    final connected = ref.watch(remoteAgentRpcProvider) != null;
    final isLocalCodex = ref.watch(isLocalCodexModeProvider);
    final localCodex = isLocalCodex ? ref.watch(localCodexProvider) : null;
    final host = ref.watch(activeHostProvider);
    final isRelayHost = !isLocalCodex && host.kind == HostKind.relay;
    final forceRelayOnly = isRelayHost ? ref.watch(remoteRelayForceOnlyProvider) : false;
    final carrier = isRelayHost ? ref.watch(remoteAgentCarrierProvider) : null;
    final hostVersion = carrier?.hostVersion;
    final hostStatusView = isLocalCodex ? null : watchHostStatus(ref, host, showRelayPath: true);
    final linkStatus = ref.watch(remoteHostLinkStatusProvider);
    final hostLabel = isLocalCodex ? '本机 PRoot Codex' : (ref.watch(activeConnectionProvider).value?.label ?? '远程主机');

    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dsh = DshColors.of(context);
    final isDark = colors.brightness == Brightness.dark;
    final cardFill = isDark
        ? Colors.white.withValues(alpha: 0.06)
        : colors.surfaceContainerHighest.withValues(alpha: 0.55);

    final conv = chat.conversation;
    final turnCount = chat.entries.where((e) => e.role == RemoteMessageRole.user).length;
    final toolCount = chat.entries.fold<int>(0, (sum, e) => sum + e.tools.length);
    final cwd = conv?.cwd ??
        catalog.selectedWorkspacePath ??
        (catalog.workspaces.isNotEmpty ? catalog.workspaces.first.path : null);
    final modelText = chat.selectedModel != null
        ? (chat.selectedModel!.reasoningEffort != null
              ? '${chat.selectedModel!.shortDisplayName} · ${formatRemoteEffortLabel(chat.selectedModel!.reasoningEffort!)}'
              : chat.selectedModel!.shortDisplayName)
        : '选择模型';
    final permLabel = formatRemotePermissionLabel(chat.permissionPreset);
    final modeName = chat.currentMode?.name;
    final petName = watchBackendPetDisplayName(ref, backend);

    final (StatusTone hostTone, String hostStateText) = () {
      if (isLocalCodex) {
        if (localCodex?.running == true) return (StatusTone.ok, '${localCodex?.version ?? 'Codex'} · 运行中');
        if (localCodex?.starting == true) return (StatusTone.busy, '正在启动与握手…');
        if (localCodex?.installed == true) return (StatusTone.idle, '${localCodex?.version ?? 'Codex'} · 未启动');
        return (StatusTone.idle, '尚未安装本机二进制');
      }
      if (hostStatusView != null) {
        return (hostStatusView.tone, hostStatusView.label);
      }
      if (connected) return (StatusTone.ok, '已连接');
      return switch (linkStatus.phase) {
        HostLinkPhase.connecting || HostLinkPhase.reconnecting => (StatusTone.busy, '正在重连…'),
        HostLinkPhase.failed => (StatusTone.error, '连接失败'),
        _ => (StatusTone.idle, '已断开'),
      };
    }();

    Future<void> promptRename() async {
      if (conv == null) return;
      final controller = TextEditingController(text: conv.title);
      final newTitle = await showAppDialog<String>(
        context: context,
        builder: (dialogCtx) => AlertDialog(
          title: const Text('重命名对话'),
          content: TextField(
            controller: controller,
            autofocus: true,
            decoration: const InputDecoration(hintText: '输入新标题'),
            onSubmitted: (v) => Navigator.of(dialogCtx).pop(v.trim()),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.of(dialogCtx).pop(), child: const Text('取消')),
            FilledButton(
              onPressed: () => Navigator.of(dialogCtx).pop(controller.text.trim()),
              child: const Text('保存'),
            ),
          ],
        ),
      );
      controller.dispose();
      if (newTitle == null || newTitle.isEmpty || newTitle == conv.title) return;
      try {
        await ref.read(remoteAgentCatalogProvider.notifier).renameConversation(conv, newTitle);
      } catch (e) {
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('重命名失败: $e')));
        }
      }
    }

    Future<void> confirmDeleteOrHide() async {
      if (conv == null) return;
      final isCodex = conv.kind == RemoteAgentKind.codex;
      final ok = await showAppDialog<bool>(
        context: context,
        builder: (dialogCtx) => AlertDialog(
          title: Text(isCodex ? '归档 / 删除对话' : '隐藏对话'),
          content: Text(
            isCodex
                ? '确认归档「${conv.title}」吗？归档后会从当前会话列表中移除。'
                : '确认在手机端隐藏「${conv.title}」吗？可在抽屉底部恢复显示。',
          ),
          actions: [
            TextButton(onPressed: () => Navigator.of(dialogCtx).pop(false), child: const Text('取消')),
            FilledButton(
              onPressed: () => Navigator.of(dialogCtx).pop(true),
              child: Text(isCodex ? '归档' : '隐藏'),
            ),
          ],
        ),
      );
      if (ok != true) return;
      try {
        await ref.read(remoteAgentCatalogProvider.notifier).deleteOrHideConversation(conv);
        widget.onClose?.call();
      } catch (e) {
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('操作失败: $e')));
        }
      }
    }

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
      children: [
        // 1. Conversation title & stats
        Text(
          conv?.title ?? '${backend.label} 新对话',
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 6),
        Row(
          children: [
            _MiniStat(label: '后端', value: backend.label),
            const SizedBox(width: 8),
            _MiniStat(label: '轮次', value: '$turnCount'),
            const SizedBox(width: 8),
            _MiniStat(label: '工具', value: '$toolCount'),
          ],
        ),
        const SizedBox(height: 14),

        // 2. Host connection / Local Codex runtime card (network path, VPN relay mode & 4-stage self-check)
        Material(
          color: cardFill,
          shape: AppShape.card,
          clipBehavior: Clip.antiAlias,
          child: Column(
            children: [
              InkWell(
                onTap: () {
                  if (isLocalCodex) {
                    unawaited(showLocalCodexSetupSheet(context, ref));
                  } else {
                    unawaited(showRemoteNetworkDetails(context, host));
                  }
                },
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(14, 10, 10, 10),
                  child: Row(
                    children: [
                      StatusDot(tone: hostTone, size: 8),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              hostVersion != null ? '$hostLabel · v$hostVersion' : hostLabel,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                            ),
                            Text(
                              isLocalCodex
                                  ? hostStateText
                                  : () {
                                      final rtt = linkStatus.network?.roundTripTime;
                                      final rttSuffix = rtt != null ? ' · ${rtt.inMilliseconds}ms' : '';
                                      return '$hostStateText$rttSuffix · 点此查看通道详情';
                                    }(),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 11.5, color: dsh.textTertiary),
                            ),
                          ],
                        ),
                      ),
                      if (isLocalCodex)
                        TextButton(
                          onPressed: () {
                            unawaited(showLocalCodexSetupSheet(context, ref));
                          },
                          child: const Text('管理'),
                        )
                      else ...[
                        TextButton(
                          onPressed: () {
                            unawaited(reconnectRemoteHost(ref, forceReconnect: !connected));
                          },
                          child: Text(connected ? '刷新' : '重连'),
                        ),
                        if (connected)
                          IconButton(
                            tooltip: '强制重新握手连接',
                            visualDensity: VisualDensity.compact,
                            iconSize: 18,
                            onPressed: () {
                              unawaited(reconnectRemoteHost(ref, forceReconnect: true));
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(content: Text('正在重新建立远程主机连接…')),
                              );
                            },
                            icon: Icon(Icons.bolt_rounded, color: dsh.textTertiary),
                          ),
                      ],
                    ],
                  ),
                ),
              ),
              if (isRelayHost) ...[
                Divider(height: 1, indent: 14, endIndent: 14, color: colors.outlineVariant.withValues(alpha: 0.35)),
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 4, 8, 4),
                  child: Row(
                    children: [
                      Icon(
                        forceRelayOnly ? Icons.cloud_done_outlined : Icons.hub_outlined,
                        size: 16,
                        color: forceRelayOnly ? colors.primary : dsh.textTertiary,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text('仅 Relay 中继（VPN 推荐）', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500)),
                            Text(
                              forceRelayOnly ? '跳过 P2P 打洞，VPN 下重连更稳更快' : '自动优先直连，失败时自动回落中继',
                              style: TextStyle(fontSize: 11, color: dsh.textTertiary),
                            ),
                          ],
                        ),
                      ),
                      Transform.scale(
                        scale: 0.82,
                        child: Switch(
                          value: forceRelayOnly,
                          onChanged: (v) async {
                            final container = ProviderScope.containerOf(context, listen: false);
                            await ref.read(remoteRelayForceOnlyProvider.notifier).setForceRelayOnly(v);
                            if (!context.mounted) return;
                            final streaming = container.read(remoteAgentChatProvider).streaming;
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(
                                  streaming
                                      ? (v ? '已开启仅 Relay 中继，将在下次重连时生效' : '已恢复自动直连优先，将在下次重连时生效')
                                      : (v ? '已切换为仅 Relay 中继' : '已恢复自动直连优先'),
                                ),
                                action: streaming
                                    ? null
                                    : SnackBarAction(
                                        label: '立即重连',
                                        onPressed: () {
                                          container.invalidate(remoteConnectionProvider(host));
                                        },
                                      ),
                              ),
                            );
                          },
                        ),
                      ),
                    ],
                  ),
                ),
                Divider(height: 1, indent: 14, endIndent: 14, color: colors.outlineVariant.withValues(alpha: 0.35)),
                InkWell(
                  onTap: _checking ? null : _runSelfCheck,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(14, 8, 12, 8),
                    child: Row(
                      children: [
                        if (_checking)
                          SizedBox.square(
                            dimension: 14,
                            child: CircularProgressIndicator(strokeWidth: 1.8, color: colors.primary),
                          )
                        else
                          Icon(Icons.health_and_safety_outlined, size: 16, color: colors.primary),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _checking
                                ? '正在执行四段式连接自检…'
                                : (_selfCheck == null
                                      ? '一键连接自检（网络 / 通道 / 守护进程 / 后端）'
                                      : (_selfCheck!.allHealthy ? '连接自检通过 · 点此复测' : '连接自检发现异常 · 点此复测')),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
                          ),
                        ),
                        if (_selfCheck != null && !_checking)
                          IconButton(
                            tooltip: '收起自检结果',
                            visualDensity: VisualDensity.compact,
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints(minWidth: 24, minHeight: 24),
                            iconSize: 16,
                            onPressed: () => setState(() => _selfCheck = null),
                            icon: Icon(Icons.close_rounded, color: dsh.textTertiary),
                          ),
                      ],
                    ),
                  ),
                ),
                if (_selfCheck != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(14, 0, 14, 10),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (final step in _selfCheck!.steps)
                          Padding(
                            padding: const EdgeInsets.only(top: 6),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Padding(
                                  padding: const EdgeInsets.only(top: 4),
                                  child: StatusDot(
                                    tone: switch (step.status) {
                                      RemoteSelfCheckStatus.ok => StatusTone.ok,
                                      RemoteSelfCheckStatus.warn => StatusTone.busy,
                                      RemoteSelfCheckStatus.fail => StatusTone.error,
                                    },
                                    size: 7,
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        '${step.title}：${step.summary}',
                                        style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w500),
                                      ),
                                      if (step.detail != null)
                                        Text(
                                          step.detail!,
                                          style: TextStyle(fontSize: 11, color: dsh.textTertiary),
                                        ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 12),

        // 3. Live 5h & weekly quota card
        RemoteQuotaSummaryCard(selectedModelName: chat.selectedModel?.displayName),
        const SizedBox(height: 14),

        // 4. Antigravity account / source switcher (Desktop / CLI / custom accounts)
        if (backend == RemoteAgentKind.antigravity && caps.agyBackends.isNotEmpty) ...[
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 6),
            child: Text('Antigravity 来源 / 账号', style: TextStyle(fontSize: 12, color: dsh.textTertiary)),
          ),
          Material(
            color: cardFill,
            shape: AppShape.card,
            child: Padding(
              padding: const EdgeInsets.all(10),
              child: Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final opt in caps.agyBackends)
                    ChoiceChip(
                      label: Text(opt.label, style: const TextStyle(fontSize: 12)),
                      selected: opt.id == activeAgyBackend,
                      visualDensity: VisualDensity.compact,
                      onSelected: (_) => ref.read(remoteAgentAgyBackendProvider.notifier).select(opt.id),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 14),
        ],

        // 5. Run configuration card (matching DSH ConversationOverview _Basics)
        Padding(
          padding: const EdgeInsets.only(left: 4, bottom: 6),
          child: Text('运行配置', style: TextStyle(fontSize: 12, color: dsh.textTertiary)),
        ),
        Material(
          color: cardFill,
          shape: AppShape.card,
          clipBehavior: Clip.antiAlias,
          child: Column(
            children: [
              ListTile(
                dense: true,
                leading: Icon(Icons.auto_awesome_rounded, size: 18, color: colors.primary),
                title: const Text('模型与思考深度', style: TextStyle(fontSize: 13.5)),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 120),
                      child: Text(
                        modelText,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, color: dsh.textTertiary),
                      ),
                    ),
                    Icon(Icons.chevron_right_rounded, size: 18, color: dsh.textTertiary),
                  ],
                ),
                onTap: () => unawaited(showRemoteModelSheet(context, ref)),
              ),
              Divider(height: 1, indent: 46, color: colors.outlineVariant.withValues(alpha: 0.35)),
              ListTile(
                dense: true,
                leading: Icon(
                  chat.permissionPreset == 'danger-full-access' ? Icons.bolt_rounded : Icons.shield_outlined,
                  size: 18,
                  color: chat.permissionPreset == 'danger-full-access' ? dsh.warning : colors.onSurfaceVariant,
                ),
                title: Text(modeName != null ? '模式与权限' : '权限策略', style: const TextStyle(fontSize: 13.5)),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 120),
                      child: Text(
                        modeName != null ? '$modeName · $permLabel' : permLabel,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, color: dsh.textTertiary),
                      ),
                    ),
                    Icon(Icons.chevron_right_rounded, size: 18, color: dsh.textTertiary),
                  ],
                ),
                onTap: () => unawaited(showRemoteModeAndPermissionSheet(context, ref)),
              ),
              Divider(height: 1, indent: 46, color: colors.outlineVariant.withValues(alpha: 0.35)),
              ListTile(
                dense: true,
                leading: Icon(AppIcons.pet, size: 18, color: colors.onSurfaceVariant),
                title: Text('${backend.label} 宠物', style: const TextStyle(fontSize: 13.5)),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 120),
                      child: Text(
                        petName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, color: dsh.textTertiary),
                      ),
                    ),
                    Icon(Icons.chevron_right_rounded, size: 18, color: dsh.textTertiary),
                  ],
                ),
                onTap: () => unawaited(RemotePetSettingsPage.open(context, initialBackend: backend)),
              ),
              if (cwd != null && cwd.isNotEmpty) ...[
                Divider(height: 1, indent: 46, color: colors.outlineVariant.withValues(alpha: 0.35)),
                ListTile(
                  dense: true,
                  leading: Icon(Icons.folder_outlined, size: 18, color: colors.onSurfaceVariant),
                  title: Text(remoteWorkspaceBasename(cwd), maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13.5)),
                  subtitle: Text(cwd, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 11, color: dsh.textTertiary)),
                  trailing: Icon(AppIcons.copy, size: 16, color: dsh.textTertiary),
                  onTap: () {
                    unawaited(Clipboard.setData(ClipboardData(text: cwd)));
                    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('已复制工作区路径')));
                  },
                ),
              ],
              if (backend == RemoteAgentKind.codex && quota?.planType != null && quota!.planType!.isNotEmpty) ...[
                Divider(height: 1, indent: 46, color: colors.outlineVariant.withValues(alpha: 0.35)),
                ListTile(
                  dense: true,
                  leading: Icon(Icons.verified_user_outlined, size: 18, color: colors.onSurfaceVariant),
                  title: const Text('Codex 套餐', style: TextStyle(fontSize: 13.5)),
                  trailing: Text(
                    quota.planType!.toUpperCase(),
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: colors.primary),
                  ),
                ),
              ],
            ],
          ),
        ),

        // 6. Conversation actions (when viewing an existing conversation)
        if (conv != null) ...[
          const SizedBox(height: 14),
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 6),
            child: Text('对话操作', style: TextStyle(fontSize: 12, color: dsh.textTertiary)),
          ),
          Material(
            color: cardFill,
            shape: AppShape.card,
            clipBehavior: Clip.antiAlias,
            child: Column(
              children: [
                ListTile(
                  dense: true,
                  leading: const Icon(Icons.edit_outlined, size: 18),
                  title: const Text('重命名对话', style: TextStyle(fontSize: 13.5)),
                  onTap: () => unawaited(promptRename()),
                ),
                if (conv.kind == RemoteAgentKind.antigravity) ...[
                  Divider(height: 1, indent: 46, color: colors.outlineVariant.withValues(alpha: 0.35)),
                  ListTile(
                    dense: true,
                    leading: Icon(conv.pinned ? Icons.push_pin_outlined : Icons.push_pin_rounded, size: 18),
                    title: Text(conv.pinned ? '取消置顶' : '置顶对话', style: const TextStyle(fontSize: 13.5)),
                    onTap: () async {
                      try {
                        await ref.read(remoteAgentCatalogProvider.notifier).togglePinConversation(conv);
                      } catch (e) {
                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('操作失败: $e')));
                        }
                      }
                    },
                  ),
                ],
                Divider(height: 1, indent: 46, color: colors.outlineVariant.withValues(alpha: 0.35)),
                ListTile(
                  dense: true,
                  leading: Icon(
                    conv.kind == RemoteAgentKind.codex ? Icons.delete_outline_rounded : Icons.visibility_off_outlined,
                    size: 18,
                    color: colors.error,
                  ),
                  title: Text(
                    conv.kind == RemoteAgentKind.codex ? '归档 / 删除对话' : '从手机列表隐藏',
                    style: TextStyle(fontSize: 13.5, color: colors.error),
                  ),
                  onTap: () => unawaited(confirmDeleteOrHide()),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}

class _MiniStat extends StatelessWidget {
  const _MiniStat({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final dsh = DshColors.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: ShapeDecoration(
        color: colors.onSurface.withValues(alpha: 0.05),
        shape: const StadiumBorder(),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text('$label ', style: TextStyle(fontSize: 11.5, color: dsh.textTertiary)),
          Text(
            value,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              color: colors.onSurface,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
  }
}

class _RemoteFilesPane extends ConsumerStatefulWidget {
  const _RemoteFilesPane({super.key});

  @override
  ConsumerState<_RemoteFilesPane> createState() => _RemoteFilesPaneState();
}

class _RemoteFilesPaneState extends ConsumerState<_RemoteFilesPane> {
  String _relPath = '';
  String? _loadedConvId;
  List<RemoteFileEntry> _entries = const [];
  bool _loading = false;
  String? _error;

  Future<void> _loadDir(String relPath) async {
    final conv = ref.read(remoteAgentChatProvider).conversation;
    if (conv == null) return;
    setState(() {
      _loading = true;
      _error = null;
      _relPath = relPath;
      _loadedConvId = conv.id;
    });
    try {
      final res = await ref.read(remoteAgentChatProvider.notifier).listWorkspaceFiles(path: relPath);
      if (!mounted) return;
      setState(() {
        _entries = res.entries;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final chat = ref.watch(remoteAgentChatProvider);
    final conv = chat.conversation;
    final colors = Theme.of(context).colorScheme;
    final dsh = DshColors.of(context);

    if (conv == null) {
      return const Center(
        child: EmptyView(
          compact: true,
          icon: AppIcons.folderOpen,
          title: '工作区文件',
          message: '打开或发起对话后，可在此直接浏览工作区文件与对话提及的文件',
        ),
      );
    }

    if (_loadedConvId != conv.id && !_loading) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_loadDir(''));
      });
    }

    // Collect distinct file paths mentioned in conversation entries and tools.
    final mentioned = <String>[];
    final seen = <String>{};
    for (final e in chat.entries.reversed) {
      for (final p in e.filePaths) {
        if (seen.add(p.toLowerCase())) mentioned.add(p);
      }
      for (final t in e.tools) {
        for (final p in t.filePaths) {
          if (seen.add(p.toLowerCase())) mentioned.add(p);
        }
      }
      if (mentioned.length >= 12) break;
    }

    final parentPath = _relPath.contains('/')
        ? _relPath.substring(0, _relPath.lastIndexOf('/'))
        : '';

    return ListView(
      padding: const EdgeInsets.fromLTRB(14, 4, 14, 16),
      children: [
        if (mentioned.isNotEmpty) ...[
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 6),
            child: Text('对话提及的文件 (${mentioned.length})', style: TextStyle(fontSize: 12, color: dsh.textTertiary)),
          ),
          for (final p in mentioned)
            ListTile(
              dense: true,
              contentPadding: const EdgeInsets.symmetric(horizontal: 8),
              leading: FileGlyph(name: remoteWorkspaceBasename(p), size: 22),
              title: Text(remoteWorkspaceBasename(p), maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13)),
              subtitle: Text(p, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 11, color: dsh.textTertiary)),
              shape: RoundedRectangleBorder(borderRadius: AppShape.radiusMd),
              onTap: () => unawaited(openRemoteFilePreview(context, ref, p)),
            ),
          const SizedBox(height: 12),
        ],
        Row(
          children: [
            Expanded(
              child: Padding(
                padding: const EdgeInsets.only(left: 4),
                child: Text(
                  _relPath.isEmpty ? '工作区目录' : '工作区 / $_relPath',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: dsh.textTertiary),
                ),
              ),
            ),
            if (_relPath.isNotEmpty)
              IconButton(
                tooltip: '返回上级',
                visualDensity: VisualDensity.compact,
                iconSize: 18,
                onPressed: () => unawaited(_loadDir(parentPath)),
                icon: const Icon(Icons.arrow_upward_rounded),
              ),
            IconButton(
              tooltip: '刷新目录',
              visualDensity: VisualDensity.compact,
              iconSize: 18,
              onPressed: _loading ? null : () => unawaited(_loadDir(_relPath)),
              icon: const Icon(Icons.refresh_rounded),
            ),
          ],
        ),
        if (_loading)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 24),
            child: Center(child: QuietArc(size: 16, color: colors.primary)),
          )
        else if (_error != null)
          Padding(
            padding: const EdgeInsets.all(8),
            child: Text(_error!, style: TextStyle(fontSize: 12.5, color: colors.error)),
          )
        else if (_entries.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 20),
            child: Text('当前目录为空', textAlign: TextAlign.center, style: TextStyle(fontSize: 12.5, color: dsh.textTertiary)),
          )
        else
          for (final item in _entries)
            ListTile(
              dense: true,
              contentPadding: const EdgeInsets.symmetric(horizontal: 8),
              leading: item.isDirectory
                  ? Icon(Icons.folder_rounded, size: 20, color: colors.primary)
                  : FileGlyph(name: item.name, size: 22),
              title: Text(item.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13)),
              trailing: item.isDirectory ? Icon(Icons.chevron_right_rounded, size: 18, color: dsh.textTertiary) : null,
              shape: RoundedRectangleBorder(borderRadius: AppShape.radiusMd),
              onTap: () {
                if (item.isDirectory) {
                  unawaited(_loadDir(item.relativePath));
                } else {
                  unawaited(openRemoteFilePreview(context, ref, item.relativePath));
                }
              },
            ),
      ],
    );
  }
}

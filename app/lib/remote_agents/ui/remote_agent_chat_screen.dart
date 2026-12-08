// [custom:remote-agents]
// Unified native DSH-Go chat screen for remote Codex and Antigravity sessions.
// Directly reuses DSH Go's ChatHeader, Composer, AttachButton, ComposerTray,
// UserBubble, ThinkingPill, StreamRowFrame/StreamThread, ToolGlyph, FileGlyph,
// CodeBlock, and MarkdownBody so visual style and ergonomics match DSH 1:1.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/attachments.dart'
    show
        DraftAttachment,
        PickedAttachments,
        attachmentBudgetProblem,
        attachmentPickerProvider,
        attachmentProblem,
        maxAttachments,
        totalAttachmentBytes;
import '../../state/connection_state.dart';
import '../../ui/chat/chat_header.dart';
import '../../ui/chat/composer.dart';
import '../../ui/chat/render/code_block.dart';
import '../../ui/chat/render/markdown_body.dart';
import '../../ui/chat/widgets/attachments.dart' show AttachButton, AttachSource, ComposerTray;
import '../../ui/chat/widgets/plus_panel.dart' show PlusPanelMetrics;
import '../../ui/chat/widgets/stream_row.dart';
import '../../ui/chat/widgets/thinking_pill.dart';
import '../../ui/chat/widgets/user_bubble.dart';
import '../../ui/common/app_sheet.dart';
import '../../ui/common/status_dot.dart';
import '../../ui/common/tool_glyph.dart';
import '../../ui/files/file_glyph.dart';
import '../../ui/theme/app_icons.dart';
import '../../ui/theme/theme.dart';
import '../remote_agent_models.dart';
import '../remote_agent_state.dart';
import 'remote_agent_file_viewer.dart';
import 'remote_agent_model_sheet.dart';

class RemoteAgentChatScreen extends ConsumerStatefulWidget {
  const RemoteAgentChatScreen({super.key, required this.onOpenDrawer});

  final VoidCallback onOpenDrawer;

  @override
  ConsumerState<RemoteAgentChatScreen> createState() => _RemoteAgentChatScreenState();
}

class _RemoteAgentChatScreenState extends ConsumerState<RemoteAgentChatScreen> {
  final _inputController = TextEditingController();
  final _focusNode = FocusNode();
  final _scrollController = ScrollController();
  final _scrolledUnder = ValueNotifier<double>(0);
  List<DraftAttachment> _drafts = const [];

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScroll);
  }

  void _onScroll() {
    if (!_scrollController.hasClients) return;
    final v = (_scrollController.offset / 16.0).clamp(0.0, 1.0);
    if ((v - _scrolledUnder.value).abs() > 0.02) {
      _scrolledUnder.value = v;
    }
  }

  @override
  void dispose() {
    _scrollController.removeListener(_onScroll);
    _inputController.dispose();
    _focusNode.dispose();
    _scrollController.dispose();
    _scrolledUnder.dispose();
    super.dispose();
  }

  void _scrollToBottom({bool animate = true}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scrollController.hasClients) return;
      final target = _scrollController.position.maxScrollExtent;
      if (animate) {
        _scrollController.animateTo(
          target,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
        );
      } else {
        _scrollController.jumpTo(target);
      }
    });
  }

  Future<void> _send() async {
    final text = _inputController.text.trim();
    if (text.isEmpty && _drafts.isEmpty) return;
    final outgoingDrafts = _drafts;
    _inputController.clear();
    if (_drafts.isNotEmpty) {
      setState(() => _drafts = const []);
    }
    _scrollToBottom();
    await ref.read(remoteAgentChatProvider.notifier).sendMessage(text, attachments: outgoingDrafts);
    _scrollToBottom();
  }

  Future<void> _newChat() async {
    final catalog = ref.read(remoteAgentCatalogProvider);
    final cwd = catalog.selectedWorkspacePath ?? (catalog.workspaces.isNotEmpty ? catalog.workspaces.first.path : null);
    if (cwd == null || cwd.isEmpty) {
      widget.onOpenDrawer();
      return;
    }
    try {
      final created = await ref.read(remoteAgentCatalogProvider.notifier).createConversation(cwd);
      if (created != null) {
        unawaited(ref.read(remoteAgentChatProvider.notifier).openConversation(created));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('新建对话失败: $e')));
      }
    }
  }

  void _pasteContent(KeyboardInsertedContent content) {
    final data = content.data;
    if (data == null || data.isEmpty) return;
    final ext = switch (content.mimeType) {
      'image/jpeg' => 'jpg',
      'image/gif' => 'gif',
      'image/webp' => 'webp',
      _ => 'png',
    };
    _addDrafts([DraftAttachment.sniff('image.$ext', data)]);
  }

  void _addDrafts(List<DraftAttachment> picked, {String? problem}) {
    final room = maxAttachments - _drafts.length;
    var heldBytes = totalAttachmentBytes(_drafts);
    final ok = <DraftAttachment>[];
    for (final a in picked) {
      final p = attachmentProblem(a) ?? attachmentBudgetProblem(heldBytes, a);
      if (p != null) {
        problem ??= p;
      } else if (ok.length < room) {
        ok.add(a);
        heldBytes += a.size;
      } else {
        problem ??= '单条消息最多附加 $maxAttachments 个附件';
      }
    }
    if (ok.isNotEmpty) {
      setState(() => _drafts = [..._drafts, ...ok]);
    }
    if (problem != null && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(problem)));
    }
  }

  void _removeDraft(DraftAttachment a) {
    setState(() => _drafts = [for (final d in _drafts) if (d.id != a.id) d]);
  }

  Future<void> _pickAttachment(AttachSource source) async {
    final room = maxAttachments - _drafts.length;
    if (room <= 0) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('附件数量已达上限')));
      }
      return;
    }
    final picker = ref.read(attachmentPickerProvider);
    try {
      final PickedAttachments picked = switch (source) {
        AttachSource.gallery => PickedAttachments(await picker.pickImages(limit: room)),
        AttachSource.camera => PickedAttachments([?await picker.takePhoto()]),
        AttachSource.files => await picker.pickFiles(limit: room, heldBytes: totalAttachmentBytes(_drafts)),
      };
      if (!mounted) return;
      _addDrafts(picked.attachments, problem: picked.problem);
    } on PlatformException catch (e) {
      if (!mounted) return;
      final msg = e.code.contains('denied') || e.code.contains('permission')
          ? '请在系统设置中授予相册/相机/文件权限'
          : '打开附件失败：${e.message ?? e.code}';
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('读取附件失败：$e')));
      }
    }
  }

  Future<void> _openPlusSheet() async {
    _focusNode.unfocus();
    final chat = ref.read(remoteAgentChatProvider);
    final scheme = Theme.of(context).colorScheme;
    final dsh = DshColors.of(context);
    final isDark = scheme.brightness == Brightness.dark;
    final cardFill = isDark
        ? Colors.white.withValues(alpha: 0.06)
        : scheme.surfaceContainerHighest.withValues(alpha: 0.55);

    final action = await showAppSheet<String>(
      context,
      glass: true,
      builder: (sheetCtx) {
        final modelLabel = chat.selectedModel != null
            ? (chat.selectedModel!.reasoningEffort != null
                  ? '${chat.selectedModel!.displayName} · ${formatRemoteEffortLabel(chat.selectedModel!.reasoningEffort!)}'
                  : chat.selectedModel!.displayName)
            : '选择模型';
        final permLabel = formatRemotePermissionLabel(chat.permissionPreset);
        final modeLabel = chat.currentMode?.name;

        Widget tile({
          required IconData icon,
          required String label,
          required Color color,
          required String value,
        }) {
          return Expanded(
            child: InkWell(
              borderRadius: AppShape.radiusMd,
              onTap: () => Navigator.of(sheetCtx).pop(value),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: PlusPanelMetrics.square,
                      height: PlusPanelMetrics.square,
                      decoration: ShapeDecoration(
                        color: color.withValues(alpha: isDark ? 0.2 : 0.12),
                        shape: Squircle.border(16),
                      ),
                      child: Icon(icon, size: 26, color: color),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: scheme.onSurface),
                    ),
                  ],
                ),
              ),
            ),
          );
        }

        return SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(PlusPanelMetrics.side, 6, PlusPanelMetrics.side, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    tile(icon: Icons.photo_library_outlined, label: '相册', color: const Color(0xFF3B82F6), value: 'gallery'),
                    const SizedBox(width: PlusPanelMetrics.gap),
                    tile(icon: Icons.photo_camera_outlined, label: '拍照', color: const Color(0xFF10B981), value: 'camera'),
                    const SizedBox(width: PlusPanelMetrics.gap),
                    tile(icon: Icons.attach_file_rounded, label: '传文件', color: const Color(0xFFF59E0B), value: 'files'),
                    const SizedBox(width: PlusPanelMetrics.gap),
                    tile(icon: Icons.folder_open_rounded, label: '工作区', color: const Color(0xFF8B5CF6), value: 'workspace'),
                  ],
                ),
                const SizedBox(height: 16),
                Padding(
                  padding: const EdgeInsets.only(left: 4, bottom: 8),
                  child: Text('本对话', style: groupTitleStyle(sheetCtx)),
                ),
                Material(
                  color: cardFill,
                  shape: AppShape.card,
                  clipBehavior: Clip.antiAlias,
                  child: Column(
                    children: [
                      ListTile(
                        dense: true,
                        leading: Icon(Icons.auto_awesome_rounded, size: 19, color: scheme.primary),
                        title: const Text('模型与思考深度', style: TextStyle(fontSize: 14)),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 150),
                              child: Text(
                                modelLabel,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 12.5, color: dsh.textTertiary),
                              ),
                            ),
                            Icon(Icons.chevron_right_rounded, size: 18, color: dsh.textTertiary),
                          ],
                        ),
                        onTap: () => Navigator.of(sheetCtx).pop('model'),
                      ),
                      Divider(height: 1, indent: 48, color: scheme.outlineVariant.withValues(alpha: 0.4)),
                      ListTile(
                        dense: true,
                        leading: Icon(
                          chat.permissionPreset == 'danger-full-access' ? Icons.bolt_rounded : Icons.shield_outlined,
                          size: 19,
                          color: chat.permissionPreset == 'danger-full-access'
                              ? const Color(0xFFF59E0B)
                              : scheme.onSurfaceVariant,
                        ),
                        title: Text(modeLabel != null ? '模式与权限' : '权限策略', style: const TextStyle(fontSize: 14)),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              modeLabel != null ? '$modeLabel · $permLabel' : permLabel,
                              style: TextStyle(fontSize: 12.5, color: dsh.textTertiary),
                            ),
                            Icon(Icons.chevron_right_rounded, size: 18, color: dsh.textTertiary),
                          ],
                        ),
                        onTap: () => Navigator.of(sheetCtx).pop('permission'),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );

    if (!mounted || action == null) return;
    switch (action) {
      case 'gallery':
        await _pickAttachment(AttachSource.gallery);
      case 'camera':
        await _pickAttachment(AttachSource.camera);
      case 'files':
        await _pickAttachment(AttachSource.files);
      case 'workspace':
        if (ref.read(remoteAgentChatProvider).conversation != null) {
          await showRemoteWorkspaceBrowser(context, ref);
        } else if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('请先打开或发送消息建立对话后再浏览工作区')));
        }
      case 'model':
        await showRemoteModelSheet(context, ref);
      case 'permission':
        await showRemoteModeAndPermissionSheet(context, ref);
    }
  }

  @override
  Widget build(BuildContext context) {
    final backend = ref.watch(remoteAgentBackendProvider);
    final caps = ref.watch(remoteAgentCapabilitiesProvider);
    final activeAgyBackend = ref.watch(remoteAgentAgyBackendProvider);
    final chat = ref.watch(remoteAgentChatProvider);
    final connected = ref.watch(remoteAgentRpcProvider) != null;
    final hostLabel = ref.watch(activeConnectionProvider).value?.label ?? '远程主机';
    final scheme = Theme.of(context).colorScheme;
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    final bottomPad = MediaQuery.paddingOf(context).bottom;
    final headerHeight = ChatHeader.heightOf(context);

    // Jump to bottom on conversation switch; animate on newly appended entries (not when loading older).
    ref.listen<(String?, int, bool)>(
      remoteAgentChatProvider.select((s) => (s.conversation?.id, s.entries.length, s.loadingOlder)),
      (prev, next) {
        if (prev?.$1 != next.$1) {
          _scrolledUnder.value = 0;
          _scrollToBottom(animate: false);
          return;
        }
        final prevCount = prev?.$2 ?? 0;
        final wasLoadingOlder = prev?.$3 ?? false;
        if (!wasLoadingOlder && !next.$3 && next.$2 > prevCount) {
          _scrollToBottom(animate: true);
        }
      },
    );

    final agyProfileLabel = backend == RemoteAgentKind.antigravity
        ? (caps.agyBackendById(activeAgyBackend)?.label ?? '桌面端')
        : null;
    final backendDisplay = agyProfileLabel != null ? 'AGY $agyProfileLabel' : backend.label;
    final title = chat.conversation?.title ?? '$backendDisplay 新对话';

    final (StatusTone tone, String statusLabel) = () {
      if (!connected) return (StatusTone.idle, '未连接');
      if (chat.uploading) return (StatusTone.busy, chat.uploadStatus ?? '上传中');
      if (chat.streaming) return (StatusTone.busy, '生成中');
      if (chat.loading) return (StatusTone.busy, '加载中');
      if (chat.syncing) return (StatusTone.ok, '同步中');
      return (StatusTone.ok, backendDisplay);
    }();

    final wsFolder = chat.conversation?.cwd != null && chat.conversation!.cwd!.isNotEmpty
        ? remoteWorkspaceBasename(chat.conversation!.cwd!)
        : null;
    final detailLabel = wsFolder != null ? '$hostLabel · $wsFolder' : hostLabel;

    final itemCount = chat.entries.length + (chat.hasMoreHistory ? 1 : 0);

    return Stack(
      children: [
        // Main scrollable chat body + bottom composer column
        Column(
          children: [
            Expanded(
              child: chat.loading && chat.entries.isEmpty
                  ? Padding(
                      padding: EdgeInsets.only(top: headerHeight),
                      child: const Center(child: CircularProgressIndicator(strokeWidth: 2)),
                    )
                  : chat.entries.isEmpty
                  ? Padding(
                      padding: EdgeInsets.fromLTRB(28, headerHeight + 12, 28, 12),
                      child: Center(
                        child: GlassSurface(
                          tier: GlassTier.card,
                          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 18),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                backend == RemoteAgentKind.codex
                                    ? Icons.terminal_rounded
                                    : Icons.auto_awesome_rounded,
                                size: 28,
                                color: scheme.primary,
                              ),
                              const SizedBox(height: 10),
                              Text(
                                '已切换到远程 $backendDisplay',
                                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: scheme.onSurface),
                              ),
                              const SizedBox(height: 6),
                              Text(
                                chat.conversation == null
                                    ? '直接发送消息或点左下角 ＋ 上传图片/文件，也可左滑打开抽屉选择会话。'
                                    : '点击顶栏模型切换模型与深度，点左下角 ＋ 可上传图片/文件或浏览工作区。',
                                textAlign: TextAlign.center,
                                style: TextStyle(fontSize: 13, color: scheme.onSurfaceVariant, height: 1.45),
                              ),
                            ],
                          ),
                        ),
                      ),
                    )
                  : ListView.builder(
                      controller: _scrollController,
                      padding: EdgeInsets.fromLTRB(AppSpace.gutter, headerHeight + 8, AppSpace.gutter, 16),
                      itemCount: itemCount,
                      itemBuilder: (context, index) {
                        if (chat.hasMoreHistory && index == 0) {
                          return Padding(
                            padding: const EdgeInsets.only(bottom: 14),
                            child: Center(
                              child: GlassSurface(
                                tier: GlassTier.pill,
                                stadium: true,
                                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                                onTap: chat.loadingOlder
                                    ? null
                                    : () => unawaited(ref.read(remoteAgentChatProvider.notifier).loadOlderHistory()),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if (chat.loadingOlder)
                                      const SizedBox(
                                        width: 13,
                                        height: 13,
                                        child: CircularProgressIndicator(strokeWidth: 2),
                                      )
                                    else
                                      Icon(Icons.history_rounded, size: 15, color: scheme.primary),
                                    const SizedBox(width: 6),
                                    Text(
                                      chat.loadingOlder ? '加载更早消息…' : '加载更早消息',
                                      style: TextStyle(
                                        fontSize: 12.5,
                                        fontWeight: FontWeight.w500,
                                        color: scheme.primary,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          );
                        }
                        final entryIndex = chat.hasMoreHistory ? index - 1 : index;
                        final entry = chat.entries[entryIndex];
                        final nextRole = entryIndex + 1 < chat.entries.length ? chat.entries[entryIndex + 1].role : null;
                        final gap = (nextRole != null && nextRole != entry.role) ? AppSpace.betweenTurns : AppSpace.md;
                        return Padding(
                          padding: EdgeInsets.only(bottom: gap),
                          child: _UnifiedChatEntry(
                            entry: entry,
                            onOpenFile: (path) => unawaited(openRemoteFilePreview(context, ref, path)),
                            onExpandDetail: (toolId, detailId) => unawaited(
                              ref.read(remoteAgentChatProvider.notifier).expandToolDetail(entry.id, toolId, detailId),
                            ),
                          ),
                        );
                      },
                    ),
            ),

            // Error / upload status banner above composer
            if (chat.error != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: GlassSurface(
                  tier: GlassTier.card,
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  child: Row(
                    children: [
                      Icon(Icons.warning_amber_rounded, size: 17, color: scheme.error),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(chat.error!, style: TextStyle(fontSize: 12.5, color: scheme.error)),
                      ),
                    ],
                  ),
                ),
              ),

            // Pending tool approval cards (matching DSH ApprovalCard tone)
            for (final req in chat.pendingApprovals)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                child: GlassSurface(
                  tier: GlassTier.card,
                  borderRadius: AppShape.radiusLg,
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(Icons.shield_outlined, size: 18, color: scheme.primary),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              req.toolName,
                              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: scheme.onSurface),
                            ),
                          ),
                        ],
                      ),
                      if (req.detail != null && req.detail!.isNotEmpty) ...[
                        const SizedBox(height: 6),
                        Text(
                          req.detail!,
                          maxLines: 5,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12.5, color: scheme.onSurfaceVariant),
                        ),
                      ],
                      const SizedBox(height: 10),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          OutlinedButton(
                            onPressed: () =>
                                ref.read(remoteAgentChatProvider.notifier).respondApproval(req, allow: false),
                            child: const Text('拒绝'),
                          ),
                          const SizedBox(width: 10),
                          FilledButton(
                            onPressed: () =>
                                ref.read(remoteAgentChatProvider.notifier).respondApproval(req, allow: true),
                            child: const Text('允许'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),

            // Native DSH-Go Composer (exact same 28dp chrome-glass pill, + AttachButton, ComposerTray, send/stop key)
            Padding(
              padding: EdgeInsets.fromLTRB(12, 4, 12, (bottomInset > 0 ? bottomInset : bottomPad) + 8),
              child: Composer(
                controller: _inputController,
                focusNode: _focusNode,
                connected: connected,
                running: chat.streaming,
                busy: chat.uploading,
                onSend: _send,
                onStop: () => unawaited(ref.read(remoteAgentChatProvider.notifier).interrupt()),
                placeholder: '给远程 $backendDisplay 发消息…',
                leading: AttachButton(onPressed: chat.uploading ? null : () => unawaited(_openPlusSheet())),
                tray: _drafts.isEmpty ? null : ComposerTray(items: _drafts, onRemove: _removeDraft),
                hasAttachments: _drafts.isNotEmpty,
                onContentInserted: _pasteContent,
                maxLines: Composer.linesFor(context),
                keyboardInset: bottomInset,
              ),
            ),
          ],
        ),

        // Floating native DSH-Go ChatHeader with ModelChip (exact 1:1 visual parity with DSH)
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          child: ChatHeader(
            title: title,
            status: HeaderStatus(tone, statusLabel),
            detail: detailLabel,
            trailing: _RemoteModelChip(
              selection: chat.selectedModel,
              loading: chat.loadingModels,
              onTap: () => unawaited(showRemoteModelSheet(context, ref)),
            ),
            onOpenDrawer: widget.onOpenDrawer,
            onTitleTap: chat.conversation != null
                ? () => unawaited(showRemoteWorkspaceBrowser(context, ref))
                : widget.onOpenDrawer,
            onNewChat: _newChat,
            scrolledUnder: _scrolledUnder,
          ),
        ),
      ],
    );
  }
}

/// Top-bar model capsule matching native DSH-Go's `ModelChip` (`✦ Model · Effort ⌄`).
class _RemoteModelChip extends StatelessWidget {
  const _RemoteModelChip({
    required this.selection,
    required this.loading,
    required this.onTap,
  });

  final RemoteModelSelection? selection;
  final bool loading;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dsh = DshColors.of(context);
    final name = selection?.displayName ?? (loading ? '模型…' : '模型');
    final effort = selection?.reasoningEffort;
    final effortText = (effort != null && effort.isNotEmpty) ? formatRemoteEffortLabel(effort) : null;
    final style = theme.textTheme.labelMedium?.copyWith(fontSize: 13, color: colors.onSurface);

    return GlassSurface(
      tier: GlassTier.chrome,
      style: DshThemeStyle.of(context).headerGlass(colors),
      stadium: true,
      grouped: true,
      onTap: onTap,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 44, maxWidth: 168),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 8, 0),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.auto_awesome_rounded, size: 13.5, color: colors.primary),
              const SizedBox(width: 5),
              Flexible(
                child: Text(
                  effortText != null ? '$name · $effortText' : name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: style,
                ),
              ),
              const SizedBox(width: 2),
              Icon(AppIcons.expand, size: 15, color: dsh.textTertiary),
            ],
          ),
        ),
      ),
    );
  }
}

class _UnifiedChatEntry extends StatelessWidget {
  const _UnifiedChatEntry({
    required this.entry,
    required this.onOpenFile,
    required this.onExpandDetail,
  });

  final RemoteChatEntry entry;
  final ValueChanged<String> onOpenFile;
  final void Function(String toolId, String detailId) onExpandDetail;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dsh = DshColors.of(context);

    // 1. User message -> native DSH UserBubble!
    if (entry.role == RemoteMessageRole.user) {
      final hasVisualAttachments = entry.images.isNotEmpty || entry.filePaths.isNotEmpty;
      return UserBubble(
        text: entry.text,
        attachments: !hasVisualAttachments
            ? null
            : Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  if (entry.images.isNotEmpty) _ImageStrip(images: entry.images),
                  if (entry.images.isNotEmpty && entry.filePaths.isNotEmpty) const SizedBox(height: 6),
                  if (entry.filePaths.isNotEmpty) _FilePathChips(paths: entry.filePaths, onTap: onOpenFile),
                ],
              ),
      );
    }

    // 2. Error row
    if (entry.role == RemoteMessageRole.error) {
      return GlassSurface(
        tier: GlassTier.card,
        padding: const EdgeInsets.all(12),
        child: Text(entry.text, style: TextStyle(color: scheme.error, fontSize: 13.5)),
      );
    }

    // 3. Assistant turn -> native ThinkingPill + borderless StreamRow tool rows + full-width MarkdownBody!
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (entry.reasoning.isNotEmpty) ...[
          ThinkingPill(
            reasoning: entry.reasoning,
            active: entry.streaming && entry.text.isEmpty,
            streaming: entry.streaming,
          ),
          const SizedBox(height: AppSpace.inTurn),
        ],
        if (entry.tools.isNotEmpty) ...[
          for (final tool in entry.tools)
            _RemoteStreamToolRow(
              tool: tool,
              onOpenFile: onOpenFile,
              onExpandDetail: tool.remoteDetailId == null
                  ? null
                  : () => onExpandDetail(tool.id, tool.remoteDetailId!),
            ),
          const SizedBox(height: AppSpace.inTurn),
        ],
        if (entry.images.isNotEmpty) ...[
          _ImageStrip(images: entry.images),
          const SizedBox(height: AppSpace.inTurn),
        ],
        if (entry.text.isNotEmpty)
          MarkdownBody(text: entry.text, streaming: entry.streaming, replyTypography: true)
        else if (entry.streaming && entry.reasoning.isEmpty && entry.tools.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              children: [
                const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)),
                const SizedBox(width: 8),
                Text('正在等待响应…', style: TextStyle(fontSize: 13.5, color: dsh.textTertiary)),
              ],
            ),
          ),
        if (entry.filePaths.isNotEmpty) ...[
          const SizedBox(height: 10),
          _FilePathChips(paths: entry.filePaths, onTap: onOpenFile),
        ],
        if (!entry.streaming && entry.text.isNotEmpty) ...[
          const SizedBox(height: 4),
          Row(
            children: [
              InkWell(
                borderRadius: AppShape.radiusSm,
                onTap: () {
                  unawaited(Clipboard.setData(ClipboardData(text: entry.text)));
                  ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('已复制回复内容')));
                },
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(AppIcons.copy, size: 15, color: dsh.textTertiary),
                      const SizedBox(width: 4),
                      Text('复制', style: TextStyle(fontSize: 12, color: dsh.textTertiary)),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ],
      ],
    );
  }
}

/// Borderless 32dp tool step row matching native DSH-Go's `ToolRow` (`StreamRowFrame` + `ToolGlyph` + `StreamThread`).
class _RemoteStreamToolRow extends StatefulWidget {
  const _RemoteStreamToolRow({
    required this.tool,
    required this.onOpenFile,
    this.onExpandDetail,
  });

  final RemoteToolStep tool;
  final ValueChanged<String> onOpenFile;
  final VoidCallback? onExpandDetail;

  @override
  State<_RemoteStreamToolRow> createState() => _RemoteStreamToolRowState();
}

class _RemoteStreamToolRowState extends State<_RemoteStreamToolRow> {
  bool _expanded = false;

  bool get _hasDetail =>
      (widget.tool.output != null && widget.tool.output!.trim().isNotEmpty) ||
      widget.tool.filePaths.isNotEmpty ||
      widget.onExpandDetail != null;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dsh = DshColors.of(context);
    final tool = widget.tool;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        StreamRowFrame(
          onTap: _hasDetail ? () => setState(() => _expanded = !_expanded) : null,
          child: Row(
            children: [
              StreamLead(child: ToolGlyph(name: mapRemoteToolGlyphName(tool.name))),
              const SizedBox(width: StreamRow.gap),
              Expanded(
                child: Text(
                  tool.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: StreamRow.label(context),
                ),
              ),
              const SizedBox(width: 6),
              if (tool.isRunning)
                const SizedBox(width: 13, height: 13, child: CircularProgressIndicator(strokeWidth: 1.8))
              else if (tool.isFailed)
                Icon(Icons.error_outline_rounded, size: 15, color: scheme.error)
              else if (_hasDetail)
                StreamChevron(open: _expanded)
              else
                Icon(Icons.check_rounded, size: 14, color: dsh.textTertiary),
            ],
          ),
        ),
        if (_expanded && _hasDetail)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: StreamThread(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (tool.filePaths.isNotEmpty) ...[
                    _FilePathChips(paths: tool.filePaths, onTap: widget.onOpenFile),
                    const SizedBox(height: 6),
                  ],
                  if (tool.output != null && tool.output!.trim().isNotEmpty)
                    Container(
                      width: double.infinity,
                      decoration: ShapeDecoration(
                        color: dsh.codeWellBg,
                        shape: AppShape.card,
                      ),
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                      child: CodeBlock(
                        code: tool.output!.length > 2400 ? '${tool.output!.substring(0, 2400)}…' : tool.output!,
                        embedded: true,
                        dense: true,
                        maxHeight: 240,
                      ),
                    ),
                  if (widget.onExpandDetail != null) ...[
                    const SizedBox(height: 4),
                    TextButton.icon(
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                      ),
                      onPressed: widget.onExpandDetail,
                      icon: const Icon(Icons.unfold_more_rounded, size: 15),
                      label: const Text('展开完整输出', style: TextStyle(fontSize: 12)),
                    ),
                  ],
                ],
              ),
            ),
          ),
      ],
    );
  }
}

class _FilePathChips extends StatelessWidget {
  const _FilePathChips({required this.paths, required this.onTap});

  final List<String> paths;
  final ValueChanged<String> onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = scheme.brightness == Brightness.dark;
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: [
        for (final path in paths.take(6))
          Material(
            color: scheme.surfaceContainerHighest.withValues(alpha: isDark ? 0.55 : 0.7),
            shape: AppShape.outlined(scheme.outlineVariant.withValues(alpha: 0.45), radius: AppShape.sm),
            child: InkWell(
              borderRadius: AppShape.radiusSm,
              onTap: () => onTap(path),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(6, 5, 10, 5),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    FileGlyph(name: remoteWorkspaceBasename(path), size: 20),
                    const SizedBox(width: 6),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 190),
                      child: Text(
                        remoteWorkspaceBasename(path),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: scheme.onSurface),
                      ),
                    ),
                    const SizedBox(width: 3),
                    Icon(Icons.open_in_new_rounded, size: 12, color: scheme.primary),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _ImageStrip extends ConsumerWidget {
  const _ImageStrip({required this.images});

  final List<RemoteChatImage> images;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (final img in images) _RemoteInlineImageCard(image: img),
      ],
    );
  }
}

class _RemoteInlineImageCard extends ConsumerStatefulWidget {
  const _RemoteInlineImageCard({required this.image});

  final RemoteChatImage image;

  @override
  ConsumerState<_RemoteInlineImageCard> createState() => _RemoteInlineImageCardState();
}

class _RemoteInlineImageCardState extends ConsumerState<_RemoteInlineImageCard> {
  Uint8List? _bytes;
  bool _loading = false;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _initImage();
  }

  void _initImage() {
    final rawB64 = widget.image.base64Data;
    if (rawB64 != null && rawB64.isNotEmpty) {
      try {
        _bytes = base64Decode(rawB64);
        return;
      } catch (_) {
        _failed = true;
        return;
      }
    }
    if (widget.image.attachmentId != null || widget.image.path != null) {
      unawaited(_loadRemoteBytes());
    }
  }

  Future<void> _loadRemoteBytes() async {
    setState(() => _loading = true);
    try {
      Uint8List? data;
      final ctrl = ref.read(remoteAgentChatProvider.notifier);
      if (widget.image.attachmentId != null) {
        data = await ctrl.readCodexAttachment(widget.image.attachmentId!);
      } else if (widget.image.path != null) {
        final content = await ctrl.readWorkspaceFileBytes(widget.image.path!);
        data = content.bytes;
      }
      if (!mounted) return;
      setState(() {
        _bytes = data;
        _loading = false;
        _failed = data == null || data.isEmpty;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _failed = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final title = widget.image.path != null ? remoteWorkspaceBasename(widget.image.path!) : '图片附件';
    if (_bytes != null) {
      return GestureDetector(
        onTap: () => unawaited(openRemoteImageViewer(context, title: title, bytes: _bytes!)),
        child: ClipRRect(
          borderRadius: AppShape.radiusMd,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 220, maxHeight: 180),
            child: Image.memory(_bytes!, fit: BoxFit.cover),
          ),
        ),
      );
    }
    return Container(
      width: 120,
      height: 84,
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.5),
        borderRadius: AppShape.radiusMd,
      ),
      alignment: Alignment.center,
      child: _loading
          ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
          : InkWell(
              onTap: _failed ? _loadRemoteBytes : null,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.image_outlined, size: 22, color: scheme.onSurfaceVariant),
                  const SizedBox(height: 4),
                  Text(
                    _failed ? '点击重试' : title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
                  ),
                ],
              ),
            ),
    );
  }
}

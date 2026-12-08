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

import '../../remote/link_status.dart' show HostLinkPhase;
import '../../state/attachments.dart'
    show
        DraftAttachment,
        PickedAttachments,
        attachmentBudgetProblem,
        attachmentPickerProvider,
        attachmentProblem,
        maxAttachments,
        totalAttachmentBytes;
import '../../state/composer_quote.dart' show composerQuoteProvider, withQuote;
import '../../state/connection_state.dart';
import '../../state/draft_store.dart' show ChatDraft, DraftStore, draftStoreProvider;
import '../../ui/chat/chat_header.dart';
import '../../ui/chat/composer.dart';
import '../../ui/chat/render/code_block.dart';
import '../../ui/chat/render/markdown_body.dart';
import '../../ui/chat/widgets/attachments.dart' show AttachButton, AttachSource, ComposerTray;
import '../../ui/chat/widgets/notice_row.dart' show ErrorBanner;
import '../../ui/chat/widgets/plus_panel.dart' show PlusPanelMetrics;
import '../../ui/chat/widgets/quote_chip.dart' show ComposerTrayStack, QuoteChip;
import '../../ui/chat/widgets/stream_row.dart';
import '../../ui/chat/widgets/thinking_pill.dart';
import '../../ui/chat/widgets/user_bubble.dart';
import '../../ui/common/app_sheet.dart';
import '../../ui/common/fluid_bits.dart';
import '../../ui/common/pressable.dart';
import '../../ui/common/smooth_size.dart';
import '../../ui/common/status_dot.dart';
import '../../ui/common/tool_glyph.dart';
import '../../ui/files/file_glyph.dart';
import '../../ui/theme/app_icons.dart';
import '../../ui/theme/theme.dart';
import '../remote_agent_models.dart';
import '../remote_agent_state.dart';
import 'remote_agent_file_viewer.dart';
import 'remote_agent_model_sheet.dart';
import 'remote_agent_quota_sheet.dart';

class RemoteAgentChatScreen extends ConsumerStatefulWidget {
  const RemoteAgentChatScreen({
    super.key,
    required this.onOpenDrawer,
    this.onOpenQuickPanel,
  });

  final VoidCallback onOpenDrawer;
  final VoidCallback? onOpenQuickPanel;

  @override
  ConsumerState<RemoteAgentChatScreen> createState() => _RemoteAgentChatScreenState();
}

class _RemoteAgentChatScreenState extends ConsumerState<RemoteAgentChatScreen> {
  final _inputController = TextEditingController();
  final _focusNode = FocusNode();
  final _scrollController = ScrollController();
  final _scrolledUnder = ValueNotifier<double>(0);
  final _showJumpToBottom = ValueNotifier<bool>(false);
  List<DraftAttachment> _drafts = const [];
  late final DraftStore _draftStore;
  String _activeDraftKey = 'codex:new';
  bool _swappingDraft = false;
  bool _draftEdited = false;

  @override
  void initState() {
    super.initState();
    _draftStore = ref.read(draftStoreProvider.notifier);
    _activeDraftKey = _computeCurrentDraftKey();
    _restoreDraftForKey(_activeDraftKey, notify: false);
    _inputController.addListener(_onInputChanged);
    _scrollController.addListener(_onScroll);
    ref.listenManual(draftStoreProvider.select((s) => s.loaded), (_, loaded) {
      if (loaded && !_draftEdited && mounted) {
        _restoreDraftForKey(_activeDraftKey, notify: true);
      }
    });
  }

  String _computeCurrentDraftKey() {
    final backend = ref.read(remoteAgentBackendProvider);
    final agyBackend = ref.read(remoteAgentAgyBackendProvider);
    final convId = ref.read(remoteAgentChatProvider).conversation?.id;
    return remoteAgentDraftKey(kind: backend, agyBackendId: agyBackend, conversationId: convId);
  }

  void _onInputChanged() {
    if (_swappingDraft) return;
    _draftEdited = true;
    _draftStore.save(_activeDraftKey, _inputController.text, _drafts);
  }

  void _persistCurrentDraft() {
    _draftStore.save(_activeDraftKey, _inputController.text, _drafts);
  }

  void _restoreDraftForKey(String key, {required bool notify}) {
    final ChatDraft? saved = ref.read(draftStoreProvider).drafts[key];
    _swappingDraft = true;
    final text = saved?.text ?? '';
    _inputController.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    _swappingDraft = false;
    final nextAttachments = saved?.attachments ?? const <DraftAttachment>[];
    if (notify) {
      setState(() => _drafts = List<DraftAttachment>.of(nextAttachments));
    } else {
      _drafts = List<DraftAttachment>.of(nextAttachments);
    }
  }

  void _switchDraftKeyIfNeeded(String nextKey) {
    if (nextKey == _activeDraftKey) return;
    _persistCurrentDraft();
    _activeDraftKey = nextKey;
    _draftEdited = false;
    _restoreDraftForKey(nextKey, notify: true);
  }

  void _onScroll() {
    if (!_scrollController.hasClients) return;
    final pos = _scrollController.position;
    final v = (pos.pixels / 16.0).clamp(0.0, 1.0);
    if ((v - _scrolledUnder.value).abs() > 0.02) {
      _scrolledUnder.value = v;
    }
    final farFromBottom = (pos.maxScrollExtent - pos.pixels) > 220.0;
    if (farFromBottom != _showJumpToBottom.value) {
      _showJumpToBottom.value = farFromBottom;
    }
  }

  @override
  void dispose() {
    _persistCurrentDraft();
    unawaited(_draftStore.flush());
    _inputController.removeListener(_onInputChanged);
    _scrollController.removeListener(_onScroll);
    _inputController.dispose();
    _focusNode.dispose();
    _scrollController.dispose();
    _scrolledUnder.dispose();
    _showJumpToBottom.dispose();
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
      _showJumpToBottom.value = false;
    });
  }

  Future<void> _send() async {
    final outgoingKey = _activeDraftKey;
    final quote = ref.read(composerQuoteProvider)[outgoingKey];
    final rawText = _inputController.text.trim();
    if (rawText.isEmpty && _drafts.isEmpty && quote == null) return;
    final composedText = quote != null ? withQuote(quote, rawText) : rawText;
    final outgoingDrafts = List<DraftAttachment>.of(_drafts);

    _swappingDraft = true;
    _inputController.clear();
    _swappingDraft = false;
    if (_drafts.isNotEmpty) {
      setState(() => _drafts = const []);
    }
    _draftStore.clear(outgoingKey);
    ref.read(composerQuoteProvider.notifier).clear(outgoingKey);

    _scrollToBottom();
    await ref.read(remoteAgentChatProvider.notifier).sendMessage(composedText, attachments: outgoingDrafts);
    _scrollToBottom();
  }

  void _startNewChat() {
    _persistCurrentDraft();
    ref.read(remoteAgentChatProvider.notifier).startNewChat();
  }

  void _quoteMessage(String passage) {
    final clean = passage.trim();
    if (clean.isEmpty) return;
    ref.read(composerQuoteProvider.notifier).set(_activeDraftKey, clean);
    _focusNode.requestFocus();
  }

  Future<void> _showMessageActions(RemoteChatEntry entry) async {
    final text = entry.text.trim();
    if (text.isEmpty) return;
    await showAppSheet<void>(
      context,
      glass: true,
      builder: (sheetCtx) => SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ListTile(
                leading: Icon(AppIcons.copy, size: 20),
                title: const Text('复制文本'),
                shape: RoundedRectangleBorder(borderRadius: AppShape.radiusMd),
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  unawaited(Clipboard.setData(ClipboardData(text: text)));
                  if (mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('已复制内容')));
                  }
                },
              ),
              ListTile(
                leading: Icon(AppIcons.quote, size: 20),
                title: const Text('引用回复'),
                shape: RoundedRectangleBorder(borderRadius: AppShape.radiusMd),
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  _quoteMessage(text);
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _pickNewChatWorkspace() async {
    final catalog = ref.read(remoteAgentCatalogProvider);
    final workspaces = catalog.workspaces;
    if (workspaces.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('暂无可用工作区，可先刷新主机列表')));
      }
      return;
    }
    final picked = await showAppSheet<String>(
      context,
      glass: true,
      builder: (sheetCtx) => SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
                child: Text(
                  '选择新对话工作区',
                  style: Theme.of(sheetCtx).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                ),
              ),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 340),
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    for (final ws in workspaces)
                      ListTile(
                        leading: const Icon(Icons.folder_outlined, size: 20),
                        title: Text(ws.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                        subtitle: Text(ws.path, maxLines: 1, overflow: TextOverflow.ellipsis),
                        trailing: catalog.selectedWorkspacePath == ws.path
                            ? Icon(Icons.check_rounded, size: 18, color: Theme.of(sheetCtx).colorScheme.primary)
                            : null,
                        shape: RoundedRectangleBorder(borderRadius: AppShape.radiusMd),
                        onTap: () => Navigator.of(sheetCtx).pop(ws.path),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (picked != null && mounted) {
      ref.read(remoteAgentCatalogProvider.notifier).selectWorkspace(picked);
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
      final next = [..._drafts, ...ok];
      setState(() => _drafts = next);
      _draftEdited = true;
      _draftStore.save(_activeDraftKey, _inputController.text, next);
    }
    if (problem != null && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(problem)));
    }
  }

  void _removeDraft(DraftAttachment a) {
    final next = [for (final d in _drafts) if (d.id != a.id) d];
    setState(() => _drafts = next);
    _draftEdited = true;
    _draftStore.save(_activeDraftKey, _inputController.text, next);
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
    final catalog = ref.watch(remoteAgentCatalogProvider);
    final chat = ref.watch(remoteAgentChatProvider);
    final connected = ref.watch(remoteAgentRpcProvider) != null;
    final linkStatus = ref.watch(remoteHostLinkStatusProvider);
    final hostLabel = ref.watch(activeConnectionProvider).value?.label ?? '远程主机';
    final scheme = Theme.of(context).colorScheme;
    final dsh = DshColors.of(context);
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    final bottomPad = MediaQuery.paddingOf(context).bottom;
    final headerHeight = ChatHeader.heightOf(context);
    final isNewChat = chat.conversation == null;

    // Keep per-conversation draft isolated & persisted in native DraftStore.
    final nextDraftKey = remoteAgentDraftKey(
      kind: backend,
      agyBackendId: activeAgyBackend,
      conversationId: chat.conversation?.id,
    );
    if (nextDraftKey != _activeDraftKey) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _switchDraftKeyIfNeeded(nextDraftKey);
      });
    }
    final quote = ref.watch(composerQuoteProvider.select((m) => m[nextDraftKey]));

    // Jump to bottom on conversation switch; animate on newly appended entries (not when loading older).
    ref.listen<(String?, int, bool)>(
      remoteAgentChatProvider.select((s) => (s.conversation?.id, s.entries.length, s.loadingOlder)),
      (prev, next) {
        if (prev?.$1 != next.$1) {
          _scrolledUnder.value = 0;
          _showJumpToBottom.value = false;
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
    final title = isNewChat ? '新对话' : chat.conversation!.title;

    final (StatusTone tone, String statusLabel) = () {
      if (!connected) {
        return switch (linkStatus.phase) {
          HostLinkPhase.connecting || HostLinkPhase.reconnecting => (StatusTone.busy, '重连中'),
          HostLinkPhase.failed => (StatusTone.error, '连接断开'),
          _ => (StatusTone.idle, '未连接'),
        };
      }
      if (chat.uploading) return (StatusTone.busy, chat.uploadStatus ?? '上传中');
      if (chat.streaming) return (StatusTone.busy, '生成中');
      if (chat.loading) return (StatusTone.busy, '加载中');
      if (chat.syncing) return (StatusTone.ok, '同步中');
      return (StatusTone.ok, backendDisplay);
    }();

    final selectedWorkspacePath =
        chat.conversation?.cwd ??
        catalog.selectedWorkspacePath ??
        (catalog.workspaces.isNotEmpty ? catalog.workspaces.first.path : null);
    final wsFolder = selectedWorkspacePath != null && selectedWorkspacePath.isNotEmpty
        ? remoteWorkspaceBasename(selectedWorkspacePath)
        : null;
    final detailLabel = wsFolder != null ? '$hostLabel · $wsFolder' : hostLabel;

    final itemCount = chat.entries.length + (chat.hasMoreHistory ? 1 : 0);
    final isDangerPerm = chat.permissionPreset == 'danger-full-access';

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
                  ? _RemoteEmptyState(
                      backend: backend,
                      backendDisplay: backendDisplay,
                      isNewChat: isNewChat,
                      connected: connected,
                      workspaceName: wsFolder,
                      selectedModelName: chat.selectedModel?.displayName,
                      headerHeight: headerHeight,
                      onPickWorkspace: _pickNewChatWorkspace,
                      onReconnect: () => unawaited(reconnectRemoteHost(ref)),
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
                            onLongPress: () => unawaited(_showMessageActions(entry)),
                            onQuote: entry.text.trim().isNotEmpty ? () => _quoteMessage(entry.text) : null,
                          ),
                        );
                      },
                    ),
            ),

            // Host disconnect / reconnect banner (one-tap reconnect matching DSH ErrorBanner)
            if (!connected)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                child: ErrorBanner(
                  info: linkStatus.phase == HostLinkPhase.connecting || linkStatus.phase == HostLinkPhase.reconnecting,
                  message: linkStatus.phase == HostLinkPhase.reconnecting
                      ? '主机连接已断开，正在尝试自动重连…'
                      : (linkStatus.error?.message ?? '远程主机连接已断开，请点击重连刷新'),
                  action: (
                    label: '重连主机',
                    onPressed: () => unawaited(reconnectRemoteHost(ref)),
                  ),
                ),
              ),

            // Error banner above composer
            if (chat.error != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                child: ErrorBanner(
                  message: chat.error!,
                  action: !connected
                      ? (label: '重连', onPressed: () => unawaited(reconnectRemoteHost(ref)))
                      : null,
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

            // Permission risk pill above composer (matches DSH PermissionPill when in full-access)
            if (isDangerPerm)
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 0, 14, 6),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: GlassSurface(
                    tier: GlassTier.pill,
                    stadium: true,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    onTap: () => unawaited(showRemoteModeAndPermissionSheet(context, ref)),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.warning_amber_rounded, size: 14, color: dsh.warning),
                        const SizedBox(width: 5),
                        Text(
                          '完全权限',
                          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: dsh.warning),
                        ),
                        const SizedBox(width: 2),
                        Icon(Icons.chevron_right_rounded, size: 14, color: dsh.warning),
                      ],
                    ),
                  ),
                ),
              ),

            // Native DSH-Go Composer with in-composer compact Model Pill footer, QuoteChip, and ComposerTray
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
                footer: _RemoteComposerModelPill(
                  selection: chat.selectedModel,
                  loading: chat.loadingModels,
                  onTap: () {
                    Composer.prepareFooterAction(context);
                    unawaited(showRemoteModelSheet(context, ref));
                  },
                ),
                tray: ComposerTrayStack.maybe(
                  quote: quote == null
                      ? null
                      : QuoteChip(
                          quote: quote,
                          onRemove: () => ref.read(composerQuoteProvider.notifier).clear(nextDraftKey),
                        ),
                  attachments: _drafts.isEmpty ? null : ComposerTray(items: _drafts, onRemove: _removeDraft),
                ),
                hasAttachments: _drafts.isNotEmpty || quote != null,
                onContentInserted: _pasteContent,
                maxLines: Composer.linesFor(context),
                keyboardInset: bottomInset,
              ),
            ),
          ],
        ),

        // Floating jump-to-bottom circular glass key (matching native DSH)
        Positioned(
          right: 16,
          bottom: (bottomInset > 0 ? bottomInset : bottomPad) + 84,
          child: ValueListenableBuilder<bool>(
            valueListenable: _showJumpToBottom,
            builder: (context, show, _) => AnimatedOpacity(
              duration: AppMotion.of(context, AppMotion.quick),
              opacity: show ? 1 : 0,
              child: IgnorePointer(
                ignoring: !show,
                child: SizedBox.square(
                  dimension: 40,
                  child: GlassSurface(
                    tier: GlassTier.chrome,
                    circle: true,
                    onTap: () => _scrollToBottom(animate: true),
                    child: Center(
                      child: Icon(Icons.keyboard_arrow_down_rounded, size: 22, color: scheme.onSurface),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),

        // Floating native DSH-Go ChatHeader:
        // - New chat: top-right shows compact ModelChip (`4 Carbon`, `6.2 Astra`), no `+` button.
        // - Existing chat: single title pill + clickable Quota capsule directly left of `+` (no model chip).
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          child: ChatHeader(
            title: title,
            status: HeaderStatus(tone, statusLabel),
            detail: detailLabel,
            trailing: isNewChat
                ? _RemoteModelChip(
                    selection: chat.selectedModel,
                    loading: chat.loadingModels,
                    onTap: () => unawaited(showRemoteModelSheet(context, ref)),
                  )
                : RemoteQuotaCapsule(selectedModelName: chat.selectedModel?.displayName),
            onOpenDrawer: widget.onOpenDrawer,
            onTitleTap: !isNewChat
                ? (widget.onOpenQuickPanel ?? () => unawaited(showRemoteWorkspaceBrowser(context, ref)))
                : null,
            onNewChat: isNewChat ? null : _startNewChat,
            scrolledUnder: _scrolledUnder,
          ),
        ),
      ],
    );
  }
}

/// Top-bar compact model capsule shown ONLY on New Chat, matching native DSH's `ModelChip`.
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
    final name = selection?.shortDisplayName ?? (loading ? '模型…' : '选择模型');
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

/// In-composer model switch pill matching native DSH's [ComposerModelPill] inside `Composer.footer`.
class _RemoteComposerModelPill extends StatelessWidget {
  const _RemoteComposerModelPill({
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
    final name = selection?.shortDisplayName ?? (loading ? '加载模型…' : '选择模型');
    final effort = selection?.reasoningEffort;
    final effortText = (effort != null && effort.isNotEmpty) ? formatRemoteEffortLabel(effort) : null;
    final label = effortText != null ? '$name $effortText' : name;

    return Pressable(
      behavior: HitTestBehavior.translucent,
      child: InkResponse(
        onTap: onTap,
        highlightShape: BoxShape.rectangle,
        borderRadius: AppShape.radiusLg,
        child: Container(
          constraints: const BoxConstraints(minHeight: 36, maxWidth: 185),
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: ShapeDecoration(
            color: colors.onSurface.withValues(alpha: 0.06),
            shape: const StadiumBorder(),
          ),
          child: Center(
            widthFactor: 1,
            heightFactor: 1,
            child: SmoothSize(
              duration: AppMotion.of(context, AppMotion.quick),
              curve: AppMotion.std,
              alignment: AlignmentDirectional.centerStart,
              child: FluidTextSwap(
                value: label,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Flexible(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelMedium?.copyWith(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w500,
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                    const SizedBox(width: 2),
                    Icon(AppIcons.expand, size: 14, color: colors.onSurfaceVariant),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Airy DSH-aligned empty state with workspace selector & live quota pill on New Chat.
class _RemoteEmptyState extends ConsumerWidget {
  const _RemoteEmptyState({
    required this.backend,
    required this.backendDisplay,
    required this.isNewChat,
    required this.connected,
    required this.workspaceName,
    required this.selectedModelName,
    required this.headerHeight,
    required this.onPickWorkspace,
    required this.onReconnect,
  });

  final RemoteAgentKind backend;
  final String backendDisplay;
  final bool isNewChat;
  final bool connected;
  final String? workspaceName;
  final String? selectedModelName;
  final double headerHeight;
  final VoidCallback onPickWorkspace;
  final VoidCallback onReconnect;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dsh = DshColors.of(context);

    return Padding(
      padding: EdgeInsets.fromLTRB(24, headerHeight + 12, 24, 12),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 52,
              height: 52,
              decoration: ShapeDecoration(
                color: colors.primary.withValues(alpha: 0.1),
                shape: Squircle.border(16),
              ),
              child: Icon(
                backend == RemoteAgentKind.codex ? Icons.terminal_rounded : Icons.auto_awesome_rounded,
                size: 26,
                color: colors.primary,
              ),
            ),
            const SizedBox(height: 14),
            Text(
              isNewChat ? '$backendDisplay 新对话' : '开始对话',
              style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 6),
            Text(
              connected
                  ? '直接输入消息开始，或右滑打开抽屉、左滑查看会话与文件'
                  : '当前与电脑主机断开连接，点击下方按钮重连',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: dsh.textTertiary, height: 1.45),
            ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: [
                if (isNewChat && connected)
                  GlassSurface(
                    tier: GlassTier.pill,
                    stadium: true,
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    onTap: onPickWorkspace,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.folder_outlined, size: 15, color: colors.primary),
                        const SizedBox(width: 6),
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 160),
                          child: Text(
                            workspaceName ?? '选择工作区',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: colors.onSurface),
                          ),
                        ),
                        const SizedBox(width: 2),
                        Icon(AppIcons.expand, size: 14, color: dsh.textTertiary),
                      ],
                    ),
                  ),
                if (isNewChat && connected)
                  RemoteQuotaCapsule(selectedModelName: selectedModelName),
                if (!connected)
                  FilledButton.tonalIcon(
                    onPressed: onReconnect,
                    icon: const Icon(Icons.refresh_rounded, size: 17),
                    label: const Text('重新连接主机'),
                  ),
              ],
            ),
          ],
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
    this.onLongPress,
    this.onQuote,
  });

  final RemoteChatEntry entry;
  final ValueChanged<String> onOpenFile;
  final void Function(String toolId, String detailId) onExpandDetail;
  final VoidCallback? onLongPress;
  final VoidCallback? onQuote;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dsh = DshColors.of(context);

    // 1. User message -> native DSH UserBubble + long-press copy/quote
    if (entry.role == RemoteMessageRole.user) {
      final hasVisualAttachments = entry.images.isNotEmpty || entry.filePaths.isNotEmpty;
      return GestureDetector(
        onLongPress: entry.text.trim().isNotEmpty ? onLongPress : null,
        child: UserBubble(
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
    return GestureDetector(
      onLongPress: !entry.streaming && entry.text.trim().isNotEmpty ? onLongPress : null,
      child: Column(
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
                if (onQuote != null) ...[
                  const SizedBox(width: 8),
                  InkWell(
                    borderRadius: AppShape.radiusSm,
                    onTap: onQuote,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(AppIcons.quote, size: 15, color: dsh.textTertiary),
                          const SizedBox(width: 4),
                          Text('引用', style: TextStyle(fontSize: 12, color: dsh.textTertiary)),
                        ],
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ],
        ],
      ),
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

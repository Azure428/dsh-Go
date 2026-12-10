// [custom:remote-agents]
// Production-grade, 1:1 DSH-native aligned chat screen for remote Codex,
// Antigravity (ACP), and on-device PRoot Codex sessions.
//
// Unified with native DSH across:
// - CustomMultiChildLayout + BackdropVeil fade under composer + ChatTextScale
// - Feel haptics & sound cues (StreamTexture, tool beats, send, settle/done/error, approval)
// - Native top 48dp 16dp QuietArc history header + automatic scroll-near-top pagination
// - Finger-respecting smart bottom-pinning + 44dp RemoteJumpToBottom with unread dot & approval pill
// - Native TypingIndicator handoff, ThinkingPill, ToolRow, TurnProcess, MarkdownBody(reveal)
// - Native ChatEmptyState, RemoteActivityStripSlot, PermissionPill/StripRiskChip, RemoteApprovalCard
// - Lossless draft give-back on send failure & AppLifecycleState.resumed self-healing

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../../notify/chat_alerts.dart' show AlertKind;
import '../../remote/link_status.dart' show HostLinkPhase;
import '../../speech/read_aloud.dart' show readAloudProvider;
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
import '../../state/settings_state.dart' show settingsProvider;
import '../../ui/chat/activity_copy.dart' show extractNarration;
import '../../ui/chat/chat_header.dart';
import '../../ui/chat/composer.dart';
import '../../ui/chat/empty_state.dart';
import '../../ui/chat/run_info.dart' show ActivityKind, AfterTool, RunActivity;
import '../../ui/chat/widgets/attachments.dart' show AttachButton, AttachSource, ComposerTray;
import '../../ui/chat/widgets/message_actions.dart'
    show MessageAction, copyMessage, showMessageMenu, showSelectTextSheet;
import '../../ui/chat/widgets/notice_row.dart' show ErrorBanner;
import '../../ui/chat/widgets/permission_pill.dart';
import '../../ui/chat/widgets/plus_panel.dart' show PlusPanelMetrics;
import '../../ui/chat/widgets/quote_chip.dart' show ComposerTrayStack, QuoteChip;
import '../../ui/chat/widgets/user_bubble.dart';
import '../../ui/common/app_sheet.dart';
import '../../ui/common/fluid_bits.dart';
import '../../ui/common/pressable.dart';
import '../../ui/common/sheet_title_bar.dart';
import '../../ui/common/smooth_size.dart';
import '../../ui/common/status_dot.dart';
import '../../ui/pets/pet_perch.dart';
import '../../ui/speech/speech_ui.dart' show readAloudReply;
import '../../ui/theme/app_icons.dart';
import '../../ui/theme/theme.dart';
import '../local_codex_bridge.dart';
import '../remote_agent_models.dart';
import '../remote_agent_state.dart';
import 'local_codex_setup_sheet.dart';
import 'remote_agent_chat_widgets.dart';
import 'remote_agent_file_viewer.dart';
import 'remote_agent_model_sheet.dart';
import 'remote_agent_pet.dart';
import 'remote_agent_quota_sheet.dart';
import 'remote_agent_session_list.dart' show RemoteAgentDrawerControls;

/// Matches native `ChatScreen._feelDoneAfter`: turns >= 10s play full done beat + chime;
/// shorter watched turns land with quiet settle.
const _kFeelDoneAfter = Duration(seconds: 10);

String? _streamingAssistantText(RemoteAgentChatState s) {
  final last = s.entries.lastOrNull;
  if (last == null || last.role != RemoteMessageRole.assistant || !last.streaming) return null;
  return last.text;
}

(int, int, int) _streamingToolBeats(RemoteAgentChatState s) {
  final last = s.entries.lastOrNull;
  if (last == null || last.role != RemoteMessageRole.assistant) return (0, 0, 0);
  var started = 0;
  var done = 0;
  var failed = 0;
  for (final t in last.tools) {
    started++;
    if (t.isFailed) {
      failed++;
    } else if (!t.isRunning) {
      done++;
    }
  }
  return (started, done, failed);
}

enum _RemoteSlot { body, veil, header, composer }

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

class _RemoteAgentChatScreenState extends ConsumerState<RemoteAgentChatScreen> with WidgetsBindingObserver {
  final _inputController = TextEditingController();
  final _focusNode = FocusNode();
  late final _scrollController = _RemoteTopBoundedScrollController(_leadingBoundary);
  final _centerKey = GlobalKey();
  final _beforeKey = GlobalKey();
  final _historyKey = GlobalKey();
  final _scrolledUnder = ValueNotifier<double>(0);
  final _showJumpToBottom = ValueNotifier<bool>(false);
  final _hasNew = ValueNotifier<bool>(false);
  final _veilHeight = ValueNotifier<double>(0);

  /// Native DSH streaming reply texture (words / paragraph / code haptic beats).
  final _texture = StreamTexture();

  List<DraftAttachment> _drafts = const [];
  late final DraftStore _draftStore;
  String _activeDraftKey = 'codex:new';
  bool _swappingDraft = false;
  bool _draftEdited = false;
  String? _branchingEntryId;
  bool _regenerating = false;

  // Center-anchored two-sliver split state (mirrors native DSH ChatList).
  // Entries [0 .. _split - 1] live in `_beforeKey` growing upward from `_centerKey`,
  // so prepending older history pages never moves the viewport or cascades.
  // Entries [_split .. length - 1] live in `_centerKey` growing downward.
  int _split = 0;
  String? _lastSplitConvId;
  int _lastHistoryVersion = -1;
  int _lastEntryCount = 0;
  String? _lastFirstEntryId;
  double _anchorPixels = 0;
  double _lastHeaderHeight = 0;

  // Finger-respecting auto-follow state (mirrors native ChatList).
  bool _pinned = true;
  bool _held = false;
  int _fingers = 0;
  bool _followScheduled = false;
  bool _userStopped = false;
  int? _lastTurnStartMs;
  DateTime? _pausedAt;

  double? _leadingBoundary() {
    final before = _beforeKey.currentContext?.findRenderObject();
    final header = _historyKey.currentContext?.findRenderObject();
    if (before is! RenderSliver || header is! RenderSliver) return null;
    final rows = before.geometry?.scrollExtent;
    final history = header.geometry?.scrollExtent;
    if (rows == null || history == null) return null;
    return _anchorPixels - rows - history - _lastHeaderHeight - AppSpace.sm;
  }

  void _syncSplitFor(RemoteAgentChatState chat) {
    final convId = chat.conversation?.id;
    final version = chat.historyVersion;
    final count = chat.entries.length;
    final firstId = count > 0 ? chat.entries.first.id : null;

    if (convId != _lastSplitConvId || version != _lastHistoryVersion) {
      _lastSplitConvId = convId;
      _lastHistoryVersion = version;
      _lastEntryCount = count;
      _lastFirstEntryId = firstId;
      // Put authoritative loaded history into the upward-growing reverse segment so
      // `pixels == 0` lands with the latest message right above the composer (0px jump).
      _split = count;
      return;
    }

    // Older history page prepended at index 0: advance `_split` by the prepended count
    // so every existing row in `_beforeKey` keeps its exact offset above `_centerKey`.
    if (count > _lastEntryCount && firstId != null && _lastFirstEntryId != null && firstId != _lastFirstEntryId) {
      final delta = count - _lastEntryCount;
      _split = (_split + delta).clamp(0, count);
    } else if (_split > count) {
      _split = count;
    }

    _lastEntryCount = count;
    _lastFirstEntryId = firstId;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _draftStore = ref.read(draftStoreProvider.notifier);
    _activeDraftKey = _computeCurrentDraftKey();
    _restoreDraftForKey(_activeDraftKey, notify: false);
    _inputController.addListener(_onInputChanged);
    ref.listenManual(draftStoreProvider.select((s) => s.loaded), (_, loaded) {
      if (loaded && !_draftEdited && mounted) {
        _restoreDraftForKey(_activeDraftKey, notify: true);
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) {
      _pausedAt ??= DateTime.now();
      return;
    }
    if (state == AppLifecycleState.resumed && mounted) {
      final pausedAt = _pausedAt;
      _pausedAt = null;
      final away = pausedAt == null ? null : DateTime.now().difference(pausedAt);
      // Do NOT unconditionally tear down a healthy live stream on resume:
      // `resumeActiveConversation` probes if away >= 5s and only resubscribes
      // when the stream dropped or the RPC session changed.
      unawaited(ref.read(remoteAgentChatProvider.notifier).resumeActiveConversation(awayDuration: away));
    }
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
    ref.read(readAloudProvider.notifier).stop();
    _persistCurrentDraft();
    _activeDraftKey = nextKey;
    _draftEdited = false;
    _texture.reset();
    _restoreDraftForKey(nextKey, notify: true);
  }

  bool _atBottom([double slop = 28]) {
    if (!_scrollController.hasClients) return true;
    final pos = _scrollController.position;
    return pos.maxScrollExtent - pos.pixels <= slop;
  }

  bool _onScrollNotification(ScrollNotification n) {
    if (n.depth != 0) return false;
    final metrics = n.metrics;
    final v = ((metrics.pixels - metrics.minScrollExtent) / 24.0).clamp(0.0, 1.0);
    if ((v - _scrolledUnder.value).abs() > 0.02) {
      _scrolledUnder.value = v;
    }

    if (n is UserScrollNotification) {
      _held = false;
      if (n.direction == ScrollDirection.forward) {
        // Finger dragging down to read earlier messages: never fight the user.
        _pinned = false;
      } else if (n.direction == ScrollDirection.reverse && _atBottom(32)) {
        _pinned = true;
      }
    } else if (n is ScrollEndNotification) {
      _pinned = _atBottom(32);
    } else if (n is ScrollUpdateNotification && n.dragDetails != null) {
      // Dismiss keyboard on user drag, matching native ChatList.
      if (_focusNode.hasFocus) _focusNode.unfocus();
      _pinned = _atBottom(32);
    }

    final far = !_atBottom(_showJumpToBottom.value ? 24 : 160);
    if (_showJumpToBottom.value != far) {
      _showJumpToBottom.value = far;
    }
    if (!far && _hasNew.value) {
      _hasNew.value = false;
    }

    // Automatic seamless older-history pagination when nearing top (matches native ChatList <= 800dp).
    // Never fire while pinned at the bottom of a scrollable chat so idle frames never jump history.
    final isIdleAtBottom = _pinned && metrics.maxScrollExtent > metrics.minScrollExtent;
    if (!isIdleAtBottom && metrics.pixels - metrics.minScrollExtent <= 800) {
      final chat = ref.read(remoteAgentChatProvider);
      if (chat.hasMoreHistory &&
          !chat.loadingOlder &&
          !chat.loading &&
          !chat.syncing &&
          chat.entries.isNotEmpty) {
        unawaited(ref.read(remoteAgentChatProvider.notifier).loadOlderHistory());
      }
    }
    return false;
  }

  void _followBottom({bool animate = false, bool force = false}) {
    if (!force && (!_pinned || _held || _fingers > 0)) return;
    if (_followScheduled && !force) return;
    _followScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _followScheduled = false;
      if (!mounted || !_scrollController.hasClients) return;
      if (!force && (!_pinned || _held || _fingers > 0)) return;
      final target = _scrollController.position.maxScrollExtent;
      if ((target - _scrollController.position.pixels).abs() < 1.0) return;
      if (animate) {
        unawaited(
          _scrollController.animateTo(
            target,
            duration: AppMotion.of(context, const Duration(milliseconds: 220)),
            curve: Curves.easeOutCubic,
          ),
        );
      } else {
        _scrollController.jumpTo(target);
      }
      _showJumpToBottom.value = false;
      _hasNew.value = false;
    });
  }

  void _jumpToBottom() {
    _pinned = true;
    _held = false;
    _hasNew.value = false;
    _showJumpToBottom.value = false;
    _followBottom(animate: true, force: true);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _persistCurrentDraft();
    unawaited(_draftStore.flush());
    _inputController.removeListener(_onInputChanged);
    _inputController.dispose();
    _focusNode.dispose();
    _scrollController.dispose();
    _scrolledUnder.dispose();
    _showJumpToBottom.dispose();
    _hasNew.dispose();
    _veilHeight.dispose();
    super.dispose();
  }

  void _giveBack(String draftKey, String text, List<DraftAttachment> attachments, {String? quote}) {
    if (quote != null && ref.read(composerQuoteProvider)[draftKey] == null) {
      ref.read(composerQuoteProvider.notifier).set(draftKey, quote);
    }
    if (_activeDraftKey != draftKey) {
      if (ref.read(draftStoreProvider).drafts[draftKey] == null) {
        _draftStore.save(draftKey, text, attachments);
      }
      return;
    }
    if (_drafts.isEmpty && attachments.isNotEmpty) {
      setState(() => _drafts = attachments);
    }
    if (_inputController.text.isEmpty && text.isNotEmpty) {
      _swappingDraft = true;
      _inputController.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      );
      _swappingDraft = false;
    }
    _persistCurrentDraft();
  }

  Future<void> _send() async {
    final outgoingKey = _activeDraftKey;
    final quote = ref.read(composerQuoteProvider)[outgoingKey];
    final rawText = _inputController.text.trim();
    if (rawText.isEmpty && _drafts.isEmpty && quote == null) return;
    final composedText = quote != null ? withQuote(quote, rawText) : rawText;
    final outgoingDrafts = List<DraftAttachment>.of(_drafts);

    ref.read(readAloudProvider.notifier).stop();
    _swappingDraft = true;
    _inputController.clear();
    _swappingDraft = false;
    if (_drafts.isNotEmpty) {
      setState(() => _drafts = const []);
    }
    _draftStore.clear(outgoingKey);
    ref.read(composerQuoteProvider.notifier).clear(outgoingKey);

    _pinned = true;
    _held = false;
    _userStopped = false;
    _followBottom(animate: true, force: true);
    final ok = await ref.read(remoteAgentChatProvider.notifier).sendMessage(composedText, attachments: outgoingDrafts);
    if (!mounted) return;
    if (ok) {
      Feel.cue(Cue.send);
      _followBottom(animate: true, force: true);
    } else {
      _giveBack(outgoingKey, rawText, outgoingDrafts, quote: quote);
    }
  }

  void _startNewChat() {
    Feel.tick();
    _persistCurrentDraft();
    ref.read(remoteAgentChatProvider.notifier).startNewChat();
  }

  void _quoteMessage(String passage) {
    final clean = passage.trim();
    if (clean.isEmpty) return;
    ref.read(composerQuoteProvider.notifier).set(_activeDraftKey, clean);
    _focusNode.requestFocus();
  }

  void _editPrompt(String text) {
    final clean = text.trim();
    if (clean.isEmpty) return;
    _inputController.value = TextEditingValue(
      text: clean,
      selection: TextSelection.collapsed(offset: clean.length),
    );
    _draftEdited = true;
    _persistCurrentDraft();
    _focusNode.requestFocus();
  }

  Future<void> _branchFromEntry(RemoteChatEntry entry) async {
    if (_branchingEntryId != null) return;
    setState(() => _branchingEntryId = entry.id);
    try {
      final forked = await ref.read(remoteAgentChatProvider.notifier).forkConversation();
      if (mounted && forked != null) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('已在新对话中分叉打开')));
      }
    } finally {
      if (mounted) setState(() => _branchingEntryId = null);
    }
  }

  Future<void> _regenerateLast() async {
    if (_regenerating) return;
    setState(() => _regenerating = true);
    try {
      await ref.read(remoteAgentChatProvider.notifier).regenerateLastReply();
    } finally {
      if (mounted) setState(() => _regenerating = false);
    }
  }

  Future<void> _showMessageActions(RemoteChatEntry entry, {required bool isLastAssistant}) async {
    final text = entry.text.trim();
    if (text.isEmpty) return;
    final isUser = entry.role == RemoteMessageRole.user;
    final actions = <MessageAction>[
      MessageAction.copy,
      MessageAction.selectText,
      MessageAction.quote,
      if (!isUser) MessageAction.readAloud,
      if (isUser) MessageAction.edit,
      if (!isUser && isLastAssistant) MessageAction.regenerate,
      if (!isUser && ref.read(remoteAgentChatProvider).conversation != null) MessageAction.branch,
    ];
    final picked = await showMessageMenu(context, text: text, actions: actions);
    if (!mounted || picked == null) return;
    switch (picked) {
      case MessageAction.copy:
        await copyMessage(context, text);
      case MessageAction.selectText:
        await showSelectTextSheet(context, text, markdown: !isUser, onQuote: _quoteMessage);
      case MessageAction.quote:
        _quoteMessage(text);
      case MessageAction.readAloud:
        readAloudReply(context, 'remote:${entry.id}', text);
      case MessageAction.edit:
        _editPrompt(text);
      case MessageAction.regenerate:
        await _regenerateLast();
      case MessageAction.branch:
        await _branchFromEntry(entry);
      default:
        break;
    }
  }

  Future<void> _pickNewChatWorkspace() async {
    final catalog = ref.read(remoteAgentCatalogProvider);
    final workspaces = catalog.workspaces;
    final l10n = context.l10n;
    if (workspaces.isEmpty) {
      await RemoteAgentDrawerControls.addWorkspaceFlow(context);
      return;
    }
    const margin = EdgeInsets.fromLTRB(SheetTitleBar.inset, 0, SheetTitleBar.inset, 12);
    const addAction = '__add_workspace__';
    final picked = await showAppSheet<String>(
      context,
      glass: true,
      isScrollControlled: true,
      builder: (sheetCtx) => SafeArea(
        top: false,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(sheetCtx).height * 0.72),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SheetTitleBar('选择工作区'),
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SheetGroup(
                        margin: margin,
                        children: [
                          for (final ws in workspaces)
                            ListTile(
                              leading: const Icon(AppIcons.workspace, size: 20),
                              title: Text(ws.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                              subtitle: Text(ws.path, maxLines: 1, overflow: TextOverflow.ellipsis),
                              trailing: catalog.selectedWorkspacePath == ws.path
                                  ? Icon(AppIcons.done, size: 18, color: Theme.of(sheetCtx).colorScheme.primary)
                                  : null,
                              onTap: () {
                                Navigator.of(sheetCtx).pop(ws.path);
                              },
                            ),
                        ],
                      ),
                      SheetGroup(
                        margin: margin,
                        children: [
                          ListTile(
                            leading: const Icon(AppIcons.newFolder, size: 20),
                            title: Text(l10n.remoteWorkspaceAdd),
                            onTap: () => Navigator.of(sheetCtx).pop(addAction),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
    if (!mounted || picked == null) return;
    if (picked == addAction) {
      await RemoteAgentDrawerControls.addWorkspaceFlow(context);
      return;
    }
    ref.read(remoteAgentCatalogProvider.notifier).selectWorkspace(picked);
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
              onTap: () {
                Navigator.of(sheetCtx).pop(value);
              },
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
                        leading: Icon(Icons.tune_rounded, size: 19, color: scheme.primary),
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
                            Icon(AppIcons.disclosure, size: 18, color: dsh.textTertiary),
                          ],
                        ),
                        onTap: () {
                          Navigator.of(sheetCtx).pop('model');
                        },
                      ),
                      Divider(height: 1, indent: 48, color: scheme.outlineVariant.withValues(alpha: 0.4)),
                      ListTile(
                        dense: true,
                        leading: Icon(
                          chat.permissionPreset == 'danger-full-access'
                              ? AppIcons.permissionRisky
                              : Icons.shield_outlined,
                          size: 19,
                          color: chat.permissionPreset == 'danger-full-access'
                              ? dsh.warning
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
                            Icon(AppIcons.disclosure, size: 18, color: dsh.textTertiary),
                          ],
                        ),
                        onTap: () {
                          Navigator.of(sheetCtx).pop('permission');
                        },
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

  void _onSuggestion(ChatSuggestion suggestion) {
    _inputController.value = TextEditingValue(
      text: suggestion.prompt,
      selection: TextSelection.collapsed(offset: suggestion.prompt.length),
    );
    _draftEdited = true;
    _persistCurrentDraft();
    _focusNode.requestFocus();
  }

  ({RunActivity activity, int speedLevel}) _activityInfo(RemoteAgentChatState chat) {
    final turnStart = chat.turnStartedAtMs != null
        ? DateTime.fromMillisecondsSinceEpoch(chat.turnStartedAtMs!)
        : null;
    final last = chat.entries.lastOrNull;
    final tools = (last != null && last.role == RemoteMessageRole.assistant && last.streaming)
        ? last.tools
        : const <RemoteToolStep>[];
    final completedTools = [for (final t in tools) if (!t.isRunning) t];
    final lastDone = completedTools.lastOrNull;
    final AfterTool? afterTool = lastDone == null
        ? null
        : () {
            final formatted = formatRemoteToolActivity(lastDone);
            final cmd = extractRemoteToolTarget(lastDone);
            return (
              name: formatted.normalizedToolName,
              command: cmd.isEmpty ? null : cmd,
              failed: lastDone.isFailed,
            );
          }();

    if (chat.pendingApprovals.isNotEmpty) {
      final req = chat.pendingApprovals.first;
      final split = splitRemoteToolLabel(req.toolName);
      final approvalDetail = req.detail?.trim().isNotEmpty == true
          ? '${split.verb} ${req.detail!.trim().replaceAll(RegExp(r'\s+'), ' ')}'.trim()
          : req.toolName;
      return (
        activity: RunActivity(
          kind: ActivityKind.approval,
          title: appL10n.commonWaitingApproval,
          detail: approvalDetail,
          toolName: req.toolName,
          since: turnStart,
          turnStart: turnStart,
          toolsDone: completedTools.length,
        ),
        speedLevel: 0,
      );
    }
    if (chat.uploading) {
      return (
        activity: RunActivity(
          kind: ActivityKind.tool,
          title: '上传中',
          detail: chat.uploadStatus ?? '',
          since: turnStart,
          turnStart: turnStart,
        ),
        speedLevel: 1,
      );
    }
    if (last != null && last.role == RemoteMessageRole.assistant && last.streaming) {
      final runningTools = [for (final t in tools) if (t.isRunning) t];
      final runningTool = runningTools.lastOrNull;
      if (runningTool != null) {
        final formatted = formatRemoteToolActivity(runningTool, runningCount: runningTools.length);
        return (
          activity: RunActivity(
            kind: ActivityKind.tool,
            title: formatted.title,
            detail: formatted.detail,
            detailIsCode: formatted.detailIsCode,
            toolName: formatted.normalizedToolName,
            since: turnStart,
            turnStart: turnStart,
            toolsDone: completedTools.length,
          ),
          speedLevel: 1,
        );
      }
      final narration = extractNarration(last.text);
      if (last.text.trim().isNotEmpty) {
        return (
          activity: RunActivity(
            kind: ActivityKind.writing,
            title: appL10n.activityWriting,
            since: turnStart,
            turnStart: turnStart,
            narration: narration,
            firstStep: completedTools.isEmpty,
            after: afterTool,
            toolsDone: completedTools.length,
          ),
          speedLevel: 3,
        );
      }
      if (last.reasoning.trim().isNotEmpty) {
        return (
          activity: RunActivity(
            kind: ActivityKind.thinking,
            title: appL10n.activityThinkingNow,
            since: turnStart,
            turnStart: turnStart,
            narration: narration,
            firstStep: completedTools.isEmpty,
            after: afterTool,
            toolsDone: completedTools.length,
          ),
          speedLevel: 2,
        );
      }
    }
    return (
      activity: RunActivity(
        kind: ActivityKind.waiting,
        title: appL10n.activityThinkingNow,
        since: turnStart,
        turnStart: turnStart,
        firstStep: completedTools.isEmpty,
        after: afterTool,
        toolsDone: completedTools.length,
      ),
      speedLevel: 1,
    );
  }

  @override
  Widget build(BuildContext context) {
    final backend = ref.watch(remoteAgentBackendProvider);
    final caps = ref.watch(remoteAgentCapabilitiesProvider);
    final activeAgyBackend = ref.watch(remoteAgentAgyBackendProvider);
    final catalog = ref.watch(remoteAgentCatalogProvider);
    final chat = ref.watch(remoteAgentChatProvider);
    final connected = ref.watch(remoteAgentRpcProvider) != null;
    final isLocalCodex = ref.watch(isLocalCodexModeProvider);
    final localCodex = isLocalCodex ? ref.watch(localCodexProvider) : null;
    final linkStatus = ref.watch(remoteHostLinkStatusProvider);
    final hostLabel = isLocalCodex ? '本机' : (ref.watch(activeConnectionProvider).value?.label ?? '远程主机');
    final chatSuggestions = ref.watch(settingsProvider.select((s) => s.chatSuggestions));
    final chatTextScale = ref.watch(settingsProvider.select((s) => s.chatTextScale));
    final foldCompletedTurns = ref.watch(settingsProvider.select((s) => s.foldCompletedTurns));
    final bgTaskCount = ref.watch(remoteBackgroundTasksProvider.select((l) => l.length));
    final shapes = DshThemeStyle.of(context).shapes;
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    final bottomPad = MediaQuery.paddingOf(context).bottom;
    final headerHeight = ChatHeader.heightOf(context);
    final isNewChat = chat.conversation == null;

    // -----------------------------------------------------------------------
    // 1. Native DSH Feel haptics & sound listeners
    // -----------------------------------------------------------------------
    bool inFront() => ModalRoute.isCurrentOf(context) ?? true;

    // Streaming reply text texture (words / paragraph / code beats).
    ref.listen<String?>(remoteAgentChatProvider.select(_streamingAssistantText), (previous, next) {
      if (next == null) {
        _texture.reset();
        return;
      }
      final beat = _texture.next(next);
      if (beat != null && inFront()) Feel.stream(beat);
      if (_pinned && _fingers == 0) {
        _followBottom(animate: false);
      } else if (!_pinned) {
        _hasNew.value = true;
      }
    });

    // Streaming tool start / complete / fail beats.
    ref.listen<(int, int, int)>(remoteAgentChatProvider.select(_streamingToolBeats), (previous, next) {
      if (previous == null || !ref.read(remoteAgentChatProvider).streaming || !inFront()) return;
      if (next.$3 > previous.$3) {
        Feel.tool(ok: false);
      } else if (next.$2 > previous.$2) {
        Feel.tool(ok: true);
      } else if (next.$1 > previous.$1) {
        Feel.tool();
      }
      if (_pinned && _fingers == 0) {
        _followBottom(animate: false);
      } else if (!_pinned) {
        _hasNew.value = true;
      }
    });

    // Turn completion & failure haptics/sounds (exact 10s settle vs done rule).
    ref.listen<bool>(remoteAgentChatProvider.select((s) => s.streaming), (previous, running) {
      if (running) {
        _lastTurnStartMs = ref.read(remoteAgentChatProvider).turnStartedAtMs ?? DateTime.now().millisecondsSinceEpoch;
        return;
      }
      if (previous == true && inFront()) {
        if (_userStopped) {
          _userStopped = false;
          return;
        }
        final err = ref.read(remoteAgentChatProvider).error;
        if (err != null && err.isNotEmpty) {
          AlertKind.failed.feel();
        } else {
          final elapsed = _lastTurnStartMs == null
              ? Duration.zero
              : Duration(milliseconds: math.max(0, DateTime.now().millisecondsSinceEpoch - _lastTurnStartMs!));
          if (elapsed < _kFeelDoneAfter) {
            Feel.moment(Haptic.settle, Cue.settle);
          } else {
            AlertKind.done.feel();
          }
        }
      }
    });

    // Pending approval knock haptics/sound.
    ref.listen<String?>(
      remoteAgentChatProvider.select((s) => s.pendingApprovals.lastOrNull?.requestHandle),
      (previous, next) {
        if (next != null && next != previous && inFront()) {
          AlertKind.approval.feel();
        }
      },
    );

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

    // Conversation switch / authoritative history reload / entry arrival scrolling.
    ref.listen<(String?, int, int, bool)>(
      remoteAgentChatProvider.select((s) => (s.conversation?.id, s.historyVersion, s.entries.length, s.loadingOlder)),
      (prev, next) {
        if (prev?.$1 != next.$1 || prev?.$2 != next.$2) {
          _scrolledUnder.value = 0;
          _showJumpToBottom.value = false;
          _hasNew.value = false;
          _pinned = true;
          _followBottom(animate: false, force: true);
          return;
        }
        final prevCount = prev?.$3 ?? 0;
        final wasLoadingOlder = prev?.$4 ?? false;
        if (!wasLoadingOlder && !next.$4 && next.$3 > prevCount) {
          if (_pinned && _fingers == 0) {
            _followBottom(animate: true);
          } else {
            _hasNew.value = true;
          }
        }
      },
    );

    final agyProfileLabel = backend == RemoteAgentKind.antigravity
        ? (caps.agyBackendById(activeAgyBackend)?.label ?? '桌面端')
        : null;
    final backendDisplay = isLocalCodex
        ? '本机 Codex'
        : (agyProfileLabel != null ? 'AGY $agyProfileLabel' : backend.label);
    final title = isNewChat ? '新对话' : chat.conversation!.title;

    final (StatusTone tone, String statusLabel) = () {
      if (!connected) {
        if (isLocalCodex) {
          if (localCodex?.installing == true) return (StatusTone.busy, '安装中');
          if (localCodex?.starting == true) return (StatusTone.busy, '启动中');
          if (localCodex?.loggingIn == true) return (StatusTone.busy, '等待登录');
          if (localCodex?.installed == false) return (StatusTone.idle, '未安装');
          if (localCodex?.hasAuth == false) return (StatusTone.idle, '待登录');
          return (StatusTone.idle, '未启动');
        }
        return switch (linkStatus.phase) {
          HostLinkPhase.connecting || HostLinkPhase.reconnecting => (StatusTone.busy, '重连中'),
          HostLinkPhase.failed => (StatusTone.error, '连接断开'),
          _ => (StatusTone.idle, '未连接'),
        };
      }
      if (chat.pendingApprovals.isNotEmpty) return (StatusTone.warn, '等待审批');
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

    final isDangerPerm = chat.permissionPreset == 'danger-full-access';
    final showActivity = chat.streaming || chat.uploading;
    final activity = showActivity ? _activityInfo(chat) : null;
    final showInitialHistoryHeader = chat.loading && chat.entries.isEmpty;
    final showEmpty = !chat.loading && chat.entries.isEmpty;

    var lastAssistantIdx = -1;
    for (var i = chat.entries.length - 1; i >= 0; i--) {
      if (chat.entries[i].role == RemoteMessageRole.assistant) {
        lastAssistantIdx = i;
        break;
      }
    }

    _lastHeaderHeight = headerHeight;
    _syncSplitFor(chat);

    Widget buildEntryRow(int index) {
      final entry = chat.entries[index];
      final prevRole = index > 0 ? chat.entries[index - 1].role : null;
      final topGap = index == 0 ? 0.0 : (prevRole != entry.role ? shapes.turnGap : shapes.inTurnGap);
      final isLastAssistant = index == lastAssistantIdx;
      return Center(
        key: ValueKey(entry.id),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: AppSpace.readingWidth),
          child: Container(
            width: double.infinity,
            padding: EdgeInsets.fromLTRB(shapes.gutter, topGap, shapes.gutter, 0),
            child: _UnifiedChatEntry(
              entry: entry,
              isLastAssistant: isLastAssistant,
              canBranch: connected && chat.conversation != null && !chat.streaming,
              branching: _branchingEntryId == entry.id,
              regenerating: isLastAssistant && _regenerating,
              onOpenFile: (path) => unawaited(openRemoteFilePreview(context, ref, path)),
              onExpandDetail: (toolId, detailId) => unawaited(
                ref.read(remoteAgentChatProvider.notifier).expandToolDetail(entry.id, toolId, detailId),
              ),
              onMore: () => unawaited(_showMessageActions(entry, isLastAssistant: isLastAssistant)),
              onQuoteSelection: _quoteMessage,
              onBranch: () => unawaited(_branchFromEntry(entry)),
              onRegenerate: isLastAssistant && connected && !chat.streaming
                  ? () => unawaited(_regenerateLast())
                  : null,
              scrollController: _scrollController,
              topInset: headerHeight,
              isUserDragging: () => _fingers > 0,
              onToggleHold: () => _held = true,
              foldCompletedTurns: foldCompletedTurns,
            ),
          ),
        ),
      );
    }

    Widget buildBody() {
      if (showInitialHistoryHeader) {
        return Align(
          alignment: Alignment.topCenter,
          child: Padding(
            padding: EdgeInsets.only(top: headerHeight + AppSpace.sm),
            child: const RemoteHistoryHeader(loading: true, hasMore: false),
          ),
        );
      }
      if (showEmpty) {
        if (isLocalCodex && !connected) {
          return Padding(
            padding: EdgeInsets.only(top: headerHeight, bottom: _RemoteChatLayout.overlap),
            child: const Center(
              child: SingleChildScrollView(
                padding: EdgeInsets.fromLTRB(18, 16, 18, 16),
                child: LocalCodexSetupCard(),
              ),
            ),
          );
        }
        return Padding(
          padding: EdgeInsets.only(top: headerHeight, bottom: _RemoteChatLayout.overlap),
          child: Align(
            alignment: const Alignment(0, -0.25),
            child: SingleChildScrollView(
              child: ChatEmptyState(
                connected: connected,
                connecting: !connected &&
                    (isLocalCodex
                        ? (localCodex?.starting == true)
                        : (linkStatus.phase == HostLinkPhase.connecting ||
                              linkStatus.phase == HostLinkPhase.reconnecting)),
                starting: isLocalCodex && localCodex?.starting == true,
                suggestions: chatSuggestions ? defaultSuggestions : const [],
                onReconnect: !connected ? () => unawaited(reconnectRemoteHost(ref)) : null,
                onSuggestion: _onSuggestion,
                workspace: wsFolder,
                onWorkspace: connected ? _pickNewChatWorkspace : null,
                options: connected
                    ? Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        alignment: WrapAlignment.center,
                        children: [
                          RemoteQuotaCapsule(selectedModelName: chat.selectedModel?.displayName),
                        ],
                      )
                    : null,
              ),
            ),
          ),
        );
      }

      // Center-anchored two-sliver conversation stream (1:1 mirror of native DSH ChatList):
      // prepending older history into `_beforeKey` grows upward with 0px viewport jump,
      // while live streaming appends downward into `_centerKey`.
      final split = _split.clamp(0, chat.entries.length);
      final list = LayoutBuilder(
        builder: (context, constraints) {
          final viewport = constraints.maxHeight;
          const bottomPad = _RemoteChatLayout.overlap + AppSpace.sm + 8;
          final anchor = viewport <= 0 ? 1.0 : ((viewport - bottomPad) / viewport).clamp(0.0, 1.0);
          _anchorPixels = viewport * anchor;

          return Stack(
            children: [
              Listener(
                onPointerDown: (_) {
                  _fingers++;
                  _held = true;
                },
                onPointerUp: (_) {
                  if (_fingers > 0) _fingers--;
                },
                onPointerCancel: (_) {
                  if (_fingers > 0) _fingers--;
                },
                child: NotificationListener<ScrollNotification>(
                  onNotification: _onScrollNotification,
                  child: CustomScrollView(
                    controller: _scrollController,
                    scrollBehavior: ScrollConfiguration.of(context).copyWith(overscroll: false),
                    center: _centerKey,
                    anchor: anchor,
                    keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.manual,
                    slivers: [
                      SliverToBoxAdapter(child: SizedBox(height: headerHeight + AppSpace.sm)),
                      SliverToBoxAdapter(
                        key: _historyKey,
                        child: RemoteHistoryHeader(
                          loading: chat.loadingOlder,
                          hasMore: chat.hasMoreHistory,
                        ),
                      ),
                      SliverList(
                        key: _beforeKey,
                        delegate: SliverChildBuilderDelegate(
                          (context, i) => buildEntryRow(split - 1 - i),
                          childCount: split,
                        ),
                      ),
                      SliverList(
                        key: _centerKey,
                        delegate: SliverChildBuilderDelegate(
                          (context, i) => buildEntryRow(split + i),
                          childCount: chat.entries.length - split,
                        ),
                      ),
                      const SliverToBoxAdapter(child: SizedBox(height: bottomPad)),
                    ],
                  ),
                ),
              ),
              Positioned(
                right: math.max(0.0, (constraints.maxWidth - AppSpace.readingWidth) / 2) + AppSpace.floatInset,
                bottom: _RemoteChatLayout.overlap + 12,
                child: ValueListenableBuilder<bool>(
                  valueListenable: _showJumpToBottom,
                  builder: (context, visible, child) => PetAvoid(active: visible, child: child!),
                  child: RemoteJumpToBottom(
                    visible: _showJumpToBottom,
                    hasNew: _hasNew,
                    waiting: chat.pendingApprovals.length,
                    onTap: _jumpToBottom,
                  ),
                ),
              ),
            ],
          );
        },
      );

      final scaled = chatTextScale == 1.0
          ? list
          : MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: _RemoteChatTextScaler(MediaQuery.textScalerOf(context), chatTextScale),
              ),
              child: list,
            );
      return FluidFadeIn(key: ValueKey(chat.conversation?.id ?? 'new'), child: scaled);
    }

    final liveEntry = chat.entries.lastOrNull;
    final runningToolCount = (liveEntry != null && liveEntry.role == RemoteMessageRole.assistant && liveEntry.streaming)
        ? liveEntry.tools.where((t) => t.isRunning).length
        : 0;
    final landscapeTyping = bottomInset > 0 && MediaQuery.sizeOf(context).height < 520;

    return RemotePetStage(
      backend: backend,
      activityKind: showActivity ? activity?.activity.kind : null,
      runningToolCount: runningToolCount,
      backgroundTaskCount: bgTaskCount,
      hasError: chat.error != null,
      aside: landscapeTyping,
      child: CustomMultiChildLayout(
        delegate: _RemoteChatLayout(_veilHeight),
        children: [
        LayoutId(id: _RemoteSlot.body, child: buildBody()),
        LayoutId(
          id: _RemoteSlot.veil,
          child: BackdropVeil(solidHeight: _veilHeight),
        ),
        LayoutId(
          id: _RemoteSlot.header,
          child: ChatHeader(
            title: title,
            status: HeaderStatus(tone, statusLabel),
            detail: detailLabel,
            trailing: isNewChat
                ? _RemoteModelChip(
                    selection: chat.selectedModel,
                    loading: chat.loadingModels,
                    onTap: () {
                      unawaited(showRemoteModelSheet(context, ref));
                    },
                  )
                : RemoteQuotaCapsule(selectedModelName: chat.selectedModel?.displayName),
            onOpenDrawer: widget.onOpenDrawer,
            onTitleTap: !isNewChat
                ? (widget.onOpenQuickPanel ?? () => unawaited(showRemoteWorkspaceBrowser(context, ref)))
                : null,
            onNewChat: isNewChat ? null : _startNewChat,
            scrolledUnder: isNewChat ? null : _scrolledUnder,
          ),
        ),
        LayoutId(
          id: _RemoteSlot.composer,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: AppSpace.floatingWidth),
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  AppSpace.floatInset,
                  0,
                  AppSpace.floatInset,
                  (bottomInset > 0 ? bottomInset : bottomPad) + 8,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // Host disconnect / local runtime banner
                    if (!connected && !(isLocalCodex && chat.entries.isEmpty))
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: ErrorBanner(
                          info: isLocalCodex ||
                              linkStatus.phase == HostLinkPhase.connecting ||
                              linkStatus.phase == HostLinkPhase.reconnecting,
                          message: isLocalCodex
                              ? (localCodex?.starting == true
                                    ? '本机 Codex 正在启动并完成握手…'
                                    : '本机 Codex 尚未运行，点击启动或配置登录')
                              : (linkStatus.phase == HostLinkPhase.reconnecting
                                    ? '主机连接已断开，正在尝试自动重连…'
                                    : (linkStatus.error?.message ?? '远程主机连接已断开，请点击重连刷新')),
                          action: (
                            label: isLocalCodex ? '管理本机' : '重连主机',
                            onPressed: isLocalCodex
                                ? () => unawaited(showLocalCodexSetupSheet(context, ref))
                                : () => unawaited(reconnectRemoteHost(ref)),
                          ),
                        ),
                      ),

                    // Error banner above composer
                    if (chat.error != null)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: ErrorBanner(
                          message: chat.error!,
                          action: !connected
                              ? (label: '重连', onPressed: () => unawaited(reconnectRemoteHost(ref)))
                              : null,
                        ),
                      ),

                    // Native attention-tone approval cards
                    for (final req in chat.pendingApprovals)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: RemoteApprovalCard(
                          key: ValueKey('approval-${req.requestHandle}'),
                          request: req,
                          onRespond: (allow) =>
                              ref.read(remoteAgentChatProvider.notifier).respondApproval(req, allow: allow),
                        ),
                      ),

                    // Live background task progress pill (shows running Codex/AGY tasks
                    // in other conversations with live phase + elapsed clock + 1-tap jump)
                    PetPerch(
                      kind: PerchKind.banner,
                      active: bgTaskCount > 0,
                      child: const RemoteBackgroundTasksPill(),
                    ),

                    // Native live activity strip while streaming (direct DSH ActivityStrip with
                    // rotating phrases, tips, easter eggs, narration, and long-press stats)
                    BackdropGroup(
                      child: RemoteActivityStripSlot(
                        activity: showActivity ? activity?.activity : null,
                        speedLevel: activity?.speedLevel ?? 1,
                        trailing: isDangerPerm
                            ? StripRiskChip.permission(
                                context,
                                preset: 'danger-full-access',
                                onTap: () {
                                  unawaited(showRemoteModeAndPermissionSheet(context, ref));
                                },
                              )
                            : null,
                      ),
                    ),

                    // Native PermissionPill when idle and in full-access
                    if (isDangerPerm && !showActivity)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: PetPerch(
                            kind: PerchKind.banner,
                            child: PermissionPill(
                              preset: 'danger-full-access',
                              onTap: () {
                                unawaited(showRemoteModeAndPermissionSheet(context, ref));
                              },
                            ),
                          ),
                        ),
                      ),

                    // Native DSH-Go Composer
                    PetPerch(
                      kind: PerchKind.composer,
                      child: Composer(
                        controller: _inputController,
                        focusNode: _focusNode,
                        connected: connected,
                        running: chat.streaming,
                        busy: chat.uploading,
                        sendSound: false,
                        onSend: _send,
                        onStop: () {
                          _userStopped = true;
                          unawaited(ref.read(remoteAgentChatProvider.notifier).interrupt());
                        },
                        placeholder: isLocalCodex ? '给本机 Codex 发消息…' : '给远程 $backendDisplay 发消息…',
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
              ),
            ),
          ),
        ),
      ],
      ),
    );
  }
}

/// Same-frame composer + body + BackdropVeil layout delegate (1:1 mirror of native `_ChatLayout`).
class _RemoteChatLayout extends MultiChildLayoutDelegate {
  _RemoteChatLayout(this.veilHeight);

  static const overlap = 6.0;
  final ValueNotifier<double> veilHeight;

  @override
  void performLayout(Size size) {
    final width = size.width;
    final along = BoxConstraints(minWidth: width, maxWidth: width);
    final composer = layoutChild(_RemoteSlot.composer, along);
    final top = size.height - composer.height;
    positionChild(_RemoteSlot.composer, Offset(0, top));
    veilHeight.value = math.max(0, composer.height - overlap);

    layoutChild(_RemoteSlot.body, BoxConstraints.tight(Size(width, math.max(0, top + overlap))));
    positionChild(_RemoteSlot.body, Offset.zero);
    layoutChild(_RemoteSlot.veil, BoxConstraints.tight(size));
    positionChild(_RemoteSlot.veil, Offset.zero);
    layoutChild(_RemoteSlot.header, along);
    positionChild(_RemoteSlot.header, Offset.zero);
  }

  @override
  bool shouldRelayout(_RemoteChatLayout oldDelegate) => oldDelegate.veilHeight != veilHeight;
}

class _RemoteChatTextScaler extends TextScaler {
  const _RemoteChatTextScaler(this.base, this.factor);
  final TextScaler base;
  final double factor;

  @override
  double scale(double fontSize) => base.scale(fontSize) * factor;

  @override
  double get textScaleFactor => scale(1);

  @override
  bool operator ==(Object other) => other is _RemoteChatTextScaler && other.base == base && other.factor == factor;

  @override
  int get hashCode => Object.hash(base, factor);
}

/// Top-bar compact model capsule shown ONLY on New Chat, 1:1 aligned with native `ModelChip`
/// (clean label + subtle `· effort` + expand chevron, SmoothSize + AnimatedSwitcher, no extra sparkle icon).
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
    final quick = AppMotion.of(context, AppMotion.quick);
    final name = selection?.shortDisplayName ?? (loading ? '模型…' : '选择模型');
    final effort = selection?.reasoningEffort;
    final effortText = (effort != null && effort.isNotEmpty) ? formatRemoteEffortLabel(effort) : null;
    final style = theme.textTheme.labelMedium?.copyWith(fontSize: 13);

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
          child: SmoothSize(
            duration: AppMotion.of(context, AppMotion.standard),
            curve: AppMotion.std,
            alignment: Alignment.centerRight,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: AnimatedSwitcher(
                    duration: quick,
                    layoutBuilder: (current, previous) =>
                        Stack(alignment: Alignment.centerLeft, children: [...previous, ?current]),
                    child: Text.rich(
                      key: ValueKey('$name\u0000$effortText'),
                      TextSpan(
                        children: [
                          TextSpan(text: name),
                          if (effortText != null)
                            TextSpan(
                              text: ' · $effortText',
                              style: TextStyle(
                                color: colors.onSurfaceVariant,
                                fontWeight: FontWeight.w400,
                              ),
                            ),
                        ],
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: style,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                Icon(AppIcons.expand, size: 16, color: colors.onSurfaceVariant),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// In-composer model pill 1:1 aligned with native `ComposerModelPill`
/// (clean 36dp stadium pill, plain label `fontSize: 12.5 w400 onSurface`, no trailing chevron).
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
    final name = selection?.shortDisplayName ?? (loading ? '模型…' : '选择模型');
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
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelMedium?.copyWith(
                    fontSize: 12.5,
                    color: colors.onSurface,
                    fontWeight: FontWeight.w400,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _UnifiedChatEntry extends StatelessWidget {
  const _UnifiedChatEntry({
    required this.entry,
    required this.isLastAssistant,
    required this.canBranch,
    required this.branching,
    required this.regenerating,
    required this.onOpenFile,
    required this.onExpandDetail,
    required this.onMore,
    required this.onQuoteSelection,
    required this.onBranch,
    this.onRegenerate,
    this.scrollController,
    this.topInset = 0,
    this.isUserDragging,
    this.onToggleHold,
    this.foldCompletedTurns = true,
  });

  final RemoteChatEntry entry;
  final bool isLastAssistant;
  final bool canBranch;
  final bool branching;
  final bool regenerating;
  final ValueChanged<String> onOpenFile;
  final void Function(String toolId, String detailId) onExpandDetail;
  final VoidCallback onMore;
  final ValueChanged<String> onQuoteSelection;
  final VoidCallback onBranch;
  final VoidCallback? onRegenerate;
  final ScrollController? scrollController;
  final double topInset;
  final bool Function()? isUserDragging;
  final VoidCallback? onToggleHold;
  final bool foldCompletedTurns;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    // 1. User message -> native DSH UserBubble + native showMessageMenu on long press
    if (entry.role == RemoteMessageRole.user) {
      final hasVisualAttachments = entry.images.isNotEmpty || entry.filePaths.isNotEmpty;
      return UserBubble(
        text: entry.text,
        onEdit: entry.text.trim().isNotEmpty ? onMore : null,
        onQuote: onQuoteSelection,
        attachments: !hasVisualAttachments
            ? null
            : Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  if (entry.images.isNotEmpty) _ImageStrip(images: entry.images),
                  if (entry.images.isNotEmpty && entry.filePaths.isNotEmpty) const SizedBox(height: 6),
                  if (entry.filePaths.isNotEmpty) RemoteFilePathChips(paths: entry.filePaths, onTap: onOpenFile),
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

    // 3. Assistant turn -> 1:1 DSH RemoteAssistantTurn (TypingIndicator handoff, ThinkingPill,
    // ToolRow, TurnProcess, MarkdownBody(reveal), ExpandReveal ReplyActionRow)
    return RemoteAssistantTurn(
      key: ValueKey('turn-${entry.id}'),
      entry: entry,
      isLastAssistant: isLastAssistant,
      canBranch: canBranch,
      branching: branching,
      regenerating: regenerating,
      onOpenFile: onOpenFile,
      onExpandDetail: onExpandDetail,
      onMore: onMore,
      onQuoteSelection: onQuoteSelection,
      onBranch: onBranch,
      onRegenerate: onRegenerate,
      imageBuilder: (images) => _ImageStrip(images: images),
      fileChipsBuilder: (paths) => RemoteFilePathChips(paths: paths, onTap: onOpenFile),
      scrollController: scrollController,
      topInset: topInset,
      isUserDragging: isUserDragging,
      onToggleHold: onToggleHold,
      foldCompletedTurns: foldCompletedTurns,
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
          ? QuietArc(size: 16, color: scheme.primary)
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

/// Center-anchored scroll controller mirroring native DSH `_TopBoundedScrollController`:
/// removes the viewport's artificial leading gap on short chats while preserving 0px-jump
/// upward history prepending on long chats.
class _RemoteTopBoundedScrollController extends ScrollController {
  _RemoteTopBoundedScrollController(this.leadingBoundary);

  final double? Function() leadingBoundary;

  @override
  ScrollPosition createScrollPosition(ScrollPhysics physics, ScrollContext context, ScrollPosition? oldPosition) =>
      _RemoteTopBoundedScrollPosition(
        leadingBoundary: leadingBoundary,
        physics: physics,
        context: context,
        initialPixels: initialScrollOffset,
        keepScrollOffset: keepScrollOffset,
        oldPosition: oldPosition,
        debugLabel: debugLabel,
      );
}

class _RemoteTopBoundedScrollPosition extends ScrollPositionWithSingleContext {
  _RemoteTopBoundedScrollPosition({
    required this.leadingBoundary,
    required super.physics,
    required super.context,
    super.initialPixels,
    super.keepScrollOffset,
    super.oldPosition,
    super.debugLabel,
  });

  final double? Function() leadingBoundary;

  @override
  bool applyContentDimensions(double minScrollExtent, double maxScrollExtent) {
    if (minScrollExtent == 0) {
      final leading = leadingBoundary();
      if (leading != null && leading.isFinite && leading > 0) {
        minScrollExtent = leading;
        maxScrollExtent = math.max(leading, maxScrollExtent);
      }
    }
    if (!hasContentDimensions || minScrollExtent == maxScrollExtent) {
      final initial = hasContentDimensions ? pixels.clamp(minScrollExtent, maxScrollExtent) : maxScrollExtent;
      if (initial != pixels) {
        correctPixels(initial);
        return false;
      }
    }
    return super.applyContentDimensions(minScrollExtent, maxScrollExtent);
  }
}

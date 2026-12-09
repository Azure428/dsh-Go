// [custom:remote-agents]
// 1:1 DSH-native aligned chat widgets for Codex, Antigravity, and Local PRoot Codex:
// - RemoteHistoryHeader (top 48dp slot with 16dp QuietArc / thin spinner)
// - RemoteJumpToBottom (44dp chrome circle with unread dot & pending-approval morph)
// - RemoteApprovalCard (native ChatCard attention tone + command well + equal buttons)
// - RemoteActivityStrip (live WhaleTail + status + ticking LiveElapsed clock)
// - RemoteSkeletonList (breathing 44dp placeholder rows matching SessionsDrawer)
// - RemoteTurnProcess & RemoteStreamToolRow (native ThinkingPill, ToolGlyph, QuietArc/ThinkingOrb,
//   900ms DrawnCheck, ExpandReveal, StreamThread, and TypingIndicator handoff)

import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../../speech/read_aloud.dart';
import '../../ui/chat/render/code_block.dart';
import '../../ui/chat/render/markdown_body.dart';
import '../../ui/chat/widgets/chat_card.dart';
import '../../ui/chat/widgets/live_clock.dart';
import '../../ui/chat/widgets/message_actions.dart' show ReplyActionRow;
import '../../ui/chat/widgets/message_selection.dart' show MessageSelection;
import '../../ui/chat/widgets/stream_row.dart';
import '../../ui/chat/widgets/thinking_pill.dart';
import '../../ui/chat/widgets/whale_tail.dart';
import '../../ui/common/expand_reveal.dart';
import '../../ui/common/fluid_bits.dart';
import '../../ui/common/smooth_size.dart';
import '../../ui/common/tool_glyph.dart';
import '../../ui/common/typing_indicator.dart';
import '../../ui/files/file_glyph.dart';
import '../../ui/fx/orbs/thinking_orb.dart';
import '../../ui/speech/speech_ui.dart';
import '../../ui/theme/app_icons.dart';
import '../../ui/theme/theme.dart';
import '../remote_agent_models.dart';

// ---------------------------------------------------------------------------
// 1. Top 48dp History Loading Header (1:1 mirror of ChatList._HistoryHeader)
// ---------------------------------------------------------------------------

class RemoteHistoryHeader extends StatelessWidget {
  const RemoteHistoryHeader({super.key, required this.loading, required this.hasMore});

  final bool loading;
  final bool hasMore;

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    final fluid = AppMotion.fluid(context);
    return SmoothSize(
      duration: AppMotion.of(context, AppMotion.quick),
      curve: AppMotion.std,
      child: !loading && !hasMore
          ? const SizedBox.shrink()
          : SizedBox(
              height: 48,
              child: Center(
                child: AnimatedSwitcher(
                  duration: AppMotion.of(context, AppMotion.quick),
                  child: loading
                      ? fluid
                            ? QuietArc(key: const ValueKey('loading'), size: 16, color: primary)
                            : SizedBox.square(
                                key: const ValueKey('loading'),
                                dimension: 16,
                                child: CircularProgressIndicator(strokeWidth: 1.8, color: primary),
                              )
                      : const SizedBox.shrink(key: ValueKey('idle')),
                ),
              ),
            ),
    );
  }
}

// ---------------------------------------------------------------------------
// 2. Drawer Breathing Skeleton List (1:1 mirror of SessionsDrawer._SkeletonList)
// ---------------------------------------------------------------------------

class RemoteSkeletonList extends StatefulWidget {
  const RemoteSkeletonList({super.key});

  @override
  State<RemoteSkeletonList> createState() => _RemoteSkeletonListState();
}

class _RemoteSkeletonListState extends State<RemoteSkeletonList> with SingleTickerProviderStateMixin {
  late final AnimationController _breath = AnimationController(vsync: this, duration: AppMotion.breath);
  late final Animation<double> _opacity = _breath.drive(
    Tween(begin: 0.55, end: 1.0).chain(CurveTween(curve: AppMotion.std)),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (AppMotion.reduced(context)) {
      _breath
        ..stop()
        ..value = 1;
    } else if (!_breath.isAnimating) {
      _breath.repeat(reverse: true);
    }
  }

  @override
  void dispose() {
    _breath.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final scheme = Theme.of(context).colorScheme;
    final fill = scheme.onSurface.withValues(alpha: scheme.brightness == Brightness.dark ? 0.09 : 0.07);
    Widget bar(double width, double height) => Container(
      width: width,
      height: height,
      decoration: ShapeDecoration(color: fill, shape: const StadiumBorder()),
    );
    const widths = [0.72, 0.5, 0.64, 0.42, 0.58];
    return Semantics(
      label: l10n.shellLoadingChats,
      child: FadeTransition(
        opacity: _opacity,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final row = (constraints.maxWidth - 40).clamp(60.0, double.infinity);
            return ListView(
              physics: const NeverScrollableScrollPhysics(),
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
              children: [
                Padding(padding: const EdgeInsets.only(top: 19, bottom: 9), child: bar(28, 8)),
                for (final w in widths)
                  SizedBox(
                    height: 44,
                    child: Align(alignment: Alignment.centerLeft, child: bar(row * w, 10)),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 3. 44dp Jump-To-Bottom Circle / Pending-Approval Pill (1:1 mirror)
// ---------------------------------------------------------------------------

class RemoteJumpToBottom extends StatelessWidget {
  const RemoteJumpToBottom({
    super.key,
    required this.visible,
    required this.hasNew,
    required this.waiting,
    required this.onTap,
  });

  final ValueListenable<bool> visible;
  final ValueListenable<bool> hasNew;
  final int waiting;
  final VoidCallback onTap;

  static const _size = 44.0;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dsh = DshColors.of(context);
    final quick = AppMotion.of(context, AppMotion.quick);
    final fluid = AppMotion.fluid(context);

    final pill = GlassSurface(
      key: const ValueKey('waiting'),
      tier: GlassTier.chrome,
      blur: false,
      stadium: true,
      onTap: () {
        Feel.tick();
        onTap();
      },
      child: SizedBox(
        height: _size,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(AppIcons.approval, size: 18, color: dsh.warning),
              const SizedBox(width: 8),
              Text(l10n.chatWaitingCount(waiting), style: AppType.tabular(theme.textTheme.labelLarge!)),
              const SizedBox(width: 4),
              Icon(AppIcons.scrollToBottom, size: 18, color: colors.onSurfaceVariant),
            ],
          ),
        ),
      ),
    );

    final circle = SizedBox.square(
      key: const ValueKey('jump'),
      dimension: _size,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Positioned.fill(
            child: GlassSurface(
              tier: GlassTier.chrome,
              blur: false,
              circle: true,
              onTap: () {
                Feel.tick();
                onTap();
              },
              child: Center(child: Icon(AppIcons.scrollToBottom, size: 22, color: colors.onSurface)),
            ),
          ),
          Positioned(
            top: 2,
            right: 2,
            child: ValueListenableBuilder<bool>(
              valueListenable: hasNew,
              builder: (context, fresh, _) => AnimatedScale(
                scale: fresh ? 1 : 0,
                duration: fluid && fresh ? AppMotion.popCurve.duration : quick,
                curve: fluid && fresh ? AppMotion.popCurve : AppMotion.std,
                child: Container(
                  width: 9,
                  height: 9,
                  decoration: BoxDecoration(
                    color: colors.primary,
                    shape: BoxShape.circle,
                    border: Border.all(color: colors.surface, width: 1.5),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );

    return ValueListenableBuilder<bool>(
      valueListenable: visible,
      builder: (context, show, _) => IgnorePointer(
        ignoring: !show,
        child: AnimatedScale(
          scale: show ? 1 : (fluid ? 0.6 : 0.8),
          duration: fluid && show ? AppMotion.popCurve.duration : quick,
          curve: fluid && show ? AppMotion.popCurve : AppMotion.enter,
          child: AnimatedOpacity(
            opacity: show ? 1 : 0,
            duration: quick,
            child: Semantics(
              button: true,
              label: waiting > 0 ? l10n.chatWaitingBackToBottom(waiting) : l10n.chatBackToBottom,
              excludeSemantics: true,
              onTap: onTap,
              child: AnimatedSwitcher(
                duration: quick,
                layoutBuilder: (current, previous) =>
                    Stack(alignment: Alignment.centerRight, children: [...previous, ?current]),
                child: waiting > 0 ? pill : circle,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 4. Native Attention-Tone Approval Card (1:1 mirror of ApprovalCard)
// ---------------------------------------------------------------------------

class RemoteApprovalCard extends StatefulWidget {
  const RemoteApprovalCard({
    super.key,
    required this.request,
    required this.onRespond,
  });

  final RemoteApprovalRequest request;
  final Future<void> Function(bool allow) onRespond;

  @override
  State<RemoteApprovalCard> createState() => _RemoteApprovalCardState();
}

class _RemoteApprovalCardState extends State<RemoteApprovalCard> {
  bool? _busyAllow;

  Future<void> _tap(bool allow) async {
    if (_busyAllow != null) return;
    Feel.tap();
    setState(() => _busyAllow = allow);
    await widget.onRespond(allow);
    if (mounted) setState(() => _busyAllow = null);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dsh = DshColors.of(context);
    final detail = widget.request.detail?.trim();
    final isCommand = widget.request.method?.contains('command') == true;
    const button = Size(0, 44);

    return ChatCard(
      icon: AppIcons.approval,
      title: widget.request.toolName,
      tone: ChatCardTone.attention,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(ChatCard.inset, 0, ChatCard.inset, ChatCard.inset),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (detail != null && detail.isNotEmpty) ...[
                const SizedBox(height: 6),
                DecoratedBox(
                  decoration: ShapeDecoration(
                    color: dsh.codeWellBg,
                    shape: RoundedSuperellipseBorder(
                      borderRadius: AppShape.radiusSm,
                      side: BorderSide(color: dsh.codeWellBorder, width: 0.5),
                    ),
                  ),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 148),
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
                      child: SelectableText.rich(
                        TextSpan(
                          style: AppType.mono(color: dsh.codeWellFg),
                          children: [
                            if (isCommand)
                              TextSpan(
                                text: r'$ ',
                                style: TextStyle(color: dsh.lineNumberFg),
                              ),
                            TextSpan(text: detail),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: _busyAllow == null ? () => unawaited(_tap(false)) : null,
                      style: OutlinedButton.styleFrom(
                        minimumSize: button,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        side: BorderSide(color: colors.outline.withValues(alpha: 0.5)),
                      ),
                      child: _busyAllow == false
                          ? QuietArc(size: 16, color: colors.onSurfaceVariant)
                          : Text(l10n.chatDecline),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: FilledButton(
                      onPressed: _busyAllow == null ? () => unawaited(_tap(true)) : null,
                      style: FilledButton.styleFrom(
                        minimumSize: button,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      child: _busyAllow == true
                          ? QuietArc(size: 16, color: colors.onPrimary)
                          : Text(l10n.chatAllowOnce),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// 5. Native Live Activity Strip above Composer (WhaleTail + LiveElapsed)
// ---------------------------------------------------------------------------

class RemoteActivityStripSlot extends StatelessWidget {
  const RemoteActivityStripSlot({
    super.key,
    required this.visible,
    required this.title,
    required this.detail,
    required this.waiting,
    required this.speedLevel,
    required this.since,
    this.trailing,
  });

  final bool visible;
  final String title;
  final String detail;
  final bool waiting;
  final int speedLevel;
  final DateTime? since;
  final Widget? trailing;

  static String _formatElapsed(Duration? elapsed) {
    if (elapsed == null) return '';
    final totalSec = elapsed.inSeconds;
    final m = totalSec ~/ 60;
    final s = totalSec % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dsh = DshColors.of(context);
    final whale = waiting ? dsh.warning : whaleColorFor(theme.brightness);

    return ExpandReveal(
      open: visible,
      duration: AppMotion.standard,
      curve: AppMotion.std,
      child: Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: Row(
          children: [
            Expanded(
              child: GlassSurface(
                tier: GlassTier.chrome,
                stadium: true,
                grouped: true,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 36),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(9, 6, 14, 6),
                    child: Row(
                      children: [
                        WhaleTail(level: waiting ? 0 : speedLevel, color: whale, height: 18),
                        const SizedBox(width: 8),
                        Text(
                          title,
                          maxLines: 1,
                          style: theme.textTheme.labelMedium?.copyWith(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: waiting ? dsh.warning : colors.onSurface,
                          ),
                        ),
                        if (detail.isNotEmpty) ...[
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              detail,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall?.copyWith(
                                fontSize: 12.5,
                                color: dsh.textTertiary,
                              ),
                            ),
                          ),
                        ] else
                          const Spacer(),
                        if (since != null) ...[
                          const SizedBox(width: 8),
                          LiveElapsed(
                            since: since,
                            builder: (context, elapsed) => Text(
                              _formatElapsed(elapsed),
                              style: AppType.tabular(
                                theme.textTheme.labelSmall!.copyWith(
                                  fontSize: 12,
                                  color: dsh.textTertiary,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
            if (trailing != null) ...[
              const SizedBox(width: 8),
              trailing!,
            ],
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 6. Native Assistant Turn Handoff + TurnProcess + ToolRow
// ---------------------------------------------------------------------------

({String verb, String summary, bool isCode}) splitRemoteToolLabel(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return (verb: '工具', summary: '', isCode: false);

  final colonIdx = trimmed.indexOf(':');
  final zhColonIdx = trimmed.indexOf('：');
  final sep = (colonIdx > 0 && (zhColonIdx < 0 || colonIdx < zhColonIdx)) ? colonIdx : zhColonIdx;
  if (sep > 0 && sep < 18) {
    final head = trimmed.substring(0, sep).trim();
    final rest = trimmed.substring(sep + 1).trim();
    final lowerHead = head.toLowerCase();
    if (lowerHead == '命令' || lowerHead == 'bash' || lowerHead == 'shell' || lowerHead == 'run' || lowerHead == 'exec') {
      return (verb: '运行', summary: rest, isCode: true);
    }
    return (verb: head, summary: rest, isCode: lowerHead.contains('cmd') || lowerHead.contains('shell'));
  }

  final lower = trimmed.toLowerCase();
  if (lower.startsWith('read') || lower.contains('view_file') || trimmed.startsWith('读取')) {
    return (verb: '读取', summary: trimmed.replaceFirst(RegExp(r'^(read[_a-z]*|view_file|读取)\s*', caseSensitive: false), '').trim(), isCode: true);
  }
  if (lower.startsWith('write') || lower.startsWith('edit') || lower.contains('patch') || trimmed == '文件变更') {
    return (verb: '编辑', summary: trimmed == '文件变更' ? '' : trimmed.replaceFirst(RegExp(r'^(write|edit|patch)[_a-z]*\s*', caseSensitive: false), '').trim(), isCode: true);
  }
  if (lower.startsWith('search') || lower.startsWith('grep') || lower.startsWith('find') || lower.startsWith('glob')) {
    return (verb: '检索', summary: trimmed.replaceFirst(RegExp(r'^(search|grep|find|glob)[_a-z]*\s*', caseSensitive: false), '').trim(), isCode: false);
  }
  if (lower.startsWith('run') || lower.startsWith('bash') || lower.startsWith('exec') || trimmed.startsWith('执行命令')) {
    return (verb: '运行', summary: trimmed.replaceFirst(RegExp(r'^(run|bash|exec|执行命令)[_a-z]*\s*', caseSensitive: false), '').trim(), isCode: true);
  }
  return (verb: trimmed, summary: '', isCode: false);
}

OrbState _orbForRemoteTool(String glyphName) => switch (glyphName) {
  'bash' => OrbState.solving,
  'edit' || 'write' => OrbState.composing,
  'read' || 'grep' || 'glob' || 'web_search' || 'web_fetch' => OrbState.searching,
  'subagent' => OrbState.working,
  _ => OrbState.connecting,
};

/// Native DSH-aligned assistant turn widget with:
/// - `TypingIndicator` + smooth 90ms handoff when waiting for first token
/// - `RemoteTurnProcess` (live `ThinkingPill` + `RemoteStreamToolRow` -> settled `TurnProcess` summary)
/// - `MarkdownBody(reveal: fluid, replyTypography: true)` + `_StallDot` + `_FirstTextIn`
/// - `ExpandReveal`-animated `ReplyActionRow` (with ReadAloud, Branch, Regenerate, More)
class RemoteAssistantTurn extends StatefulWidget {
  const RemoteAssistantTurn({
    super.key,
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
    this.imageBuilder,
    this.fileChipsBuilder,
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
  final Widget Function(List<RemoteChatImage> images)? imageBuilder;
  final Widget Function(List<String> paths)? fileChipsBuilder;

  @override
  State<RemoteAssistantTurn> createState() => _RemoteAssistantTurnState();
}

class _RemoteAssistantTurnState extends State<RemoteAssistantTurn> {
  bool _waited = false;
  bool _startedEmpty = false;
  bool _reveal = false;
  bool _textAfterThinking = false;

  static bool _isWaiting(RemoteChatEntry e) =>
      e.streaming && e.text.trimRight().isEmpty && e.reasoning.trim().isEmpty && e.tools.isEmpty;

  @override
  void initState() {
    super.initState();
    _waited = _isWaiting(widget.entry);
    _startedEmpty = widget.entry.text.trimRight().isEmpty;
  }

  @override
  void didUpdateWidget(covariant RemoteAssistantTurn oldWidget) {
    super.didUpdateWidget(oldWidget);
    final old = oldWidget.entry;
    final cur = widget.entry;
    _waited = _waited || _isWaiting(cur);
    if (!_textAfterThinking &&
        old.streaming &&
        old.text.trimRight().isEmpty &&
        (old.reasoning.trim().isNotEmpty || old.tools.isNotEmpty) &&
        cur.text.trimRight().isNotEmpty) {
      _textAfterThinking = true;
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final entry = widget.entry;
    final text = entry.text.trimRight();
    final reasoning = entry.reasoning.trim();
    final hasProcess = reasoning.isNotEmpty || entry.tools.isNotEmpty;
    final streaming = entry.streaming;

    if (text.isEmpty && !hasProcess && entry.images.isEmpty) {
      if (streaming) {
        return _RemoteHandOff(
          waiting: true,
          child: Align(
            key: const ValueKey('dots'),
            alignment: Alignment.centerLeft,
            heightFactor: 1,
            child: Semantics(label: l10n.chatReplying, child: const TypingIndicator()),
          ),
        );
      }
      return const SizedBox.shrink();
    }

    final reveal = _reveal = _reveal || (streaming && _startedEmpty && AppMotion.fluid(context));
    final actions = !streaming && text.isNotEmpty;

    Widget markdown = MarkdownBody(
      text: text,
      streaming: streaming,
      reveal: reveal,
      selectable: false,
      replyTypography: true,
    );
    if (reveal && streaming) {
      markdown = Stack(
        clipBehavior: Clip.none,
        children: [
          markdown,
          PositionedDirectional(
            start: 1,
            bottom: -_RemoteStallDot.size - 6,
            child: _RemoteStallDot(text: text),
          ),
        ],
      );
    }

    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (hasProcess) ...[
          RemoteTurnProcess(
            key: ValueKey('proc-${entry.id}'),
            reasoning: entry.reasoning,
            tools: entry.tools,
            streaming: streaming,
            hasReplyText: text.isNotEmpty,
            growInThinking: _waited && entry.tools.isEmpty,
            onOpenFile: widget.onOpenFile,
            onExpandDetail: widget.onExpandDetail,
          ),
          if (text.isNotEmpty && !_textAfterThinking) const SizedBox(height: AppSpace.inTurn),
        ],
        if (entry.images.isNotEmpty && widget.imageBuilder != null) ...[
          widget.imageBuilder!(entry.images),
          const SizedBox(height: AppSpace.inTurn),
        ],
        if (text.isNotEmpty)
          MessageSelection(
            text: text,
            live: streaming,
            onQuote: widget.onQuoteSelection,
            onMore: !streaming ? widget.onMore : null,
            child: _textAfterThinking
                ? _RemoteFirstTextIn(child: markdown)
                : markdown,
          ),
        if (entry.filePaths.isNotEmpty && widget.fileChipsBuilder != null) ...[
          const SizedBox(height: 10),
          widget.fileChipsBuilder!(entry.filePaths),
        ],
        ExpandReveal(
          open: actions,
          duration: AppMotion.standard,
          curve: AppMotion.std,
          child: actions
              ? Consumer(
                  builder: (context, ref, _) => ReplyActionRow(
                    text: () => text,
                    onBranch: widget.canBranch ? widget.onBranch : null,
                    branching: widget.branching,
                    onReadAloud: () => readAloudReply(context, 'remote:${entry.id}', text),
                    reading: ref.watch(readAloudProvider.select((s) => s.phaseOf('remote:${entry.id}'))),
                    onRegenerate: widget.isLastAssistant ? widget.onRegenerate : null,
                    regenerating: widget.regenerating,
                    onMore: widget.onMore,
                  ),
                )
              : const SizedBox.shrink(),
        ),
      ],
    );

    final wrapped = Semantics(
      key: const ValueKey('reply'),
      container: true,
      explicitChildNodes: true,
      child: body,
    );
    return _waited ? _RemoteHandOff(waiting: false, child: wrapped) : wrapped;
  }
}

class _RemoteHandOff extends StatelessWidget {
  const _RemoteHandOff({required this.waiting, required this.child});

  final bool waiting;
  final Widget child;

  static const _handOffOut = Duration(milliseconds: 90);
  static const _handOffIn = AppMotion.quick;
  static const _handOffCurve = Cubic(0.23, 1, 0.32, 1);

  @override
  Widget build(BuildContext context) {
    final fadeIn = AppMotion.of(context, _handOffIn);
    final fadeOut = AppMotion.of(context, _handOffOut);
    return SmoothSize(
      duration: fadeIn,
      curve: _handOffCurve,
      alignment: AlignmentDirectional.topStart,
      child: AnimatedSwitcher(
        duration: fadeIn,
        reverseDuration: fadeOut,
        switchInCurve: _handOffCurve,
        switchOutCurve: Curves.linear,
        layoutBuilder: (current, previous) => Stack(
          alignment: AlignmentDirectional.topStart,
          children: [...previous, ?current],
        ),
        transitionBuilder: (child, animation) {
          if (child.key == const ValueKey('dots')) {
            return FadeTransition(opacity: animation, child: child);
          }
          final dy = Tween<double>(begin: 3.0, end: 0).animate(animation);
          return FadeTransition(
            opacity: animation,
            child: AnimatedBuilder(
              animation: dy,
              child: child,
              builder: (_, c) => Transform.translate(offset: Offset(0, dy.value), child: c),
            ),
          );
        },
        child: waiting
            ? ConstrainedBox(
                key: const ValueKey('dots'),
                constraints: const BoxConstraints(minHeight: StreamRow.minHeight),
                child: Align(alignment: AlignmentDirectional.centerStart, child: child),
              )
            : child,
      ),
    );
  }
}

class _RemoteFirstTextIn extends StatefulWidget {
  const _RemoteFirstTextIn({required this.child});

  final Widget child;

  @override
  State<_RemoteFirstTextIn> createState() => _RemoteFirstTextInState();
}

class _RemoteFirstTextInState extends State<_RemoteFirstTextIn> with SingleTickerProviderStateMixin {
  late final AnimationController _fade = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 200),
  );

  @override
  void initState() {
    super.initState();
    _fade.forward();
  }

  @override
  void dispose() {
    _fade.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: AppSpace.inTurn),
      child: FadeTransition(opacity: _fade, child: widget.child),
    );
  }
}

class _RemoteStallDot extends StatefulWidget {
  const _RemoteStallDot({required this.text});

  final String text;
  static const size = 6.0;

  @override
  State<_RemoteStallDot> createState() => _RemoteStallDotState();
}

class _RemoteStallDotState extends State<_RemoteStallDot> with SingleTickerProviderStateMixin {
  Timer? _wait;
  bool _stalled = false;
  late final AnimationController _pulse = AnimationController(vsync: this, duration: AppMotion.breath);

  @override
  void initState() {
    super.initState();
    _arm();
  }

  @override
  void didUpdateWidget(covariant _RemoteStallDot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text) _arm();
  }

  void _arm() {
    _wait?.cancel();
    if (_stalled) {
      _pulse.stop();
      _stalled = false;
    }
    _wait = Timer(const Duration(milliseconds: 900), () {
      if (!mounted) return;
      setState(() => _stalled = true);
      if (!AppMotion.reduced(context)) _pulse.repeat(reverse: true);
    });
  }

  @override
  void dispose() {
    _wait?.cancel();
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_stalled) return const SizedBox.shrink();
    final color = DshColors.of(context).textTertiary;
    return FadeTransition(
      opacity: _pulse.drive(Tween(begin: 0.35, end: 0.85)),
      child: Container(
        width: _RemoteStallDot.size,
        height: _RemoteStallDot.size,
        decoration: BoxDecoration(color: color, shape: BoxShape.circle),
      ),
    );
  }
}

/// DSH 1:1 collapsible turn process matching `TurnProcess` + `ThinkingPill` + `ToolRow`.
class RemoteTurnProcess extends StatefulWidget {
  const RemoteTurnProcess({
    super.key,
    required this.reasoning,
    required this.tools,
    required this.streaming,
    required this.hasReplyText,
    required this.onOpenFile,
    required this.onExpandDetail,
    this.growInThinking = false,
  });

  final String reasoning;
  final List<RemoteToolStep> tools;
  final bool streaming;
  final bool hasReplyText;
  final bool growInThinking;
  final ValueChanged<String> onOpenFile;
  final void Function(String toolId, String detailId) onExpandDetail;

  @override
  State<RemoteTurnProcess> createState() => _RemoteTurnProcessState();
}

class _RemoteTurnProcessState extends State<RemoteTurnProcess> {
  bool _expanded = false;
  bool _liveGroupExpanded = false;

  @override
  void initState() {
    super.initState();
    _expanded = !widget.streaming && widget.tools.any((t) => t.isFailed);
  }

  @override
  void didUpdateWidget(covariant RemoteTurnProcess oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.streaming && !widget.streaming && !widget.tools.any((t) => t.isFailed)) {
      _expanded = false;
    }
  }

  String _summaryLabel() {
    final hasThoughts = widget.reasoning.trim().isNotEmpty;
    final toolCount = widget.tools.length;
    final failedCount = widget.tools.where((t) => t.isFailed).length;
    final parts = <String>[
      failedCount > 0 ? '包含 $failedCount 个失败步骤' : appL10n.commonCompleted,
      if (toolCount > 0) appL10n.chatTurnToolCalls(toolCount),
      if (toolCount == 0 && hasThoughts) appL10n.chatTurnThoughts(1),
    ];
    return parts.join(' · ');
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dsh = DshColors.of(context);
    final hasThoughts = widget.reasoning.trim().isNotEmpty;
    final tools = widget.tools;

    // 1. Live streaming turn: ThinkingPill is ONLY active while neither tools nor reply text have started.
    if (widget.streaming) {
      final thinkingActive = !widget.hasReplyText && tools.isEmpty;
      final foldOlder = tools.length >= 3;
      final olderTools = foldOlder ? tools.sublist(0, tools.length - 1) : const <RemoteToolStep>[];
      final visibleTools = foldOlder ? [tools.last] : tools;

      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (hasThoughts)
            ThinkingPill(
              reasoning: widget.reasoning,
              active: thinkingActive,
              streaming: true,
              growIn: widget.growInThinking,
            ),
          if (foldOlder) ...[
            StreamRowFrame(
              onTap: () {
                Feel.tick();
                setState(() => _liveGroupExpanded = !_liveGroupExpanded);
              },
              child: Row(
                children: [
                  const StreamLead(child: ToolGlyph(name: 'tool')),
                  const SizedBox(width: StreamRow.gap),
                  Expanded(
                    child: Text(
                      '已执行 ${olderTools.length} 次工具调用',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: StreamRow.label(context),
                    ),
                  ),
                  const SizedBox(width: 4),
                  StreamChevron(open: _liveGroupExpanded),
                ],
              ),
            ),
            ExpandReveal(
              open: _liveGroupExpanded,
              child: Padding(
                padding: const EdgeInsets.only(top: 4, bottom: 4),
                child: StreamThread(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final tool in olderTools)
                        RemoteStreamToolRow(
                          key: ValueKey('tool-${tool.id}'),
                          tool: tool,
                          onOpenFile: widget.onOpenFile,
                          onExpandDetail: tool.remoteDetailId == null
                              ? null
                              : () => widget.onExpandDetail(tool.id, tool.remoteDetailId!),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ],
          for (final tool in visibleTools)
            RemoteStreamToolRow(
              key: ValueKey('tool-${tool.id}'),
              tool: tool,
              onOpenFile: widget.onOpenFile,
              onExpandDetail: tool.remoteDetailId == null
                  ? null
                  : () => widget.onExpandDetail(tool.id, tool.remoteDetailId!),
            ),
        ],
      );
    }

    // 2. Completed turn with ONLY thinking -> native ThinkingPill directly (1-line preview).
    if (hasThoughts && tools.isEmpty) {
      return ThinkingPill(reasoning: widget.reasoning, active: false, streaming: false);
    }

    // 3. Completed turn with tools -> native TurnProcess summary row + ExpandReveal + StreamThread.
    final hasFailure = tools.any((t) => t.isFailed);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        StreamRowFrame(
          onTap: () {
            Feel.tick();
            setState(() => _expanded = !_expanded);
          },
          child: Row(
            children: [
              StreamLead(
                child: Icon(
                  hasFailure ? AppIcons.failed : AppIcons.completed,
                  size: 18,
                  color: hasFailure ? scheme.error : dsh.textTertiary,
                ),
              ),
              const SizedBox(width: StreamRow.gap),
              Expanded(
                child: Text(
                  _summaryLabel(),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: StreamRow.label(context)?.copyWith(
                    color: hasFailure ? scheme.error : null,
                  ),
                ),
              ),
              const SizedBox(width: 4),
              StreamChevron(open: _expanded),
            ],
          ),
        ),
        ExpandReveal(
          open: _expanded,
          child: Padding(
            padding: const EdgeInsets.only(top: 4, bottom: 4),
            child: StreamThread(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (hasThoughts) ThinkingPill(reasoning: widget.reasoning, active: false, streaming: false),
                  for (final tool in tools)
                    RemoteStreamToolRow(
                      key: ValueKey('tool-${tool.id}'),
                      tool: tool,
                      onOpenFile: widget.onOpenFile,
                      onExpandDetail: tool.remoteDetailId == null
                          ? null
                          : () => widget.onExpandDetail(tool.id, tool.remoteDetailId!),
                    ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// 1:1 DSH-aligned tool step row (`ToolGlyph` + `verb` + `StreamDot` + mono `summary` +
/// fluid `QuietArc`/900ms `DrawnCheck` or standard `ThinkingOrb` + `ExpandReveal`).
class RemoteStreamToolRow extends StatefulWidget {
  const RemoteStreamToolRow({
    super.key,
    required this.tool,
    required this.onOpenFile,
    this.onExpandDetail,
  });

  final RemoteToolStep tool;
  final ValueChanged<String> onOpenFile;
  final VoidCallback? onExpandDetail;

  @override
  State<RemoteStreamToolRow> createState() => _RemoteStreamToolRowState();
}

class _RemoteStreamToolRowState extends State<RemoteStreamToolRow> {
  static const _checkFor = Duration(milliseconds: 900);

  bool _expanded = false;
  bool _justDone = false;
  Timer? _doneTimer;

  bool get _hasDetail =>
      (widget.tool.output != null && widget.tool.output!.trim().isNotEmpty) ||
      widget.tool.filePaths.isNotEmpty ||
      widget.onExpandDetail != null;

  @override
  void didUpdateWidget(covariant RemoteStreamToolRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.tool.isRunning && !widget.tool.isRunning && !widget.tool.isFailed) {
      _justDone = true;
      _doneTimer?.cancel();
      _doneTimer = Timer(_checkFor, () {
        if (mounted) setState(() => _justDone = false);
      });
    } else if (widget.tool.isRunning) {
      _doneTimer?.cancel();
      _justDone = false;
    }
  }

  @override
  void dispose() {
    _doneTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final dsh = DshColors.of(context);
    final fluid = AppMotion.fluid(context);
    final tool = widget.tool;
    final glyphName = mapRemoteToolGlyphName(tool.name);
    final (:verb, :summary, :isCode) = splitRemoteToolLabel(tool.name);
    final summaryColor = tool.isFailed ? dsh.danger : dsh.textTertiary;
    final summaryStyle = isCode
        ? AppType.mono(size: 12.5, color: summaryColor, height: 1.3)
        : StreamRow.detail(context)?.copyWith(color: summaryColor);

    final Widget trail = tool.isRunning
        ? (fluid
              ? QuietArc(key: const ValueKey('spinner'), color: dsh.textTertiary)
              : ThinkingOrb(
                  key: const ValueKey('orb'),
                  state: _orbForRemoteTool(glyphName),
                  size: OrbSize.px20,
                  displaySize: 18,
                ))
        : tool.isFailed
        ? Icon(AppIcons.failed, key: const ValueKey('failed'), size: 16, color: dsh.danger)
        : _justDone
        ? DrawnCheck(key: const ValueKey('done'), size: 14, color: dsh.textTertiary)
        : const SizedBox.shrink(key: ValueKey('quiet'));

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        StreamRowFrame(
          onTap: _hasDetail
              ? () {
                  Feel.tick();
                  setState(() => _expanded = !_expanded);
                }
              : null,
          child: Row(
            children: [
              ToolGlyph(name: glyphName, size: StreamRow.lead),
              const SizedBox(width: StreamRow.gap),
              Text(verb, style: StreamRow.label(context)),
              if (summary.isNotEmpty) ...[
                const StreamDot(),
                Expanded(
                  child: Text(
                    summary,
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.ellipsis,
                    style: summaryStyle,
                  ),
                ),
              ] else
                const Spacer(),
              const SizedBox(width: 8),
              SmoothSize(
                duration: AppMotion.of(context, AppMotion.quick),
                alignment: Alignment.centerRight,
                child: AnimatedSwitcher(
                  duration: AppMotion.of(context, AppMotion.standard),
                  switchInCurve: AppMotion.std,
                  switchOutCurve: AppMotion.std,
                  layoutBuilder: (current, previous) =>
                      Stack(alignment: Alignment.centerRight, children: [...previous, ?current]),
                  child: trail,
                ),
              ),
            ],
          ),
        ),
        ExpandReveal(
          open: _expanded && _hasDetail,
          child: Padding(
            padding: const EdgeInsets.only(top: 4, bottom: 8),
            child: StreamThread(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (tool.filePaths.isNotEmpty) ...[
                    RemoteFilePathChips(paths: tool.filePaths, onTap: widget.onOpenFile),
                    const SizedBox(height: 6),
                  ],
                  if (tool.output != null && tool.output!.trim().isNotEmpty)
                    Container(
                      width: double.infinity,
                      decoration: ShapeDecoration(
                        color: dsh.codeWellBg,
                        shape: RoundedSuperellipseBorder(
                          borderRadius: AppShape.radiusSm,
                          side: BorderSide(color: dsh.codeWellBorder, width: 0.5),
                        ),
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
        ),
      ],
    );
  }
}

class RemoteFilePathChips extends StatelessWidget {
  const RemoteFilePathChips({super.key, required this.paths, required this.onTap});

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
              onTap: () {
                Feel.tick();
                onTap(path);
              },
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

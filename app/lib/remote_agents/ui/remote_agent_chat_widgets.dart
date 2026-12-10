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
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderAbstractViewport;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../../speech/read_aloud.dart';
import '../../state/android_features.dart' show operatingSystemProvider;
import '../../ui/chat/render/code_block.dart';
import '../../ui/chat/render/markdown_body.dart';
import '../../ui/chat/run_info.dart' show RunActivity;
import '../../ui/chat/widgets/activity_strip.dart' show ActivityStrip;
import '../../ui/chat/widgets/chat_card.dart';
import '../../ui/chat/widgets/message_actions.dart' show ReplyActionRow;
import '../../ui/chat/widgets/message_selection.dart' show MessageSelection;
import '../../ui/chat/widgets/stream_row.dart';
import '../../ui/chat/widgets/thinking_pill.dart';
import '../../ui/common/app_sheet.dart';
import '../../ui/common/expand_reveal.dart';
import '../../ui/common/fluid_bits.dart';
import '../../ui/common/list_page_row.dart';
import '../../ui/common/sheet_title_bar.dart';
import '../../ui/common/smooth_size.dart';
import '../../ui/common/status_dot.dart';
import '../../ui/common/tool_glyph.dart';
import '../../ui/common/typing_indicator.dart';
import '../../ui/files/file_glyph.dart';
import '../../ui/fx/orbs/thinking_orb.dart';
import '../../ui/pets/pet_perch.dart';
import '../../ui/speech/speech_ui.dart';
import '../../ui/theme/app_icons.dart';
import '../../ui/theme/theme.dart';
import '../remote_agent_models.dart';
import '../remote_agent_state.dart';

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
      onTap: onTap,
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
              onTap: onTap,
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
// 5. Native Live Activity Strip above Composer (direct DSH ActivityStrip reuse)
// ---------------------------------------------------------------------------

final _noRemotePet = ValueNotifier<PerchKind?>(null);

class RemoteActivityStripSlot extends ConsumerStatefulWidget {
  const RemoteActivityStripSlot({
    super.key,
    required this.activity,
    this.speedLevel = 1,
    this.trailing,
  });

  final RunActivity? activity;
  final int speedLevel;
  final Widget? trailing;

  @override
  ConsumerState<RemoteActivityStripSlot> createState() => _RemoteActivityStripSlotState();
}

class _RemoteActivityStripSlotState extends ConsumerState<RemoteActivityStripSlot>
    with SingleTickerProviderStateMixin {
  late final AnimationController _rise = AnimationController(vsync: this, duration: AppMotion.standard)
    ..addStatusListener(_onStatus);
  late final CurvedAnimation _height = CurvedAnimation(
    parent: _rise,
    curve: AppMotion.std,
    reverseCurve: AppMotion.std.flipped,
  );

  RunActivity? _last;
  int _lastLevel = 1;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _rise.duration = AppMotion.of(context, AppMotion.standard);
  }

  @override
  void dispose() {
    _height.dispose();
    _rise.dispose();
    super.dispose();
  }

  void _onStatus(AnimationStatus status) {
    if (status != AnimationStatus.dismissed) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _rise.isDismissed) setState(() => _last = null);
    });
  }

  void _drive(bool visible) {
    final status = _rise.status;
    final going = visible
        ? status != AnimationStatus.forward && status != AnimationStatus.completed
        : status != AnimationStatus.reverse && status != AnimationStatus.dismissed;
    if (!going) return;
    visible ? _rise.forward() : _rise.reverse();
  }

  @override
  Widget build(BuildContext context) {
    final current = widget.activity;
    if (current != null) {
      _last = current;
      _lastLevel = current.waiting ? 0 : widget.speedLevel;
    }
    _drive(current != null);
    final strip = _last;
    if (strip == null) return const SizedBox(width: double.infinity);
    final operatingSystem = ref.watch(operatingSystemProvider);
    final perches = PetPerchScope.maybeOf(context);

    return AnimatedBuilder(
      animation: _height,
      builder: (context, child) => Align(alignment: Alignment.topCenter, heightFactor: _height.value, child: child),
      child: Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: PetPerch(
          kind: PerchKind.strip,
          active: current != null,
          child: Row(
            children: [
              Expanded(
                child: ValueListenableBuilder<PerchKind?>(
                  valueListenable: perches?.occupied ?? _noRemotePet,
                  builder: (context, occupied, _) => ActivityStrip(
                    activity: strip,
                    speedLevel: _lastLevel,
                    todoProgress: false,
                    whale: occupied != PerchKind.strip,
                    operatingSystem: operatingSystem,
                  ),
                ),
              ),
              if (widget.trailing != null) ...[
                const SizedBox(width: 8),
                widget.trailing!,
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Extracts a single-line command / path / pattern target from a [RemoteToolStep]
/// matching native DSH `ToolView._summary()` (including JSON & streaming-JSON args).
String extractRemoteToolTarget(RemoteToolStep tool) {
  String oneLine(String s) => s.trim().replaceAll(RegExp(r'\s+'), ' ');
  String compactPath(String p) {
    final norm = p.trim().replaceAll('\\', '/');
    if (norm.isEmpty) return '';
    final parts = norm.split('/').where((s) => s.isNotEmpty).toList();
    if (parts.length <= 2) return norm;
    return '${parts[parts.length - 2]}/${parts.last}';
  }

  final rawInput = tool.inputSummary?.trim() ?? '';
  if (rawInput.isNotEmpty) {
    Map<String, Object?>? decoded;
    if (rawInput.startsWith('{') && rawInput.endsWith('}')) {
      try {
        final v = jsonDecode(rawInput);
        if (v is Map) decoded = Map<String, Object?>.from(v);
      } catch (_) {}
    }
    String? pickArg(List<String> keys) {
      if (decoded != null) {
        for (final k in keys) {
          final v = decoded[k];
          if (v is String && v.trim().isNotEmpty) return v;
        }
        return null;
      }
      if (rawInput.startsWith('{')) {
        for (final k in keys) {
          final m = RegExp('"${RegExp.escape(k)}"\\s*:\\s*"((?:[^"\\\\]|\\\\.)*)').firstMatch(rawInput);
          if (m != null && m.group(1)!.trim().isNotEmpty) {
            return m.group(1)!.replaceAll(r'\n', ' ').replaceAll(r'\"', '"').replaceAll(r'\\', r'\');
          }
        }
      }
      return null;
    }

    final cmd = pickArg(const ['command', 'CommandLine', 'cmd', 'script', 'code']);
    if (cmd != null) return oneLine(cmd);
    final filePath = pickArg(const ['file_path', 'path', 'TargetFile', 'AbsolutePath', 'FilePath']);
    if (filePath != null) return compactPath(filePath);
    final pattern = pickArg(const ['pattern', 'Pattern', 'Query', 'query', 'SearchPath']);
    if (pattern != null) return oneLine(pattern);
    final url = pickArg(const ['url', 'Url']);
    if (url != null) return oneLine(url).replaceFirst(RegExp(r'^https?://'), '');
    final desc = pickArg(const ['description', 'Description', 'prompt', 'Prompt', 'name']);
    if (desc != null) return oneLine(desc);

    if (!rawInput.startsWith('{')) {
      return oneLine(rawInput);
    }
  }

  final (:verb, :summary, :isCode) = splitRemoteToolLabel(tool.name);
  if (summary.isNotEmpty) return oneLine(summary);
  // Avoid repeating generic verbs as summary.
  final _ = (verb, isCode);
  return '';
}

/// Maps a [RemoteToolStep] to native DSH `ActivityStrip` fields (`run_info.dart:480-500 & 583-595`):
/// single-character short verb (`跑` / `读` / `改` / `写` / `搜` / `找`), monospace command/path
/// detail, normalized `toolName` for DSH easter eggs, and `  等 N 项` for parallel runs.
({String title, String detail, bool detailIsCode, String normalizedToolName}) formatRemoteToolActivity(
  RemoteToolStep tool, {
  int runningCount = 1,
}) {
  final rawName = tool.name.trim();
  final lower = rawName.toLowerCase();
  final split = splitRemoteToolLabel(rawName);
  final headLower = split.verb.toLowerCase();

  bool isAny(List<String> keys) =>
      keys.any((k) => lower == k || lower.startsWith('$k:') || lower.startsWith('$k ') || lower.startsWith('${k}_') || headLower == k);

  final String shortVerb;
  final bool isCode;
  final String normalizedName;

  if (isAny(const ['bash', 'pwsh', 'shell', 'exec', 'run_command', 'run', 'terminal', 'commandexecution']) ||
      lower.contains('command') ||
      split.verb == '运行' ||
      rawName.startsWith('命令') ||
      rawName.startsWith('执行命令')) {
    shortVerb = appL10n.activityVerbRun;
    isCode = true;
    normalizedName = 'bash';
  } else if (isAny(const ['read_image', 'view_image'])) {
    shortVerb = appL10n.activityVerbImage;
    isCode = true;
    normalizedName = 'read_image';
  } else if (isAny(const ['read', 'view_file', 'view_file_outline', 'view_code_item', '读取']) ||
      split.verb == '读取') {
    shortVerb = appL10n.activityVerbRead;
    isCode = true;
    normalizedName = 'read';
  } else if (isAny(const ['write', 'write_to_file', 'create']) || split.verb == '写入') {
    shortVerb = appL10n.activityVerbWrite;
    isCode = true;
    normalizedName = 'write';
  } else if (isAny(const ['edit', 'replace', 'multi_replace', 'patch', 'apply_patch', 'str_replace']) ||
      rawName == '文件变更' ||
      split.verb == '编辑') {
    shortVerb = appL10n.activityVerbEdit;
    isCode = true;
    normalizedName = 'edit';
  } else if (isAny(const ['glob', 'find', 'find_by_name', 'list_dir'])) {
    shortVerb = appL10n.activityVerbFind;
    isCode = true;
    normalizedName = 'glob';
  } else if (isAny(const ['web_search', 'search_web'])) {
    shortVerb = appL10n.activityVerbWebSearch;
    isCode = false;
    normalizedName = 'web_search';
  } else if (isAny(const ['web_fetch', 'read_url', 'fetch'])) {
    shortVerb = appL10n.activityVerbWebView;
    isCode = false;
    normalizedName = 'web_fetch';
  } else if (isAny(const ['grep', 'grep_search', 'search', '检索']) || split.verb == '检索') {
    shortVerb = appL10n.activityVerbSearch;
    isCode = true;
    normalizedName = 'grep';
  } else if (isAny(const ['subagent', 'invoke_subagent', 'agent'])) {
    shortVerb = appL10n.activityVerbSubagent;
    isCode = false;
    normalizedName = 'subagent';
  } else if (isAny(const ['todo', 'todo_write', 'update_steps'])) {
    shortVerb = appL10n.activityVerbTodo;
    isCode = false;
    normalizedName = 'todo_write';
  } else {
    shortVerb = split.verb.isNotEmpty ? split.verb : rawName;
    isCode = split.isCode;
    normalizedName = rawName;
  }

  final target = extractRemoteToolTarget(tool);
  final more = runningCount > 1 ? appL10n.activityRunningItems(runningCount) : '';
  final detail = [target, more].where((p) => p.isNotEmpty).join('  ');

  return (
    title: shortVerb,
    detail: detail,
    detailIsCode: isCode && target.isNotEmpty,
    normalizedToolName: normalizedName,
  );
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
  final Widget Function(List<RemoteChatImage> images)? imageBuilder;
  final Widget Function(List<String> paths)? fileChipsBuilder;
  final ScrollController? scrollController;
  final double topInset;
  final bool Function()? isUserDragging;
  final VoidCallback? onToggleHold;
  final bool foldCompletedTurns;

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
          _ScrollAnchoredExpand(
            scrollController: widget.scrollController,
            topInset: widget.topInset,
            isUserDragging: widget.isUserDragging,
            onToggleHold: widget.onToggleHold,
            child: RemoteTurnProcess(
              key: ValueKey('proc-${entry.id}'),
              reasoning: entry.reasoning,
              tools: entry.tools,
              streaming: streaming,
              hasReplyText: text.isNotEmpty,
              growInThinking: _waited && entry.tools.isEmpty,
              foldCompletedTurns: widget.foldCompletedTurns,
              onOpenFile: widget.onOpenFile,
              onExpandDetail: widget.onExpandDetail,
            ),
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
    this.foldCompletedTurns = true,
  });

  final String reasoning;
  final List<RemoteToolStep> tools;
  final bool streaming;
  final bool hasReplyText;
  final bool growInThinking;
  final bool foldCompletedTurns;
  final ValueChanged<String> onOpenFile;
  final void Function(String toolId, String detailId) onExpandDetail;

  @override
  State<RemoteTurnProcess> createState() => _RemoteTurnProcessState();
}

class _RemoteTurnProcessState extends State<RemoteTurnProcess> {
  bool _expanded = false;
  bool _liveGroupExpanded = false;

  /// Mirrors native DSH `chat_rows.dart:127 & 379`:
  /// A normally completed turn (including turns that had an early intermediate
  /// tool failure before succeeding with a final answer) ALWAYS folds by default
  /// when `foldCompletedTurns == true`. Only a turn that stopped/failed with NO
  /// final reply text stays open so the user immediately sees where it stopped.
  bool get _turnFailedWithoutReply => !widget.hasReplyText && widget.tools.any((t) => t.isFailed);

  @override
  void initState() {
    super.initState();
    _expanded = !widget.streaming && widget.foldCompletedTurns && _turnFailedWithoutReply;
  }

  @override
  void didUpdateWidget(covariant RemoteTurnProcess oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.streaming && !widget.streaming) {
      _expanded = widget.foldCompletedTurns && _turnFailedWithoutReply;
    } else if (!oldWidget.foldCompletedTurns && widget.foldCompletedTurns && !widget.streaming) {
      _expanded = _turnFailedWithoutReply;
    }
  }

  String _summaryLabel() {
    final hasThoughts = widget.reasoning.trim().isNotEmpty;
    final toolCount = widget.tools.length;
    final failedCount = widget.tools.where((t) => t.isFailed).length;
    final parts = <String>[
      _turnFailedWithoutReply ? '包含 $failedCount 个失败步骤' : appL10n.commonCompleted,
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

    // 1. Live streaming turn (or completed turn when user explicitly disabled
    // `foldCompletedTurns` in Settings): show ThinkingPill (3-line rolling ticker
    // only while actively thinking before tools/text, otherwise 1-line collapsed)
    // plus tool rows with >= 3 older tools grouped cleanly.
    if (widget.streaming || !widget.foldCompletedTurns) {
      final thinkingActive = widget.streaming && !widget.hasReplyText && tools.isEmpty;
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
              streaming: widget.streaming,
              growIn: widget.streaming && widget.growInThinking,
            ),
          if (foldOlder) ...[
            StreamRowFrame(
              onTap: () => setState(() => _liveGroupExpanded = !_liveGroupExpanded),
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

    // 2. Completed turn with ONLY thinking -> native ThinkingPill directly (1-line preview, collapsed).
    if (hasThoughts && tools.isEmpty) {
      return ThinkingPill(reasoning: widget.reasoning, active: false, streaming: false);
    }

    // 3. Completed turn with tools -> native TurnProcess summary row + ExpandReveal + StreamThread.
    final showFailureTone = _turnFailedWithoutReply;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        StreamRowFrame(
          onTap: () => setState(() => _expanded = !_expanded),
          child: Row(
            children: [
              StreamLead(
                child: Icon(
                  showFailureTone ? AppIcons.failed : AppIcons.completed,
                  size: 18,
                  color: showFailureTone ? scheme.error : dsh.textTertiary,
                ),
              ),
              const SizedBox(width: StreamRow.gap),
              Expanded(
                child: Text(
                  _summaryLabel(),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: StreamRow.label(context)?.copyWith(
                    color: showFailureTone ? scheme.error : null,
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
          onTap: _hasDetail ? () => setState(() => _expanded = !_expanded) : null,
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

// ---------------------------------------------------------------------------
// 7. Zero-Drift Scroll Anchor Wrapper for Collapsible Thinking / Tool Blocks
// ---------------------------------------------------------------------------

/// Anchors a collapsible [RemoteTurnProcess] / [ThinkingPill] to its header's viewport
/// position during expand/collapse animations in both reverse (`_beforeKey`) and forward
/// (`_centerKey`) slivers:
/// - Tapping a visible header keeps the header glued to the exact pixel under the finger
///   while the body expands or collapses smoothly underneath (0px drift).
/// - Tapping the body of a tall expanded thinking block whose header scrolled above the
///   viewport smoothly lands the collapsed header right at `topInset + 12` instead of
///   drifting off to an unrelated turn.
class _ScrollAnchoredExpand extends StatefulWidget {
  const _ScrollAnchoredExpand({
    required this.child,
    this.scrollController,
    this.topInset = 0,
    this.isUserDragging,
    this.onToggleHold,
  });

  final Widget child;
  final ScrollController? scrollController;
  final double topInset;
  final bool Function()? isUserDragging;
  final VoidCallback? onToggleHold;

  @override
  State<_ScrollAnchoredExpand> createState() => _ScrollAnchoredExpandState();
}

class _ScrollAnchoredExpandState extends State<_ScrollAnchoredExpand> {
  Offset? _downGlobal;
  double? _downTop;
  double? _downHeight;

  bool _tracking = false;
  int _startedAtMs = 0;
  int _stableFrames = 0;
  double _targetTop = 0;
  bool _headerWasOffscreenAbove = false;
  double _lastHeight = 0;

  ({double top, double height})? _measureInViewport() {
    final ro = context.findRenderObject();
    if (ro is! RenderBox || !ro.hasSize || !ro.attached) return null;
    final RenderObject? viewport = RenderAbstractViewport.maybeOf(ro);
    if (viewport is! RenderBox || !viewport.hasSize) return null;
    final dy = ro.localToGlobal(Offset.zero, ancestor: viewport).dy;
    return (top: dy, height: ro.size.height);
  }

  void _onPointerDown(PointerDownEvent event) {
    final m = _measureInViewport();
    if (m == null) return;
    _downGlobal = event.position;
    _downTop = m.top;
    _downHeight = m.height;
    _tracking = false;
  }

  void _onPointerUp(PointerUpEvent event) {
    final downPos = _downGlobal;
    final downTop = _downTop;
    final downHeight = _downHeight;
    _downGlobal = null;
    _downTop = null;
    _downHeight = null;
    if (downPos == null || downTop == null || downHeight == null) return;
    // Only arm scroll anchoring on a real tap, never after a vertical scroll drag.
    if ((event.position - downPos).distance > 18.0) return;
    final controller = widget.scrollController;
    if (controller == null || !controller.hasClients) return;

    widget.onToggleHold?.call();
    final safeTop = widget.topInset + 12.0;
    _headerWasOffscreenAbove = downTop < widget.topInset + 8.0;
    _targetTop = _headerWasOffscreenAbove ? safeTop : downTop;
    _lastHeight = downHeight;
    _startedAtMs = DateTime.now().millisecondsSinceEpoch;
    _stableFrames = 0;
    if (!_tracking) {
      _tracking = true;
      WidgetsBinding.instance.addPostFrameCallback(_onAnchorFrame);
    }
  }

  void _onPointerCancel(PointerCancelEvent _) {
    _downGlobal = null;
    _downTop = null;
    _downHeight = null;
  }

  void _onAnchorFrame(Duration _) {
    if (!mounted || !_tracking) return;
    if (widget.isUserDragging?.call() == true) {
      _tracking = false;
      return;
    }
    final controller = widget.scrollController;
    if (controller == null || !controller.hasClients) {
      _tracking = false;
      return;
    }
    final elapsed = DateTime.now().millisecondsSinceEpoch - _startedAtMs;
    if (elapsed > 460) {
      _tracking = false;
      return;
    }
    final m = _measureInViewport();
    if (m == null) {
      _tracking = false;
      return;
    }
    final heightDelta = m.height - _lastHeight;
    if (heightDelta.abs() > 0.5) {
      _stableFrames = 0;
      _lastHeight = m.height;
      // When the header was off-screen above, only pull it into view while collapsing.
      final shouldAdjust = !_headerWasOffscreenAbove || heightDelta < 0;
      if (shouldAdjust) {
        final pos = controller.position;
        final drift = m.top - _targetTop;
        if (drift.abs() > 0.5) {
          final targetPixels = (pos.pixels + drift).clamp(pos.minScrollExtent, pos.maxScrollExtent).toDouble();
          if ((targetPixels - pos.pixels).abs() > 0.5) {
            pos.jumpTo(targetPixels);
          }
        }
      }
    } else {
      _stableFrames++;
      // Allow a few initial frames for setState + ExpandReveal ticker to start.
      if (elapsed > 140 && _stableFrames >= 4) {
        _tracking = false;
        return;
      }
    }
    WidgetsBinding.instance.addPostFrameCallback(_onAnchorFrame);
  }

  @override
  void dispose() {
    _tracking = false;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.scrollController == null) return widget.child;
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: _onPointerDown,
      onPointerUp: _onPointerUp,
      onPointerCancel: _onPointerCancel,
      child: widget.child,
    );
  }
}

// ---------------------------------------------------------------------------
// 8. Live Background Tasks Progress Pill & Multi-Task Sheet + Completion Banner
// ---------------------------------------------------------------------------

String _formatElapsedCompact(int startedAtMs) {
  final secs = math.max(0, (DateTime.now().millisecondsSinceEpoch - startedAtMs) ~/ 1000);
  if (secs < 60) return '${secs}s';
  final m = secs ~/ 60;
  final s = secs % 60;
  return '${m}m${s.toString().padLeft(2, '0')}s';
}

/// Compact DSH chrome-glass pill rendered above the composer whenever one or more
/// Codex / Antigravity conversations are streaming in the background.
class RemoteBackgroundTasksPill extends ConsumerStatefulWidget {
  const RemoteBackgroundTasksPill({super.key, this.onJump});

  final Future<void> Function(RemoteAgentConversation conv)? onJump;

  @override
  ConsumerState<RemoteBackgroundTasksPill> createState() => _RemoteBackgroundTasksPillState();
}

class _RemoteBackgroundTasksPillState extends ConsumerState<RemoteBackgroundTasksPill> {
  Timer? _tick;

  void _syncTicker(bool active) {
    if (active && _tick == null) {
      _tick = Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
    } else if (!active && _tick != null) {
      _tick?.cancel();
      _tick = null;
    }
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  Future<void> _openTask(RemoteAgentConversation conv) async {
    if (widget.onJump != null) {
      await widget.onJump!(conv);
    } else {
      await ref.read(remoteAgentChatProvider.notifier).openConversationAcrossBackends(conv);
    }
  }

  Future<void> _showTasksSheet(BuildContext context) async {
    await showAppSheet<void>(
      context,
      glass: true,
      isScrollControlled: true,
      builder: (sheetCtx) => _RemoteBackgroundTasksSheet(
        onSelect: (conv) async {
          Navigator.of(sheetCtx).pop();
          await _openTask(conv);
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final tasks = ref.watch(remoteBackgroundTasksProvider);
    _syncTicker(tasks.isNotEmpty);
    if (tasks.isEmpty) return const SizedBox.shrink();

    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dsh = DshColors.of(context);
    final hasApproval = tasks.any((t) => t.needsApproval);
    final leadTask = tasks.firstWhere((t) => t.needsApproval, orElse: () => tasks.last);
    final elapsed = _formatElapsedCompact(leadTask.startedAtMs);

    final summary = tasks.length == 1
        ? '后台 · ${leadTask.conversation.title} · ${leadTask.phaseLabel}'
        : '后台 ${tasks.length} 项进行中 · ${leadTask.phaseLabel}';

    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Align(
        alignment: Alignment.centerLeft,
        child: GlassSurface(
          tier: GlassTier.chrome,
          stadium: true,
          onTap: () {
            if (tasks.length == 1) {
              unawaited(_openTask(leadTask.conversation));
            } else {
              unawaited(_showTasksSheet(context));
            }
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                StatusDot(
                  tone: hasApproval ? StatusTone.warn : StatusTone.busy,
                  size: 7,
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    summary,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelMedium?.copyWith(
                      fontSize: 12,
                      color: hasApproval ? dsh.warning : colors.onSurface,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  elapsed,
                  style: AppType.tabular(
                    theme.textTheme.labelSmall!.copyWith(fontSize: 11, color: dsh.textTertiary),
                  ),
                ),
                const SizedBox(width: 2),
                Icon(Icons.chevron_right_rounded, size: 15, color: dsh.textTertiary),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _RemoteBackgroundTasksSheet extends ConsumerStatefulWidget {
  const _RemoteBackgroundTasksSheet({required this.onSelect});

  final Future<void> Function(RemoteAgentConversation conv) onSelect;

  @override
  ConsumerState<_RemoteBackgroundTasksSheet> createState() => _RemoteBackgroundTasksSheetState();
}

class _RemoteBackgroundTasksSheetState extends ConsumerState<_RemoteBackgroundTasksSheet> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tasks = ref.watch(remoteBackgroundTasksProvider);
    final dsh = DshColors.of(context);
    const margin = EdgeInsets.fromLTRB(SheetTitleBar.inset, 0, SheetTitleBar.inset, 12);

    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.65),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SheetTitleBar('后台运行中 (${tasks.length})'),
              if (tasks.isEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
                  child: Text('所有后台任务均已完成', style: TextStyle(fontSize: 13, color: dsh.textTertiary)),
                )
              else
                SheetGroup(
                  margin: margin,
                  children: [
                    for (final task in tasks)
                      ListPageRow(
                        icon: task.needsApproval ? AppIcons.approval : Icons.bolt_rounded,
                        title: task.conversation.title,
                        subtitle: [
                          task.backendTag,
                          task.phaseLabel,
                          if (task.detail != null && task.detail!.isNotEmpty) task.detail!,
                        ].join(' · '),
                        meta: _formatElapsedCompact(task.startedAtMs),
                        chevron: true,
                        onTap: () => unawaited(widget.onSelect(task.conversation)),
                      ),
                  ],
                ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
  }
}

/// Top in-app glass banner rendered across HomeShell (works even when the user switched
/// back to native DSH!) whenever a background Codex / Antigravity task completes, fails,
/// or requests permission approval. Tap to jump straight into that conversation.
class RemoteBackgroundBannerHost extends ConsumerStatefulWidget {
  const RemoteBackgroundBannerHost({super.key, this.onReveal});

  final ValueChanged<bool>? onReveal;

  @override
  ConsumerState<RemoteBackgroundBannerHost> createState() => _RemoteBackgroundBannerHostState();
}

class _RemoteBackgroundBannerHostState extends ConsumerState<RemoteBackgroundBannerHost> {
  Timer? _autoHide;
  int? _lastEventId;

  @override
  void dispose() {
    _autoHide?.cancel();
    super.dispose();
  }

  void _armDismiss(RemoteBackgroundEvent? event) {
    _autoHide?.cancel();
    if (event == null) return;
    if (_lastEventId != event.id) {
      _lastEventId = event.id;
      if (event.kind == RemoteBackgroundEventKind.needsApproval) {
        Feel.tap();
      } else {
        Feel.tick();
      }
    }
    final duration = event.kind == RemoteBackgroundEventKind.needsApproval
        ? const Duration(seconds: 8)
        : const Duration(seconds: 4, milliseconds: 500);
    _autoHide = Timer(duration, () {
      if (mounted) {
        ref.read(remoteBackgroundEventProvider.notifier).dismiss(event.id);
      }
    });
  }

  Future<void> _openEvent(RemoteBackgroundEvent event) async {
    _autoHide?.cancel();
    widget.onReveal?.call(true);
    await ref.read(remoteAgentChatProvider.notifier).openConversationAcrossBackends(event.conversation);
  }

  @override
  Widget build(BuildContext context) {
    final event = ref.watch(remoteBackgroundEventProvider);
    ref.listen<RemoteBackgroundEvent?>(remoteBackgroundEventProvider, (_, next) => _armDismiss(next));
    if (event == null) return const SizedBox.shrink();

    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dsh = DshColors.of(context);
    final topPad = MediaQuery.paddingOf(context).top;

    final (icon, accent, badge) = switch (event.kind) {
      RemoteBackgroundEventKind.completed => (AppIcons.completed, colors.primary, '已完成'),
      RemoteBackgroundEventKind.failed => (AppIcons.failed, colors.error, '执行失败'),
      RemoteBackgroundEventKind.needsApproval => (AppIcons.approval, dsh.warning, '等待审批'),
    };

    return Positioned(
      left: 12,
      right: 12,
      top: topPad + 8,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: AppSpace.floatingWidth),
          child: Dismissible(
            key: ValueKey('remote-bg-event-${event.id}'),
            direction: DismissDirection.up,
            onDismissed: (_) => ref.read(remoteBackgroundEventProvider.notifier).dismiss(event.id),
            child: GlassSurface(
              tier: GlassTier.chrome,
              borderRadius: AppShape.radiusLg,
              onTap: () => unawaited(_openEvent(event)),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(14, 11, 12, 11),
                child: Row(
                  children: [
                    Container(
                      width: 30,
                      height: 30,
                      decoration: ShapeDecoration(
                        color: accent.withValues(alpha: 0.14),
                        shape: Squircle.border(9),
                      ),
                      child: Icon(icon, size: 17, color: accent),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Flexible(
                                child: Text(
                                  event.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.titleSmall?.copyWith(fontSize: 13.5, fontWeight: FontWeight.w600),
                                ),
                              ),
                              const SizedBox(width: 6),
                              Text(
                                badge,
                                style: theme.textTheme.labelSmall?.copyWith(
                                  fontSize: 11,
                                  color: accent,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 2),
                          Text(
                            event.subtitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(fontSize: 12, color: dsh.textTertiary),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      '查看',
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: colors.primary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Icon(Icons.chevron_right_rounded, size: 16, color: colors.primary),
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

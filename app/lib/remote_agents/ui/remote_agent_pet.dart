// [custom:remote-agents]
// 1:1 DSH-aligned desktop pet stage, shared-library picker, and independent
// per-backend pet settings for Codex and Antigravity (while keeping DSH's own
// upstream `petPrefsProvider` intact and sharing the same built-in + user pet library).

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../../pets/pet_library.dart';
import '../../pets/pet_pack.dart';
import '../../pets/pet_prefs.dart';
import '../../pets/pet_sheets.dart';
import '../../pets/pet_signals.dart';
import '../../pets/pet_state.dart';
import '../../state/hosts_state.dart';
import '../../ui/bots/bot_sheets.dart' show confirmDelete;
import '../../ui/chat/run_info.dart' show ActivityKind;
import '../../ui/chat/widgets/message_menu.dart' show MenuItem, MenuSheet;
import '../../ui/common/app_sheet.dart';
import '../../ui/common/expand_reveal.dart';
import '../../ui/common/pressable.dart';
import '../../ui/common/sheet_title_bar.dart';
import '../../ui/pets/pet_bubble.dart';
import '../../ui/pets/pet_custom_size.dart' show PetCustomSizePanel;
import '../../ui/pets/pet_menu.dart' show PetMenuAction, petHideFor;
import '../../ui/pets/pet_perch.dart';
import '../../ui/pets/pet_picker.dart'
    show PetPicker, PetPreview, petImportProblemText, petNames, petPackPickerProvider;
import '../../ui/pets/pet_sprite.dart';
import '../../ui/pets/pet_stage.dart' show PetMetrics;
import '../../ui/settings/settings_widgets.dart';
import '../../ui/shell/page_frame.dart';
import '../../ui/theme/app_icons.dart';
import '../../ui/theme/theme.dart';
import '../remote_agent_models.dart';
import '../remote_agent_state.dart';

/// Independent per-backend [PetPrefs] controller for Codex and Antigravity.
/// Shares the exact same pet library (`builtInPets` + `userPetsProvider` + `petPackProvider`)
/// as native DSH, while persisting display choice, size, quiet mode, position, and hide timer
/// independently per backend (`remote_pet.codex.*` / `remote_pet.antigravity.*`).
class RemotePetPrefsController extends Notifier<PetPrefs> {
  RemotePetPrefsController(this.kind);

  final RemoteAgentKind kind;
  late Future<void> _loaded;

  String get _prefix => 'remote_pet.${kind.name}';
  String get _kPack => '$_prefix.pack';
  String get _kSize => '$_prefix.size';
  String get _kCustomHeight => '$_prefix.custom_height';
  String get _kQuiet => '$_prefix.quiet';
  String get _kPosition => '$_prefix.position';
  String get _kHidden => '$_prefix.hidden_until';

  static double? _readDouble(SharedPreferences prefs, String key) => switch (prefs.get(key)) {
    num value => value.toDouble(),
    _ => null,
  };

  static double _clampCustomHeight(double? value) {
    if (value == null || !value.isFinite) return const PetPrefs().customHeight;
    return value.clamp(PetSize.customMin, PetSize.customMax).toDouble();
  }

  @override
  PetPrefs build() {
    // If a user-imported pet pack is deleted from the shared library, fall back cleanly.
    ref.listen<AsyncValue<List<PetPack>>>(userPetsProvider, (_, next) {
      final packs = next.value;
      if (packs == null) return;
      final current = state.packId;
      if (isUserPet(current) && !packs.any((p) => p.id == current)) {
        unawaited(replacePack(defaultPetId));
      }
    });
    _loaded = _load();
    return const PetPrefs(packExplicit: false);
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!ref.mounted) return;
      final pack = prefs.getString(_kPack);
      final explicit = pack == noPetId || builtInPets.contains(pack) || (pack != null && isUserPet(pack));
      final hidden = prefs.getInt(_kHidden);
      state = PetPrefs(
        packId: explicit ? pack! : defaultPetId,
        packExplicit: explicit,
        size: PetSize.fromName(prefs.getString(_kSize)),
        customHeight: _clampCustomHeight(_readDouble(prefs, _kCustomHeight)),
        quiet: prefs.getBool(_kQuiet) ?? false,
        position: (_readDouble(prefs, _kPosition) ?? PetPrefs.defaultPosition).clamp(0.0, 1.0),
        hiddenUntil: hidden == null ? null : DateTime.fromMillisecondsSinceEpoch(hidden),
        loaded: true,
      );
    } catch (_) {
      if (ref.mounted) state = state.copyWith(loaded: true);
    }
  }

  Future<void> _save(PetPrefs Function(PetPrefs) apply, Future<void> Function(SharedPreferences) write) async {
    await _loaded;
    if (!ref.mounted) return;
    state = apply(state);
    try {
      await write(await SharedPreferences.getInstance());
    } catch (_) {}
  }

  Future<void> setPack(String id) =>
      _save((s) => s.copyWith(packId: id, packExplicit: true, clearHidden: true), (p) async {
        await p.setString(_kPack, id);
        await p.remove(_kHidden);
      });

  Future<void> replacePack(String id) =>
      _save((s) => s.copyWith(packId: id, packExplicit: true), (p) => p.setString(_kPack, id));

  Future<void> setSize(PetSize size) =>
      _save((s) => s.copyWith(size: size), (p) => p.setString(_kSize, size.name));

  Future<void> setCustomHeight(double height) {
    final clamped = _clampCustomHeight(height);
    return _save(
      (s) => s.copyWith(size: PetSize.custom, customHeight: clamped),
      (p) async {
        await p.setString(_kSize, PetSize.custom.name);
        await p.setDouble(_kCustomHeight, clamped);
      },
    );
  }

  Future<void> setQuiet(bool quiet) =>
      _save((s) => s.copyWith(quiet: quiet), (p) => p.setBool(_kQuiet, quiet));

  Future<void> setPosition(double share) {
    final clamped = share.clamp(0.0, 1.0);
    return _save((s) => s.copyWith(position: clamped), (p) => p.setDouble(_kPosition, clamped));
  }

  Future<void> hideUntil(DateTime until) =>
      _save((s) => s.copyWith(hiddenUntil: until), (p) => p.setInt(_kHidden, until.millisecondsSinceEpoch));

  Future<void> unhide() =>
      _save((s) => s.copyWith(clearHidden: true), (p) => p.remove(_kHidden));
}

final remotePetPrefsProvider = NotifierProvider.family<RemotePetPrefsController, PetPrefs, RemoteAgentKind>(
  RemotePetPrefsController.new,
);

/// Effective [PetPrefs] for any backend: DSH reads upstream `petPrefsProvider`,
/// Codex & Antigravity each read their own independent `remotePetPrefsProvider`.
PetPrefs watchBackendPetPrefs(WidgetRef ref, RemoteAgentKind kind) {
  if (kind == RemoteAgentKind.dsh) return ref.watch(petPrefsProvider);
  return ref.watch(remotePetPrefsProvider(kind));
}

/// Effective loaded [PetPack] from the shared library for [kind].
PetPack? watchBackendPetPack(WidgetRef ref, RemoteAgentKind kind) {
  final id = watchBackendPetPrefs(ref, kind).packId;
  if (id == noPetId) return null;
  return ref.watch(petPackProvider(id)).value;
}

String watchBackendPetDisplayName(WidgetRef ref, RemoteAgentKind kind) {
  final id = watchBackendPetPrefs(ref, kind).packId;
  final packName = id == noPetId ? null : ref.watch(petPackProvider(id)).value?.name;
  return AppLocale.isEnglish ? petNames[id] ?? packName ?? id : packName ?? petNames[id] ?? id;
}

// ---------------------------------------------------------------------------
// RemotePetStage & _RemotePetLayer (1:1 DSH PetStage over RemoteAgentChatScreen)
// ---------------------------------------------------------------------------

/// Wraps [RemoteAgentChatScreen] with DSH's exact [PetPerchScope] + overlay pet layer.
/// The pet hops onto `RemoteActivityStripSlot` (`PerchKind.strip`) when thinking/running,
/// rests on `Composer` (`PerchKind.composer`) when idle, avoids `RemoteJumpToBottom`,
/// and respects independent Codex / Antigravity display settings.
class RemotePetStage extends ConsumerStatefulWidget {
  const RemotePetStage({
    super.key,
    required this.backend,
    required this.activityKind,
    required this.runningToolCount,
    required this.backgroundTaskCount,
    required this.hasError,
    this.aside = false,
    required this.child,
  });

  final RemoteAgentKind backend;
  final ActivityKind? activityKind;
  final int runningToolCount;
  final int backgroundTaskCount;
  final bool hasError;
  final bool aside;
  final Widget child;

  @override
  ConsumerState<RemotePetStage> createState() => _RemotePetStageState();
}

class _RemotePetStageState extends ConsumerState<RemotePetStage> {
  final _registry = PerchRegistry();
  final _scrolling = ValueNotifier<bool>(false);
  final _touchSignal = ValueNotifier<int>(0);

  @override
  void dispose() {
    _registry.dispose();
    _scrolling.dispose();
    _touchSignal.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return PetPerchScope(
      registry: _registry,
      child: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: (_) => _touchSignal.value++,
        child: NotificationListener<ScrollNotification>(
          onNotification: (n) {
            if (n is ScrollStartNotification) _scrolling.value = true;
            if (n is ScrollEndNotification) _scrolling.value = false;
            return false;
          },
          child: Stack(
            fit: StackFit.expand,
            children: [
              widget.child,
              Positioned.fill(
                child: _RemotePetLayer(
                  registry: _registry,
                  backend: widget.backend,
                  activityKind: widget.activityKind,
                  runningToolCount: widget.runningToolCount,
                  backgroundTaskCount: widget.backgroundTaskCount,
                  hasError: widget.hasError,
                  aside: widget.aside,
                  scrolling: _scrolling,
                  touchSignal: _touchSignal,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _RemotePetLayer extends ConsumerStatefulWidget {
  const _RemotePetLayer({
    required this.registry,
    required this.backend,
    required this.activityKind,
    required this.runningToolCount,
    required this.backgroundTaskCount,
    required this.hasError,
    required this.aside,
    required this.scrolling,
    required this.touchSignal,
  });

  final PerchRegistry registry;
  final RemoteAgentKind backend;
  final ActivityKind? activityKind;
  final int runningToolCount;
  final int backgroundTaskCount;
  final bool hasError;
  final bool aside;
  final ValueNotifier<bool> scrolling;
  final ValueNotifier<int> touchSignal;

  @override
  ConsumerState<_RemotePetLayer> createState() => _RemotePetLayerState();
}

class _RemotePetLayerState extends ConsumerState<_RemotePetLayer> with TickerProviderStateMixin {
  static final _random = math.Random();
  static const _sleepAfter = Duration(seconds: 60);
  static const _wakeFor = Duration(milliseconds: 1200);
  static const _errorHold = Duration(seconds: 6);

  PerchSpot? _spot;
  Size _stage = Size.zero;
  Offset _stageGlobal = Offset.zero;
  List<Rect> _avoid = const [];
  bool _covered = false;
  Offset? _lastFoot;
  bool _polling = false;

  late final AnimationController _hop = AnimationController(vsync: this, value: 1, duration: PetMetrics.hop)
    ..addListener(_tick);
  Offset _hopFrom = Offset.zero;

  late final AnimationController _walk = AnimationController(vsync: this)
    ..addListener(_tick)
    ..addStatusListener(_walked);
  double _walkFrom = 0;
  double _walkTo = 0;
  double? _roamed;
  bool _walking = false;
  bool _walkRight = false;

  bool _dragging = false;
  double _dragFoot = 0;
  double _lift = 0;
  late final AnimationController _drop = AnimationController(vsync: this, value: 1)..addListener(_tick);
  double _dropFrom = 0;

  PetAnimation? _reaction;
  Timer? _reactionTimer;
  PetAnimation? _variant;
  Timer? _variantTimer;
  Timer? _idleTimer;
  Timer? _roamTimer;
  Timer? _unhideTimer;
  Timer? _sleepTimer;
  Timer? _wakeTimer;
  Timer? _errorTimer;
  Timer? _bubbleTimer;

  bool _sleeping = false;
  bool _waking = false;
  bool _showingError = false;
  PetBubble? _bubble;
  RemoteAgentConversation? _bubbleConv;
  int _lastEventId = -1;

  final List<DateTime> _taps = [];
  bool _ready = false;
  bool _bodyFullyHidden = true;
  PetStateName? _lastState;
  PetPack? _statePack;
  PetPack? _pinned;
  bool _active = true;

  @override
  void initState() {
    super.initState();
    widget.registry.addListener(_schedulePoll);
    widget.touchSignal.addListener(_onTouch);
    _armSleep();
  }

  @override
  void deactivate() {
    _active = false;
    super.deactivate();
  }

  @override
  void activate() {
    super.activate();
    _active = true;
    _schedulePoll();
  }

  @override
  void didUpdateWidget(covariant _RemotePetLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.registry != widget.registry) {
      oldWidget.registry.removeListener(_schedulePoll);
      widget.registry.addListener(_schedulePoll);
    }
    if (oldWidget.touchSignal != widget.touchSignal) {
      oldWidget.touchSignal.removeListener(_onTouch);
      widget.touchSignal.addListener(_onTouch);
    }
    if (oldWidget.aside != widget.aside || oldWidget.backend != widget.backend) {
      _roamed = null;
      _schedulePoll();
    }
    if (!oldWidget.hasError && widget.hasError) {
      _errorTimer?.cancel();
      _showingError = true;
      _errorTimer = Timer(_errorHold, () {
        if (mounted) setState(() => _showingError = false);
      });
    }
    if (widget.activityKind != null && (_sleeping || _waking)) {
      _sleeping = false;
      _waking = false;
      _sleepTimer?.cancel();
      _wakeTimer?.cancel();
    } else if (oldWidget.activityKind != null && widget.activityKind == null) {
      _armSleep();
    }
  }

  @override
  void dispose() {
    widget.registry.removeListener(_schedulePoll);
    widget.touchSignal.removeListener(_onTouch);
    widget.registry.occupied.value = null;
    _reactionTimer?.cancel();
    _variantTimer?.cancel();
    _idleTimer?.cancel();
    _roamTimer?.cancel();
    _unhideTimer?.cancel();
    _sleepTimer?.cancel();
    _wakeTimer?.cancel();
    _errorTimer?.cancel();
    _bubbleTimer?.cancel();
    _hop.dispose();
    _walk.dispose();
    _drop.dispose();
    super.dispose();
  }

  void _tick() => setState(() {});

  DateTime get _now => ref.read(petClockProvider)();

  PetPrefs get _prefs => ref.read(remotePetPrefsProvider(widget.backend));

  PetPack? get _pack {
    final id = _prefs.packId;
    if (id == noPetId) return null;
    return ref.read(petPackProvider(id)).value;
  }

  void _onTouch() {
    if (!mounted) return;
    if (_sleeping) {
      _wakeTimer?.cancel();
      setState(() {
        _sleeping = false;
        _waking = true;
      });
      _wakeTimer = Timer(_wakeFor, () {
        if (mounted) setState(() => _waking = false);
      });
    }
    _armSleep();
  }

  void _armSleep() {
    _sleepTimer?.cancel();
    if (widget.activityKind != null || widget.backgroundTaskCount > 0) return;
    _sleepTimer = Timer(_sleepAfter, () {
      if (!mounted || widget.activityKind != null || widget.backgroundTaskCount > 0) return;
      setState(() => _sleeping = true);
    });
  }

  PetStateName _computeMood() {
    switch (widget.activityKind) {
      case ActivityKind.approval || ActivityKind.question:
        return PetStateName.notification;
      case ActivityKind.tool:
        return (widget.runningToolCount > 1 || widget.backgroundTaskCount > 0)
            ? PetStateName.juggling
            : PetStateName.working;
      case ActivityKind.writing || ActivityKind.compaction:
        return PetStateName.working;
      case ActivityKind.thinking || ActivityKind.waiting || ActivityKind.retry:
        return PetStateName.thinking;
      case ActivityKind.stopping:
        return PetStateName.attention;
      case null:
        break;
    }
    if (widget.backgroundTaskCount > 0) return PetStateName.working;
    if (_showingError) return PetStateName.error;
    if (_waking) return PetStateName.waking;
    if (_sleeping) return PetStateName.sleeping;
    return PetStateName.idle;
  }

  void _schedulePoll() {
    if (_polling || !mounted) return;
    _polling = true;
    SchedulerBinding.instance.addPostFrameCallback(_poll);
    SchedulerBinding.instance.ensureVisualUpdate();
  }

  void _poll(Duration _) {
    _polling = false;
    if (!mounted || !_active) return;
    final stage = context.findRenderObject();
    if (stage is! RenderBox || !stage.hasSize || !stage.attached) return;
    var spots = widget.registry.spots(stage);
    if (widget.aside) {
      spots = [
        for (final s in spots)
          if (s.kind == PerchKind.composer) s,
      ];
    }
    PerchSpot? top;
    for (final s in spots) {
      if (top == null || s.rect.top < top.rect.top - 0.5) top = s;
    }
    final avoid = [for (final r in widget.registry.avoids(stage)) r.inflate(PetMetrics.avoidGap)];
    final covered = widget.registry.covered;
    final global = stage.localToGlobal(Offset.zero);
    final old = _spot;
    final moved = top?.perch != old?.perch;
    final changed =
        moved ||
        (top != null &&
            old != null &&
            ((top.rect.width - old.rect.width).abs() > 0.25 || (top.rect.left - old.rect.left).abs() > 0.25)) ||
        stage.size != _stage ||
        (global - _stageGlobal).distance > 0.01 ||
        covered != _covered ||
        !_sameRects(avoid, _avoid);
    if (moved && top != null && old != null && _lastFoot != null) {
      _spot = top;
      _hopFrom = _lastFoot! - (top.rect.topLeft + Offset(_footX(top), 0));
      if (AppMotion.reduced(context) || _hopFrom.distance < 1 || !_visible) {
        _hop.value = 1;
      } else {
        _hop.duration = PetMetrics.hop;
        unawaited(_hop.forward(from: 0));
      }
    }
    if (changed) {
      setState(() {
        _spot = top;
        _stage = stage.size;
        _stageGlobal = global;
        _avoid = avoid;
        _covered = covered;
      });
    }
    final spot = _spot;
    _lastFoot = spot == null ? null : spot.rect.topLeft + Offset(_footX(spot), 0);
    final shown = _visible && _ready;
    final leading = _ready && _pack != null;
    if (widget.registry.leading.value != leading) widget.registry.leading.value = leading;
    final occupied = shown ? spot?.kind : null;
    if (widget.registry.occupied.value != occupied) widget.registry.occupied.value = occupied;
    _polling = true;
    SchedulerBinding.instance.addPostFrameCallback(_poll);
  }

  static bool _sameRects(List<Rect> a, List<Rect> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if ((a[i].topLeft - b[i].topLeft).distance > 0.25 || a[i].size != b[i].size) return false;
    }
    return true;
  }

  double get _dpr => MediaQuery.devicePixelRatioOf(context);

  double get _scale {
    final pack = _pack;
    if (pack == null) return 1;
    final prefs = _prefs;
    return petScale(pack, prefs.size, _dpr, customHeight: prefs.customHeight);
  }

  (double, double) _extents(PetPack pack, double s) =>
      ((pack.anchorX - pack.contentBox.left) * s, (pack.contentBox.right - pack.anchorX) * s);

  (double, double) _range(PerchSpot spot) {
    final pack = _pack;
    final w = spot.rect.width;
    if (pack == null) return (w / 2, w / 2);
    final (left, right) = _extents(pack, _scale);
    final lo = PetMetrics.inset + left;
    final hi = w - PetMetrics.inset - right;
    if (hi <= lo) return (w / 2, w / 2);
    return (lo, hi);
  }

  double _clear(PerchSpot spot, double x) {
    final pack = _pack;
    final (lo, hi) = _range(spot);
    if (pack == null) return x.clamp(lo, hi);
    final s = _scale;
    final (left, right) = _extents(pack, s);
    final height = (pack.baseline - pack.contentBox.top) * s;
    for (final area in _avoid) {
      final r = area.shift(-spot.rect.topLeft);
      if (r.bottom < -height || r.top > 0) continue;
      if (x + right <= r.left || x - left >= r.right) continue;
      final before = r.left - right;
      final after = r.right + left;
      final fitsBefore = before >= lo;
      final fitsAfter = after <= hi;
      if (fitsBefore && (!fitsAfter || x - before <= after - x)) {
        x = before;
      } else if (fitsAfter) {
        x = after;
      }
    }
    return x.clamp(lo, hi);
  }

  double _footX(PerchSpot spot) {
    final (lo, hi) = _range(spot);
    if (_dragging) return _dragFoot.clamp(lo, hi);
    final share = _walking ? _walkFrom + (_walkTo - _walkFrom) * _walk.value : (_roamed ?? _prefs.position);
    return _clear(spot, (share * spot.rect.width).clamp(lo, hi));
  }

  bool get _visible {
    final prefs = _prefs;
    return _pack != null && prefs.loaded && prefs.enabled && !prefs.hiddenAt(_now) && _spot != null && !_covered;
  }

  void _onState(PetStateName next) {
    if (!mounted || !_active) return;
    final pack = _pack;
    if (pack == null) return;
    _variantTimer?.cancel();
    _variant = null;
    if (next != PetStateName.idle) {
      _idleTimer?.cancel();
      _roamTimer?.cancel();
      if (_walking) {
        _roamed = _walkFrom + (_walkTo - _walkFrom) * _walk.value;
        _walk.stop();
        _walking = false;
      }
    }
    final bonus = next == PetStateName.idle ? null : pack.bonusOf(next);
    if (bonus != null && _random.nextDouble() < bonus.chance) {
      _startVariant(pack.animations[bonus.anims[_random.nextInt(bonus.anims.length)]]);
    }
    if (next == PetStateName.sleeping || next == PetStateName.waking) _clearReaction();
    if (next == PetStateName.idle) _armIdle();
    setState(() {});
  }

  void _startVariant(PetAnimation? anim) {
    if (anim == null) return;
    final pack = _pack;
    _variant = anim;
    _variantTimer?.cancel();
    _variantTimer = Timer(Duration(milliseconds: pack?.playOf(anim) ?? anim.durationMs), () {
      if (mounted) setState(() => _variant = null);
    });
  }

  void _armIdle() {
    _idleTimer?.cancel();
    _roamTimer?.cancel();
    final pack = _pack;
    if (AppMotion.reduced(context) || pack == null) return;
    _idleTimer = Timer(pack.idleEvery.draw(_random.nextDouble()), _idleTick);
    _armRoam();
  }

  void _armRoam() {
    _roamTimer?.cancel();
    _roamTimer = Timer(PetMetrics.roamEvery.draw(_random.nextDouble()), _roam);
  }

  void _idleTick() {
    if (!mounted || !_active) return;
    final pack = _pack;
    if (pack == null || _lastState != PetStateName.idle) return;
    final pool = pack.idles;
    if (pool.isEmpty) return;
    if (_walking || _reaction != null || _dragging || !_visible) {
      _idleTimer = Timer(pack.idleEvery.draw(_random.nextDouble()), _idleTick);
      return;
    }
    final total = pool.fold<double>(0, (sum, e) => sum + e.weight);
    var pick = _random.nextDouble() * total;
    var chosen = pool.last;
    for (final entry in pool) {
      pick -= entry.weight;
      if (pick <= 0) {
        chosen = entry;
        break;
      }
    }
    final anim = pack.animations[chosen.anim];
    setState(() => _variant = anim);
    final ms = chosen.ms > 0 ? chosen.ms : (anim?.durationMs ?? 4800);
    _idleTimer = Timer(Duration(milliseconds: ms), () {
      if (!mounted) return;
      setState(() => _variant = null);
      _idleTimer = Timer(pack.idleEvery.draw(_random.nextDouble()), _idleTick);
    });
  }

  bool get _typing {
    final ctx = FocusManager.instance.primaryFocus?.context;
    if (ctx == null) return false;
    return ctx.widget is EditableText || ctx.findAncestorWidgetOfExactType<EditableText>() != null;
  }

  void _roam() {
    if (!mounted || !_active) return;
    final spot = _spot;
    final pack = _pack;
    if (spot == null || pack == null || _lastState != PetStateName.idle) return;
    if (_dragging || _reaction != null || _typing || widget.scrolling.value || _bubble != null || !_visible) {
      _armRoam();
      return;
    }
    final home = _prefs.position;
    final from = _roamed ?? home;
    final to = _roamed != null
        ? home
        : (from +
                  (_random.nextBool() ? 1 : -1) *
                      (PetMetrics.walkMin + _random.nextDouble() * (PetMetrics.walkMax - PetMetrics.walkMin)))
              .clamp(0.0, 1.0);
    final (lo, hi) = _range(spot);
    final endX = _clear(spot, (to * spot.rect.width).clamp(lo, hi));
    final startX = _footX(spot);
    final distance = (endX - startX).abs();
    if (distance < 4) {
      _armRoam();
      return;
    }
    setState(() {
      _walkFrom = startX / spot.rect.width;
      _walkTo = endX / spot.rect.width;
      _walkRight = endX > startX;
      _walking = true;
      _variant = null;
    });
    _walk.duration = Duration(milliseconds: (distance / PetMetrics.walkSpeed * 1000).round());
    unawaited(_walk.forward(from: 0));
  }

  void _walked(AnimationStatus status) {
    if (status != AnimationStatus.completed || !_walking) return;
    final home = _prefs.position;
    setState(() {
      _walking = false;
      _roamed = (_walkTo - home).abs() < 0.002 ? null : _walkTo;
    });
    if (_lastState == PetStateName.idle) _armRoam();
  }

  void _play(PetAnimation? anim) {
    final pack = _pack;
    if (anim == null || pack == null) return;
    _reactionTimer?.cancel();
    setState(() {
      _reaction = anim;
      _variant = null;
    });
    _reactionTimer = Timer(Duration(milliseconds: pack.playOf(anim)), () {
      if (mounted) setState(() => _reaction = null);
    });
  }

  void _clearReaction() {
    _reactionTimer?.cancel();
    _reaction = null;
  }

  void _onTapUp(TapUpDetails details) {
    final pack = _pack;
    if (pack == null) return;
    _onTouch();
    if (_sleeping || _waking) return;
    final now = _now;
    _taps
      ..removeWhere((t) => now.difference(t) > PetMetrics.tickleWithin)
      ..add(now);
    if (_taps.length >= PetMetrics.annoyedTaps && pack.reactions.containsKey('annoyed')) {
      _taps.clear();
      Feel.haptic(Haptic.thud);
      _play(pack.reactionOutOf('annoyed', _random));
      return;
    }
    if (_taps.length >= PetMetrics.tickleTaps) {
      Feel.tap();
      _play(pack.reactionOutOf('tickle', _random));
      return;
    }
    final tickling = _reaction;
    if (tickling != null && (pack.reactions['tickle']?.contains(tickling.name) ?? false)) {
      _play(pack.reactionOutOf('tickle', _random));
      return;
    }
    Feel.tick();
    final left = details.localPosition.dx < pack.anchorX * _scale;
    _play(pack.reactionOutOf(left ? 'tapLeft' : 'tapRight', _random));
  }

  void _onDragStart(DragStartDetails details) {
    final spot = _spot;
    if (spot == null) return;
    Feel.tick();
    _onTouch();
    _roamTimer?.cancel();
    _idleTimer?.cancel();
    _walk.stop();
    setState(() {
      _dragFoot = _footX(spot);
      _dragging = true;
      _walking = false;
      _roamed = null;
      _variant = null;
      _clearReaction();
      _lift = -PetMetrics.dragLift;
      _drop.value = 1;
    });
  }

  void _onDragUpdate(DragUpdateDetails details) {
    final spot = _spot;
    if (spot == null || !_dragging) return;
    final (lo, hi) = _range(spot);
    setState(() {
      _dragFoot = (_dragFoot + details.delta.dx).clamp(lo, hi);
      _lift = (_lift + details.delta.dy * 0.4).clamp(-PetMetrics.dragLift * 4, -PetMetrics.dragLift * 0.5);
    });
  }

  void _onDragEnd([DragEndDetails? _]) {
    final spot = _spot;
    if (!_dragging || spot == null) return;
    final x = _clear(spot, _dragFoot);
    setState(() {
      _dragging = false;
      _dropFrom = _lift;
      _lift = 0;
    });
    unawaited(ref.read(remotePetPrefsProvider(widget.backend).notifier).setPosition(x / spot.rect.width));
    final drop = AppMotion.of(context, AppMotion.standard);
    if (drop == Duration.zero) {
      _drop.value = 1;
    } else {
      _drop.duration = drop;
      unawaited(_drop.forward(from: 0));
    }
    if (_lastState == PetStateName.idle) _armIdle();
  }

  Future<void> _menu() async {
    final pack = _pack;
    if (pack == null) return;
    _onTouch();
    await showRemotePetMenu(context, backend: widget.backend, pack: pack);
  }

  void _showEventBubble(RemoteBackgroundEvent event) {
    if (_prefs.quiet) return;
    final kind = switch (event.kind) {
      RemoteBackgroundEventKind.completed => PetBubbleKind.done,
      RemoteBackgroundEventKind.failed => PetBubbleKind.failed,
      RemoteBackgroundEventKind.needsApproval => PetBubbleKind.approval,
    };
    final now = _now;
    final host = ref.read(activeHostProvider);
    final bubble = PetBubble(
      id: 'remote-bg-${event.id}',
      kind: kind,
      title: event.conversation.title,
      target: PetTarget(host, event.conversation.id),
      until: now.add(kind.shownFor),
    );
    _bubbleTimer?.cancel();
    setState(() {
      _bubble = bubble;
      _bubbleConv = event.conversation;
    });
    _bubbleTimer = Timer(kind.shownFor, () {
      if (mounted && _bubble?.id == bubble.id) {
        setState(() {
          _bubble = null;
          _bubbleConv = null;
        });
      }
    });
  }

  Offset _snap(PerchSpot spot, Offset origin) {
    final dpr = _dpr;
    final global = _stageGlobal + spot.rect.topLeft + origin;
    final snapped = Offset((global.dx * dpr).roundToDouble() / dpr, (global.dy * dpr).roundToDouble() / dpr);
    return origin + (snapped - global);
  }

  void _armUnhide(PetPrefs prefs) {
    _unhideTimer?.cancel();
    final until = prefs.hiddenUntil;
    if (until == null) return;
    final wait = until.difference(_now);
    if (wait.isNegative) return;
    _unhideTimer = Timer(wait + const Duration(milliseconds: 10), () {
      if (mounted) setState(() {});
    });
  }

  @override
  Widget build(BuildContext context) {
    final prefs = ref.watch(remotePetPrefsProvider(widget.backend));
    final pack = prefs.packId == noPetId ? null : ref.watch(petPackProvider(prefs.packId)).value;
    final bgEvent = ref.watch(remoteBackgroundEventProvider);
    if (bgEvent != null && bgEvent.id != _lastEventId) {
      _lastEventId = bgEvent.id;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _showEventBubble(bgEvent);
      });
    }

    final mood = _computeMood();
    if (mood != _lastState || !identical(pack, _statePack)) {
      _lastState = mood;
      _statePack = pack;
      WidgetsBinding.instance.addPostFrameCallback((_) => _onState(mood));
    }
    if (!identical(pack, _pinned)) {
      _pinned = pack;
      if (pack != null) {
        PetSheets.instance.pin(pack, pack.animFor(PetStateName.idle));
        _ready = false;
      }
    }
    _armUnhide(prefs);
    _schedulePoll();

    final spot = _spot;
    if (pack == null || spot == null) {
      _bodyFullyHidden = true;
      return const SizedBox.expand();
    }
    final s = _scale;
    final visible = _visible;
    final canvas = Size(pack.canvas.width * s, pack.canvas.height * s);
    final footX = _footX(spot);

    final t = _hop.value;
    final eased = Curves.easeInOut.transform(t);
    final hop = _hopFrom * (1 - eased) + Offset(0, t < 1 ? -PetMetrics.hopHeight * 4 * t * (1 - t) : 0);
    final lift = _dragging ? _lift : _dropFrom * (1 - Curves.easeIn.transform(_drop.value));
    var origin = Offset(footX - pack.anchorX * s, -pack.baseline * s) + hop + Offset(0, lift);
    if (!_dragging && !_hop.isAnimating && !_walking && !_drop.isAnimating) origin = _snap(spot, origin);

    final anim = _dragging
        ? (pack.reaction('drag') ?? pack.animFor(mood))
        : _reaction ?? (_walking ? pack.roam : null) ?? _variant ?? pack.animFor(mood);
    final flip = _walking && pack.mirrorWalking(right: _walkRight);

    final box = pack.hitBoxFor(anim);
    final mirrored = flip
        ? Rect.fromLTRB(2 * pack.anchorX - box.right, box.top, 2 * pack.anchorX - box.left, box.bottom)
        : box;
    final hitRect = Rect.fromLTRB(
      mirrored.left * s,
      mirrored.top * s,
      mirrored.right * s,
      math.min(mirrored.bottom, pack.baseline) * s,
    );
    final shown = visible && _ready;
    final fadeDuration = AppMotion.of(context, AppMotion.standard);
    if (shown) _bodyFullyHidden = false;
    final pauseSprite = !visible && (_bodyFullyHidden || fadeDuration == Duration.zero);

    final body = CompositedTransformFollower(
      link: spot.link,
      showWhenUnlinked: false,
      offset: origin,
      child: IgnorePointer(
        ignoring: !shown,
        child: AnimatedOpacity(
          opacity: shown ? 1 : 0,
          duration: fadeDuration,
          curve: AppMotion.std,
          onEnd: () {
            if (shown) return;
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (!mounted || (_visible && _ready) || _bodyFullyHidden) return;
              setState(() => _bodyFullyHidden = true);
            });
          },
          child: MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(gestureSettings: const DeviceGestureSettings(touchSlop: PetMetrics.dragSlop / 2)),
            child: GestureDetector(
              dragStartBehavior: DragStartBehavior.down,
              onTapUp: _onTapUp,
              onLongPress: _menu,
              onPanStart: _onDragStart,
              onPanUpdate: _onDragUpdate,
              onPanEnd: _onDragEnd,
              onPanCancel: _onDragEnd,
              child: _RemoteHitRect(
                rect: hitRect,
                child: RepaintBoundary(
                  child: SizedBox.fromSize(
                    key: ValueKey('remote-pet-body-${widget.backend.name}'),
                    size: canvas,
                    child: PetSprite(
                      pack: pack,
                      anim: anim,
                      scale: s,
                      flip: flip,
                      paused: pauseSprite,
                      onShown: () {
                        if (_ready) return;
                        WidgetsBinding.instance.addPostFrameCallback((_) {
                          if (mounted && !_ready) setState(() => _ready = true);
                        });
                      },
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    final bubble = shown && !_dragging && !prefs.quiet ? _bubble : null;
    const room = 160.0;
    final stateAnim = _variant ?? pack.animFor(mood);
    final headArt = math.min(pack.contentBox.top, stateAnim.box.top) * s;
    final bubbleBox = Size(math.max(0, _stage.width - 2 * PetMetrics.bubbleMargin), room);
    final centre = spot.rect.left + origin.dx + pack.anchorX * s - PetMetrics.bubbleMargin;
    final speech = TweenAnimationBuilder<double>(
      tween: Tween(end: headArt),
      duration: AppMotion.of(context, AppMotion.standard),
      curve: AppMotion.std,
      builder: (context, head, child) => CompositedTransformFollower(
        link: spot.link,
        showWhenUnlinked: false,
        offset: Offset(PetMetrics.bubbleMargin - spot.rect.left, origin.dy + head - PetBubbleMetrics.lift - room),
        child: child,
      ),
      child: SizedBox.fromSize(
        size: bubbleBox,
        child: CustomSingleChildLayout(
          delegate: _RemoteBubbleLayout(centre),
          child: PetBubbleSwitcher(
            child: bubble == null
                ? null
                : GestureDetector(
                    key: ValueKey(bubble.id),
                    onVerticalDragEnd: (d) {
                      if ((d.primaryVelocity ?? 0) < -150) {
                        setState(() {
                          _bubble = null;
                          _bubbleConv = null;
                        });
                      }
                    },
                    child: PetBubbleView(
                      bubble: bubble,
                      onTap: () {
                        final target = _bubbleConv;
                        setState(() {
                          _bubble = null;
                          _bubbleConv = null;
                        });
                        if (target != null) {
                          unawaited(
                            ref.read(remoteAgentChatProvider.notifier).openConversationAcrossBackends(target),
                          );
                        }
                      },
                    ),
                  ),
          ),
        ),
      ),
    );

    return Stack(clipBehavior: Clip.none, children: [body, speech]);
  }
}

class _RemoteBubbleLayout extends SingleChildLayoutDelegate {
  _RemoteBubbleLayout(this.centre);
  final double centre;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) => constraints.loosen();

  @override
  Offset getPositionForChild(Size size, Size child) {
    final x = (centre - child.width / 2).clamp(0.0, math.max(0.0, size.width - child.width));
    return Offset(x.roundToDouble(), size.height - child.height);
  }

  @override
  bool shouldRelayout(_RemoteBubbleLayout old) => old.centre != centre;
}

class _RemoteHitRect extends SingleChildRenderObjectWidget {
  const _RemoteHitRect({required this.rect, super.child});
  final Rect rect;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderRemoteHitRect(rect);

  @override
  void updateRenderObject(BuildContext context, _RenderRemoteHitRect renderObject) => renderObject.rect = rect;
}

class _RenderRemoteHitRect extends RenderProxyBox {
  _RenderRemoteHitRect(this.rect);
  Rect rect;

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    if (!rect.contains(position)) return false;
    result.add(BoxHitTestEntry(this, position));
    return true;
  }
}

// ---------------------------------------------------------------------------
// Long-press Menu, Shared-Library Picker & Independent Multi-Backend Settings Page
// ---------------------------------------------------------------------------

Future<void> showRemotePetMenu(
  BuildContext context, {
  required RemoteAgentKind backend,
  required PetPack pack,
}) async {
  final container = ProviderScope.containerOf(context);
  final action = await showAppSheet<PetMenuAction>(
    context,
    isScrollControlled: true,
    builder: (sheet) => MenuSheet(
      preview: Row(
        children: [
          SizedBox.square(dimension: 56, child: PetPreview(pack: pack, side: 56)),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  pack.name,
                  style: Theme.of(sheet).textTheme.titleMedium,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                Text(
                  '${backend.label} 独立宠物显示',
                  style: TextStyle(fontSize: 12, color: DshColors.of(sheet).textTertiary),
                ),
              ],
            ),
          ),
        ],
      ),
      groups: [
        [
          for (final a in [PetMenuAction.swap, PetMenuAction.hide])
            MenuItem(icon: a.icon, label: a.label, onTap: () => Navigator.pop(sheet, a)),
        ],
        [
          MenuItem(
            icon: PetMenuAction.settings.icon,
            label: '${backend.label} 宠物设置',
            onTap: () => Navigator.pop(sheet, PetMenuAction.settings),
          ),
        ],
      ],
    ),
  );
  if (action == null || !context.mounted) return;
  switch (action) {
    case PetMenuAction.swap:
      await showAppSheet<void>(
        context,
        isScrollControlled: true,
        builder: (sheet) => SafeArea(
          top: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SheetTitleBar('更换 ${backend.label} 宠物'),
              Flexible(
                child: SingleChildScrollView(
                  child: SharedLibraryPetPicker(
                    backend: backend,
                    padding: const EdgeInsets.fromLTRB(SheetTitleBar.inset, 8, SheetTitleBar.inset, 24),
                    onPicked: (_) => Navigator.pop(sheet),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    case PetMenuAction.hide:
      final now = container.read(petClockProvider)();
      unawaited(container.read(remotePetPrefsProvider(backend).notifier).hideUntil(now.add(petHideFor)));
    case PetMenuAction.settings:
      await RemotePetSettingsPage.open(context, initialBackend: backend);
  }
}

/// Shared-library pet picker (built-in + user-imported pets + 不显示 + optional ZIP 导入)
/// that reads/writes the chosen backend's independent preference (`DSH` / `Codex` / `Antigravity`).
class SharedLibraryPetPicker extends ConsumerStatefulWidget {
  const SharedLibraryPetPicker({
    super.key,
    required this.backend,
    this.padding = const EdgeInsets.all(16),
    this.onPicked,
    this.importable = false,
  });

  final RemoteAgentKind backend;
  final EdgeInsetsGeometry padding;
  final ValueChanged<String>? onPicked;
  final bool importable;

  @override
  ConsumerState<SharedLibraryPetPicker> createState() => _SharedLibraryPetPickerState();
}

class _SharedLibraryPetPickerState extends ConsumerState<SharedLibraryPetPicker> {
  bool _importing = false;

  void _pick(String id) {
    if (widget.backend == RemoteAgentKind.dsh) {
      unawaited(ref.read(petPrefsProvider.notifier).setPack(id));
    } else {
      unawaited(ref.read(remotePetPrefsProvider(widget.backend).notifier).setPack(id));
    }
    widget.onPicked?.call(id);
  }

  Future<void> _import() async {
    if (_importing) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    final l10n = context.l10n;
    File? zip;
    setState(() => _importing = true);
    try {
      zip = await ref.read(petPackPickerProvider)();
      if (zip == null || !mounted) return;
      final (:pack, :replaced) = await ref.read(userPetsProvider.notifier).import(zip);
      if (!mounted) return;
      _pick(pack.id);
      messenger?.showSnackBar(
        SnackBar(content: Text(replaced ? l10n.botsPetImportReplaced(pack.name) : l10n.botsPetImportDone(pack.name))),
      );
    } on PetImportException catch (error) {
      messenger?.showSnackBar(SnackBar(content: Text(petImportProblemText(l10n, error))));
    } on Object {
      messenger?.showSnackBar(SnackBar(content: Text(l10n.botsPetImportStorage)));
    } finally {
      if (zip != null) unawaited(zip.delete().then((_) {}, onError: (_) {}));
      if (mounted) setState(() => _importing = false);
    }
  }

  Future<void> _remove(PetPack pack) async {
    final l10n = context.l10n;
    final messenger = ScaffoldMessenger.maybeOf(context);
    final ok = await confirmDelete(context, title: l10n.botsPetRemoveTitle(pack.name), body: l10n.botsPetRemoveBody);
    if (!ok || !mounted) return;
    Feel.thud();
    try {
      await ref.read(userPetsProvider.notifier).remove(pack.id);
    } on Object {
      messenger?.showSnackBar(SnackBar(content: Text(l10n.botsPetRemoveFailed(pack.name))));
    }
  }

  @override
  Widget build(BuildContext context) {
    final selected = watchBackendPetPrefs(ref, widget.backend).packId;
    final brought = ref.watch(userPetsProvider).value ?? const <PetPack>[];
    final tiles = <Widget>[
      for (final id in builtInPets) _SharedPetOption(id: id, selected: id == selected, onTap: () => _pick(id)),
      for (final pack in brought)
        _SharedPetOption(
          id: pack.id,
          selected: pack.id == selected,
          onTap: () => _pick(pack.id),
          onLongPress: () => unawaited(_remove(pack)),
        ),
      _SharedPetOption(id: noPetId, selected: selected == noPetId, onTap: () => _pick(noPetId)),
      if (widget.importable) _SharedImportOption(busy: _importing, onTap: () => unawaited(_import())),
    ];
    const perRow = PetPicker.perRow;
    return Padding(
      padding: widget.padding,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var start = 0; start < tiles.length; start += perRow) ...[
            if (start > 0) const SizedBox(height: 16),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (var i = start; i < start + perRow; i++) ...[
                  if (i > start) const SizedBox(width: PetPicker.gap),
                  Expanded(child: i < tiles.length ? tiles[i] : const SizedBox.shrink()),
                ],
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _SharedPetOption extends ConsumerWidget {
  const _SharedPetOption({required this.id, required this.selected, required this.onTap, this.onLongPress});

  final String id;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final duration = AppMotion.of(context, AppMotion.quick);
    final pack = id == noPetId ? null : ref.watch(petPackProvider(id)).value;
    final name = AppLocale.isEnglish ? petNames[id] ?? pack?.name ?? id : pack?.name ?? petNames[id] ?? id;
    return Semantics(
      selected: selected,
      inMutuallyExclusiveGroup: true,
      child: Pressable(
        onTap: onTap,
        onLongPress: onLongPress,
        semanticLabel: name,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            AspectRatio(
              aspectRatio: 1,
              child: AnimatedContainer(
                duration: duration,
                curve: AppMotion.std,
                decoration: ShapeDecoration(
                  color: dark ? Colors.white.withValues(alpha: 0.05) : scheme.onSurface.withValues(alpha: 0.04),
                  shape: const RoundedSuperellipseBorder(borderRadius: AppShape.radiusMd),
                ),
                foregroundDecoration: ShapeDecoration(
                  shape: RoundedSuperellipseBorder(
                    borderRadius: AppShape.radiusMd,
                    side: BorderSide(
                      color: selected ? scheme.primary : scheme.outlineVariant.withValues(alpha: dark ? 0.5 : 0.7),
                      width: selected ? PetPicker.ring : 1,
                      strokeAlign: BorderSide.strokeAlignInside,
                    ),
                  ),
                ),
                child: LayoutBuilder(
                  builder: (context, constraints) => PetPreview(pack: pack, side: constraints.maxWidth),
                ),
              ),
            ),
            const SizedBox(height: 8),
            AnimatedDefaultTextStyle(
              duration: duration,
              style: theme.textTheme.labelMedium!.copyWith(
                color: selected ? scheme.primary : scheme.onSurfaceVariant,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
              ),
              child: Text(name, textAlign: TextAlign.center, maxLines: 1, overflow: TextOverflow.ellipsis),
            ),
          ],
        ),
      ),
    );
  }
}

class _SharedImportOption extends StatelessWidget {
  const _SharedImportOption({required this.busy, required this.onTap});
  final bool busy;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final label = context.l10n.botsPetImport;
    return Pressable(
      onTap: busy ? null : onTap,
      semanticLabel: label,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AspectRatio(
            aspectRatio: 1,
            child: DecoratedBox(
              decoration: ShapeDecoration(
                shape: RoundedSuperellipseBorder(
                  borderRadius: AppShape.radiusMd,
                  side: BorderSide(
                    color: scheme.outlineVariant.withValues(alpha: dark ? 0.5 : 0.7),
                    strokeAlign: BorderSide.strokeAlignInside,
                  ),
                ),
              ),
              child: Center(
                child: busy
                    ? const SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2))
                    : Icon(AppIcons.add, size: 22, color: scheme.onSurfaceVariant),
              ),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            label,
            textAlign: TextAlign.center,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.labelMedium!.copyWith(color: scheme.onSurfaceVariant, fontWeight: FontWeight.w500),
          ),
        ],
      ),
    );
  }
}

/// Independent per-backend pet settings page sharing the exact same pet library
/// across DSH, Codex, and Antigravity.
class RemotePetSettingsPage extends ConsumerStatefulWidget {
  const RemotePetSettingsPage({super.key, this.initialBackend = RemoteAgentKind.codex});

  final RemoteAgentKind initialBackend;

  static Future<void> open(BuildContext context, {RemoteAgentKind initialBackend = RemoteAgentKind.codex}) =>
      Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => RemotePetSettingsPage(initialBackend: initialBackend)),
      );

  @override
  ConsumerState<RemotePetSettingsPage> createState() => _RemotePetSettingsPageState();
}

class _RemotePetSettingsPageState extends ConsumerState<RemotePetSettingsPage> {
  late RemoteAgentKind _backend = widget.initialBackend;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final prefs = watchBackendPetPrefs(ref, _backend);
    final pack = watchBackendPetPack(ref, _backend);
    final now = ref.watch(petClockProvider)();
    final hidden = prefs.hiddenAt(now) ? prefs.hiddenUntil : null;

    Future<void> setSize(PetSize size) => _backend == RemoteAgentKind.dsh
        ? ref.read(petPrefsProvider.notifier).setSize(size)
        : ref.read(remotePetPrefsProvider(_backend).notifier).setSize(size);

    Future<void> setQuiet(bool quiet) => _backend == RemoteAgentKind.dsh
        ? ref.read(petPrefsProvider.notifier).setQuiet(quiet)
        : ref.read(remotePetPrefsProvider(_backend).notifier).setQuiet(quiet);

    Future<void> unhide() => _backend == RemoteAgentKind.dsh
        ? ref.read(petPrefsProvider.notifier).unhide()
        : ref.read(remotePetPrefsProvider(_backend).notifier).unhide();

    return AppPage.list(
      title: l10n.botsPets,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
          child: SegmentedPill<RemoteAgentKind>(
            segments: const [
              PillSegment(RemoteAgentKind.dsh, 'DSH'),
              PillSegment(RemoteAgentKind.codex, 'Codex'),
              PillSegment(RemoteAgentKind.antigravity, 'Antigravity'),
            ],
            selected: _backend,
            onChanged: (v) => setState(() => _backend = v),
          ),
        ),
        SettingsSection(
          footer: Text(
            '当前正在配置「${_backend.label}」的宠物显示（DSH / Codex / Antigravity 各自独立保存，导入的宠物包三端共用）。',
          ),
          children: [
            SharedLibraryPetPicker(backend: _backend, importable: true),
          ],
        ),
        ExpandReveal(
          open: prefs.enabled,
          child: SettingsSection(
            children: [
              SettingsSegmentTile<PetSize>(
                title: '大小',
                segments: [for (final s in PetSize.values) PillSegment(s, s.label)],
                selected: prefs.size,
                onChanged: (s) => unawaited(setSize(s)),
              ),
              ExpandReveal(
                open: prefs.size == PetSize.custom,
                child: _BackendCustomSizePanel(backend: _backend, pack: pack, customHeight: prefs.customHeight),
              ),
              SettingsSwitchTile(
                title: l10n.botsPetQuiet,
                subtitle: l10n.botsPetQuietSubtitle,
                value: prefs.quiet,
                onChanged: (v) => unawaited(setQuiet(v)),
              ),
              if (hidden != null)
                SettingsTile(
                  title: l10n.botsPetShowNow,
                  value: Text(l10n.botsPetHiddenUntil('${hidden.hour}:${hidden.minute.toString().padLeft(2, '0')}')),
                  chevron: false,
                  onTap: () => unawaited(unhide()),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _BackendCustomSizePanel extends ConsumerStatefulWidget {
  const _BackendCustomSizePanel({
    required this.backend,
    required this.pack,
    required this.customHeight,
  });

  final RemoteAgentKind backend;
  final PetPack? pack;
  final double customHeight;

  @override
  ConsumerState<_BackendCustomSizePanel> createState() => _BackendCustomSizePanelState();
}

class _BackendCustomSizePanelState extends ConsumerState<_BackendCustomSizePanel> {
  double? _draft;
  static const _previewHeight = 132.0;

  @override
  void didUpdateWidget(covariant _BackendCustomSizePanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.backend != widget.backend) _draft = null;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final height = _draft ?? widget.customHeight;
    final pack = widget.pack;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(SettingsMetrics.inset, 6, SettingsMetrics.inset, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (pack != null)
            SizedBox(
              height: _previewHeight,
              child: LayoutBuilder(
                builder: (context, box) {
                  final s = petScale(pack, PetSize.custom, dpr, customHeight: height);
                  final perchTop = _previewHeight - 10;
                  final left = box.maxWidth / 2 - ((pack.contentBox.left + pack.contentBox.right) / 2) * s;
                  final top = perchTop - pack.baseline * s;
                  final perchWidth = math.min(box.maxWidth, math.max(48.0, pack.contentBox.width * s * 1.6));
                  return Stack(
                    clipBehavior: Clip.hardEdge,
                    children: [
                      Positioned(
                        left: (box.maxWidth - perchWidth) / 2,
                        top: perchTop,
                        width: perchWidth,
                        height: 6,
                        child: DecoratedBox(
                          decoration: ShapeDecoration(
                            color: scheme.onSurface.withValues(alpha: 0.10),
                            shape: const StadiumBorder(),
                          ),
                        ),
                      ),
                      Positioned(
                        left: (left * dpr).roundToDouble() / dpr,
                        top: (top * dpr).roundToDouble() / dpr,
                        child: ExcludeSemantics(
                          child: PetSprite(pack: pack, anim: pack.animFor(PetStateName.idle), scale: s),
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          Row(
            children: [
              Expanded(child: Text(l10n.botsPetCustomSize, style: settingsTitleStyle(context))),
              const SizedBox(width: 12),
              Text(
                PetCustomSizePanel.label(height),
                style: theme.textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ],
          ),
          Slider(
            value: height.clamp(PetSize.customMin, PetSize.customMax),
            min: PetSize.customMin,
            max: PetSize.customMax,
            onChanged: (v) {
              final snapped = PetCustomSizePanel.snap(v);
              if (snapped != _draft) {
                Feel.tick();
                setState(() => _draft = snapped);
              }
            },
            onChangeEnd: (v) {
              final snapped = PetCustomSizePanel.snap(v);
              setState(() => _draft = null);
              if (widget.backend == RemoteAgentKind.dsh) {
                unawaited(ref.read(petPrefsProvider.notifier).setCustomHeight(snapped));
              } else {
                unawaited(ref.read(remotePetPrefsProvider(widget.backend).notifier).setCustomHeight(snapped));
              }
            },
          ),
        ],
      ),
    );
  }
}

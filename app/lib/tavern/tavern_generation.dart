// 酒馆设置 › 生成: how much of the story goes to the model, how long a reply
// may be, and how freely it writes. The engine's global preset numbers are
// read and written through readSettings / setSettings; a chat can select its
// own library preset (tavern_presets_page.dart).

import 'package:dsh_tavern/dsh_tavern.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'tavern_provider.dart';

/// The context the model sees (tokens): ST's default 4K, then what DeepSeek's
/// window allows. More context remembers more, and costs more each turn.
/// Another channel's model may take more: any size in the range can be typed.
const tavernContextSizes = [4095, 16384, 32768, 65536, 131072];
const tavernContextRange = (min: 512, max: 2097152);

/// 16384 as `16K` (ST's 4095 as `4K`).
String tavernContextLabel(num tokens) => '${(tokens + 1) ~/ 1024}K';

/// The longest reply (tokens).
const tavernReplySizes = [300, 1000, 2000, 4000];
const tavernReplyRange = (min: 16, max: 131072);

/// How freely it writes: DeepSeek suggests 1.3 for conversation, 1.5 for
/// creative writing. The Chat Completions range is 0–2.
const tavernTemperatures = [0.7, 1.0, 1.3, 1.5];
const tavernTemperatureRange = (min: 0.0, max: 2.0);

/// A preset's other sampling numbers (the preset page): its common values,
/// and the Chat Completions range for typing another.
const tavernTopPs = [0.8, 0.9, 0.95, 1.0];
const tavernTopPRange = (min: 0.0, max: 1.0);
const tavernPenalties = [0.0, 0.5, 1.0];
const tavernPenaltyRange = (min: -2.0, max: 2.0);

class TavernGeneration {
  const TavernGeneration({required this.maxContext, required this.maxReply, required this.temperature});

  /// The default preset's values when nothing is set: ST's own.
  static const standard = TavernGeneration(maxContext: 4095, maxReply: 300, temperature: 1);

  final int maxContext;
  final int maxReply;
  final double temperature;

  static TavernGeneration of(Map<String, Object?> preset) => standard._with(preset);

  TavernGeneration _with(Map<String, Object?> patch) => TavernGeneration(
    maxContext: (patch['openai_max_context'] as num?)?.toInt() ?? maxContext,
    maxReply: (patch['openai_max_tokens'] as num?)?.toInt() ?? maxReply,
    temperature: (patch['temperature'] as num?)?.toDouble() ?? temperature,
  );
}

class TavernGenerationController extends AsyncNotifier<TavernGeneration> {
  static const contextKey = 'openai_max_context';
  static const replyKey = 'openai_max_tokens';
  static const temperatureKey = 'temperature';

  TavernGeneration _saved = TavernGeneration.standard;
  Future<void> _tail = Future.value();
  Future<void>? _scheduled;
  Map<String, Object?> _changes = {};

  @override
  Future<TavernGeneration> build() async {
    final preset = await _preset(ref.read(tavernProvider));
    return _saved = TavernGeneration.of(preset ?? ChatPreset.stDefault().raw);
  }

  Future<Map<String, Object?>?> _preset(Tavern engine) async {
    final settings = await engine.readSettings();
    return switch (settings['preset']) {
      final Map<String, Object?> preset when preset.isNotEmpty => preset,
      _ => null,
    };
  }

  Future<void> setMaxContext(int tokens) => _set(contextKey, tokens);
  Future<void> setMaxReply(int tokens) => _set(replyKey, tokens);
  Future<void> setTemperature(double value) => _set(temperatureKey, value);

  Future<void> _set(String key, Object value) {
    final ready = future;
    _changes[key] = value;
    if (state.value case final shown?) state = AsyncData(shown._with(_changes));
    if (_scheduled case final scheduled?) return scheduled;
    final owner = ref;
    final engine = ref.read(tavernProvider);
    final saving = _tail.then((_) async {
      // Let the initial read publish first. A failed read can be retried by this edit.
      await ready.then<void>((_) {}, onError: (Object _, StackTrace _) {});
      final changes = _changes;
      _changes = {};
      _scheduled = null;
      var confirmed = _saved;
      try {
        final selected = await _preset(engine);
        final base = selected ?? ChatPreset.stDefault().raw;
        confirmed = TavernGeneration.of(base);
        final patch = selected == null ? {...base, ...changes} : changes;
        await engine.setSettings({'preset': patch});
        confirmed = confirmed._with(changes);
        if (owner.mounted) {
          // A separate preset edit can commit while our field patch is saving.
          try {
            final current = await _preset(engine);
            confirmed = TavernGeneration.of(current ?? ChatPreset.stDefault().raw);
          } catch (_) {
            // The write succeeded. Keep its known values if the refresh fails.
          }
        }
      } finally {
        if (owner.mounted) {
          _saved = confirmed;
          state = AsyncData(confirmed._with(_changes));
        }
      }
    });
    // The caller receives its own error. A subsequent batch can still run.
    _tail = saving.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return _scheduled = saving;
  }
}

final tavernGenerationProvider = AsyncNotifierProvider<TavernGenerationController, TavernGeneration>(
  TavernGenerationController.new,
);

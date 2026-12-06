// A chat's two card players on the canvas (酒馆助手's 播放音频 pages, 'bgm'
// and 'ambient'): the lists and settings its scripts set, kept on this phone
// per chat. The page plays; what is playing goes with the page.

import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

const tavernAudioChannels = ['bgm', 'ambient'];
const tavernAudioModes = {'repeat_one', 'repeat_all', 'shuffle', 'play_one_and_stop'};

/// [json] as it is kept: for each channel its list ({title, url}, every one
/// with a url) and the settings it names that are right (enabled, mode,
/// muted, volume 0–100). What is missing or wrong is left out.
Map<String, Object?> tavernAudioState(Object? json) {
  if (json is! Map) return const {};
  return {
    for (final type in tavernAudioChannels)
      if (json[type] case final Map<Object?, Object?> channel)
        type: {
          'list': [
            if (channel['list'] case final List<Object?> items)
              for (final item in items)
                if (item case {'url': final String url} when url.isNotEmpty)
                  {'title': item['title'] is String ? item['title'] : '', 'url': url},
          ],
          'settings': {
            if (channel['settings'] case final Map<Object?, Object?> s) ...{
              if (s['enabled'] case final bool enabled) 'enabled': enabled,
              if (s['mode'] case final String mode when tavernAudioModes.contains(mode)) 'mode': mode,
              if (s['muted'] case final bool muted) 'muted': muted,
              if (s['volume'] case final num volume when volume.isFinite) 'volume': volume.clamp(0, 100),
            },
          },
        },
  };
}

String _key(String chatId) => 'tavern.audio.$chatId';

Map<String, Object?> _readAudio(SharedPreferences prefs, String chatId) {
  try {
    final raw = prefs.getString(_key(chatId));
    return raw == null ? const {} : tavernAudioState(jsonDecode(raw));
  } on Object {
    return const {};
  }
}

final _audioWrites = <String, Future<void>>{};
// A page has already applied these edits to its player. Keep just the edits,
// so the next confirmed write can rebase them on the latest stored chat.
final _unsavedEdits = <String, List<Map>>{};

/// What [chatId]'s players were left at; nothing when never set, or unreadable.
Future<Map<String, Object?>> tavernLoadAudio(String chatId) async {
  try {
    if (_audioWrites[chatId] case final pending?) await pending.catchError((_) {});
    return _readAudio(await SharedPreferences.getInstance(), chatId);
  } on Object {
    return const {};
  }
}

/// Each live page knows its own players. Apply what that page changed to
/// the latest saved chat, preserving independent edits from other pages.
Map<String, Object?> _applyAudioChange(Map<String, Object?> saved, Map change, String type) {
  final stored = saved[type] as Map? ?? const {};
  final cleaned =
      tavernAudioState({
            type: {'list': change['list'] ?? change['append'], 'settings': change['settings']},
          })[type]
          as Map;
  var list = (stored['list'] as List?) ?? const [];
  if (change['list'] is List) {
    list = cleaned['list'] as List;
  } else if (change['append'] is List) {
    // The app's add button uses URL identity. A card's append also checks
    // the title, including edits the other live page made meanwhile.
    final urls = {for (final item in list) item['url']};
    final titles = {for (final item in list) item['title']};
    final merged = [...list];
    for (final item in cleaned['list'] as List) {
      if (urls.contains(item['url']) || (change['uniqueTitle'] == true && titles.contains(item['title']))) continue;
      merged.add(item);
      urls.add(item['url']);
      titles.add(item['title']);
    }
    list = merged;
  } else if (change['settings'] is! Map) {
    return saved;
  }
  return {
    ...saved,
    type: {
      'list': list,
      'settings': {...?stored['settings'] as Map?, ...cleaned['settings'] as Map},
    },
  };
}

/// Saves page edits in arrival order per chat. Earlier pages and backups
/// can still submit the full two-player state.
Future<void> tavernSaveAudio(String chatId, Object? state) => _saveAudio(chatId, state, retainOnFailure: false);

Future<void> _saveAudio(String chatId, Object? state, {required bool retainOnFailure}) {
  final previous = _audioWrites[chatId];
  final write = () async {
    if (previous != null) await previous.catchError((_) {});
    final delta = state is Map && state.containsKey('channel') ? state : null;
    if (delta != null && !tavernAudioChannels.contains(delta['channel'])) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final Map<String, Object?> saved;
      if (delta == null) {
        saved = tavernAudioState(state);
      } else {
        var current = _readAudio(prefs, chatId);
        for (final edit in _unsavedEdits[chatId] ?? const <Map>[]) {
          current = _applyAudioChange(current, edit, edit['channel'] as String);
        }
        saved = _applyAudioChange(current, delta, delta['channel'] as String);
      }
      await _writeAudio(prefs, chatId, saved);
      _unsavedEdits.remove(chatId);
    } on Object {
      if (retainOnFailure && delta != null) (_unsavedEdits[chatId] ??= []).add(delta);
      rethrow;
    }
  }();
  _audioWrites[chatId] = write;
  return write.whenComplete(() {
    if (identical(_audioWrites[chatId], write)) _audioWrites.remove(chatId);
  });
}

Future<void> _writeAudio(SharedPreferences prefs, String chatId, Map<String, Object?> saved) async {
  final key = _key(chatId);
  final prior = prefs.get(key);
  final encoded = jsonEncode(saved);
  if (prior == encoded) return;
  try {
    if (!await prefs.setString(key, encoded)) throw StateError('Audio preferences were not saved');
  } on Object {
    // Legacy SharedPreferences updates its cache before the platform replies.
    // Restore this key before handing the next edit its input snapshot.
    try {
      await switch (prior) {
        String v => prefs.setString(key, v),
        bool v => prefs.setBool(key, v),
        int v => prefs.setInt(key, v),
        double v => prefs.setDouble(key, v),
        List v when v.every((item) => item is String) => prefs.setStringList(key, v.cast<String>()),
        _ => prefs.remove(key),
      };
    } on Object {
      // The synchronous cache has the prior value even if storage stays unavailable.
    }
    rethrow;
  }
}

/// One of a page's players as the page last said it was: the track it is on
/// (its title; empty when none or not in the list), whether it is playing,
/// how many tracks its list has, and its settings.
class TavernAudioNow {
  const TavernAudioNow({
    this.title = '',
    this.playing = false,
    this.tracks = 0,
    this.enabled = true,
    this.mode = 'repeat_all',
    this.volume = 100,
  });

  static TavernAudioNow? fromJson(Object? json) {
    if (json is! Map) return null;
    final settings = json['settings'] is Map ? json['settings'] as Map : const {};
    return TavernAudioNow(
      title: json['title'] is String ? json['title'] as String : '',
      playing: json['playing'] == true,
      tracks: json['tracks'] is num ? (json['tracks'] as num).toInt() : 0,
      enabled: settings['enabled'] != false,
      mode: tavernAudioModes.contains(settings['mode']) ? settings['mode'] as String : 'repeat_all',
      volume: settings['volume'] is num && (settings['volume'] as num).isFinite
          ? (settings['volume'] as num).clamp(0, 100)
          : 100,
    );
  }

  final String title;
  final bool playing;
  final int tracks;
  final bool enabled;
  final String mode;
  final num volume;

  /// Anything for the player to see: a list, or a track on.
  bool get any => tracks > 0 || title.isNotEmpty;

  @override
  bool operator ==(Object other) =>
      other is TavernAudioNow &&
      other.title == title &&
      other.playing == playing &&
      other.tracks == tracks &&
      other.enabled == enabled &&
      other.mode == mode &&
      other.volume == volume;

  @override
  int get hashCode => Object.hash(title, playing, tracks, enabled, mode, volume);
}

/// [chatId]'s canvas players as its page says they are ('bgm', 'ambient'),
/// and the way to tell that page what the player wants; empty while no page
/// is up.
final tavernCanvasAudioProvider = NotifierProvider.family<TavernCanvasAudio, Map<String, TavernAudioNow>, String>(
  TavernCanvasAudio.new,
);

class TavernCanvasAudio extends Notifier<Map<String, TavernAudioNow>> {
  TavernCanvasAudio(this.chatId);

  final String chatId;
  Future<void> Function(Map<String, Object?> command)? _send;

  @override
  Map<String, TavernAudioNow> build() => const {};

  /// The page that takes commands now ([send]), or none.
  void attach(Future<void> Function(Map<String, Object?> command) send) => _send = send;

  /// [send]'s page is gone: nothing playing to show, unless another took over.
  void detach(Future<void> Function(Map<String, Object?> command) send) {
    if (_send != send) return;
    _send = null;
    state = const {};
  }

  /// What the page says ({bgm: {title, playing, tracks, settings}, ambient: …}).
  void report(Object? json) {
    final next = {
      if (json is Map)
        for (final type in tavernAudioChannels) type: ?TavernAudioNow.fromJson(json[type]),
    };
    if (next.length != state.length || next.entries.any((e) => state[e.key] != e.value)) state = next;
  }

  /// A live player has already applied this edit. Keep its intent if the
  /// platform refuses to save it, for the next write from either page.
  Future<void> save(Object? value) => _saveAudio(chatId, value, retainOnFailure: true);

  /// Plays or pauses [type]'s player.
  Future<void> toggle(String type) => _command({'type': type, 'action': 'toggle'});

  /// Adds the track at [url] to [type]'s list, as a script would (kept with
  /// the chat); not twice.
  Future<void> append(String type, String url) => _command({
    'type': type,
    'append': [
      {'url': url},
    ],
  });

  /// Changes [type]'s settings as a script would (kept with the chat).
  Future<void> settle(String type, Map<String, Object?> settings) => _command({'type': type, 'settings': settings});

  Future<void> _command(Map<String, Object?> command) async {
    try {
      await _send?.call(command);
    } on Object {
      // The page went: nothing to tell.
    }
  }
}

/// A canvas's players while the app is out of sight: [suspend] (true) when it
/// goes, so a card's music does not play on behind other apps, and (false)
/// when it is back, for what was playing to go on.
class TavernCanvasAudioLifecycle {
  TavernCanvasAudioLifecycle(this.suspend) {
    _listener = AppLifecycleListener(onHide: () => suspend(true), onShow: () => suspend(false));
  }

  final void Function(bool on) suspend;
  late final AppLifecycleListener _listener;

  void dispose() => _listener.dispose();
}

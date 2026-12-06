// ignore_for_file: depend_on_referenced_packages
import 'dart:convert';

import 'package:dsh_app/tavern/tavern_canvas.dart';
import 'package:dsh_app/tavern/tavern_canvas_audio.dart';
import 'package:dsh_app/tavern/tavern_canvas_calls.dart';
import 'package:dsh_app/tavern/tavern_preview.dart';
import 'package:dsh_app/tavern/tavern_provider.dart';
import 'package:dsh_app/tavern/tavern_settings.dart';
import 'package:dsh_app/ui/tavern/tavern_canvas_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';

import '../chat/support/harness.dart';
import '../web/support/fake_webview.dart';

class _Settings extends TavernSettingsController {
  @override
  TavernSettings build() => const TavernSettings(loaded: true);
}

class _UnavailablePlatform extends WebViewPlatform {}

void main() {
  testWidgets('the first card can use the saved tracks before changing one player', (tester) async {
    final previous = WebViewPlatform.instance;
    final web = FakeWebViewPlatform();
    WebViewPlatform.instance = web;
    addTearDown(() => WebViewPlatform.instance = previous ?? _UnavailablePlatform());
    const tracks = {
      'bgm': {
        'list': [
          {'title': '曲', 'url': 'music.ogg'},
        ],
        'settings': {'volume': 62},
      },
      'ambient': {
        'list': [
          {'title': '雨', 'url': 'rain.ogg'},
        ],
        'settings': {'volume': 32},
      },
    };
    SharedPreferences.setMockInitialValues({'tavern.audio.chat': jsonEncode(tracks)});
    final tavern = PreviewTavern(tick: Duration.zero);
    final calls = TavernCanvasCalls(tavern.scripts, chatId: 'chat', characterId: () => null);
    final stream = ValueNotifier<(String, String)?>(null);
    addTearDown(stream.dispose);
    await tester.pumpWidget(
      testApp(
        Scaffold(
          body: TavernCanvasView(
            entries: const [TavernCanvasEntry(mesid: 0, nodeId: 'first', name: 'reader', html: '<p>story</p>')],
            streaming: stream,
            calls: calls,
            onMenu: (_) {},
          ),
        ),
        overrides: [
          tavernProvider.overrideWith((_) => tavern),
          tavernSettingsProvider.overrideWith(_Settings.new),
          tavernCanvasLibrariesProvider.overrideWith((_) async => const ['']),
          tavernSPresetRuntimeProvider.overrideWith((_) async => ''),
        ],
      ),
    );
    await tester.pumpAndSettle();
    final controller = web.controllers.single;
    bool? hydrated;
    controller.results = (script) {
      if (script.contains('dsh.render(')) {
        hydrated = controller.scripts.any((s) => s.contains('setAudioState') && s.contains('rain.ogg'));
      }
      return true;
    };
    controller.post('DshTavern', '{"page":1,"type":"ready"}');
    await tester.pumpAndSettle();
    expect(controller.scripts.any((s) => s.contains('setAudioState') && s.contains('rain.ogg')), true);
    expect(hydrated, true, reason: 'render starts front-end card scripts that may immediately save player changes');
    expect((await tavernLoadAudio('chat')).keys, containsAll(['bgm', 'ambient']));
  });
}

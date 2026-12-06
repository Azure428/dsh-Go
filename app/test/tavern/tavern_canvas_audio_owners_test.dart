// ignore_for_file: depend_on_referenced_packages
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dsh_app/tavern/tavern_canvas.dart';
import 'package:dsh_app/tavern/tavern_canvas_audio.dart';
import 'package:dsh_app/tavern/tavern_canvas_calls.dart';
import 'package:dsh_app/tavern/tavern_preview.dart';
import 'package:dsh_app/tavern/tavern_provider.dart';
import 'package:dsh_app/tavern/tavern_settings.dart';
import 'package:dsh_app/ui/plugins/islands/island_platform.dart';
import 'package:dsh_app/ui/tavern/tavern_canvas_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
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

const _saved = {
  'bgm': {
    'list': [
      {'title': 'Rain', 'url': 'rain.ogg'},
    ],
    'settings': {'volume': 80},
  },
  'ambient': {
    'list': [
      {'title': 'Wind', 'url': 'wind.ogg'},
    ],
    'settings': {'volume': 35},
  },
};

Future<Map<String, dynamic>> _players(WidgetTester tester, {String? restore, String? command}) async {
  return (await tester.runAsync(() async {
    const ink = Color(0xff112233);
    final html = tavernCanvasDocument(
      text: ink,
      accent: ink,
      muted: ink,
      quote: ink,
      emphasis: ink,
      userTint: ink,
      fontSize: 15,
      lineHeight: 1.6,
      nonce: 'audio',
      page: 1,
    );
    final dir = await Directory.systemTemp.createTemp('dsh-return-audio-');
    try {
      final file = await File('${dir.path}/commands.json')
          .writeAsString(jsonEncode({'html': html, 'saved': _saved, 'restore': restore, 'command': command}));
      final run = await Process.run('node', ['test/tavern/support/canvas_audio_return.mjs', file.path]);
      expect(run.exitCode, 0, reason: '${run.stderr}');
      return jsonDecode(run.stdout as String) as Map<String, dynamic>;
    } finally {
      await dir.delete(recursive: true);
    }
  }))!;
}

void main() {
  testWidgets('the audio panel follows the top canvas and returns to the covered player on pop', (tester) async {
    final oldWeb = WebViewPlatform.instance;
    final web = FakeWebViewPlatform();
    WebViewPlatform.instance = web;
    addTearDown(() => WebViewPlatform.instance = oldWeb ?? _UnavailablePlatform());
    final oldIslands = IslandPlatform.instance;
    IslandPlatform.instance = FakeIslandPlatform();
    addTearDown(() => IslandPlatform.instance = oldIslands);
    SharedPreferences.setMockInitialValues({});
    final tavern = PreviewTavern(tick: Duration.zero);
    final chat = await tavern.createChat('sample-innkeeper');
    await tavernSaveAudio(chat, _saved);
    final stream = ValueNotifier<(String, String)?>(null);
    addTearDown(stream.dispose);
    Widget page() => Scaffold(
      body: TavernCanvasView(
        entries: const [],
        streaming: stream,
        onMenu: (_) {},
        calls: TavernCanvasCalls(tavern.scripts, chatId: chat, characterId: () => null),
      ),
    );

    await tester.pumpWidget(
      testApp(
        page(),
        overrides: [
          tavernProvider.overrideWith((_) => tavern),
          tavernSettingsProvider.overrideWith(_Settings.new),
          tavernCanvasLibrariesProvider.overrideWith((_) async => const ['']),
          tavernSPresetRuntimeProvider.overrideWith((_) async => ''),
        ],
      ),
    );
    await tester.pumpAndSettle();
    final context = tester.element(find.byType(TavernCanvasView));
    final container = ProviderScope.containerOf(context, listen: false);
    final navigator = Navigator.of(context);
    final provider = tavernCanvasAudioProvider(chat);
    String? title() => container.read(provider)['bgm']?.title;
    void ready(FakeWebViewController controller) {
      controller.results = (_) => true;
      controller.post('DshTavern', '{"page":1,"type":"ready"}');
    }

    void playing(FakeWebViewController controller, String title) {
      controller.post(
        'DshTavern',
        jsonEncode({
          'page': 1,
          'type': 'audioNow',
          'now': {
            'bgm': {'title': title, 'playing': true, 'tracks': 1},
          },
        }),
      );
    }

    int controls(FakeWebViewController page) => page.scripts.where((s) => s.contains('audioControl(')).length;

    final first = web.controller;
    ready(first);
    await tester.pumpAndSettle();
    playing(first, 'First');
    expect(title(), 'First');

    unawaited(navigator.push(MaterialPageRoute<void>(builder: (_) => page())));
    await tester.pumpAndSettle();
    expect(web.controllers, hasLength(2));
    expect(title(), isNull);
    final second = web.controllers.last;
    ready(second);
    await tester.pumpAndSettle();
    playing(second, 'Second');
    playing(first, 'Still playing underneath');
    expect(title(), 'Second');

    // A covered page can report an empty player when its document reloads.
    ready(first);
    await tester.pumpAndSettle();
    expect(title(), 'Second');
    playing(first, 'Latest from first');
    await container.read(provider.notifier).toggle('bgm');
    expect([controls(first), controls(second)], [0, 1]);

    // Another canvas adds Forest. The restored page still plays Rain.
    final upstairs = await _players(tester);
    for (final write in upstairs['newer'] as List) {
      second.post('DshTavern', jsonEncode(write));
    }
    await tester.pump();
    final restores = <String>[];
    first.results = (script) {
      if (script.contains('dsh.setAudioState(')) {
        restores.add(script);
        if (restores.length == 1) {
          first.post('DshTavern', jsonEncode(upstairs['duringReturn']));
          throw StateError('temporary bridge failure');
        }
      }
      return true;
    };
    navigator.pop();
    await tester.pumpAndSettle();
    expect(title(), 'Latest from first');
    final during = await tavernLoadAudio(chat);
    expect((during['bgm'] as Map)['settings'], containsPair('volume', 37));
    List<String> urls(Object? state) => [for (final track in (state as Map)['list'] as List) track['url'] as String];
    expect(urls(during['bgm']), ['rain.ogg', 'forest.ogg']);
    expect(urls(during['ambient']), ['wind.ogg', 'birds.ogg']);
    await container.read(provider.notifier).settle('bgm', {'volume': 40});
    expect([controls(first), controls(second)], [1, 1]);
    expect(restores, hasLength(2));
    final returned = await _players(tester, restore: restores.last, command: first.scripts.last);
    expect(returned['playing'], containsPair('playing', true));
    expect(returned['playing'], containsPair('progress', 43));
    expect(returned['playing'], containsPair('src', 'rain.ogg'));
    expect((returned['local'] as List).map((item) => item['url']), ['rain.ogg', 'forest.ogg']);
    first.post('DshTavern', jsonEncode(returned['returned']));
    await tester.pump();
    final latest = (await tavernLoadAudio(chat))['bgm'] as Map;
    expect((latest['list'] as List).map((item) => item['url']), ['rain.ogg', 'forest.ogg']);
    expect(latest['settings'], containsPair('volume', 40));
    expect(latest['settings'], containsPair('muted', true));
    expect((returned['ambient'] as List).map((item) => item['url']), ['wind.ogg', 'birds.ogg']);
    expect(urls((await tavernLoadAudio(chat))['ambient']), ['wind.ogg', 'birds.ogg']);
  });
}

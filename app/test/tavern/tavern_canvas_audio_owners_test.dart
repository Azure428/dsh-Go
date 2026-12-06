// ignore_for_file: depend_on_referenced_packages
import 'dart:async';
import 'dart:convert';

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

    int toggles(FakeWebViewController page) => page.scripts.where((s) => s.contains('audioControl(')).length;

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
    expect([toggles(first), toggles(second)], [0, 1]);

    navigator.pop();
    await tester.pumpAndSettle();
    expect(title(), 'Latest from first');
    await container.read(provider.notifier).toggle('bgm');
    expect([toggles(first), toggles(second)], [1, 1]);
  });
}

// ignore_for_file: depend_on_referenced_packages
import 'dart:convert';

import 'package:dsh_app/tavern/tavern_canvas.dart';
import 'package:dsh_app/tavern/tavern_preview.dart';
import 'package:dsh_app/tavern/tavern_provider.dart';
import 'package:dsh_app/tavern/tavern_settings.dart';
import 'package:dsh_app/ui/plugins/islands/island_platform.dart';
import 'package:dsh_app/ui/tavern/tavern_canvas_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';

import '../chat/support/harness.dart';
import '../web/support/fake_webview.dart';

class _Settings extends TavernSettingsController {
  void enableLowPower() => state = state.copyWith(lowPower: true);

  @override
  TavernSettings build() => const TavernSettings(loaded: true, islandNoScripts: true);
}

class _UnavailableWebViewPlatform extends WebViewPlatform {}

void main() {
  for (final mode in ['reading', 'at bottom', 'settings reload']) {
    testWidgets('renderer recovery uses the current document reading position ($mode)', (tester) async {
      final previousWeb = WebViewPlatform.instance;
      final previousIslands = IslandPlatform.instance;
      final web = FakeWebViewPlatform();
      final native = FakeIslandPlatform();
      WebViewPlatform.instance = web;
      IslandPlatform.instance = native;
      addTearDown(() {
        WebViewPlatform.instance = previousWeb ?? _UnavailableWebViewPlatform();
        IslandPlatform.instance = previousIslands;
      });
      SharedPreferences.setMockInitialValues({});
      final settings = _Settings();
      final stream = ValueNotifier<(String, String)?>(null);
      addTearDown(stream.dispose);
      await tester.pumpWidget(
        testApp(
          Scaffold(
            body: TavernCanvasView(
              entries: const [TavernCanvasEntry(mesid: 0, nodeId: 'floor', name: 'reader', html: '<p>page</p>')],
              streaming: stream,
              onMenu: (_) {},
            ),
          ),
          overrides: [
            tavernProvider.overrideWith((_) => PreviewTavern(tick: Duration.zero)),
            tavernSettingsProvider.overrideWith(() => settings),
            tavernCanvasLibrariesProvider.overrideWith((_) async => const []),
            tavernSPresetRuntimeProvider.overrideWith((_) async => ''),
          ],
        ),
      );
      await tester.pumpAndSettle();
      Future<String> draw(FakeWebViewController controller, int page) async {
        final renders = <String>[];
        controller.results = (script) {
          if (script.contains('dsh.render(')) renders.add(script);
          return true;
        };
        controller.post('DshTavern', jsonEncode({'page': page, 'type': 'ready'}));
        await tester.pump();
        return renders.single;
      }

      final first = web.controllers.single;
      final initial = await draw(first, 1);
      first.post('DshTavern', '{"page":1,"type":"reading","node":"floor","top":-413.5}');
      var page = 1;
      if (mode == 'settings reload') {
        settings.enableLowPower();
        await tester.pumpAndSettle();
        expect(await draw(first, ++page), isNot(contains('-413.5')));
      }
      if (mode == 'at bottom') first.post('DshTavern', '{"page":1,"type":"reading","node":null}');
      native.gone(webViewId: first.webViewIdentifier);
      await tester.pump();
      await tester.pumpAndSettle();
      final second = web.controllers.last;
      first.post('DshTavern', '{"page":1,"type":"reading","node":"stale","top":-1}');
      final recovered = await draw(second, page + 1);
      expect(initial, isNot(contains('-413.5')));
      expect(recovered, mode == 'reading' ? contains('-413.5') : isNot(contains('-413.5')));
      expect(recovered, isNot(contains('stale')));
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    });
  }
}

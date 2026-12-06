import 'dart:async';

import 'package:dsh_app/tavern/tavern_preview.dart';
import 'package:dsh_app/tavern/tavern_provider.dart';
import 'package:dsh_app/tavern/tavern_settings.dart';
import 'package:dsh_app/ui/plugins/islands/island_platform.dart';
import 'package:dsh_app/ui/tavern/tavern_canvas_view.dart';
import 'package:dsh_app/ui/tavern/tavern_island.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';

import '../chat/support/harness.dart';
import '../web/support/fake_webview.dart';

class _Settings extends TavernSettingsController {
  @override
  TavernSettings build() => const TavernSettings(islandNoScripts: true, islandOffline: true, lowPower: true);
}

class _Guard extends FakeIslandPlatform {
  final opening = Completer<void>();
  final zoomCalls = <(int, int)>[];

  @override
  Future<bool> attach(int webViewId, {required bool dark, required int textZoom}) async {
    await super.attach(webViewId, dark: dark, textZoom: textZoom);
    await opening.future;
    return true;
  }

  @override
  Future<void> setTextZoom(int webViewId, int percent) async => zoomCalls.add((webViewId, percent));
}

void main() {
  for (final canvas in [false, true]) {
    testWidgets('${canvas ? 'canvas' : 'island'} follows text scaling during attach and after load', (tester) async {
      final previousWeb = WebViewPlatform.instance;
      final previousGuard = IslandPlatform.instance;
      final platform = FakeWebViewPlatform();
      final guard = _Guard();
      WebViewPlatform.instance = platform;
      IslandPlatform.instance = guard;
      addTearDown(() {
        if (previousWeb != null) WebViewPlatform.instance = previousWeb;
        IslandPlatform.instance = previousGuard;
      });
      final appearance = ValueNotifier((1.0, Brightness.light));
      final streaming = ValueNotifier<(String, String)?>(null);
      await tester.pumpWidget(
        testApp(
          ValueListenableBuilder<(double, Brightness)>(
            valueListenable: appearance,
            child: canvas
                ? TavernCanvasView(entries: const [], streaming: streaming, onMenu: (_) {})
                : const TavernHtmlIsland(html: '<b>字号</b>'),
            builder: (context, settings, child) => Theme(
              data: testTheme(settings.$2),
              child: MediaQuery(
                data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(settings.$1)),
                child: child!,
              ),
            ),
          ),
          overrides: [
            tavernSettingsProvider.overrideWith(_Settings.new),
            tavernProvider.overrideWithValue(PreviewTavern()),
          ],
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      final id = platform.controller.webViewIdentifier;
      expect(guard.attached, [(id: id, dark: false, textZoom: 100)]);
      appearance.value = (1.4, Brightness.dark);
      await tester.pump();
      guard.opening.complete();
      await tester.pump();
      expect(guard.darkCalls, [(id, true)]);
      for (final scale in [1.8, 1.8001, 3.5, 0.3]) {
        appearance.value = (scale, Brightness.dark);
        await tester.pump();
      }
      expect(guard.zoomCalls, [(id, 140), (id, 180), (id, 300), (id, 50)]);
      expect(guard.darkCalls, [(id, true)]);
      expect(guard.attached, hasLength(1));
      expect(platform.controller.calls.where((c) => c == 'loadHtmlString'), hasLength(1));
      await tester.pumpWidget(const SizedBox());
      appearance.dispose();
      streaming.dispose();
    });
  }
}

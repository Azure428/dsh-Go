import 'dart:io';

import 'package:dsh_tavern/dsh_tavern.dart';
import 'package:test/test.dart';

void main() {
  test('a default selection separates coalesced numeric patches and leaves both original presets alone', () async {
    final dir = await Directory.systemTemp.createTemp('default-number-queue-');
    addTearDown(() => dir.delete(recursive: true));
    final engine = await openTavern(dir.path);
    addTearDown(engine.close);
    final first = (await engine.importPreset('{"source":"first","temperature":0.55}', fileName: 'First.json')).preset;
    final story = (await engine.importPreset('{"source":"story","temperature":0.77}', fileName: 'Story.json')).preset;
    await engine.setDefaultPreset(first.id);
    final changes = <String, num>{'openai_max_tokens': 1000};
    final a = engine.updateDefaultPresetNumbers(changes);
    changes['openai_max_tokens'] = 9999;
    final b = engine.updateDefaultPresetNumbers({'openai_max_context': 32768});
    final switchToStory = engine.setDefaultPreset(story.id);
    final c = engine.updateDefaultPresetNumbers({'temperature': 1.5});
    await Future.wait([a, b, switchToStory, c]);
    await engine.close();

    final reopened = await openTavern(dir.path);
    addTearDown(reopened.close);
    final rows = await reopened.listPresets();
    expect(rows, hasLength(4));
    final firstCopy = rows.singleWhere((p) => p.name == first.name && p.id != first.id);
    final savedFirst = (await reopened.preset(firstCopy.id))!.raw;
    expect(
      (savedFirst['source'], savedFirst['openai_max_tokens'], savedFirst['openai_max_context']),
      ('first', 1000, 32768),
    );
    final selected = (await reopened.presetSelection()).defaultPresetId!;
    final savedStory = (await reopened.preset(selected))!.raw;
    expect((savedStory['source'], savedStory['temperature'], savedStory['openai_max_tokens']), ('story', 1.5, null));
    expect((await reopened.preset(story.id))!.raw['temperature'], 0.77);
    expect((await reopened.preset(first.id))!.raw['openai_max_tokens'], isNull);
  });

  test('the first numeric change materializes the default ST prompts once', () async {
    final dir = await Directory.systemTemp.createTemp('default-number-seed-');
    addTearDown(() => dir.delete(recursive: true));
    final engine = await openTavern(dir.path);
    addTearDown(engine.close);
    await Future.wait([
      engine.updateDefaultPresetNumbers({'openai_max_context': 32768}),
      engine.updateDefaultPresetNumbers({'openai_max_context': 65536, 'temperature': 0.7}),
    ]);
    expect(await engine.listPresets(), hasLength(1));
    final selected = (await engine.presetSelection()).defaultPresetId!;
    final raw = (await engine.preset(selected))!.raw;
    expect(raw['openai_max_context'], 65536);
    expect(raw['temperature'], 0.7);
    expect(raw['prompts'], ChatPreset.stDefault().raw['prompts']);
    expect(raw['prompt_order'], ChatPreset.stDefault().raw['prompt_order']);
  });
}

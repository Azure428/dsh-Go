import 'package:dsh_app/tavern/tavern_canvas.dart';
import 'package:dsh_app/tavern/tavern_islands.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:html/parser.dart' as html;

void main() {
  test('HTML examples stay in native Markdown and in a canvas code node', () {
    for (final (input, text) in [
      ('说明 `<div>草木</div>` 结束', '<div>草木</div>'),
      ('说明 `` 前面 ` <div>草木</div> ` 后面 `` 结束', '前面 ` <div>草木</div> ` 后面'),
      ('说明 `` 前面 `\n<html><body>草木</body></html>\n` 后面 `` 结束', '前面 ` <html><body>草木</body></html> ` 后面'),
      ('说明 `` <dsh-item name="草木">枝叶</dsh-item> `` 结束', '<dsh-item name="草木">枝叶</dsh-item>'),
      ('说明 `` <div title="`">草木</div> `` 结束', '<div title="`">草木</div>'),
    ]) {
      expect((tavernParts(input).single as TavernTextPart).markdown, input);
      for (final streaming in [false, true]) {
        final rendered = html.parseFragment(tavernStoryHtml(input, streaming: streaming));
        expect(rendered.querySelector('code')?.text, text);
        expect(rendered.querySelectorAll('template, div, dsh-item'), isEmpty);
        expect(rendered.text, '说明 $text 结束');
      }
    }
  });

  test('real component and HTML neighbours survive code examples', () {
    const component = '<dsh-item name="枝">叶</dsh-item>';
    expect(tavernParts('示例 `` $component ``；$component').map((p) => p.runtimeType), [
      TavernTextPart,
      TavernComponentPart,
    ]);
    const sample = '说明 `` 前面 ` <div>字</div> ` 后面 ``';
    final island = tavernParts('$sample\n\n<div>实页</div>').single as TavernIslandPart;
    final doc = html.parseFragment(island.html);
    expect(doc.querySelector('code')?.text, '前面 ` <div>字</div> ` 后面');
    expect(doc.querySelectorAll('div').map((e) => e.text), ['实页']);
    const raw = '<html><body>实页</body></html>';
    final canvas = html.parseFragment(tavernStoryHtml('$sample\n\n$raw'));
    expect(canvas.querySelector('code')?.text, '前面 ` <div>字</div> ` 后面');
    expect(canvas.querySelectorAll('template'), hasLength(1));
    expect(canvas.querySelector('template')?.text, raw);
  });

  test('unmatched runs and backticks in HTML attributes cannot claim a real card', () {
    for (final prefix in ['说明 `` 未闭合 `', '<i title="`">标记</i>', '说明 `\n\n']) {
      final tail = prefix.startsWith('<i') ? '末 `' : '末';
      final page = html.parseFragment(tavernStoryHtml('$prefix\n<html><body>面板</body></html>\n$tail'));
      expect(page.querySelectorAll('template'), hasLength(1), reason: prefix);
    }
  });
}

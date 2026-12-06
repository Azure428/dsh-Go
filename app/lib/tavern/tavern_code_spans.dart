/// Markdown code spans use a closing backtick run of exactly the opening
/// length. A backtick inside a tag attribute cannot open a prose code span.
typedef TavernCodeSpan = ({int start, int contentStart, int end});

final _runs = RegExp(r'`+|\n[ \t]*\n');
// Attribute text begins at an HTML separator. Keeping it disjoint from the
// name avoids retrying every name prefix on a partially streamed tag.
final _markup = RegExp(
  r'''<!--[\s\S]*?(?:-->|$)|<(/?)([a-z][\w:.-]*)(?:[ \t\r\n\f/](?:[^<>"']|"[^"]*"|'[^']*')*)?>|`+''',
  caseSensitive: false,
);
final _rawClosings = {
  for (final name in ['script', 'style', 'pre', 'textarea', 'title', 'iframe'])
    name: RegExp('</$name\\s*>', caseSensitive: false),
};

/// The closing run for each possible prose opener. HTML scanners consult it
/// only when their own cursor is outside the preceding card.
Map<int, int> tavernCodeRunEnds(String source) {
  // Index the next matching runs within each paragraph once, including
  // unmatched opening runs in examples with many different delimiters.
  final next = <int, int>{};
  final ends = <int, int>{};
  for (final run in _runs.allMatches(source).toList().reversed) {
    if (source.codeUnitAt(run.start) == 10) {
      next.clear();
      continue;
    }
    final width = run.end - run.start;
    if (next[width] case final end?) ends[run.start] = end;
    // An escaped first backtick leaves the rest free to open a span.
    if (width > 1) {
      if (next[width - 1] case final end?) ends[run.start + 1] = end;
    }
    next[width] = run.end;
  }
  return ends;
}

/// A backslash escapes the first tick, leaving any remaining ticks free.
int tavernCodeStart(String source, int run) {
  var slash = run;
  while (slash > 0 && source.codeUnitAt(slash - 1) == 92) slash--;
  return run + ((run - slash) % 2);
}

const tavernVoidTags = {
  'area',
  'base',
  'br',
  'col',
  'embed',
  'hr',
  'img',
  'input',
  'link',
  'meta',
  'param',
  'source',
  'track',
  'wbr',
};

bool _documentRoot(String name) => name == 'html' || name == 'head' || name == 'body';

List<TavernCodeSpan> tavernCodeSpans(String source, {bool Function(String) preserveElement = _documentRoot}) {
  if (!source.contains('`')) return const [];
  Map<int, int>? closers;
  final spans = <TavernCodeSpan>[];
  var pos = 0;
  String? root;
  var depth = 0;
  while (pos < source.length) {
    final m = _markup.allMatches(source, pos).firstOrNull;
    if (m == null) break;
    pos = m.end;
    if (source.codeUnitAt(m.start) != 96) {
      final name = m[2]?.toLowerCase();
      if (name == null) continue; // HTML comment.
      final opening = m[1]!.isEmpty;
      final raw = _rawClosings[name];
      if (opening && raw != null) {
        pos = raw.allMatches(source, pos).firstOrNull?.end ?? source.length;
      } else if (!tavernVoidTags.contains(name)) {
        // Whole HTML elements in a raw block keep their own text as written.
        // Only count tags of the root's name: other children nest inside it.
        if (opening && (root != null || preserveElement(name)) && !source.startsWith('/>', pos - 2)) {
          root ??= name;
          if (name == root) depth++;
        } else if (!opening && name == root && --depth == 0) {
          root = null;
        }
      }
      continue;
    }
    if (root != null) continue;
    final start = tavernCodeStart(source, m.start);
    if (start == m.end) continue;
    if ((closers ??= tavernCodeRunEnds(source))[start] case final end?) {
      spans.add((start: start, contentStart: m.end, end: end));
      pos = end;
    }
  }
  return spans;
}

/// Normalized code text in the canvas's HTML. Preserve existing single-line
/// single-backtick formatting, and CommonMark's padding for longer delimiters.
String tavernCodeText(String source, TavernCodeSpan span) {
  final width = span.contentStart - span.start;
  final raw = source.substring(span.contentStart, span.end - width);
  if (width == 1 && !raw.contains('\n')) return raw;
  final text = raw.replaceAll('\n', ' ');
  return text.startsWith(' ') && text.endsWith(' ') && text.trim().isNotEmpty
      ? text.substring(1, text.length - 1)
      : text;
}

/// Keep complete elements as authored while rendering backtick examples in
/// the prose that can follow or separate them on the same line.
String tavernHtmlBlockCode(String text) {
  final spans = tavernCodeSpans(text, preserveElement: (_) => true);
  if (spans.isEmpty) return text;
  final out = StringBuffer();
  var at = 0;
  for (final span in spans) {
    out.write(text.substring(at, span.start));
    final code = tavernCodeText(text, span).replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;');
    out.write('<code>$code</code>');
    at = span.end;
  }
  return (out..write(text.substring(at))).toString();
}

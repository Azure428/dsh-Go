/// Markdown code spans use a closing backtick run of exactly the opening
/// length. A backtick inside a tag attribute cannot open a prose code span.
typedef TavernCodeSpan = ({int start, int contentStart, int end});

final _runs = RegExp(r'`+|\n[ \t]*\n');
final _markup = RegExp(
  r'''<!--[\s\S]*?(?:-->|$)|</?[a-z][\w:.-]*(?:[^<>"']|"[^"]*"|'[^']*')*>|`+''',
  caseSensitive: false,
);
final _rawOpening = RegExp(r'^<(script|style|pre|textarea|title|iframe)\b', caseSensitive: false);
final _rawClosings = {
  for (final name in ['script', 'style', 'pre', 'textarea', 'title', 'iframe'])
    name: RegExp('</$name\\s*>', caseSensitive: false),
};

Map<int, int> _closingRuns(String source) {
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

List<TavernCodeSpan> tavernCodeSpans(String source) {
  if (!source.contains('`')) return const [];
  Map<int, int>? closers;
  final spans = <TavernCodeSpan>[];
  var pos = 0;
  while (pos < source.length) {
    final m = _markup.allMatches(source, pos).firstOrNull;
    if (m == null) break;
    pos = m.end;
    if (source.codeUnitAt(m.start) != 96) {
      final name = _rawOpening.firstMatch(m[0]!)?[1]?.toLowerCase();
      if (name != null) pos = _rawClosings[name]!.allMatches(source, pos).firstOrNull?.end ?? source.length;
      continue;
    }
    var slash = m.start;
    while (slash > 0 && source.codeUnitAt(slash - 1) == 92) slash--;
    final start = m.start + ((m.start - slash) % 2);
    if (start == m.end) continue;
    if ((closers ??= _closingRuns(source))[start] case final end?) {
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

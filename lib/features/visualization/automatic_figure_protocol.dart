import 'package:markstream/markstream_core.dart';

const automaticFigureToolId = 'automatic_visualization';
const automaticFigureLimit = 4;
const automaticFigureLanguage = 'kelivo-figure';

const automaticFigurePrompt = '''<kelivo_automatic_visualization>
Keep the user's requested format, the assistant's voice and the complete answer. If a diagram would materially help explain a structure, process or relationship, put a request for it on its own, unindented Markdown block between paragraphs. The app replaces it with an illustration. Use this exact format (one line inside the fence):

```kelivo-figure
[[图：Short title in the answer language｜Self-contained brief in the answer language]]
```

Use at most four distinct illustrations. Do not use this format in code, quotes, lists, reasoning or tool calls. Do not write SVG or explain the marker. Skip illustrations when they do not add value or when the user requests a format that leaves no room for them. The brief must describe the graphic, not the conversation: include necessary labels and relationships, but omit personal data, secrets, links and details not needed in the illustration. Do not invent measurements or data.
</kelivo_automatic_visualization>''';

class AutomaticFigureBrief {
  const AutomaticFigureBrief(this.title, this.description);

  final String title;
  final String description;

  // Scoped to a revision in the job pool. Identical briefs share one result.
  String get key => '$title\n$description';

  static final _marker = RegExp(
    r'^\[\[图[:：][ \t]*([^\[\]\r\n｜|]{1,100})[｜|]([^\[\]\r\n]{1,1800})\]\]$',
  );

  static AutomaticFigureBrief? parse(String code) {
    if (code.length > 1940) return null;
    final match = _marker.firstMatch(code.trim());
    if (match == null) return null;
    final title = match[1]!.trim();
    final description = match[2]!.trim();
    if (title.isEmpty || description.isEmpty) return null;
    return AutomaticFigureBrief(title, description);
  }
}

/// Use the same Markdown parser as the view. A code sample containing the
/// marker, or a fence nested in a quote/list, is not a request.
Iterable<AutomaticFigureBrief> scanAutomaticFigures(
  String source, {
  required bool complete,
}) sync* {
  if (source.length > 160000 ||
      !source.contains('```$automaticFigureLanguage')) {
    return;
  }
  if (!complete) {
    final end = source.lastIndexOf('\n');
    if (end < 0) return;
    // A tentative closing fence at EOF can still turn into a normal line.
    source = source.substring(0, end + 1);
  }
  final document = MarkdownParser().parse(source);
  final seen = <String>{};
  for (final node in document.children) {
    if (node is! CodeBlockNode ||
        !node.fenced ||
        !node.closed ||
        node.info.trim() != automaticFigureLanguage ||
        !source.startsWith('```$automaticFigureLanguage', node.span.start) ||
        (node.span.start != 0 && source[node.span.start - 1] != '\n')) {
      continue;
    }
    final brief = AutomaticFigureBrief.parse(node.code);
    if (brief != null && seen.add(brief.key)) {
      yield brief;
      if (seen.length == automaticFigureLimit) return;
    }
  }
}

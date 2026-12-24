import 'dart:math';

import 'package:material_ui/material_ui.dart';

import '../core/i18n.dart';
import 'glass.dart';

/// Colours keys and comments. Anything more would need a parser for every language.
class CodeController extends TextEditingController {
  CodeController(String name)
      : _keys = RegExp(r'\.(ya?ml|toml|ini|conf|env|service|properties)$|^\.env|^docker-compose').hasMatch(name.toLowerCase()),
        _hash = !RegExp(r'\.(js|ts|dart|java|kt|c|cc|cpp|h|cs|go|rs|css|json|md|html)$').hasMatch(name.toLowerCase());

  final bool _keys, _hash;
  static final _key = RegExp(r'^(\s*(?:- )?)([\w.$/-]+\s*[:=]|\[[^\]]+\])', multiLine: true);
  static final _hashNote = RegExp(r'(?<=^|\s)#.*$', multiLine: true);
  static final _slashNote = RegExp(r'(?<=^|\s)//.*$', multiLine: true);

  @override
  TextSpan buildTextSpan({required BuildContext context, TextStyle? style, required bool withComposing}) {
    // The underline of a word being typed matters more than colours, and large files must stay quick.
    if (withComposing && value.isComposingRangeValid || text.length > 60000) {
      return super.buildTextSpan(context: context, style: style, withComposing: withComposing);
    }
    final marks = <(int, int, Color)>[
      for (final m in (_hash ? _hashNote : _slashNote).allMatches(text)) (m.start, m.end, const Color(0xff9a9794)),
      if (_keys)
        for (final m in _key.allMatches(text)) (m.start + m[1]!.length, m.end, const Color(0xffffa04d)),
    ]..sort((a, b) => a.$1 - b.$1);
    final parts = <TextSpan>[];
    var at = 0;
    for (final (start, end, color) in marks) {
      if (start < at) continue;
      parts
        ..add(TextSpan(text: text.substring(at, start)))
        ..add(TextSpan(text: text.substring(start, end), style: TextStyle(color: color)));
      at = end;
    }
    parts.add(TextSpan(text: text.substring(at)));
    return TextSpan(style: style, children: parts);
  }
}

class CodeEditor extends StatelessWidget {
  const CodeEditor(this.text, {super.key, required this.undo, this.readOnly = false});

  final TextEditingController text;
  final UndoHistoryController undo;
  final bool readOnly;

  @override
  Widget build(BuildContext context) => Glass(
      dark: true,
      radius: 24,
      child: LayoutBuilder(
          builder: (context, box) => ListenableBuilder(
              listenable: text,
              builder: (context, _) {
                final lines = text.text.split('\n');
                final digits = '${lines.length}'.length;
                final gutter = digits * 8.0 + 30;
                // Long lines scroll sideways, so that line numbers always match.
                final longest = lines.fold(0, (longest, line) => max(longest, line.length));
                final width = max(box.maxWidth - gutter, longest * 8.0 + 60);
                return Directionality(textDirection: TextDirection.ltr, child: SingleChildScrollView(
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      SizedBox(
                          width: gutter,
                          child: Padding(
                              padding: const EdgeInsets.only(right: 14),
                              child: ExcludeSemantics(
                                  child: Text([for (var i = 1; i <= lines.length; i++) i].join('\n'),
                                      textAlign: TextAlign.right,
                                      strutStyle: _strut,
                                      style: mono.copyWith(color: const Color(0xff9a9794)))))),
                      Expanded(
                          child: SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              child: SizedBox(
                                  width: width,
                                  child: TextField(
                                      controller: text,
                                      undoController: undo,
                                      readOnly: readOnly,
                                      maxLines: null,
                                      minLines: max(1, (box.maxHeight - 40) ~/ (13 * 1.6)),
                                      autocorrect: false,
                                      enableSuggestions: false,
                                      keyboardType: TextInputType.multiline,
                                      style: mono,
                                      strutStyle: _strut,
                                      decoration: const InputDecoration.collapsed(hintText: ''))))),
                    ])));
              })));

  static const _strut = StrutStyle(fontFamily: 'JetBrainsMono', fontSize: 13, height: 1.6, forceStrutHeight: true);
}

/// Lines of [before] and [after] as (mark, text), where mark is '-', '+' or ' '.
List<(String, String)> differences(String before, String after) {
  final a = before.split('\n'), b = after.split('\n');
  var start = 0;
  while (start < a.length && start < b.length && a[start] == b[start]) {
    start++;
  }
  var tail = 0;
  while (tail < a.length - start && tail < b.length - start && a[a.length - 1 - tail] == b[b.length - 1 - tail]) {
    tail++;
  }
  final x = a.sublist(start, a.length - tail), y = b.sublist(start, b.length - tail);
  final middle = <(String, String)>[];
  if (x.length * y.length > 1000000) {
    middle
      ..addAll([for (final line in x) ('-', line)])
      ..addAll([for (final line in y) ('+', line)]);
  } else {
    // Longest common subsequence, filled from the end.
    final table = List.generate(x.length + 1, (_) => List.filled(y.length + 1, 0));
    for (var i = x.length - 1; i >= 0; i--) {
      for (var j = y.length - 1; j >= 0; j--) {
        table[i][j] = x[i] == y[j] ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1]);
      }
    }
    var i = 0, j = 0;
    while (i < x.length || j < y.length) {
      if (i < x.length && j < y.length && x[i] == y[j]) {
        middle.add((' ', x[i]));
        i++;
        j++;
      } else if (j == y.length || i < x.length && table[i + 1][j] >= table[i][j + 1]) {
        middle.add(('-', x[i++]));
      } else {
        middle.add(('+', y[j++]));
      }
    }
  }
  if (middle.isEmpty) return const [];
  return [
    for (final line in a.sublist(max(0, start - 3), start)) (' ', line),
    ...middle,
    for (final line in a.sublist(a.length - tail, min(a.length, a.length - tail + 3))) (' ', line),
  ];
}

class Changes extends StatelessWidget {
  const Changes(this.before, this.after, {super.key});

  final String before, after;

  @override
  Widget build(BuildContext context) {
    final lines = differences(before, after);
    if (lines.isEmpty) return Text(tr('No changes.'), style: small);
    return SelectableText.rich(TextSpan(style: mono, children: [
      for (final (mark, text) in lines)
        TextSpan(
            text: '$mark $text\n',
            style: TextStyle(
                color: switch (mark) { '-' => Tint.removed, '+' => Tint.added, _ => const Color(0xffb5b2af) })),
    ]), textDirection: TextDirection.ltr);
  }
}

/// Enough Markdown for a README: headings, lists, code and paragraphs.
List<Widget> markdown(String source) {
  final result = <Widget>[];
  final paragraph = <String>[];
  void flush() {
    if (paragraph.isEmpty) return;
    result.add(_words(paragraph.join(' ')));
    paragraph.clear();
  }

  final lines = source.split('\n');
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i].trimRight();
    if (line.trimLeft().startsWith('```')) {
      flush();
      final code = <String>[];
      while (++i < lines.length && !lines[i].trimLeft().startsWith('```')) {
        code.add(lines[i]);
      }
      result.add(Well(code.join('\n'), maxHeight: double.infinity, color: const Color(0xffffc896)));
    } else if (RegExp(r'^(#{1,6})\s+(.*)').firstMatch(line) case final m?) {
      flush();
      result.add(_words(m[2]!, TextStyle(fontSize: 26 - 3.0 * min(m[1]!.length - 1, 3), fontWeight: FontWeight.w600)));
    } else if (RegExp(r'^(\s*)(?:[-*+]|(\d+[.)]))\s+(.*)').firstMatch(line) case final m?) {
      flush();
      result.add(Padding(
          padding: EdgeInsetsDirectional.only(start: 4.0 + m[1]!.length * 8),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            SizedBox(width: 24, child: Text(m[2] ?? '•')),
            Expanded(child: _words(m[3]!)),
          ])));
    } else if (line.trim().isEmpty) {
      flush();
    } else {
      paragraph.add(line.trim());
    }
  }
  flush();
  return [for (final widget in result) Padding(padding: const EdgeInsets.only(bottom: 12), child: widget)];
}

Widget _words(String text, [TextStyle? style]) {
  final parts = <TextSpan>[];
  var at = 0;
  for (final m in RegExp(r'`([^`]+)`|\*\*([^*]+)\*\*|\[([^\]]+)\]\([^)]*\)').allMatches(text)) {
    parts.add(TextSpan(text: text.substring(at, m.start)));
    parts.add(m[1] != null
        ? TextSpan(text: m[1], style: const TextStyle(fontFamily: 'JetBrainsMono', color: Color(0xffffc896)))
        : m[2] != null
            ? TextSpan(text: m[2], style: const TextStyle(fontWeight: FontWeight.w700))
            : TextSpan(text: m[3], style: const TextStyle(color: Color(0xffffb273))));
    at = m.end;
  }
  parts.add(TextSpan(text: text.substring(at)));
  return SelectableText.rich(TextSpan(style: style, children: parts));
}

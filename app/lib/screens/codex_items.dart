import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/app_state.dart';
import '../core/i18n.dart';
import '../ui/code.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';

/// A small Markdown subset. Links are inert until the full destination is confirmed.
class ChatMarkdown extends StatelessWidget {
  const ChatMarkdown(this.source, {super.key});
  final String source;

  static final _tokens = RegExp(r'\*\*([^*\n]+)\*\*|`([^`\n]+)`|\[([^\]\n]+)\]\((https?://[^\s)]+)\)');
  static final _blocks = RegExp(r'^(#{1,6}) +|^(\s*)([-*+]|\d+\.) +');

  Iterable<InlineSpan> _inline(BuildContext context, String text) sync* {
    var start = 0;
    for (final match in _tokens.allMatches(text)) {
      if (match.start > start) yield TextSpan(text: text.substring(start, match.start));
      if (match[1] != null) {
        yield TextSpan(
          text: match[1],
          style: const TextStyle(fontWeight: FontWeight.bold),
        );
      } else if (match[2] != null) {
        yield TextSpan(
          text: match[2],
          style: mono.copyWith(backgroundColor: Tint.well),
        );
      } else {
        final url = match[4]!;
        yield WidgetSpan(
          alignment: PlaceholderAlignment.middle,
          child: Tap(
            onTap: () async {
              final device = Scope.read(context).device;
              if (await confirm(context, tr('Open in browser'), url, tr('Open now')) && context.mounted) {
                await attempt(context, () => device.open(url));
              }
            },
            child: Text(
              match[3]!,
              style: TextStyle(color: Look.hueOf(context).light, decoration: TextDecoration.underline),
            ),
          ),
        );
      }
      start = match.end;
    }
    if (start < text.length) yield TextSpan(text: text.substring(start));
  }

  Widget _code(BuildContext context, String language, String text) {
    final controller = CodeController('snippet.$language')..text = text;
    final span = controller.buildTextSpan(context: context, style: mono, withComposing: false);
    controller.dispose();
    return Container(
      decoration: BoxDecoration(color: Tint.well, borderRadius: BorderRadius.circular(16)),
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(child: Text(language, style: small)),
              Act(
                tr('Copy'),
                icon: Ico.clipboard,
                height: 38,
                onTap: () => Clipboard.setData(ClipboardData(text: text)),
              ),
            ],
          ),
          Text.rich(span, textDirection: TextDirection.ltr),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final parts = <Widget>[], lines = source.split('\n'), paragraph = <String>[];
    void flush() {
      if (paragraph.isEmpty) return;
      parts.add(Text.rich(TextSpan(children: _inline(context, paragraph.join('\n')).toList())));
      paragraph.clear();
    }

    for (var i = 0; i < lines.length; i++) {
      final line = lines[i], prefix = _blocks.firstMatch(line);
      if (line.startsWith('```')) {
        flush();
        final start = ++i;
        while (i < lines.length && !lines[i].startsWith('```')) {
          i++;
        }
        parts.add(_code(context, line.substring(3).trim(), lines.sublist(start, i).join('\n')));
      } else if (prefix?[1] != null) {
        flush();
        parts.add(
          Text.rich(TextSpan(children: _inline(context, line.substring(prefix!.end)).toList()), style: heading),
        );
      } else if (prefix != null) {
        final mark = prefix[3]!;
        paragraph.add("${prefix[2]}${mark.endsWith('.') ? mark : '•'} ${line.substring(prefix.end)}");
      } else {
        paragraph.add(line);
      }
    }
    flush();
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 6, children: parts);
  }
}

class ChatTurn extends StatelessWidget {
  const ChatTurn(this.turn, {super.key});
  final Json turn;

  Widget _item(Json row) {
    final text = row['text'] as String? ?? '';
    return switch (row['kind']) {
      'command' || 'files' => _Details(row, key: ValueKey(row['id'])),
      'user' => Container(
        margin: const EdgeInsetsDirectional.only(start: 28),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(color: Tint.line, borderRadius: BorderRadius.circular(20)),
        child: ChatMarkdown(text),
      ),
      'assistant' => ChatMarkdown(text),
      'plan' => Block(title: tr('Plan'), children: [ChatMarkdown(text)]),
      'reasoning' => Text(text, style: small),
      'search' => Item(icon: Ico.search, title: text),
      _ => Item(icon: Ico.code, title: text, detail: row['status'] as String?),
    };
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (turn['cut'] == true) Text(tr('Some content was cut off.'), style: small),
      for (final row in (turn['items'] as List).cast<Json>()) ...[
        Padding(padding: const EdgeInsets.symmetric(vertical: 8), child: _item(row)),
        if (row['cut'] == true) Text(tr('Some content was cut off.'), style: small),
      ],
      if (turn['error'] case final String error) Note(error, icon: Ico.warning),
    ],
  );
}

String _change(Json change) => [
  "${change['kind']} ${change['path']}",
  if ((change['move'] ?? '') != '') "→ ${change['move']}",
  change['diff'],
].join('\n');

class _Details extends StatefulWidget {
  const _Details(this.row, {super.key});
  final Json row;

  @override
  State<_Details> createState() => _DetailsState();
}

String? _status(Json row) => switch (row['status']) {
      'inProgress' => tr('Running'),
      'declined' => tr('denied'),
      'failed' when row['exit'] == null => tr('Operation failed'),
      _ => row['exit'] is int && row['exit'] != 0 ? tr('Code {code}', {'code': row['exit']}) : null,
    };

class _DetailsState extends State<_Details> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final row = widget.row, command = row['kind'] == 'command';
    final changes = (row['changes'] as List? ?? const []).cast<Json>();
    final detail = [if (!command && changes.isNotEmpty) changes.first['path'], ?_status(row)].join(' · ');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Item(
          icon: command ? Ico.terminal : Ico.file,
          title: command ? row['command'] as String : tr('Changes'),
          detail: detail.isEmpty ? null : detail,
          end: Icn(_expanded ? Ico.up : Ico.down),
          onTap: () => setState(() => _expanded = !_expanded),
        ),
        if (_expanded)
          if (command)
            Well("${row['command']}\n${row['output'] ?? ''}", maxHeight: 360)
          else
            for (final change in changes) Well(_change(change), maxHeight: 360),
      ],
    );
  }
}

class ChatRequest extends StatefulWidget {
  const ChatRequest(this.api, this.path, this.request, {super.key});
  final Api api;
  final String path;
  final Json request;
  @override
  State<ChatRequest> createState() => _ChatRequestState();
}

class _ChatRequestState extends State<ChatRequest> {
  final _fields = <String, TextEditingController>{};
  bool _busy = false;
  Json get request => widget.request;

  @override
  void dispose() {
    for (final controller in _fields.values) {
      controller.dispose();
    }
    super.dispose();
  }

  Future<void> _send(String decision) async {
    setState(() => _busy = true);
    final sent = await attempt(
      context,
      () => widget.api.call(
        'POST',
        '${widget.path}/requests/${segment(request['id'] as String)}',
        body: {
          'decision': decision,
          if (decision == 'allow' && request['kind'] == 'question')
            'answers': {for (final field in _fields.entries) field.key: field.value.text},
        },
      ),
    );
    if (!sent && mounted) setState(() => _busy = false);
  }

  String _detail() {
    final raw = request['detail'] as String;
    if (request['complete'] != true) return raw;
    final data = jsonDecode(raw) as Json;
    return [
      for (final entry in data.entries)
        if (entry.key == 'changes')
          ...(entry.value as List).cast<Json>().map(_change)
        else
          "${entry.key}: ${entry.value is String ? entry.value : const JsonEncoder.withIndent('  ').convert(entry.value)}",
    ].join('\n');
  }

  Widget _question(Json q) {
    final field = _fields.putIfAbsent(q['id'] as String, TextEditingController.new);
    final secret = q['isSecret'] == true;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text([?q['header'], q['question']].join('\n'), style: strong),
        for (final option in (q['options'] as List? ?? const []).cast<Json>())
          Tap(
            onTap: () => setState(() => field.text = option['label'] as String),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text([option['label'], ?option['description']].join('\n'), style: small),
            ),
          ),
        Field(
          field,
          hint: tr('Or write your own answer'),
          secret: secret,
          lines: secret ? 1 : 3,
          onChange: (_) => setState(() {}),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final complete = request['complete'] == true, question = request['kind'] == 'question';
    final questions = (request['questions'] as List? ?? const []).cast<Json>();
    final ready = !_busy && (!question || questions.every((q) => _fields[q['id']]?.text.trim().isNotEmpty == true));
    return Block(
      edge: Tint.edge,
      title: tr('Waiting for you'),
      children: [
        if (question && complete)
          for (final q in questions) _question(q)
        else
          Well(_detail(), maxHeight: double.infinity),
        if (!complete) Text(tr('This request is incomplete. You can only deny it.'), style: small),
        const SizedBox(height: 10),
        Row(
          spacing: 8,
          children: [
            Expanded(child: Act(tr('Deny'), onTap: _busy ? null : () => _send('deny'))),
            if (complete)
              Expanded(
                child: Act(
                  question ? tr('Answer') : tr('Allow'),
                  primary: true,
                  onTap: ready ? () => _send('allow') : null,
                ),
              ),
          ],
        ),
        if (complete && request['session'] == true)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Act(tr('Allow for this session'), onTap: _busy ? null : () => _send('allow_session')),
          ),
      ],
    );
  }
}

import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/app_state.dart';
import '../core/i18n.dart';
import '../core/page_work.dart';
import '../ui/agent.dart';
import '../ui/code.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/words.dart';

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
          style: mono.copyWith(backgroundColor: const Color(0x1fffffff)),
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
      decoration: BoxDecoration(
        color: Tint.well,
        border: Border.all(color: const Color(0x17ffffff)),
        borderRadius: BorderRadius.circular(16),
      ),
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

/// One turn: what was asked, the work folded into a line, the answer and the files it changed.
class ChatTurn extends StatelessWidget {
  const ChatTurn(this.turn, {super.key, this.running = false, this.folder});
  final Json turn;
  final bool running;
  final String? folder;

  @override
  Widget build(BuildContext context) {
    final items = (turn['items'] as List).cast<Json>();
    // Only the last words of a finished turn are the answer. The rest is work.
    final answer = running ? -1 : items.lastIndexWhere((row) => row['kind'] == 'assistant' && row['final'] != false);
    final parts = <Widget>[], work = <Json>[];
    final single = items.indexed.where((e) => e.$2['kind'] != 'user' && e.$1 != answer && !_changed(e.$2)).length;
    void flush() {
      if (work.isEmpty) return;
      parts.add(
        _Work([...work], key: ValueKey('work ${work.first['id']}'), folder: folder, seconds: work.length == single ? turn['seconds'] as num? : null),
      );
      work.clear();
    }

    for (final (i, row) in items.indexed) {
      final text = row['text'] as String? ?? '';
      if (row['kind'] == 'user') {
        flush();
        parts.add(
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: Container(
              margin: const EdgeInsetsDirectional.only(start: 46),
              padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 11),
              decoration: BoxDecoration(color: const Color(0xff303030), borderRadius: BorderRadius.circular(20)),
              child: IntrinsicWidth(child: ChatMarkdown(text)),
            ),
          ),
        );
      } else if (i == answer) {
        flush();
        parts.add(ChatMarkdown(text));
      } else if (row['kind'] == 'plan') {
        flush();
        parts.add(_Card(title: tr('Plan'), children: [Padding(padding: const EdgeInsets.fromLTRB(14, 0, 14, 12), child: ChatMarkdown(text))]));
      } else if (running) {
        parts.add(_Step(row, key: ValueKey(row['id']), folder: folder));
      } else if (!_changed(row)) {
        work.add(row);
      }
      if (row['cut'] == true) {
        flush();
        parts.add(Text(tr('Some content was cut off.'), style: small));
      }
    }
    flush();
    final changes = running ? const <Json>[] : _merged(items);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (turn['cut'] == true) Text(tr('Some content was cut off.'), style: small),
        for (final part in parts) Padding(padding: const EdgeInsets.symmetric(vertical: 6), child: part),
        if (changes.isNotEmpty)
          Padding(padding: const EdgeInsets.symmetric(vertical: 6), child: _Files(changes, folder: folder)),
        if (running && turn['state'] != 'waiting') _Elapsed(turn['started'] as num?),
        if (turn['error'] case final String error)
          Note(error, icon: Ico.warning)
        else if (!running && (turn['state'] == 'failed' || turn['status'] == 'failed'))
          Note(tr('Operation failed'), icon: Ico.warning),
        const SizedBox(height: 10),
      ],
    );
  }
}

/// Whether files were changed. A finished turn lists them once, below the answer.
bool _changed(Json row) => row['kind'] == 'files' && row['status'] != 'declined' && row['status'] != 'failed';

/// Codex runs everything through a shell. What it asked that shell to do says more in one line.
final _shell = RegExp(r'''^"?[^"']*?(?:powershell|pwsh|bash|zsh|sh)(?:\.exe)?"?(?: -NoProfile)? -(?:Command|l?c) (.+)$''', dotAll: true, caseSensitive: false);

String shortCommand(String command) {
  final inner = _shell.firstMatch(command)?[1]?.trim();
  if (inner == null) return command;
  final quoted = inner.length > 1 && inner[0] == inner[inner.length - 1] && '\'"'.contains(inner[0]);
  return quoted ? inner.substring(1, inner.length - 1) : inner;
}

/// The changes of a whole turn, one row for each file.
List<Json> _merged(List<Json> items) {
  final files = <Object?, Json>{};
  for (final row in items) {
    if (!_changed(row)) continue;
    for (final change in (row['changes'] as List? ?? const []).cast<Json>()) {
      final before = files[change['path']];
      files[change['path']] = before == null
          ? change
          : {
              ...change,
              'diff': [before['diff'], change['diff']].join('\n'),
              for (final key in ['added', 'removed'])
                if (before[key] is int && change[key] is int) key: (before[key] as int) + (change[key] as int),
            };
    }
  }
  return files.values.toList();
}

String _inside(String path, String? folder) =>
    folder != null && path.length > folder.length + 1 && path.toLowerCase().startsWith(folder.toLowerCase()) && '/\\'.contains(path[folder.length])
    ? path.substring(folder.length + 1)
    : path;

/// A finished turn does not need its steps on screen, only how long they took.
class _Work extends StatefulWidget {
  const _Work(this.rows, {super.key, this.seconds, this.folder});
  final List<Json> rows;
  final num? seconds;
  final String? folder;

  @override
  State<_Work> createState() => _WorkState();
}

class _WorkState extends State<_Work> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final seconds = widget.seconds, n = widget.rows.length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Tap(
          onTap: () => setState(() => _open = !_open),
          radius: 10,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 40),
            child: LayoutBuilder(builder: (context, limits) => Row(
              spacing: 7,
              children: [
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: limits.maxWidth - 40),
                  child: Text(
                    seconds == null ? trn(n, '{n} step', '{n} steps') : tr('Worked for {time}', {'time': took(seconds)}),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: small,
                  ),
                ),
                Fold(_open),
                Expanded(child: Container(height: 1, color: const Color(0x1affffff))),
              ],
            )),
          ),
        ),
        if (_open)
          for (final row in widget.rows) _Step(row, key: ValueKey(row['id']), folder: widget.folder),
      ],
    );
  }
}

/// Counts the seconds of the running turn.
class _Elapsed extends StatefulWidget {
  const _Elapsed(this.started);
  final num? started;

  @override
  State<_Elapsed> createState() => _ElapsedState();
}

class _ElapsedState extends State<_Elapsed> {
  late final PageWork _work;

  @override
  void initState() {
    super.initState();
    _work = PageWork(Scope.pageVisibilityOf(context), resume: () => setState(() {}), every: const Duration(seconds: 1));
    _work.start();
  }

  @override
  void dispose() {
    _work.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final started = widget.started;
    final seconds = started == null ? 0 : DateTime.now().millisecondsSinceEpoch / 1000 - started;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        spacing: 9,
        children: [
          Beat(color: Hue.blue.light, child: Dot(Hue.blue.light)),
          Expanded(
            child: Text(seconds < 1 ? tr('Running') : tr('Working for {time}', {'time': took(seconds)}), style: small),
          ),
        ],
      ),
    );
  }
}

String? _status(Json row) => switch (row['status']) {
  'inProgress' => tr('Running'),
  'declined' => tr('denied'),
  'failed' when row['exit'] == null => tr('Operation failed'),
  _ => row['exit'] is int && row['exit'] != 0 ? tr('Code {code}', {'code': row['exit']}) : null,
};

/// One thing Codex did or thought. A command and changed files open to their whole text.
class _Step extends StatefulWidget {
  const _Step(this.row, {super.key, this.folder});
  final Json row;
  final String? folder;

  @override
  State<_Step> createState() => _StepState();
}

class _StepState extends State<_Step> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final row = widget.row, text = row['text'] as String? ?? '';
    if (row['kind'] == 'assistant') {
      return Padding(padding: const EdgeInsets.symmetric(vertical: 6), child: ChatMarkdown(text));
    }
    if (row['kind'] == 'reasoning') {
      return text.isEmpty
          ? const SizedBox.shrink()
          : Padding(padding: const EdgeInsets.symmetric(vertical: 4), child: Text(text, style: small));
    }
    if (row['kind'] == 'files') {
      final changes = (row['changes'] as List? ?? const []).cast<Json>();
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: _Files(changes, folder: widget.folder, status: _status(row)),
      );
    }
    final command = row['kind'] == 'command';
    final end = [?_status(row), if (row['seconds'] case final num seconds when seconds >= 1) took(seconds)].join(' · ');
    final line = ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 40),
      child: Row(
        spacing: 9,
        children: [
          Icn(command ? Ico.terminal : (row['kind'] == 'search' ? Ico.search : Ico.code), size: 16, color: Tint.muted),
          Expanded(
            child: Text(
              command ? shortCommand(row['command'] as String) : text,
              textDirection: command ? TextDirection.ltr : null,
              maxLines: command ? 1 : 2,
              overflow: TextOverflow.ellipsis,
              style: command ? mono.copyWith(color: Tint.muted) : small,
            ),
          ),
          if (end.isNotEmpty) Text(end, style: small),
          if (command) Fold(_open),
        ],
      ),
    );
    if (!command) return line;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Tap(onTap: () => setState(() => _open = !_open), radius: 10, child: line),
        if (_open)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Well("${row['command']}\n${row['output'] ?? ''}", maxHeight: 360),
          ),
      ],
    );
  }
}

class _Card extends StatelessWidget {
  const _Card({required this.title, this.end, required this.children});
  final String title;
  final Widget? end;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Container(
    clipBehavior: Clip.antiAlias,
    decoration: BoxDecoration(
      color: Agent.codex.card,
      border: Border.all(color: const Color(0x1affffff)),
      borderRadius: BorderRadius.circular(16),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
          child: Row(spacing: 10, children: [Expanded(child: Text(title, style: strong.copyWith(fontSize: 14))), ?end]),
        ),
        ...children,
      ],
    ),
  );
}

/// Lines added and removed.
class _Lines extends StatelessWidget {
  const _Lines(this.added, this.removed);
  final Object? added, removed;

  @override
  Widget build(BuildContext context) => Text.rich(
    TextSpan(
      children: [
        if (added is int && added != 0) TextSpan(text: '+$added', style: const TextStyle(color: Tint.added)),
        if (removed is int && removed != 0)
          TextSpan(text: '  −$removed', style: const TextStyle(color: Tint.removed)),
      ],
    ),
    textDirection: TextDirection.ltr,
    style: mono,
  );
}

/// The changed files. Each one opens to its differences.
class _Files extends StatefulWidget {
  const _Files(this.changes, {this.folder, this.status});
  final List<Json> changes;
  final String? folder, status;

  @override
  State<_Files> createState() => _FilesState();
}

class _FilesState extends State<_Files> {
  final _open = <Object?>{};

  @override
  Widget build(BuildContext context) {
    final changes = widget.changes;
    int sum(String key) => changes.fold(0, (n, change) => n + (change[key] as int? ?? 0));
    return _Card(
      title: [trn(changes.length, '{n} file changed', '{n} files changed'), ?widget.status].join(' · '),
      end: _Lines(sum('added'), sum('removed')),
      children: [
        for (final change in changes) ...[
          Container(height: 1, color: const Color(0x14ffffff)),
          Tap(
            radius: 0,
            onTap: () => setState(() => _open.remove(change['path']) || _open.add(change['path'])),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              child: Row(
                spacing: 10,
                children: [
                  Expanded(
                    child: Text(
                      _inside('${change['path']}', widget.folder),
                      textDirection: TextDirection.ltr,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: mono,
                    ),
                  ),
                  _Lines(change['added'], change['removed']),
                  Fold(_open.contains(change['path'])),
                ],
              ),
            ),
          ),
          if (_open.contains(change['path'])) _Diff(_change(change)),
        ],
      ],
    );
  }
}

/// A difference with its lines in colour.
class _Diff extends StatelessWidget {
  const _Diff(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Container(
    color: Tint.well,
    constraints: const BoxConstraints(maxHeight: 360),
    child: SingleChildScrollView(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      child: Text.rich(
        TextSpan(
          children: [
            for (final line in text.split('\n'))
              TextSpan(
                text: '$line\n',
                style: TextStyle(
                  color: line.startsWith('+')
                      ? Tint.added
                      : line.startsWith('-')
                      ? Tint.removed
                      : null,
                ),
              ),
          ],
        ),
        textDirection: TextDirection.ltr,
        style: mono,
      ),
    ),
  );
}

String _change(Json change) => [
  "${change['kind']} ${change['path']}",
  if ((change['move'] ?? '') != '') "→ ${change['move']}",
  change['diff'],
].join('\n');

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

  /// The reason and the command first, then everything else the request holds.
  List<Widget> _details() {
    final raw = request['detail'] as String;
    if (request['complete'] != true) return [Well(raw, maxHeight: double.infinity)];
    final data = jsonDecode(raw) as Json, command = data['command'], reason = data['reason'];
    final rest = [
      for (final entry in data.entries)
        if (entry.key == 'changes')
          ...(entry.value as List).cast<Json>().map(_change)
        else if (entry.key != 'command' && !(entry.key == 'reason' && reason is String) && entry.value != null)
          "${entry.key}: ${entry.value is String ? entry.value : const JsonEncoder.withIndent('  ').convert(entry.value)}",
    ];
    return [
      if (reason is String && reason.isNotEmpty) Text(reason, style: small),
      if (command != null) Well(command is List ? command.join(' ') : '$command', maxHeight: double.infinity),
      if (rest.isNotEmpty) Well(rest.join('\n'), maxHeight: double.infinity),
    ];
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
    final session = complete && request['session'] == true;
    final deny = Flat(tr('Deny'), onTap: _busy ? null : () => _send('deny'));
    final always = Flat(tr('Allow for this session'), onTap: _busy ? null : () => _send('allow_session'));
    final allow = Flat(
      question ? tr('Answer') : tr('Allow'),
      agent: Agent.codex,
      onTap: ready ? () => _send('allow') : null,
    );
    return Container(
      margin: const EdgeInsets.only(top: 6),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Agent.codex.card,
        border: Border.all(color: Tint.edge.withValues(alpha: .6)),
        borderRadius: BorderRadius.circular(22),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10,
        children: [
          Text(switch (request['kind']) {
            'question' => tr('Codex has a question'),
            'command' => tr('Let Codex run this command?'),
            'files' => tr('Let Codex change these files?'),
            _ => tr('Give Codex this access?'),
          }, style: strong),
          if (question && complete)
            for (final q in questions) _question(q)
          else
            ..._details(),
          if (!complete) Text(tr('This request is incomplete. You can only deny it.'), style: small),
          LayoutBuilder(
            builder: (context, box) => box.maxWidth >= 480
                ? Row(
                    spacing: 8,
                    children: [
                      Expanded(child: deny),
                      if (session) Expanded(flex: 2, child: always),
                      if (complete) Expanded(child: allow),
                    ],
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 8,
                    children: [
                      Row(spacing: 8, children: [Expanded(child: deny), if (complete) Expanded(child: allow)]),
                      if (session) always,
                    ],
                  ),
          ),
        ],
      ),
    );
  }
}

import 'dart:convert';

import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/app_state.dart';
import '../core/i18n.dart';
import '../core/live.dart';
import '../ui/code.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/nav.dart';
import '../ui/words.dart';
import 'claude_remote.dart';
import 'codex.dart';

Ico agentIcon(Object? agent) => agent == 'claude' ? Ico.spark : Ico.code;

(String, bool) agentState(Object? state) => switch (state) {
      'waiting' || 'waiting_permission' || 'waiting_answer' => (tr('Waiting for you'), true),
      'working' => (tr('Running'), false),
      'idle' => (tr('Finish'), false),
      'finished' => (tr('Closed'), false),
      _ => (tr('Session open'), false),
    };

class AiScreen extends StatelessWidget {
  const AiScreen(this.live, {super.key});

  final Live live;

  @override
  Widget build(BuildContext context) {
    final nav = NavScope.of(context);
    final core = live.core;
    final chat = core?.has('codex_chat') == true, remote = core?.has('claude_remote') == true;
    return Gate(
      api: live.api,
      permission: 'agents',
      builder: (context) {
        if (!live.api.unlocked.value) {
          return Note(tr('Unlock to view this section.'), action: tr('Unlock'),
              onTap: () => attempt(context, () => live.api.unlock()));
        }
        if (chat && nav.thread != null) {
          return CodexChat(live, nav.thread!, key: ValueKey(nav.thread));
        }
        return Screen(title: tr('AI'), detail: live.api.machine.name, narrow: true, children: [
          for (final r in live.requests) RequestCard(live, r, key: ValueKey(r['id'])),
          for (final a in live.waitingAgents)
            if (!live.requests.any((r) => r['pane'] == a['pane']))
              Block(edge: Tint.edge, children: [
                Item(icon: agentIcon(a['agent']), lit: true,
                    title: tr('{agent} is waiting for you', {'agent': agentName(a['agent'])}),
                    detail: tr('{folder}, reply in the terminal', {'folder': shortPath(a['folder'] as String?)})),
                Act(tr('Open session terminal'), primary: true,
                    onTap: () => enter(context, live.api.machine, Section.terminal, (n) => n.session = a['session'] as String)),
              ]),
          if (!chat && !remote) Note(tr('Update the core to use Codex chat and Claude Remote Control.')),
          if (chat) CodexThreads(live),
          if (remote) ClaudeRemote(live),
          if (core?.has('agents') ?? true) Block(children: [Usage(live)]),
        ]);
      },
    );
  }
}

/// How much of each plan is left.
class Usage extends StatelessWidget {
  const Usage(this.live, {super.key, this.stacked = false});

  final Live live;
  final bool stacked;

  static String _name(String window) => switch (window) {
        'five_hour' => tr('5 hours'),
        'seven_day' => tr('Week'),
        'monthly' => tr('Month'),
        _ when window.endsWith('_minutes') => span((int.tryParse(window.split('_').first) ?? 0) * 60),
        _ => window.replaceAll('_', ' '),
      };

  Widget _one(String agent, Json? usage) {
    final windows = (usage?['windows'] as Json? ?? const {}).cast<String, dynamic>();
    final read = usage?['read_at'] as num?;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(children: [
        Expanded(child: Text(agent == 'claude' ? 'Claude' : 'Codex', style: strong)),
        Text(windows.isEmpty ? '' : tr('remaining'), style: small),
      ]),
      if (windows.isEmpty) Text(tr('No usage data yet'), style: small),
      for (final MapEntry(:key, :value) in windows.entries)
        if (value case {'used_percent': final num used}) ...[
          const SizedBox(height: 7),
          Meter(_name(key), (100 - used).clamp(0, 100).toDouble()),
          if (value['resets_at'] case final num reset)
            Text(_soon(reset)
                ? tr('Resets {date}', {'date': when(fromSeconds(reset))})
                : tr('Resets {date} {time}', {'date': when(fromSeconds(reset)), 'time': clock(fromSeconds(reset))}),
                style: small.copyWith(fontSize: 12)),
        ],
      if (read != null && windows.isNotEmpty)
        Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(tr('Read {date}', {'date': when(fromSeconds(read))}), style: small.copyWith(fontSize: 12))),
    ]);
  }

  static bool _soon(num reset) => fromSeconds(reset).day == DateTime.now().day;

  @override
  Widget build(BuildContext context) => Load<Json>(
      api: live.api,
      every: const Duration(minutes: 1),
      from: (ask) => live.api.get('/agents/usage', ask: ask),
      builder: (context, data, _) {
        final claude = _one('claude', data['claude'] as Json?), codex = _one('codex', data['codex'] as Json?);
        return stacked
            ? Column(children: [claude, const SizedBox(height: 16), codex])
            : Padding(
                padding: const EdgeInsets.all(3),
                child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Expanded(child: claude),
                  const SizedBox(width: 22),
                  Expanded(child: codex),
                ]));
      });
}

/// A question or a permission the agent waits for. The buttons appear only when the whole request is on screen.
class RequestCard extends StatefulWidget {
  const RequestCard(this.live, this.request, {super.key});

  final Live live;
  final Json request;

  @override
  State<RequestCard> createState() => _RequestCardState();
}

class _RequestCardState extends State<RequestCard> {
  final _picked = <String, Set<String>>{};
  final _typed = <String, TextEditingController>{};
  var _busy = false;

  late final Json? _input = _parse(widget.request['input']);
  bool get _question => widget.request['kind'] == 'question';
  List<Json> get _questions => (_input?['questions'] as List? ?? const []).whereType<Json>().toList();
  bool get _whole => widget.request['truncated'] != true && widget.request['complete'] == true && _input != null;

  static Json? _parse(Object? text) {
    try {
      final value = jsonDecode('$text');
      return value is Json ? value : null;
    } on FormatException {
      return null;
    }
  }

  @override
  void dispose() {
    for (final text in _typed.values) {
      text.dispose();
    }
    super.dispose();
  }

  Object? _answer(Json question) {
    final key = question['question'] as String;
    final own = _typed[key]?.text.trim() ?? '', picked = _picked[key] ?? const <String>{};
    if (own.isNotEmpty) return own;
    if (picked.isEmpty) return null;
    return question['multiSelect'] == true ? picked.toList() : picked.first;
  }

  Future<void> _send(String decision) async {
    Map<String, Object>? answers;
    if (decision == 'allow' && _question) {
      answers = {for (final q in _questions) q['question'] as String: _answer(q)!};
    }
    setState(() => _busy = true);
    await attempt(context, () => widget.live.answer(widget.request['id'] as String, decision, answers));
    if (mounted) setState(() => _busy = false);
  }

  Widget _ask(Json question) {
    final key = question['question'] as String, many = question['multiSelect'] == true;
    final picked = _picked.putIfAbsent(key, () => {});
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Padding(padding: const EdgeInsetsDirectional.fromSTEB(4, 10, 4, 6), child: Text(key, style: strong)),
      for (final option in (question['options'] as List? ?? const []).whereType<Json>())
        Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Item(
                title: '${option['label']}',
                detail: option['description'] as String?,
                chosen: picked.contains(option['label']),
                end: picked.contains(option['label']) ? Icn(Ico.check, color: Look.hueOf(context).light) : null,
                onTap: () => setState(() {
                      final label = '${option['label']}';
                      final had = picked.contains(label);
                      if (!many) picked.clear();
                      had ? picked.remove(label) : picked.add(label);
                    }))),
      Field(_typed.putIfAbsent(key, TextEditingController.new),
          hint: tr('Or write your own answer'), lines: 3, onChange: (_) => setState(() {})),
    ]);
  }

  List<Widget> _permission() {
    final input = _input;
    if (input == null) return [Well('${widget.request['input']}')];
    if (input case {'old_string': final String before, 'new_string': final String after}) {
      return [
        Text(shortPath('${input['file_path']}'), style: small),
        const SizedBox(height: 6),
        Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(color: Tint.well, borderRadius: BorderRadius.circular(16)),
            child: Changes(before, after)),
        // Whatever else the call carries belongs to the decision too.
        for (final MapEntry(:key, :value) in input.entries)
          if (!const {'file_path', 'old_string', 'new_string'}.contains(key)) Text('$key: $value', style: small),
      ];
    }
    final command = input['command'];
    final rest = {for (final e in input.entries) if (e.key != 'command') e.key: e.value};
    return [
      if (command != null) Well(command is List ? command.join(' ') : '$command', maxHeight: 260),
      if (rest.isNotEmpty) ...[
        if (command != null) const SizedBox(height: 8),
        Well([
          for (final e in rest.entries) '${e.key}: ${e.value is String ? e.value : const JsonEncoder.withIndent('  ').convert(e.value)}'
        ].join('\n'), maxHeight: 260),
      ],
    ];
  }

  @override
  Widget build(BuildContext context) {
    final request = widget.request;
    final ready = !_busy && (!_question || _questions.isNotEmpty && _questions.every((q) => _answer(q) != null));
    return Block(edge: Tint.edge, children: [
      Item(
          icon: _question ? Ico.spark : Ico.warning,
          lit: true,
          title: _question ? tr('{agent} has a question', {'agent': agentName(request['agent'])}) : tr('Allow {tool} to run?', {'tool': request['tool']}),
          detail: '${agentName(request['agent'])}, ${shortPath(request['folder'] as String?)}'),
      const SizedBox(height: 6),
      if (_question && _whole)
        for (final question in _questions) _ask(question)
      else
        ..._permission(),
      const SizedBox(height: 12),
      if (!_whole) ...[
        Text(tr('This request is too long or lacks details. Answer in the terminal.'), style: small),
        const SizedBox(height: 10),
      ],
      Row(children: [
        Expanded(child: Act(tr('Deny'), onTap: _busy ? null : () => _send('deny'))),
        const SizedBox(width: 10),
        Expanded(
            child: _whole
                ? Act(_question ? tr('Answer') : tr('Allow'), primary: true, onTap: ready ? () => _send('allow') : null)
                : Act(tr('Go to terminal'), primary: true, onTap: _busy ? null : _terminal)),
      ]),
      if (_whole)
        Tap(
            onTap: _busy ? null : _terminal,
            child: Padding(
                padding: EdgeInsets.fromLTRB(0, 13, 0, 6),
                child: Text(tr('Answer in the terminal'), textAlign: TextAlign.center, style: TextStyle(color: Color(0xfffbb0f2))))),
    ]);
  }

  Future<void> _terminal() async {
    final live = widget.live, pane = widget.request['pane'];
    final session = live.agents.where((a) => a['pane'] == pane).firstOrNull?['session'] as String?;
    final nav = NavScope.read(context), machine = live.api.machine;
    final state = Scope.read(context);
    final route = ModalRoute.of(context);
    await _send('terminal');
    if (route is PopupRoute && route.isCurrent) route.navigator?.pop();
    await nav.go(() {
      if (state.selected != machine) nav.forget();
      state.select(machine);
      nav.section = Section.terminal;
      nav.session = session;
    });
  }
}

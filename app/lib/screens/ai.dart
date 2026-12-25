import 'dart:convert';

import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/app_state.dart';
import '../core/i18n.dart';
import '../core/live.dart';
import '../ui/agent.dart';
import '../ui/code.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/layouts.dart';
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

/// The agents at work or waiting on some machines, one row for each.
List<Widget> agentItems(BuildContext context, List<Live> all) => [
      for (final live in all)
        if (sectionsOf(live).contains(Section.ai))
          for (final a in [...live.agents, ...live.codex.where((r) => r['state'] == 'working' || r['state'] == 'waiting')])
            Item(
                icon: agentIcon(a['agent']),
                lit: agentState(a['state']).$2,
                beat: a['state'] == 'working' || agentState(a['state']).$2,
                title: agentName(a['agent']),
                detail: [
                  if (all.length > 1 || a['session'] == null) live.api.machine.name,
                  if (a['session'] != null) shortPath(a['folder'] as String?),
                ].join(': '),
                end: Pill(agentState(a['state']).$1, on: agentState(a['state']).$2),
                onTap: () => a['session'] == null
                    ? enter(context, live.api.machine, Section.ai, (n) => n.thread = a['id'] as String)
                    : enter(context, live.api.machine, Section.terminal, (n) => n.session = a['session'] as String)),
    ];

class AiScreen extends StatelessWidget {
  const AiScreen(this.live, {super.key});

  final Live live;

  @override
  Widget build(BuildContext context) => switch (NavScope.of(context).room) {
        'claude' => ClaudeRoom(live),
        'codex' => CodexRoom(live),
        _ => Gate(
            api: live.api,
            permission: 'agents',
            builder: (context) => live.api.unlocked.value ? _Home(live) : lockedNote(context, live)),
      };
}

/// Shown when the core locked itself again while the page was open.
Widget lockedNote(BuildContext context, Live live) => Note(tr('Unlock to view this section.'),
    action: tr('Unlock'), onTap: () => attempt(context, () => live.api.unlock()));

/// Two large buttons with what is left of each plan, then whatever was used last.
class _Home extends StatelessWidget {
  const _Home(this.live);

  final Live live;

  @override
  Widget build(BuildContext context) {
    final nav = NavScope.read(context), core = live.core;
    final chat = core?.has('codex_chat') == true, remote = core?.has('claude_remote') == true;
    final usage = core?.has('ai_usage') == true || core?.has('agents') == true;
    return Quietly(
      live.api,
      [if (usage) '/agents/usage', if (remote) '/claude/remote', if (chat) '/codex/threads'],
      builder: (context, answers) {
        final rest = [...answers];
        final left = usage ? rest.removeAt(0) : null, claude = remote ? rest.removeAt(0) : null;
        final threads = ((chat ? rest.removeAt(0) : null)?['threads'] as List? ?? const []).cast<Json>();
        final folders = (claude?['folders'] as List? ?? const []).where((f) => f['wanted'] == true).length;
        final states = {for (final r in live.codex) r['id']: r['state']};
        final working = states.values.where((state) => state == 'working').length;
        int asked(String agent) => live.requests.where((r) => r['agent'] == agent).length;
        final rows = layoutOf(context, Part.ai) == Layout.rows;
        final cards = [
          _AgentCard(
            Agent.claude,
            slim: rows,
            usage: usage ? (left?['claude'] as Json?) ?? const {} : null,
            detail: folders > 0 ? trn(folders, '{n} folder on', '{n} folders on') : null,
            waiting: asked('claude'),
            onTap: remote ? () => nav.openRoom('claude') : null,
          ),
          _AgentCard(
            Agent.codex,
            slim: rows,
            usage: usage ? (left?['codex'] as Json?) ?? const {} : null,
            detail: working > 0 ? trn(working, '{n} running', '{n} running') : null,
            waiting: asked('codex') + live.waitingChats.length,
            onTap: chat ? () => nav.openRoom('codex') : null,
          ),
        ];
        final recent = [
          for (final row in threads.take(rows ? 20 : 5))
            ThreadRow(
              threadTitle(row),
              time: '${baseName(row['folder'] as String)} · ${when(fromSeconds(row['updated'] as num))}',
              state: states[row['id']] ?? row['state'],
              onTap: () => nav.openThread(row['id'] as String),
            ),
        ];
        return Screen(title: tr('AI'), detail: wide(context) ? null : live.api.machine.name, children: [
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
          if (rows && wide(context))
            Row(crossAxisAlignment: CrossAxisAlignment.start, spacing: 16, children: [
              Expanded(
                  flex: 7,
                  child: Block(title: tr('Recent'), children: recent.isEmpty ? [Note(tr('Nothing here yet.'), icon: Ico.spark)] : recent)),
              Expanded(flex: 5, child: Column(spacing: 14, children: cards)),
            ])
          else if (wide(context))
            IntrinsicHeight(
                child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 16, children: [
              for (final card in cards) Expanded(child: card),
            ]))
          else
            ...cards,
          if (recent.isNotEmpty && !(rows && wide(context)))
            wide(context)
                ? Block(title: tr('Recent'), children: recent)
                : Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                    Padding(
                        padding: const EdgeInsetsDirectional.fromSTEB(12, 4, 12, 4),
                        child: Text(tr('Recent'), style: heading)),
                    ...recent,
                  ]),
        ]);
      },
    );
  }
}

class _AgentCard extends StatelessWidget {
  const _AgentCard(this.agent, {this.slim = false, required this.usage, this.detail, required this.waiting, required this.onTap});

  final Agent agent;

  /// A pane like any other instead of the large coloured card.
  final bool slim;

  /// Null when this core does not read it.
  final Json? usage;
  final String? detail;
  final int waiting;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    if (slim) {
      return Block(hue: agent == Agent.claude ? Hue.orange : Hue.indigo, children: [
        Item(
            picture: AgentMark(agent, size: 44),
            title: agent.title,
            detail: [?detail, if (waiting > 0) trn(waiting, '{n} waiting for you', '{n} waiting for you')].join(' · '),
            end: onTap == null ? null : const Icn(Ico.next),
            onTap: onTap),
        if (usage != null)
          Padding(
              padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
              child: Quota(usage, hue: agent == Agent.claude ? Hue.orange : Hue.indigo)),
      ]);
    }
    final card = Container(
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
            gradient: LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: agent.face),
            border: Border.all(color: const Color(0x38ffffff)),
            borderRadius: BorderRadius.circular(32)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(children: [
            AgentMark(agent),
            const SizedBox(width: 14),
            Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(agent.title, style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w700, height: 1.25)),
              if (detail != null || waiting > 0)
                Wrap(spacing: 8, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
                  if (detail != null) Text(detail!, style: const TextStyle(fontSize: 14, height: 1.4)),
                  if (waiting > 0)
                    Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                        decoration: BoxDecoration(color: const Color(0xb3221a08), borderRadius: BorderRadius.circular(12)),
                        child: Text(trn(waiting, '{n} waiting for you', '{n} waiting for you'),
                            style: const TextStyle(fontSize: 13, height: 1.35, fontWeight: FontWeight.w600, color: Tint.edge))),
                ]),
            ])),
            if (onTap != null) const Icn(Ico.next, size: 24),
          ]),
          if (usage != null) ...[const SizedBox(height: 18), Quota(usage)],
        ]));
    return onTap == null ? card : Tap(onTap: onTap, radius: 32, child: card);
  }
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
                child: Text(tr('Answer in the terminal'), textAlign: TextAlign.center, style: TextStyle(color: Look.hueOf(context, Hue.fuchsia).light)))),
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

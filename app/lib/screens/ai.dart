import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/app_state.dart';
import '../core/live.dart';
import '../ui/code.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/nav.dart';
import '../ui/term_view.dart';
import '../ui/words.dart';
import 'files.dart';
import 'terminal.dart';

Ico agentIcon(Object? agent) => agent == 'claude' ? Ico.spark : Ico.code;

(String, bool) agentState(Object? state) => switch (state) {
      'waiting_permission' || 'waiting_answer' => ('Chờ bạn', true),
      'working' => ('Đang chạy', false),
      'idle' => ('Xong', false),
      'finished' => ('Đã đóng', false),
      _ => ('Đang mở', false),
    };

class AiScreen extends StatelessWidget {
  const AiScreen(this.live, {super.key});

  final Live live;

  @override
  Widget build(BuildContext context) {
    final nav = NavScope.of(context);
    final chosen = live.agents.where((a) => a['pane'] == nav.agentPane).firstOrNull;
    if (wide(context)) {
      return Gate(
          api: live.api,
          permission: 'agents',
          builder: (context) => LayoutBuilder(builder: (context, box) {
            final roomy = box.maxWidth >= 1000;
            final current = chosen ?? live.waitingAgents.firstOrNull ?? live.agents.firstOrNull;
            return Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              SizedBox(
                  width: 270,
                  child: Panel(
                      title: 'Phiên AI',
                      end: Round(Ico.plus,
                          size: 44,
                          on: true,
                          label: 'Mở AI mới',
                          onTap: () => sheet<void>(context, title: 'Mở AI', builder: (_) => _Start(live, nav: nav))),
                      child: ListView(children: [
                        for (final agent in live.agents) _row(nav, agent, agent == current),
                        if (live.agents.isEmpty) const Note('Chưa có Claude Code hay Codex nào đang chạy.'),
                        const SizedBox(height: 16),
                        Usage(live, stacked: true),
                        const SizedBox(height: 16),
                        Recent(live),
                      ]))),
              const SizedBox(width: 16),
              Expanded(
                  child: current == null
                      ? Glass(
                          child: Center(
                              child: SizedBox(width: 380, child: SingleChildScrollView(child: _Start(live, nav: nav)))))
                      : AgentView(live, current, key: ValueKey(current['pane']), asks: !roomy)),
              if (roomy && live.requests.isNotEmpty) ...[
                const SizedBox(width: 16),
                SizedBox(
                    width: 330,
                    child: ListView(children: [
                      for (final r in live.requests) ...[
                        RequestCard(live, r, key: ValueKey(r['id'])),
                        const SizedBox(height: 14)
                      ],
                    ])),
              ],
            ]);
          }));
    }
    if (chosen != null) return AgentView(live, chosen, key: ValueKey(chosen['pane']));
    return Screen(
        title: 'AI',
        detail: 'Claude Code và Codex trên ${live.api.machine.name}',
        body: Gate(
            api: live.api,
            permission: 'agents',
            builder: (context) => ListView(padding: const EdgeInsets.fromLTRB(20, 0, 20, 112), children: [
                  for (final part in [
                    for (final r in live.requests) RequestCard(live, r, key: ValueKey(r['id'])),
                    // Some agents wait in their own terminal without a request the app can answer.
                    for (final a in live.waitingAgents)
                      if (!live.requests.any((r) => r['pane'] == a['pane']))
                        Block(edge: Tint.edge, children: [
                          Item(
                              icon: agentIcon(a['agent']),
                              lit: true,
                              title: '${agentName(a['agent'])} đang chờ bạn',
                              detail: '${shortPath(a['folder'] as String?)}, trả lời trong terminal'),
                          const SizedBox(height: 6),
                          Act('Mở terminal của phiên',
                              primary: true, onTap: () => nav.go(() => nav.agentPane = a['pane'] as String)),
                        ]),
                    Block(children: [_Start(live, nav: nav)]),
                    if (live.agents.isNotEmpty)
                      Block(children: ruled([for (final agent in live.agents) _row(nav, agent, false, badge: true)])),
                    Block(children: [Usage(live)]),
                    Recent(live),
                  ]) ...[part, const SizedBox(height: 14)],
                ])));
  }

  Widget _row(Nav nav, Json agent, bool chosen, {bool badge = false}) {
    final (text, lit) = agentState(agent['state']);
    return Item(
        icon: agentIcon(agent['agent']),
        lit: lit,
        beat: lit || agent['state'] == 'working',
        chosen: chosen,
        title: agentName(agent['agent']),
        detail: badge ? shortPath(agent['folder'] as String?) : '${shortPath(agent['folder'] as String?)}\n$text',
        end: badge ? Pill(text, on: lit) : null,
        onTap: () => nav.go(() => nav.agentPane = agent['pane'] as String));
  }
}

Future<void> startAgent(BuildContext context, Live live, Nav nav, String agent, String folder, {String? resume}) =>
    attempt(context, () async {
      final started = await live.api
          .call('POST', '/agents/start', body: {'agent': agent, 'folder': folder, 'resume': ?resume}) as Json;
      // The agent shows up once its program runs, so look a few times before falling back to the terminal.
      for (var i = 0; i < 6; i++) {
        await live.loadWork();
        final found = agentIn(live, started['session']);
        if (found != null) {
          await nav.go(() {
            nav.section = Section.ai;
            nav.agentPane = found['pane'] as String;
          });
          return;
        }
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
      await nav.go(() {
        nav.section = Section.terminal;
        nav.session = started['session'] as String;
      });
    });

class _Start extends StatefulWidget {
  const _Start(this.live, {required this.nav});

  final Live live;
  final Nav nav;

  @override
  State<_Start> createState() => _StartState();
}

class _StartState extends State<_Start> {
  late String? _folder = widget.nav.folder;
  String? _starting;

  Future<void> _start(String agent) async {
    // On a wide window this sits in a dialog, which must close once the agent is up.
    final route = ModalRoute.of(context);
    setState(() => _starting = agent);
    await attempt(context, () async {
      final folder = _folder ?? await firstPlace(widget.live.api);
      if (mounted) await startAgent(context, widget.live, widget.nav, agent, folder);
    });
    if (!mounted) return;
    setState(() => _starting = null);
    if (route is PopupRoute && route.isCurrent) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          const Text('Mở trong', style: strong),
          const SizedBox(width: 12),
          Expanded(
              child: Tap(
                  onTap: () async {
                    final folder = await sheet<String>(context,
                        title: 'Chọn thư mục', builder: (_) => FolderPicker(widget.live.api, start: _folder));
                    if (folder != null && mounted) setState(() => _folder = widget.nav.folder = folder);
                  },
                  child: Container(
                      height: 44,
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      decoration:
                          BoxDecoration(color: const Color(0x24ffffff), borderRadius: BorderRadius.circular(22)),
                      child: Row(children: [
                        const Icn(Ico.folder, size: 18),
                        const SizedBox(width: 8),
                        Expanded(
                            child: Text(_folder == null ? 'Thư mục nhà' : shortPath(_folder),
                                maxLines: 1, overflow: TextOverflow.ellipsis)),
                        const Icn(Ico.next, size: 18),
                      ])))),
        ]),
        const SizedBox(height: 12),
        Load<Json>(
            api: widget.live.api,
            from: (ask) => widget.live.api.get('/agents/installed', ask: ask),
            builder: (context, data, _) => Row(children: [
                  for (final (i, agent) in const ['claude', 'codex'].indexed) ...[
                    if (i > 0) const SizedBox(width: 10),
                    Expanded(
                        child: Act(
                            data[agent]?['installed'] != true
                                ? 'Chưa có ${agent == 'claude' ? 'Claude' : 'Codex'}'
                                : _starting == agent
                                    ? 'Đang mở…'
                                    : agentName(agent),
                            icon: data[agent]?['installed'] == true ? agentIcon(agent) : null,
                            primary: i == 0,
                            onTap: data[agent]?['installed'] == true && _starting == null ? () => _start(agent) : null)),
                  ],
                ])),
      ]);
}

/// How much of each plan is left.
class Usage extends StatelessWidget {
  const Usage(this.live, {super.key, this.stacked = false});

  final Live live;
  final bool stacked;

  static String _name(String window) => switch (window) {
        'five_hour' => '5 giờ',
        'seven_day' => 'Tuần',
        'monthly' => 'Tháng',
        _ when window.endsWith('_minutes') => span((int.tryParse(window.split('_').first) ?? 0) * 60),
        _ => window.replaceAll('_', ' '),
      };

  Widget _one(String agent, Json? usage) {
    final windows = (usage?['windows'] as Json? ?? const {}).cast<String, dynamic>();
    final read = usage?['read_at'] as num?;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(children: [
        Expanded(child: Text(agent == 'claude' ? 'Claude' : 'Codex', style: strong)),
        Text(windows.isEmpty ? '' : 'còn lại', style: small),
      ]),
      if (windows.isEmpty) const Text('Chưa có số liệu', style: small),
      for (final MapEntry(:key, :value) in windows.entries)
        if (value case {'used_percent': final num used}) ...[
          const SizedBox(height: 7),
          Meter(_name(key), (100 - used).clamp(0, 100).toDouble()),
          if (value['resets_at'] case final num reset)
            Text('Đầy lại ${when(fromSeconds(reset))}${_soon(reset) ? '' : ' ${clock(fromSeconds(reset))}'}',
                style: small.copyWith(fontSize: 12)),
        ],
      if (read != null && windows.isNotEmpty)
        Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text('Đọc lúc ${when(fromSeconds(read))}', style: small.copyWith(fontSize: 12))),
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

/// Conversations that can be picked up again.
class Recent extends StatelessWidget {
  const Recent(this.live, {super.key});

  final Live live;

  @override
  Widget build(BuildContext context) => Load<Json>(
      api: live.api,
      from: (ask) => live.api.get('/agents/recent', ask: ask),
      builder: (context, data, _) {
        final rows = [
          for (final s in (data['sessions'] as List).cast<Json>())
            if (s['folder'] != null) s
        ].take(5);
        if (rows.isEmpty) return const SizedBox.shrink();
        return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const Padding(padding: EdgeInsets.fromLTRB(4, 0, 0, 6), child: Text('Mở lại cuộc trước', style: strong)),
          for (final s in rows)
            Item(
                icon: agentIcon(s['agent']),
                title: shortPath(s['folder'] as String),
                detail: '${agentName(s['agent'])}, ${s['updated'] is num ? when(fromSeconds(s['updated'] as num)) : ''}',
                onTap: () => startAgent(context, live, NavScope.read(context), s['agent'] as String, s['folder'] as String,
                    resume: s['id'] as String)),
        ]);
      });
}

/// One agent: what it asks, its terminal and a box to write to it.
class AgentView extends StatefulWidget {
  const AgentView(this.live, this.agent, {super.key, this.asks = true});

  final Live live;
  final Json agent;

  /// Whether to show its requests here, when no column beside it does.
  final bool asks;

  @override
  State<AgentView> createState() => _AgentViewState();
}

class _AgentViewState extends State<AgentView> {
  final _control = TermControl();
  final _message = TextEditingController();
  String? _sending;
  late final Future<void> _ready = _show();

  Api get _api => widget.live.api;

  /// Brings the agent's own window and pane to the front, in case the session holds others.
  Future<void> _show() async {
    final agent = widget.agent;
    if (agent['window'] == null) return;
    final window =
        '/terminal/sessions/${segment(agent['session'] as String)}/windows/${segment(agent['window'] as String)}';
    try {
      await _api.call('POST', '$window/select');
      await _api.call('POST', '$window/panes/${segment(agent['pane'] as String)}/select');
    } on ApiError {
      // The terminal below says what is wrong.
    }
  }

  @override
  void dispose() {
    _control.dispose();
    _message.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final text = _message.text.trim();
    if (text.isEmpty) return;
    _message.clear();
    await _control.submit(text);
  }

  Future<void> _paste() async {
    final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
    if (text != null) _control.paste(text);
  }

  Future<void> _attach() async {
    final device = Scope.read(context).device;
    await attempt(context, () async {
      for (final path in await device.pickFiles()) {
        final name = baseName(path);
        final entry = await _api.upload(File(path), name, {'pane': widget.agent['pane'] as String},
            progress: (part) => mounted ? setState(() => _sending = '$name ${(part * 100).round()}%') : null);
        if (entry['pasted'] != true && mounted) say(context, 'Đã gửi vào ${shortPath(entry['path'] as String)}');
      }
    });
    if (mounted) setState(() => _sending = null);
  }

  Future<void> _stop() async {
    final live = widget.live, name = agentName(widget.agent['agent']);
    final session = live.sessions.where((s) => s['id'] == widget.agent['session']).firstOrNull;
    if (!await confirm(context, 'Dừng $name?', 'Cuộc trò chuyện vẫn được lưu và mở lại được sau.', 'Dừng') || !mounted) return;
    await attempt(context, () async {
      // The session was made for this agent when it has one window; otherwise only the agent's pane closes.
      final path = '/terminal/sessions/${segment(widget.agent['session'] as String)}';
      try {
        await _api.call('DELETE',
            '$path/windows/${segment(widget.agent['window'] as String)}/panes/${segment(widget.agent['pane'] as String)}');
      } on ApiError catch (error) {
        if (error.code != 'last_window' || session == null) rethrow;
        await _api.call('DELETE', path, body: {'confirm': session['name']});
      }
      await live.loadWork();
    });
  }

  @override
  Widget build(BuildContext context) {
    final live = widget.live, agent = widget.agent, nav = NavScope.read(context), big = wide(context);
    final typing = MediaQuery.viewInsetsOf(context).bottom > 0;
    final (state, lit) = agentState(agent['state']);
    final mine = [for (final r in live.requests) if (r['pane'] == agent['pane']) r];
    final term = Glass(
        dark: true,
        radius: 24,
        padding: const EdgeInsets.all(8),
        child: FutureBuilder(
            future: _ready,
            builder: (context, done) => done.connectionState != ConnectionState.done
                ? const Busy()
                : !live.api.can('terminal')
                    ? const Note('Thiết bị này chưa được cấp quyền terminal.', icon: Ico.lock)
                    : SessionTerm(live, agent['session'] as String, control: _control)));
    final input = Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
      Round(Ico.clip, label: 'Gửi file hoặc ảnh', onTap: _sending == null ? _attach : null),
      const SizedBox(width: 8),
      Expanded(
          child: Field(_message,
              hint: _sending ?? 'Nhắn cho ${agent['agent'] == 'claude' ? 'Claude' : 'Codex'}',
              lines: 4,
              onSubmit: (_) => _send())),
      const SizedBox(width: 8),
      Round(Ico.send, label: 'Gửi', on: true, onTap: _send),
    ]);
    final body = LayoutBuilder(
        builder: (context, box) => Column(children: [
              if (widget.asks && mine.isNotEmpty && !typing) ...[
                ConstrainedBox(
                    constraints: BoxConstraints(maxHeight: box.maxHeight * .62),
                    child: SingleChildScrollView(
                        child: RequestCard(live, mine.first, key: ValueKey(mine.first['id'])))),
                const SizedBox(height: 10),
              ],
              Expanded(child: term),
            ]));
    if (big) {
      return Panel(
          title: agentName(agent['agent']),
          detail: '${live.api.machine.name}, ${shortPath(agent['folder'] as String?)}',
          end: Row(children: [Pill(state, on: lit), const SizedBox(width: 10), Act('Dừng phiên', height: 44, onTap: _stop)]),
          child: Column(children: [Expanded(child: body), const SizedBox(height: 14), input]));
    }
    return Column(children: [
      Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 12),
          child: Row(children: [
            Round(Ico.back, label: 'Quay lại', onTap: nav.back),
            const SizedBox(width: 12),
            Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(agentName(agent['agent']), style: heading.copyWith(fontSize: 19)),
              Text('${shortPath(agent['folder'] as String?)}, ${state.toLowerCase()}',
                  maxLines: 1, overflow: TextOverflow.ellipsis, style: small),
            ])),
            Round(Ico.power, label: 'Dừng phiên', onTap: _stop),
            const SizedBox(width: 10),
            Round(Ico.terminal,
                label: 'Mở terminal đầy đủ',
                onTap: () => nav.go(() {
                      nav.section = Section.terminal;
                      nav.session = agent['session'] as String;
                    })),
          ])),
      Expanded(child: Padding(padding: const EdgeInsets.symmetric(horizontal: 14), child: body)),
      if (live.api.can('terminal')) ...[const SizedBox(height: 8), AgentKeys(_control, onPaste: _paste)],
      Padding(padding: const EdgeInsets.fromLTRB(14, 8, 14, 0), child: input),
      SizedBox(height: typing ? 8 : 100),
    ]);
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
      Padding(padding: const EdgeInsets.fromLTRB(4, 10, 4, 6), child: Text(key, style: strong)),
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
          hint: 'Hoặc tự viết câu trả lời', lines: 3, onChange: (_) => setState(() {})),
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
          title: _question ? '${agentName(request['agent'])} hỏi bạn' : 'Cho chạy ${request['tool']}?',
          detail: '${agentName(request['agent'])}, ${shortPath(request['folder'] as String?)}'),
      const SizedBox(height: 6),
      if (_question && _whole)
        for (final question in _questions) _ask(question)
      else
        ..._permission(),
      const SizedBox(height: 12),
      if (!_whole) ...[
        const Text('Yêu cầu này quá dài hoặc thiếu chi tiết, nên cần trả lời trong terminal.', style: small),
        const SizedBox(height: 10),
      ],
      Row(children: [
        Expanded(child: Act('Từ chối', onTap: _busy ? null : () => _send('deny'))),
        const SizedBox(width: 10),
        Expanded(
            child: _whole
                ? Act(_question ? 'Trả lời' : 'Cho phép', primary: true, onTap: ready ? () => _send('allow') : null)
                : Act('Qua terminal', primary: true, onTap: _busy ? null : _terminal)),
      ]),
      if (_whole)
        Tap(
            onTap: _busy ? null : _terminal,
            child: const Padding(
                padding: EdgeInsets.fromLTRB(0, 13, 0, 6),
                child: Text('Để trả lời trong terminal', textAlign: TextAlign.center, style: TextStyle(color: Color(0xfffbb0f2))))),
    ]);
  }

  Future<void> _terminal() async {
    final nav = NavScope.read(context), pane = widget.request['pane'] as String?;
    await _send('terminal');
    if (pane != null) await nav.go(() => nav.agentPane = pane);
  }
}

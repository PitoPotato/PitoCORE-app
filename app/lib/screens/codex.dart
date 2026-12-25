import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/app_state.dart';
import '../core/i18n.dart';
import '../core/live.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/nav.dart';
import '../ui/words.dart';
import 'codex_items.dart';
import 'files.dart';

String _state(Object? state) => switch (state) {
  'waiting' => tr('Waiting for you'),
  'working' => tr('Running'),
  'failed' => tr('Operation failed'),
  _ => tr('Idle'),
};

Widget _account(Live live, Widget Function(List<Json> models) ready) => Load<Json>(
  api: live.api,
  from: (ask) => live.api.get('/codex', ask: ask),
  builder: (context, data, reload) {
    if (data['signed_in'] == true) return ready((data['models'] as List).cast<Json>());
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Note(
          data['installed'] == true
              ? tr('Run codex login in a terminal on this machine.')
              : tr('Install Codex on this machine.'),
          action: tr('Go to terminal'),
          onTap: () => NavScope.read(context).open(Section.terminal),
        ),
        Act(tr('Try again'), onTap: reload),
      ],
    );
  },
);

/// The state of the running turn after one more frame, or null when the frame does not fit.
Json? chatFrame(Json before, Json next) {
  if (next['type'] == 'snapshot') return next;
  if (next['type'] != 'items' || next['turn'] != before['turn']) return null;
  final items = {for (final row in (before['items'] as List).cast<Json>()) row['id']: row};
  for (final row in (next['items'] as List).cast<Json>()) {
    items[row['id']] = row;
  }
  for (final part in (next['added'] as List).cast<Json>()) {
    final row = items[part['id']];
    if (row == null) continue;
    final field = row['kind'] == 'command' ? 'output' : 'text';
    var text = '${row[field] ?? ''}${part['text']}';
    if (field == 'output' && text.length > 32768) text = text.substring(text.length - 32768);
    items[part['id']] = {...row, field: text};
  }
  return {...before, 'items': items.values.toList()};
}

class CodexThreads extends StatelessWidget {
  const CodexThreads(this.live, {super.key});
  final Live live;

  @override
  Widget build(BuildContext context) => Block(
    title: 'Codex',
    children: [
      if (live.windows)
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: Text(tr('The ChatGPT app also has its own remote control for Codex.'), style: small),
        ),
      _account(live, (_) => _Threads(live)),
    ],
  );
}

class _Threads extends StatefulWidget {
  const _Threads(this.live);
  final Live live;
  @override
  State<_Threads> createState() => _ThreadsState();
}

class _ThreadsState extends State<_Threads> {
  final _search = TextEditingController();
  final _rows = <String, Json>{};
  Timer? _timer;
  String? _cursor;
  ApiError? _error;
  bool _loading = true, _creating = false;
  int _generation = 0;
  Live get live => widget.live;

  @override
  void initState() {
    super.initState();
    _fetch();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _search.dispose();
    super.dispose();
  }

  Future<void> _fetch({bool more = false}) async {
    final generation = ++_generation;
    final search = _search.text.trim();
    setState(() {
      _loading = true;
      _error = null;
      if (!more) _rows.clear();
    });
    try {
      final data = await live.api.get(
        '/codex/threads',
        query: {if (search.isNotEmpty) 'search': search, if (more) 'cursor': _cursor!},
      );
      if (!mounted || generation != _generation) return;
      for (final row in (data['threads'] as List).cast<Json>()) {
        _rows[row['id'] as String] = row;
      }
      _cursor = data['cursor'] as String?;
    } on ApiError catch (error) {
      if (generation == _generation) _error = error;
    } finally {
      if (mounted && generation == _generation) setState(() => _loading = false);
    }
  }

  void _open(String id) {
    final nav = NavScope.read(context);
    nav.go(() => nav.thread = id);
  }

  Future<void> _create() async {
    final path = await chooseAgentFolder(context, live);
    if (path == null || !mounted) return;
    setState(() => _creating = true);
    await attempt(context, () async {
      final data = await live.api.call(
        'POST',
        '/codex/threads',
        body: {'folder': path, ...Scope.read(context).chatSettings(live.api.machine.id)},
      ) as Json;
      if (mounted) _open(data['id'] as String);
    });
    if (mounted) setState(() => _creating = false);
  }

  @override
  Widget build(BuildContext context) {
    final states = {for (final r in live.codex) r['id']: r['state']};
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Act(tr('New conversation'), icon: Ico.plus, primary: true, onTap: _creating ? null : _create),
        const SizedBox(height: 10),
        Field(
          _search,
          icon: Ico.search,
          hint: tr('Search conversations'),
          onChange: (_) {
            _timer?.cancel();
            _generation++;
            _timer = Timer(const Duration(milliseconds: 300), _fetch);
          },
        ),
        for (final r in live.waitingChats)
          if (!_rows.containsKey(r['id']) && _search.text.isEmpty)
            Item(
              icon: Ico.bell,
              title: tr('Waiting for you'),
              detail: r['id'] as String,
              onTap: () => _open(r['id'] as String),
            ),
        ...ruled(
          _rows.entries.map((entry) {
            final row = entry.value, state = states[entry.key] ?? row['state'], title = row['title'] as String;
            final time = fromSeconds(row['updated'] as num);
            return Item(
              title: title.isEmpty ? tr('New conversation') : title,
              detail: '${shortPath(row['folder'] as String)}\n${when(time)} · ${_state(state)}',
              end: Icn(state == 'waiting' ? Ico.bell : Ico.next),
              onTap: () => _open(entry.key),
            );
          }),
        ),
        if (_loading)
          const Busy()
        else if (_error != null)
          Note('$_error', action: tr('Try again'), onTap: _fetch)
        else if (_cursor != null)
          Act(tr('Show more'), onTap: () => _fetch(more: true))
        else if (_rows.isEmpty)
          Note(tr('No conversations found.')),
      ],
    );
  }
}

class CodexChat extends StatelessWidget {
  const CodexChat(this.live, this.id, {super.key});
  final Live live;
  final String id;

  @override
  Widget build(BuildContext context) => Screen(
    title: 'Codex',
    detail: live.api.machine.name,
    onBack: NavScope.read(context).back,
    body: Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 860),
        child: _account(live, (models) => _Conversation(live, id, models)),
      ),
    ),
  );
}

class _Conversation extends StatefulWidget {
  const _Conversation(this.live, this.id, this.models);
  final Live live;
  final String id;
  final List<Json> models;

  @override
  State<_Conversation> createState() => _ConversationState();
}

class _ConversationState extends State<_Conversation> {
  final _scroll = ScrollController();
  final _turns = <String, Json>{};
  late final AppLifecycleListener _lifecycle;
  WebSocket? _socket;
  Timer? _retry;
  String? _cursor;
  ApiError? _error;
  int _generation = 0, _historyVersion = 0;
  bool _alertReadOnly = false;
  bool _connected = false, _follow = true;
  Json _frame = const {};
  String get path => '/codex/threads/${segment(widget.id)}';
  bool get _working => _frame['state'] == 'working' || _frame['state'] == 'waiting';

  @override
  void initState() {
    super.initState();
    _scroll.addListener(() {
      final atEnd = _scroll.position.extentAfter < 48;
      if (atEnd != _follow) setState(() => _follow = atEnd);
    });
    _lifecycle = AppLifecycleListener(onPause: _pause, onResume: _connect);
    _connect();
  }

  void _pause() {
    _generation++;
    _historyVersion++;
    _retry?.cancel();
    _socket?.close();
    if (widget.live.visibleThread == widget.id) widget.live.visibleThread = null;
  }

  @override
  void dispose() {
    _pause();
    _lifecycle.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _end() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients && _follow) _scroll.jumpTo(_scroll.position.maxScrollExtent);
    });
  }

  Future<void> _history({bool older = false}) async {
    final version = ++_historyVersion;
    try {
      final result = await widget.live.api.get(path, query: {if (older) 'cursor': _cursor!}, ask: false);
      if (!mounted || version != _historyVersion) return;
      final rows = (result['turns'] as List).cast<Json>();
      final page = {for (final turn in rows.reversed) turn['id'] as String: turn};
      final previous = _scroll.hasClients ? _scroll.position.maxScrollExtent : 0.0;
      setState(() {
        _error = null;
        _cursor = result['cursor'] as String?;
        _alertReadOnly = result['alert_read_only'] == true;
        if (older) {
          final merged = {...page, ..._turns};
          _turns
            ..clear()
            ..addAll(merged);
        } else {
          _turns.addAll(page);
        }
      });
      if (older) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (_scroll.hasClients) _scroll.jumpTo(_scroll.offset + _scroll.position.maxScrollExtent - previous);
        });
      } else {
        _end();
      }
    } on ApiError catch (e) {
      if (mounted && version == _historyVersion) setState(() => _error = e);
    }
  }

  Future<void> _connect() async {
    _pause();
    final generation = _generation;
    widget.live.visibleThread = widget.id;
    setState(() => _connected = false);
    unawaited(_history());
    try {
      final socket = await widget.live.api.socket('$path/events', ask: false);
      if (!mounted || generation != _generation) {
        await socket.close();
        return;
      }
      _socket = socket;
      await for (final raw in socket) {
        if (!mounted || generation != _generation) return;
        final frame = chatFrame(_frame, jsonDecode(raw as String) as Json);
        if (frame == null) continue;
        final wasWorking = _working;
        setState(() {
          _frame = frame;
          _connected = true;
        });
        if (wasWorking && !_working) unawaited(_history());
        _end();
      }
    } on Exception {
      // Reconnect with a fresh snapshot. Never replay a message or an approval.
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _connected = false);
        _retry = Timer(const Duration(seconds: 3), _connect);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final typing = MediaQuery.viewInsetsOf(context).bottom > 0;
    final turns = {..._turns};
    final current = _frame['turn'] as String?;
    if (current != null && (_working || !turns.containsKey(current))) turns[current] = _frame;
    final requests = (_frame['requests'] as List? ?? const []).cast<Json>();
    return Padding(
      padding: EdgeInsets.fromLTRB(12, 0, 12, wide(context) || typing ? 8 : 100),
      child: Column(
        children: [
          Expanded(
            child: Stack(
              children: [
                Positioned.fill(
                  child: SingleChildScrollView(
                    controller: _scroll,
                    child: SelectionArea(child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (_error != null)
                          Note('$_error', action: tr('Try again'), onTap: _connect)
                        else if (_cursor != null)
                          Act(tr('Show earlier messages'), onTap: () => _history(older: true)),
                        for (final turn in turns.entries) ChatTurn(turn.value, key: ValueKey(turn.key)),
                        if (_connected)
                          for (final request in requests)
                            ChatRequest(widget.live.api, path, request, key: ValueKey(request['id'])),
                      ],
                    )),
                  ),
                ),
                if (!_follow)
                  PositionedDirectional(
                    bottom: 8,
                    end: 8,
                    child: Round(
                      Ico.down,
                      label: tr('Latest message'),
                      on: true,
                      onTap: () {
                        setState(() => _follow = true);
                        _end();
                      },
                    ),
                  ),
              ],
            ),
          ),
          if (!_connected || _working || _frame['state'] == 'failed')
            Padding(
              padding: const EdgeInsets.only(top: 5),
              child: Pill(_connected ? _state(_frame['state']) : tr('Disconnected. Reconnecting…'), on: _working),
            ),
          _Composer(widget.live, widget.id, path, widget.models, _connected, _working, _alertReadOnly),
        ],
      ),
    );
  }
}

class _Composer extends StatefulWidget {
  const _Composer(this.live, this.id, this.path, this.models, this.connected, this.working, this.alertReadOnly);
  final Live live;
  final String id, path;
  final List<Json> models;
  final bool connected, working, alertReadOnly;

  @override
  State<_Composer> createState() => _ComposerState();
}

class _ComposerState extends State<_Composer> {
  Live get live => widget.live;
  Api get api => live.api;
  late final _text = TextEditingController(text: live.drafts[widget.id]);
  late final _files = live.attachments.putIfAbsent(widget.id, () => []);
  bool _changeAccess = false;
  bool _busy = false;

  @override
  void dispose() {
    _text.dispose();
    if (_files.isEmpty) live.attachments.remove(widget.id);
    super.dispose();
  }

  Future<void> _attach() async {
    setState(() => _busy = true);
    await attempt(context, () async {
      for (final name in await api.device.pickFiles()) {
        if (!mounted) break;
        if (_files.length >= 16) {
          say(context, tr('You can attach up to 16 files.'));
          break;
        }
        final result = await api.upload(File(name), baseName(name), {'codex': 'true'});
        if (mounted) setState(() => _files.add(result['path'] as String));
      }
    });
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _send(Json settings) async {
    final text = _text.text;
    if (text.trim().isEmpty && _files.isEmpty) return;
    final body = {
      ...settings,
      if (widget.alertReadOnly && _changeAccess && settings['access'] == 'ask') 'change_access': true,
      'text': text.trim().isEmpty ? _files.map(baseName).join('\n') : text,
      if (_files.isNotEmpty) 'files': [..._files],
    };
    setState(() => _busy = true);
    await attempt(context, () async {
      try {
        await api.call('POST', '${widget.path}/messages', body: body);
      } on ApiError catch (e) {
        if (e.code != 'busy_elsewhere') rethrow;
        if (!mounted ||
            !await confirm(
              context,
              tr('Send anyway?'),
              tr('This conversation was recently active on another device.'),
              tr('Send'),
            )) {
          return;
        }
        if (!mounted) return;
        await api.call('POST', '${widget.path}/messages', body: {...body, 'force': true});
      }
      if (!mounted) return;
      if (_text.text == text) {
        _text.clear();
        live.drafts.remove(widget.id);
      }
      _files.clear();
    });
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final app = Scope.of(context), machine = api.machine.id;
    final prefs = app.chatSettings(machine), models = widget.models;
    final model =
        models.where((m) => m['id'] == prefs['model']).firstOrNull ??
        models.where((m) => m['default'] == true).firstOrNull ??
        models.firstOrNull;
    final efforts = (model?['efforts'] as List? ?? const []).cast<String>();
    final effort = efforts.contains(prefs['effort'])
        ? prefs['effort']
        : model?['default_effort'] ?? efforts.firstOrNull;
    final protected = widget.alertReadOnly && !_changeAccess;
    final access = protected || prefs['access'] == 'read' ? 'read' : 'ask';
    final settings = <String, dynamic>{'model': ?model?['id'], 'effort': ?effort, 'access': access};
    Widget choice(String key, String title, String label, List<Choice<String>> values) => Semantics(
      label: title,
      child: Act(
        label,
        height: 40,
        onTap: () async {
          final value = await choose(context, title, values);
          if (value == null || !mounted) return;
          if (key == 'model') settings.remove('effort');
          if (key == 'access') {
            setState(() => _changeAccess = value == 'ask');
          } else if (protected) {
            settings['access'] = prefs['access'] ?? 'ask';
          }
          app.saveChatSettings(machine, {...settings, key: value});
        },
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_files.isNotEmpty)
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (final file in _files)
                  Act(
                    baseName(file),
                    icon: Ico.close,
                    height: 38,
                    onTap: _busy ? null : () => setState(() => _files.remove(file)),
                  ),
              ],
            ),
          ),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Row(
            spacing: 6,
            children: [
              if (model != null)
                choice('model', tr('Model'), model['name'] as String, [
                  for (final m in models) (m['id'] as String, m['name'] as String, Ico.code),
                ]),
              if (efforts.isNotEmpty)
                choice('effort', tr('Reasoning effort'), '$effort', [for (final e in efforts) (e, e, Ico.tune)]),
              choice('access', tr('Access'), access == 'read' ? tr('Read only') : tr('Edit workspace'), [
                ('read', tr('Read only'), Ico.lock),
                ('ask', tr('Edit workspace'), Ico.edit),
              ]),
            ],
          ),
        ),
        Row(
          spacing: 5,
          children: [
            if (api.can('files') && (!live.windows || api.can('control')))
              Round(Ico.clip, label: tr('Send a file or image'), size: 42, onTap: _busy ? null : _attach),
            Expanded(
              child: Field(
                _text,
                hint: tr('Message {agent}', {'agent': 'Codex'}),
                lines: 4,
                onChange: (text) => live.drafts[widget.id] = text,
              ),
            ),
            if (widget.working)
              Round(
                Ico.stop,
                size: 42,
                label: tr('Stop'),
                onTap: !widget.connected ? null : () => attempt(context, () => api.call('POST', '${widget.path}/stop')),
              ),
            Round(
              Ico.send,
              size: 44,
              on: true,
              label: _busy ? tr('Sending…') : tr('Send'),
              onTap: widget.connected && !_busy ? () => _send(settings) : null,
            ),
          ],
        ),
      ],
    );
  }
}

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/app_state.dart';
import '../core/i18n.dart';
import '../core/live.dart';
import '../core/terminal_link.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/nav.dart';
import '../ui/term_view.dart';
import '../ui/words.dart';

final _names = RegExp(r'^[A-Za-z0-9_-]{1,64}$');
String get _nameHint => tr('Use unaccented letters, numbers, hyphens, and underscores');

Json? newest(Live live) => live.sessions.isEmpty
    ? null
    : live.sessions.reduce((a, b) => (b['activity'] as num? ?? 0) > (a['activity'] as num? ?? 0) ? b : a);

Json? agentIn(Live live, Object? session) => live.agents.where((a) => a['session'] == session).firstOrNull;

/// The folder new things start in: the first place the server offers.
Future<String> firstPlace(Api api) async =>
    ((await api.get('/files/places'))['places'] as List).cast<String>().firstOrNull ?? '/';

Future<void> newSession(BuildContext context, Live live, {String? folder}) async {
  final nav = NavScope.read(context);
  String? shell;
  if (live.windows) {
    if (!live.api.can('terminal') || !live.api.can('control') || !live.api.can('files')) {
      say(context, tr('Opening a Windows session requires terminal, file read, and control permissions.'));
      return;
    }
    shell = await choose(context, tr('Choose a shell'), const [
      ('powershell', 'PowerShell', Ico.terminal),
      ('cmd', 'Command Prompt', Ico.terminal),
    ]);
    if (shell == null || !context.mounted) return;
  }
  final start = folder == null ? null : baseName(folder).replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '-');
  final name = await askText(context, tr('New terminal'), hint: _nameHint, initial: start ?? '', action: tr('Open session'), allow: _names);
  if (name == null || !context.mounted) return;
  await attempt(context, () async {
    final row = await live.api.call('POST', '/terminal/sessions',
        body: {'name': name, 'path': folder ?? await firstPlace(live.api), 'shell': ?shell}) as Json;
    unawaited(live.loadWork().catchError((_) {}));
    await nav.go(() {
      nav.section = Section.terminal;
      nav.session = row['id'] as String;
    });
  });
}

Future<void> savedCommands(BuildContext context, TermControl? control) => sheet<void>(context,
    title: tr('Saved commands'),
    builder: (context) {
      final state = Scope.of(context);
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (state.commands.isEmpty)
          Padding(
              padding: const EdgeInsets.only(bottom: 14),
              child: Text(tr('Save frequently used commands to paste into the terminal.'), style: const TextStyle(color: Tint.muted))),
        for (final command in state.commands)
          Row(children: [
            Expanded(
                child: Tap(
                    onTap: () {
                      if (control == null) {
                        Clipboard.setData(ClipboardData(text: command));
                      } else {
                        control.paste(command);
                      }
                      Navigator.pop(context);
                    },
                    child: Padding(padding: const EdgeInsets.symmetric(vertical: 12), child: Text(command, textDirection: TextDirection.ltr, style: mono)))),
            Round(Ico.trash, label: tr('Delete command'), size: 40, onTap: () => state.removeCommand(command)),
          ]),
        const SizedBox(height: 10),
        Act(tr('Add command'), icon: Ico.plus, onTap: () async {
          final command = await askText(context, tr('Add command'), hint: 'docker compose ps', action: tr('Save'));
          if (command != null) state.addCommand(command);
        }),
      ]);
    });

Future<void> _sessionMenu(BuildContext context, Live live, Json session) async {
  if (live.windows && !live.api.can('control')) {
    say(context, tr('This device hasn’t been granted control permission.'));
    return;
  }
  final nav = NavScope.read(context), id = session['id'] as String, name = session['name'] as String;
  final picked = await choose(context, name, [
    ('rename', tr('Rename'), Ico.edit),
    ('end', tr('End session'), Ico.power),
  ]);
  if (picked == null || !context.mounted) return;
  if (picked == 'rename') {
    final next = await askText(context, tr('Rename session'), initial: name, hint: _nameHint, allow: _names);
    if (next == null || !context.mounted) return;
    await attempt(context, () => live.api.call('PATCH', '/terminal/sessions/${segment(id)}', body: {'name': next}));
  } else {
    final sure = await confirm(context, tr('End {name}?', {'name': name}), tr('All programs in the session will stop.'), tr('End'));
    if (!sure || !context.mounted) return;
    await attempt(context, () async {
      try {
        await live.api.call('DELETE', '/terminal/sessions/${segment(id)}');
      } on ApiError catch (error) {
        if (error.code != 'confirm_name' || !context.mounted) rethrow;
        final typed = await askText(context, tr('Programs are still running in this session'),
            note: tr('Enter the exact name {name} to end the session anyway.', {'name': name}), exact: name, action: tr('End'));
        if (typed == null) return;
        await live.api.call('DELETE', '/terminal/sessions/${segment(id)}', body: {'confirm': typed});
      }
      if (nav.session == id) await nav.go(() => nav.session = null);
    });
  }
  unawaited(live.loadWork().catchError((_) {}));
}

(Ico, String, String, bool) _describe(Live live, Json session) {
  final agent = agentIn(live, session['id']), attention = session['attention'] as Json?;
  final count = live.terminalWindows ? trn((session['windows'] as num?)?.toInt() ?? 0, '{n} window', '{n} windows') : tr('Terminal session');
  if (agent != null) {
    final icon = agent['agent'] == 'claude' ? Ico.spark : Ico.code;
    return waiting(agent['state'])
        ? (icon, tr('{agent}, waiting for you', {'agent': agentName(agent['agent'])}), tr('Waiting for you'), true)
        : (icon, '${agentName(agent['agent'])}, ${shortPath(agent['folder'] as String?)}',
            agent['state'] == 'working' ? tr('Running') : tr('Idle'), false);
  }
  return switch (attention?['kind']) {
    'waiting' => (Ico.terminal, tr('{session}, waiting for you', {'session': count}), tr('Waiting for you'), true),
    'finished' => (Ico.check, tr('{session}, command finished', {'session': count}), tr('Finished'), false),
    'bell' => (Ico.bell, tr('{session}, terminal bell', {'session': count}), tr('Bell'), false),
    _ => (
        Ico.terminal,
        count,
        (session['attached'] as num? ?? 0) > 0
            ? tr('Open now')
            : session['activity'] == null
                ? tr('Idle')
                : when(fromSeconds(session['activity'] as num)),
        false
      ),
  };
}

class TerminalScreen extends StatefulWidget {
  const TerminalScreen(this.live, {super.key});

  final Live live;

  @override
  State<TerminalScreen> createState() => _TerminalScreenState();
}

class _TerminalScreenState extends State<TerminalScreen> {
  var _filter = 0;

  List<Widget> _rows(BuildContext context, List<Json> sessions, {bool compact = false}) {
    final live = widget.live, nav = NavScope.of(context);
    return [
      for (final session in sessions)
        if (_describe(live, session) case (final icon, final detail, final badge, final lit))
          Item(
              icon: icon,
              lit: lit,
              title: '${session['name']}',
              detail: detail,
              chosen: compact && session['id'] == (nav.session ?? newest(live)?['id']),
              end: compact ? null : Pill(badge, on: lit),
              onTap: () => nav.go(() => nav.session = session['id'] as String),
              onLongPress: () => _sessionMenu(context, live, session)),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final live = widget.live, nav = NavScope.of(context);
    if (wide(context)) {
      return Gate(
          api: live.api,
          permission: 'terminal',
          builder: (context) {
            final chosen = nav.session ?? newest(live)?['id'] as String?;
            return Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              SizedBox(
                  width: 250,
                  child: Panel(
                      title: tr('Sessions'),
                      end: Round(Ico.plus,
                          label: tr('New terminal'), size: 44, on: true, onTap: () => newSession(context, live)),
                      child: ListView(children: _rows(context, live.sessions, compact: true)))),
              const SizedBox(width: 16),
              Expanded(
                  child: chosen == null
                      ? Glass(
                          dark: true,
                          child: Note(tr('No sessions yet.\nSessions keep running on the server when you close the app.'),
                              icon: Ico.terminal, action: tr('New terminal'), onTap: () => newSession(context, live)))
                      : SessionScreen(live, chosen, key: ValueKey(chosen))),
            ]);
          });
    }
    if (nav.session != null) return SessionScreen(live, nav.session!, key: ValueKey(nav.session));
    final sessions = [
      for (final s in live.sessions)
        if (switch (_filter) {
          1 => _describe(live, s).$4,
          2 => (s['attention'] as Json?)?['kind'] == 'finished',
          _ => true,
        }) s
    ];
    final waitingNow = live.sessions.where((s) => _describe(live, s).$4).length;
    return Screen(
        title: tr('Open sessions'),
        detail: !live.api.unlocked.value ? live.api.machine.name : waitingNow == 0
            ? trn(live.sessions.length, '{n} session', '{n} sessions')
            : tr('{sessions}, {waiting}', {'sessions': trn(live.sessions.length, '{n} session', '{n} sessions'), 'waiting': trn(waitingNow, '{n} session waiting for you', '{n} sessions waiting for you')}),
        actions: [Round(Ico.plus, label: tr('New terminal'), onTap: () => newSession(context, live))],
        body: Gate(
            api: live.api,
            permission: 'terminal',
            builder: (context) => ListView(padding: const EdgeInsets.fromLTRB(20, 0, 20, 112), children: [
                  Segments([tr('All'), tr('Waiting for you'), tr('Finished')],
                      index: _filter, onChange: (i) => setState(() => _filter = i)),
                  const SizedBox(height: 14),
                  Block(
                      children: sessions.isEmpty
                          ? [
                              Note(_filter == 0
                                  ? tr('No sessions yet.\nSessions keep running on the server when you close the app.')
                                  : tr('No sessions in this view.'))
                            ]
                          : ruled(_rows(context, sessions))),
                  const SizedBox(height: 14),
                  Row(children: [
                    Expanded(
                        child: Act(tr('New terminal'),
                            icon: Ico.plus, primary: true, onTap: () => newSession(context, live))),
                    const SizedBox(width: 10),
                    Expanded(child: Act(tr('Saved commands'), icon: Ico.layers, onTap: () => savedCommands(context, null))),
                  ]),
                ])));
  }
}

/// One attached session without any controls around it.
class SessionTerm extends StatefulWidget {
  const SessionTerm(this.live, this.session, {super.key, this.control, this.autofocus = false, this.ask = true});

  final Live live;
  final String session;
  final TermControl? control;
  final bool autofocus;
  final bool ask;

  @override
  State<SessionTerm> createState() => _SessionTermState();
}

class _SessionTermState extends State<SessionTerm> {
  late final _link = TerminalLink(widget.live.api, widget.session, ask: widget.ask);
  late final _own = widget.control == null ? TermControl() : null;

  @override
  void dispose() {
    _link.close();
    _own?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      Directionality(
        textDirection: TextDirection.ltr,
        child: TermView(_link, widget.control ?? _own!,
            autofocus: widget.autofocus, fontSize: Scope.of(context).prefs.terminal - (wide(context) ? 0 : 1.5)),
      );
}

/// A session with its windows, panes and helper keys.
class SessionScreen extends StatefulWidget {
  const SessionScreen(this.live, this.session, {super.key});

  final Live live;
  final String session;

  @override
  State<SessionScreen> createState() => _SessionScreenState();
}

class _SessionScreenState extends State<SessionScreen> {
  final _control = TermControl();
  List<Json> _windows = const [];
  Timer? _timer;
  String? _sending;

  Api get _api => widget.live.api;
  String get _path => '/terminal/sessions/${segment(widget.session)}/windows';
  Json? get _window => _windows.where((w) => w['active'] == true).firstOrNull ?? _windows.firstOrNull;

  @override
  void initState() {
    super.initState();
    if (widget.live.terminalWindows) {
      _refresh();
      _timer = Timer.periodic(const Duration(seconds: 4), (_) => _refresh());
    }
  }

  Future<void> _refresh() async {
    if (!widget.live.terminalWindows) {
      _timer?.cancel();
      return;
    }
    try {
      final data = await _api.get(_path, ask: false);
      if (mounted) setState(() => _windows = (data['windows'] as List).cast<Json>());
    } on ApiError {
      // The terminal itself shows whether the session is locked, lost or over.
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _control.dispose();
    super.dispose();
  }

  Future<void> _do(String method, String path, [Object? body]) async {
    await attempt(context, () => _api.call(method, path, body: body));
    await _refresh();
    _control.focus.requestFocus();
  }

  Future<String> _folder() async => _window?['folder'] as String? ?? await firstPlace(_api);

  Future<void> _addWindow() async {
    final name = await askText(context, tr('New window'), hint: _nameHint, action: tr('Open new window'), allow: _names);
    if (name == null || !mounted) return;
    await attempt(context, () async => _do('POST', _path, {'name': name, 'path': await _folder()}));
  }

  Future<void> _windowMenu(Json window) async {
    final path = '$_path/${segment(window['id'] as String)}';
    final picked = await choose(context, '${window['title']}', [
      ('rename', tr('Rename'), Ico.edit),
      ('close', tr('Close window'), Ico.close),
    ]);
    if (picked == null || !mounted) return;
    if (picked == 'rename') {
      final name = await askText(context, tr('Rename window'), initial: '${window['title']}', hint: _nameHint, allow: _names);
      if (name != null) await _do('PATCH', path, {'name': name});
    } else if (await confirm(context, tr('Close {name}?', {'name': window['title']}), tr('The program in this window will stop.'), tr('Close'))) {
      await _do('DELETE', path);
    }
  }

  Future<List<Json>> _panes() async =>
      ((await _api.get('$_path/${segment(_window!['id'] as String)}/panes'))['panes'] as List).cast<Json>();

  Future<Json?> _activePane() async {
    final panes = await _panes();
    return panes.where((p) => p['active'] == true).firstOrNull ?? panes.firstOrNull;
  }

  Future<void> _paneMenu() async {
    if (_window == null) return;
    var panes = const <Json>[];
    if (!await attempt(context, () async => panes = await _panes()) || !mounted || panes.isEmpty) return;
    final active = panes.where((p) => p['active'] == true).firstOrNull ?? panes.first;
    final picked = await choose<(String, Json)>(context, tr('Panes in this window'), [
      (('right', active), tr('Split right'), Ico.split),
      (('below', active), tr('Split below'), Ico.split),
      if (panes.length > 1) ...[
        (('zoom', active), _window!['zoomed'] == true ? tr('Restore pane size') : tr('Zoom active pane'), Ico.search),
        for (final p in panes)
          if (p != active) (('select', p), tr('Switch to pane {index}: {name}', {'index': p['index'], 'name': p['title'] ?? p['program']}), Ico.terminal),
        (('close', active), tr('Close active pane'), Ico.close),
      ],
      (('name', active), tr('Name pane'), Ico.edit),
      (('history', active), tr('Review and copy text'), Ico.file),
    ]);
    if (picked == null || !mounted) return;
    final (action, pane) = picked;
    final path = '$_path/${segment(_window!['id'] as String)}/panes/${segment(pane['id'] as String)}';
    switch (action) {
      case 'right' || 'below':
        await _do('POST', '$path/split',
            {'path': pane['folder'] ?? await _folder(), 'direction': action == 'right' ? 'horizontal' : 'vertical'});
      case 'zoom' || 'select':
        await _do('POST', '$path/$action');
      case 'close':
        if (await confirm(context, tr('Close this pane?'), tr('The program {program} in this pane will stop.', {'program': pane['program']}), tr('Close'))) {
          await _do('DELETE', path);
        }
      case 'name':
        final title = await askText(context, tr('Name pane'), initial: '${pane['title'] ?? ''}');
        if (title != null) await _do('POST', '$path/rename', {'title': title});
      case 'history':
        await sheet<void>(context,
            title: tr('Scrollback'),
            width: 1000,
            builder: (context) => Load<Json>(
                api: _api,
                from: (ask) => _api.get('$path/scrollback', ask: ask),
                builder: (context, data, _) => Directionality(
                    textDirection: TextDirection.ltr,
                    child: Well(data['text'] as String, end: true, maxHeight: MediaQuery.sizeOf(context).height * .7))));
    }
  }

  Future<void> _attach() async {
    final device = Scope.read(context).device;
    await attempt(context, () async {
      final files = await device.pickFiles();
      if (files.isEmpty || _window == null) return;
      final pane = await _activePane();
      if (pane == null) return;
      for (final path in files) {
        final name = baseName(path);
        final entry = await _api.upload(File(path), name, {'pane': pane['id'] as String},
            progress: (part) => mounted ? setState(() => _sending = '$name ${(part * 100).round()}%') : null);
        if (entry['pasted'] != true && mounted) say(context, tr('Sent to {path}', {'path': shortPath(entry['path'] as String)}));
      }
    });
    if (mounted) setState(() => _sending = null);
  }

  Future<void> _paste() async {
    final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
    if (text != null) _control.paste(text);
  }

  void _copy() {
    if (!_control.copy()) {
      say(context, widget.live.terminalWindows
          ? tr('Select text first, or open “Review and copy text” from the pane menu.')
          : tr('Select text before copying.'));
    }
  }

  Widget _tabs() => _windows.isEmpty ? const SizedBox(height: 52) : Segments([for (final w in _windows) '${w['title']}', '+'],
      scroll: true,
      index: _windows.indexOf(_window ?? const {}),
      onHold: (i) => i < _windows.length ? _windowMenu(_windows[i]) : null,
      onChange: (i) => i == _windows.length
          ? _addWindow()
          : _windows[i] == _window
              ? _windowMenu(_windows[i])
              : _do('POST', '$_path/${segment(_windows[i]['id'] as String)}/select'));

  @override
  Widget build(BuildContext context) {
    final live = widget.live, nav = NavScope.read(context);
    final session = live.sessions.where((s) => s['id'] == widget.session).firstOrNull;
    final name = '${session?['name'] ?? 'Terminal'}';
    final term = SessionTerm(live, widget.session, control: _control, autofocus: true);
    if (wide(context)) {
      return Column(children: [
        Row(children: [
          if (live.terminalWindows) ...[
            Flexible(child: Align(alignment: AlignmentDirectional.centerStart, child: _tabs())),
            const SizedBox(width: 12),
            Act(tr('Split pane'), icon: Ico.split, height: 44, onTap: _paneMenu),
            const SizedBox(width: 10),
            Act(_sending ?? tr('Send file'), icon: Ico.clip, height: 44, onTap: _sending == null ? _attach : null),
            const SizedBox(width: 10),
          ],
          Act(tr('Saved commands'), icon: Ico.layers, height: 44, onTap: () => savedCommands(context, _control)),
        ]),
        const SizedBox(height: 14),
        Expanded(
            child: Panel(
                dark: true,
                edge: Look.hueOf(context).light,
                title: name,
                detail: _window?['folder'] == null ? null : '\u2066${shortPath(_window!['folder'] as String)}\u2069',
                end: Row(children: [
                  Round(Ico.clipboard, size: 40, label: tr('Copy selected text'), onTap: _copy),
                  const SizedBox(width: 8),
                  Round(Ico.more,
                      size: 40,
                      label: tr('Session options'),
                      onTap: session == null ? null : () => _sessionMenu(context, live, session)),
                ]),
                child: term)),
      ]);
    }
    final typing = MediaQuery.viewInsetsOf(context).bottom > 0;
    return Column(children: [
      Padding(
          padding: EdgeInsets.fromLTRB(20, 12, 20, typing ? 8 : 12),
          child: Row(children: [
            Round(Ico.back, label: tr('Back'), onTap: nav.back),
            const SizedBox(width: 12),
            Expanded(
                child: Tap(
                    onTap: session == null ? null : () => _sessionMenu(context, live, session),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(name, maxLines: 1, overflow: TextOverflow.ellipsis, style: heading.copyWith(fontSize: 19)),
                      Text(_sending ?? tr('{machine}, session stays open if the connection drops', {'machine': live.api.machine.name}),
                          maxLines: 1, overflow: TextOverflow.ellipsis, style: small),
                    ]))),
            if (live.terminalWindows) ...[
              const SizedBox(width: 10),
              Round(Ico.split, label: tr('Panes in this window'), onTap: _paneMenu),
            ],
          ])),
      if (!typing && live.terminalWindows)
        Padding(padding: const EdgeInsets.fromLTRB(20, 0, 20, 12), child: _tabs()),
      Expanded(
          child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Glass(dark: true, edge: Look.hueOf(context).light, radius: 24, padding: const EdgeInsets.all(8), child: term))),
      Padding(
          padding: EdgeInsets.fromLTRB(16, 10, 16, typing ? 8 : 100),
          child: KeyRows(_control, onPaste: _paste, onCopy: _copy,
              onAttach: live.terminalWindows ? _attach : null, onCommands: () => savedCommands(context, _control))),
    ]);
  }
}

class KeyRows extends StatelessWidget {
  const KeyRows(this.control,
      {super.key, required this.onPaste, required this.onCopy, required this.onAttach, required this.onCommands});

  final TermControl control;
  final VoidCallback onPaste, onCopy, onCommands;
  final VoidCallback? onAttach;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
      listenable: control,
      builder: (context, _) => Column(children: [
            _row([
              KeyCap(text: 'Esc', onTap: () => control.press(TermKey.escape)),
              KeyCap(text: 'Tab', onTap: () => control.press(TermKey.tab)),
              KeyCap(icon: Ico.backtab, label: 'Shift Tab', onTap: () => control.press(TermKey.backtab)),
              KeyCap(text: 'Ctrl', on: control.ctrl, onTap: control.toggleCtrl),
              KeyCap(text: 'Alt', on: control.alt, onTap: control.toggleAlt),
              KeyCap(text: '^C', label: 'Ctrl C', onTap: () => control.type('\x03')),
              KeyCap(text: '/', onTap: () => control.type('/')),
              KeyCap(text: '|', onTap: () => control.type('|')),
              KeyCap(icon: Ico.layers, label: tr('Saved commands'), onTap: onCommands),
            ]),
            const SizedBox(height: 8),
            _row([
              KeyCap(icon: Ico.left, label: tr('Left'), onTap: () => control.press(TermKey.left)),
              KeyCap(icon: Ico.up, label: tr('Up'), onTap: () => control.press(TermKey.up)),
              KeyCap(icon: Ico.down, label: tr('Down'), onTap: () => control.press(TermKey.down)),
              KeyCap(icon: Ico.right, label: tr('Right'), onTap: () => control.press(TermKey.right)),
              KeyCap(icon: Ico.keyboard, label: tr('Keyboard'), onTap: () {
                control.focus.hasFocus ? control.focus.unfocus() : control.focus.requestFocus();
              }),
              KeyCap(icon: Ico.clipboard, label: tr('Paste'), onTap: onPaste),
              KeyCap(icon: Ico.file, label: tr('Copy'), onTap: onCopy),
              if (onAttach != null) KeyCap(icon: Ico.clip, label: tr('Send file'), onTap: onAttach!),
            ]),
          ]));

  Widget _row(List<Widget> keys) => Row(children: [
        for (final (i, key) in keys.indexed) ...[if (i > 0) const SizedBox(width: 6), Expanded(child: key)],
      ]);
}

/// The same keys in one row that scrolls, for the page of an agent, where a message box is below.
class AgentKeys extends StatelessWidget {
  const AgentKeys(this.control, {super.key, required this.onPaste});

  final TermControl control;
  final VoidCallback onPaste;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
      listenable: control,
      builder: (context, _) => SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          clipBehavior: Clip.none,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          child: Row(spacing: 6, children: [
            for (final (width, key) in [
              (48.0, KeyCap(text: 'Esc', onTap: () => control.press(TermKey.escape))),
              (48.0, KeyCap(text: 'Tab', onTap: () => control.press(TermKey.tab))),
              // Claude Code changes its mode with this one.
              (86.0, KeyCap(text: 'Shift+Tab', onTap: () => control.press(TermKey.backtab))),
              (44.0, KeyCap(icon: Ico.up, label: tr('Up'), onTap: () => control.press(TermKey.up))),
              (44.0, KeyCap(icon: Ico.down, label: tr('Down'), onTap: () => control.press(TermKey.down))),
              (58.0, KeyCap(text: 'Enter', onTap: () => control.press(TermKey.enter))),
              (44.0, KeyCap(text: '^C', label: 'Ctrl C', onTap: () => control.type('\x03'))),
              (44.0, KeyCap(icon: Ico.left, label: tr('Left'), onTap: () => control.press(TermKey.left))),
              (44.0, KeyCap(icon: Ico.right, label: tr('Right'), onTap: () => control.press(TermKey.right))),
              (48.0, KeyCap(text: 'Ctrl', on: control.ctrl, onTap: control.toggleCtrl)),
              (48.0, KeyCap(text: 'Alt', on: control.alt, onTap: control.toggleAlt)),
              (44.0, KeyCap(text: '/', onTap: () => control.type('/'))),
              (44.0, KeyCap(icon: Ico.keyboard, label: tr('Type directly in the terminal'), onTap: () {
                control.focus.hasFocus ? control.focus.unfocus() : control.focus.requestFocus();
              })),
              (44.0, KeyCap(icon: Ico.clipboard, label: tr('Paste'), onTap: onPaste)),
            ])
              SizedBox(width: width * MediaQuery.textScalerOf(context).scale(14) / 14, child: key),
          ])));
}

class KeyCap extends StatelessWidget {
  const KeyCap({super.key, this.text, this.icon, this.label, this.on = false, required this.onTap});

  final String? text;
  final Ico? icon;
  final String? label;
  final bool on;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final face = SizedBox(
        height: 44,
        child: Center(
            child: icon != null
                ? Icn(icon!, size: 18)
                : Text(text!, maxLines: 1, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500))));
    return Tap(
        onTap: onTap,
        label: label ?? text,
        selected: on,
        radius: 14,
        child: on ? Lit(radius: 14, child: face) : Glass(radius: 14, child: face));
  }
}

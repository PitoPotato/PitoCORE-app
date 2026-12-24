import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/app_state.dart';
import '../core/live.dart';
import '../core/terminal_link.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/nav.dart';
import '../ui/term_view.dart';
import '../ui/words.dart';

final _names = RegExp(r'^[A-Za-z0-9_-]{1,64}$');
const _nameHint = 'chữ không dấu, số, - và _';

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
      say(context, 'Mở phiên Windows cần quyền terminal, đọc file và điều khiển.');
      return;
    }
    shell = await choose(context, 'Chọn trình dòng lệnh', const [
      ('powershell', 'PowerShell', Ico.terminal),
      ('cmd', 'Command Prompt', Ico.terminal),
    ]);
    if (shell == null || !context.mounted) return;
  }
  final start = folder == null ? null : baseName(folder).replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '-');
  final name = await askText(context, 'Terminal mới', hint: _nameHint, initial: start ?? '', action: 'Mở', allow: _names);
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
    title: 'Lệnh đã lưu',
    builder: (context) {
      final state = Scope.of(context);
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (state.commands.isEmpty)
          const Padding(
              padding: EdgeInsets.only(bottom: 14),
              child: Text('Lưu những lệnh hay dùng để dán lại vào terminal.', style: TextStyle(color: Tint.muted))),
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
                    child: Padding(padding: const EdgeInsets.symmetric(vertical: 12), child: Text(command, style: mono)))),
            Round(Ico.trash, label: 'Xóa lệnh', size: 40, onTap: () => state.removeCommand(command)),
          ]),
        const SizedBox(height: 10),
        Act('Thêm lệnh', icon: Ico.plus, onTap: () async {
          final command = await askText(context, 'Thêm lệnh', hint: 'docker compose ps', action: 'Lưu');
          if (command != null) state.addCommand(command);
        }),
      ]);
    });

Future<void> _sessionMenu(BuildContext context, Live live, Json session) async {
  if (live.windows && !live.api.can('control')) {
    say(context, 'Thiết bị này chưa được cấp quyền điều khiển.');
    return;
  }
  final nav = NavScope.read(context), id = session['id'] as String, name = session['name'] as String;
  final picked = await choose(context, name, const [
    ('rename', 'Đổi tên', Ico.edit),
    ('end', 'Kết thúc phiên', Ico.power),
  ]);
  if (picked == null || !context.mounted) return;
  if (picked == 'rename') {
    final next = await askText(context, 'Đổi tên phiên', initial: name, hint: _nameHint, allow: _names);
    if (next == null || !context.mounted) return;
    await attempt(context, () => live.api.call('PATCH', '/terminal/sessions/${segment(id)}', body: {'name': next}));
  } else {
    final sure = await confirm(context, 'Kết thúc $name?', 'Mọi chương trình trong phiên sẽ dừng.', 'Kết thúc');
    if (!sure || !context.mounted) return;
    await attempt(context, () async {
      try {
        await live.api.call('DELETE', '/terminal/sessions/${segment(id)}');
      } on ApiError catch (error) {
        if (error.code != 'confirm_name' || !context.mounted) rethrow;
        final typed = await askText(context, 'Phiên còn chương trình đang chạy',
            note: 'Gõ đúng tên $name để vẫn kết thúc.', exact: name, action: 'Kết thúc');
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
  final count = live.terminalWindows ? '${session['windows']} cửa sổ' : 'Phiên terminal';
  if (agent != null) {
    final icon = agent['agent'] == 'claude' ? Ico.spark : Ico.code;
    return waiting(agent['state'])
        ? (icon, '${agentName(agent['agent'])}, đang chờ bạn', 'Chờ bạn', true)
        : (icon, '${agentName(agent['agent'])}, ${shortPath(agent['folder'] as String?)}',
            agent['state'] == 'working' ? 'Đang chạy' : 'Nghỉ', false);
  }
  return switch (attention?['kind']) {
    'waiting' => (Ico.terminal, '$count, đang chờ bạn', 'Chờ bạn', true),
    'finished' => (Ico.check, '$count, lệnh vừa xong', 'Đã xong', false),
    'bell' => (Ico.bell, '$count, có chuông báo', 'Có báo', false),
    _ => (
        Ico.terminal,
        count,
        (session['attached'] as num? ?? 0) > 0
            ? 'Đang mở'
            : session['activity'] == null
                ? 'Nghỉ'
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
                      title: 'Phiên',
                      end: Round(Ico.plus,
                          label: 'Terminal mới', size: 44, on: true, onTap: () => newSession(context, live)),
                      child: ListView(children: _rows(context, live.sessions, compact: true)))),
              const SizedBox(width: 16),
              Expanded(
                  child: chosen == null
                      ? Glass(
                          dark: true,
                          child: Note('Chưa có phiên nào.\nPhiên vẫn chạy trên máy chủ khi bạn tắt app.',
                              icon: Ico.terminal, action: 'Terminal mới', onTap: () => newSession(context, live)))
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
        title: 'Phiên đang mở',
        detail: !live.api.unlocked.value ? live.api.machine.name : '${live.sessions.length} phiên${waitingNow > 0 ? ', $waitingNow phiên chờ bạn' : ''}',
        actions: [Round(Ico.plus, label: 'Terminal mới', onTap: () => newSession(context, live))],
        body: Gate(
            api: live.api,
            permission: 'terminal',
            builder: (context) => ListView(padding: const EdgeInsets.fromLTRB(20, 0, 20, 112), children: [
                  Segments(const ['Tất cả', 'Chờ bạn', 'Đã xong'],
                      index: _filter, onChange: (i) => setState(() => _filter = i)),
                  const SizedBox(height: 14),
                  Block(
                      children: sessions.isEmpty
                          ? [
                              Note(_filter == 0
                                  ? 'Chưa có phiên nào.\nPhiên vẫn chạy trên máy chủ khi bạn tắt app.'
                                  : 'Không có phiên nào ở mục này.')
                            ]
                          : ruled(_rows(context, sessions))),
                  const SizedBox(height: 14),
                  Row(children: [
                    Expanded(
                        child: Act('Terminal mới',
                            icon: Ico.plus, primary: true, onTap: () => newSession(context, live))),
                    const SizedBox(width: 10),
                    Expanded(child: Act('Lệnh đã lưu', icon: Ico.layers, onTap: () => savedCommands(context, null))),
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
      TermView(_link, widget.control ?? _own!, 
          autofocus: widget.autofocus, fontSize: Scope.of(context).prefs.terminal - (wide(context) ? 0 : 1.5));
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
    final name = await askText(context, 'Cửa sổ mới', hint: _nameHint, action: 'Mở', allow: _names);
    if (name == null || !mounted) return;
    await attempt(context, () async => _do('POST', _path, {'name': name, 'path': await _folder()}));
  }

  Future<void> _windowMenu(Json window) async {
    final path = '$_path/${segment(window['id'] as String)}';
    final picked = await choose(context, '${window['title']}', const [
      ('rename', 'Đổi tên', Ico.edit),
      ('close', 'Đóng cửa sổ', Ico.close),
    ]);
    if (picked == null || !mounted) return;
    if (picked == 'rename') {
      final name = await askText(context, 'Đổi tên cửa sổ', initial: '${window['title']}', hint: _nameHint, allow: _names);
      if (name != null) await _do('PATCH', path, {'name': name});
    } else if (await confirm(context, 'Đóng ${window['title']}?', 'Chương trình trong cửa sổ sẽ dừng.', 'Đóng')) {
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
    final picked = await choose<(String, Json)>(context, 'Ô trong cửa sổ', [
      (('right', active), 'Chia ô sang phải', Ico.split),
      (('below', active), 'Chia ô xuống dưới', Ico.split),
      if (panes.length > 1) ...[
        (('zoom', active), _window!['zoomed'] == true ? 'Thu ô lại' : 'Phóng to ô đang gõ', Ico.search),
        for (final p in panes)
          if (p != active) (('select', p), 'Sang ô ${p['index']}: ${p['title'] ?? p['program']}', Ico.terminal),
        (('close', active), 'Đóng ô đang gõ', Ico.close),
      ],
      (('name', active), 'Đặt tên ô', Ico.edit),
      (('history', active), 'Xem lại và chép chữ', Ico.file),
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
        if (await confirm(context, 'Đóng ô này?', 'Chương trình ${pane['program']} trong ô sẽ dừng.', 'Đóng')) {
          await _do('DELETE', path);
        }
      case 'name':
        final title = await askText(context, 'Đặt tên ô', initial: '${pane['title'] ?? ''}');
        if (title != null) await _do('POST', '$path/rename', {'title': title});
      case 'history':
        await sheet<void>(context,
            title: 'Nội dung đã qua',
            width: 1000,
            builder: (context) => Load<Json>(
                api: _api,
                from: (ask) => _api.get('$path/scrollback', ask: ask),
                builder: (context, data, _) => Well(data['text'] as String,
                    end: true, maxHeight: MediaQuery.sizeOf(context).height * .7)));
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
        if (entry['pasted'] != true && mounted) say(context, 'Đã gửi vào ${shortPath(entry['path'] as String)}');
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
          ? 'Bôi đen chữ trước, hoặc mở "Xem lại và chép chữ" trong menu ô.'
          : 'Bôi đen chữ trước khi chép.');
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
            Flexible(child: Align(alignment: Alignment.centerLeft, child: _tabs())),
            const SizedBox(width: 12),
            Act('Chia ô', icon: Ico.split, height: 44, onTap: _paneMenu),
            const SizedBox(width: 10),
            Act(_sending ?? 'Gửi file', icon: Ico.clip, height: 44, onTap: _sending == null ? _attach : null),
            const SizedBox(width: 10),
          ],
          Act('Lệnh đã lưu', icon: Ico.layers, height: 44, onTap: () => savedCommands(context, _control)),
        ]),
        const SizedBox(height: 14),
        Expanded(
            child: Panel(
                dark: true,
                edge: Look.hueOf(context).light,
                title: name,
                detail: _window?['folder'] == null ? null : shortPath(_window!['folder'] as String),
                end: Row(children: [
                  Round(Ico.clipboard, size: 40, label: 'Chép chữ đang chọn', onTap: _copy),
                  const SizedBox(width: 8),
                  Round(Ico.more,
                      size: 40,
                      label: 'Tùy chọn phiên',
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
            Round(Ico.back, label: 'Quay lại', onTap: nav.back),
            const SizedBox(width: 12),
            Expanded(
                child: Tap(
                    onTap: session == null ? null : () => _sessionMenu(context, live, session),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(name, maxLines: 1, overflow: TextOverflow.ellipsis, style: heading.copyWith(fontSize: 19)),
                      Text(_sending ?? '${live.api.machine.name}, phiên giữ khi rớt mạng',
                          maxLines: 1, overflow: TextOverflow.ellipsis, style: small),
                    ]))),
            if (live.terminalWindows) ...[
              const SizedBox(width: 10),
              Round(Ico.split, label: 'Ô trong cửa sổ', onTap: _paneMenu),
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
              KeyCap(icon: Ico.layers, label: 'Lệnh đã lưu', onTap: onCommands),
            ]),
            const SizedBox(height: 8),
            _row([
              KeyCap(icon: Ico.left, label: 'Trái', onTap: () => control.press(TermKey.left)),
              KeyCap(icon: Ico.up, label: 'Lên', onTap: () => control.press(TermKey.up)),
              KeyCap(icon: Ico.down, label: 'Xuống', onTap: () => control.press(TermKey.down)),
              KeyCap(icon: Ico.right, label: 'Phải', onTap: () => control.press(TermKey.right)),
              KeyCap(icon: Ico.keyboard, label: 'Bàn phím', onTap: () {
                control.focus.hasFocus ? control.focus.unfocus() : control.focus.requestFocus();
              }),
              KeyCap(icon: Ico.clipboard, label: 'Dán', onTap: onPaste),
              KeyCap(icon: Ico.file, label: 'Chép', onTap: onCopy),
              if (onAttach != null) KeyCap(icon: Ico.clip, label: 'Gửi file', onTap: onAttach!),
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
              (44.0, KeyCap(icon: Ico.up, label: 'Lên', onTap: () => control.press(TermKey.up))),
              (44.0, KeyCap(icon: Ico.down, label: 'Xuống', onTap: () => control.press(TermKey.down))),
              (58.0, KeyCap(text: 'Enter', onTap: () => control.press(TermKey.enter))),
              (44.0, KeyCap(text: '^C', label: 'Ctrl C', onTap: () => control.type('\x03'))),
              (44.0, KeyCap(icon: Ico.left, label: 'Trái', onTap: () => control.press(TermKey.left))),
              (44.0, KeyCap(icon: Ico.right, label: 'Phải', onTap: () => control.press(TermKey.right))),
              (48.0, KeyCap(text: 'Ctrl', on: control.ctrl, onTap: control.toggleCtrl)),
              (48.0, KeyCap(text: 'Alt', on: control.alt, onTap: control.toggleAlt)),
              (44.0, KeyCap(text: '/', onTap: () => control.type('/'))),
              (44.0, KeyCap(icon: Ico.keyboard, label: 'Gõ thẳng vào terminal', onTap: () {
                control.focus.hasFocus ? control.focus.unfocus() : control.focus.requestFocus();
              })),
              (44.0, KeyCap(icon: Ico.clipboard, label: 'Dán', onTap: onPaste)),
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

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/app_state.dart';
import '../core/i18n.dart';
import '../core/live.dart';
import '../core/page_work.dart';
import '../ui/agent.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/words.dart';
import 'codex_items.dart';

/// The key of the draft for a conversation that does not exist yet.
const newChat = 'new';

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

/// The readable column of a conversation with what is written below it.
class ChatColumn extends StatelessWidget {
  const ChatColumn({super.key, required this.body, required this.foot});
  final Widget body, foot;

  @override
  Widget build(BuildContext context) => Column(
    children: [
      Expanded(child: body),
      Center(
        heightFactor: 1,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 744),
          child: Padding(padding: EdgeInsets.fromLTRB(12, 6, 12, wide(context) ? 18 : 12), child: foot),
        ),
      ),
    ],
  );
}

class Conversation extends StatefulWidget {
  const Conversation(this.live, this.id, this.models, {super.key, this.folder});
  final Live live;
  final String id;
  final List<Json> models;

  /// Paths inside it are shown without it.
  final String? folder;

  @override
  State<Conversation> createState() => _ConversationState();
}

class _ConversationState extends State<Conversation> {
  final _scroll = ScrollController();
  final _turns = <String, Json>{};
  late final PageWork _work;
  WebSocket? _socket;
  String? _cursor;
  ApiError? _error;
  int _generation = 0, _historyVersion = 0;
  bool _alertReadOnly = false;
  String? _model, _effort;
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
    _work = PageWork(Scope.pageVisibilityOf(context), pause: _pause, resume: _connect);
    _work.start();
  }

  void _pause() {
    _generation++;
    _historyVersion++;
    _work.cancelDelay();
    _socket?.close();
    if (widget.live.visibleThread == widget.id) widget.live.visibleThread = null;
  }

  @override
  void dispose() {
    _pause();
    _work.dispose();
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
        _model = result['model'] as String?;
        _effort = result['effort'] as String?;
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
    if (!_work.visible) return;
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
        _work.after(const Duration(seconds: 3), _connect);
      }
    }
  }

  Future<bool> _send(Json body) async {
    final api = widget.live.api;
    try {
      await api.call('POST', '$path/messages', body: body);
    } on ApiError catch (e) {
      if (e.code != 'busy_elsewhere') rethrow;
      if (!mounted ||
          !await confirm(
            context,
            tr('Send anyway?'),
            tr('This conversation was recently active on another device.'),
            tr('Send'),
          )) {
        return false;
      }
      if (!mounted) return false;
      await api.call('POST', '$path/messages', body: {...body, 'force': true});
    }
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final turns = {..._turns};
    final current = _frame['turn'] as String?;
    if (current != null && (_working || !turns.containsKey(current))) turns[current] = _frame;
    final requests = (_frame['requests'] as List? ?? const []).cast<Json>();
    return ChatColumn(
      body: Stack(
        children: [
          Positioned.fill(
            child: SingleChildScrollView(
              controller: _scroll,
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 712),
                  child: SelectionArea(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (_error != null)
                          Note('$_error', action: tr('Try again'), onTap: _connect)
                        else if (_cursor != null)
                          Center(child: Flat(tr('Show earlier messages'), onTap: () => _history(older: true))),
                        for (final turn in turns.entries)
                          ChatTurn(
                            turn.value,
                            key: ValueKey(turn.key),
                            running: _working && turn.key == current,
                            folder: widget.folder,
                          ),
                        if (_connected)
                          for (final request in requests)
                            ChatRequest(widget.live.api, path, request, key: ValueKey(request['id'])),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          if (!_follow)
            PositionedDirectional(
              bottom: 8,
              end: 12,
              child: Tap(
                label: tr('Latest message'),
                onTap: () {
                  setState(() => _follow = true);
                  _end();
                },
                child: Container(
                  width: 44,
                  height: 44,
                  decoration: BoxDecoration(
                    color: const Color(0xff333333),
                    border: Border.all(color: const Color(0x33ffffff)),
                    shape: BoxShape.circle,
                  ),
                  child: const Center(child: Icn(Ico.down)),
                ),
              ),
            ),
        ],
      ),
      foot: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!_connected)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Text(tr('Disconnected. Reconnecting…'), textAlign: TextAlign.center, style: small),
            ),
          Composer(
            widget.live,
            widget.id,
            widget.models,
            hint: tr('Message {agent}', {'agent': 'Codex'}),
            model: _model,
            effort: _effort,
            connected: _connected,
            alertReadOnly: _alertReadOnly,
            send: _send,
            stop: _working ? () => widget.live.api.call('POST', '$path/stop') : null,
          ),
        ],
      ),
    );
  }
}

/// The rounded box to write in, with the settings of the next turn below the text.
class Composer extends StatefulWidget {
  const Composer(
    this.live,
    this.id,
    this.models, {
    super.key,
    required this.hint,
    required this.send,
    this.stop,
    this.model,
    this.effort,
    this.connected = true,
    this.alertReadOnly = false,
  });
  final Live live;
  final String id, hint;
  final List<Json> models;

  /// Sends a message with its settings. Answers whether it went out.
  final Future<bool> Function(Json body) send;

  /// Set while a turn runs.
  final Future<Object?> Function()? stop;

  /// What this conversation used last.
  final String? model, effort;
  final bool connected, alertReadOnly;

  @override
  State<Composer> createState() => _ComposerState();
}

class _ComposerState extends State<Composer> {
  Live get live => widget.live;
  Api get api => live.api;
  late final _text = TextEditingController(text: live.drafts[widget.id]);
  late final _files = live.attachments.putIfAbsent(widget.id, () => []);
  bool _changeAccess = false;
  bool _picked = false;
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
    if (_busy || !widget.connected || text.trim().isEmpty && _files.isEmpty) return;
    final body = {
      ...settings,
      if (widget.alertReadOnly && _changeAccess && settings['access'] != 'read') 'change_access': true,
      'text': text.trim().isEmpty ? _files.map(baseName).join('\n') : text,
      if (_files.isNotEmpty) 'files': [..._files],
    };
    setState(() => _busy = true);
    await attempt(context, () async {
      if (!await widget.send(body) || !mounted) return;
      if (_text.text == text) {
        _text.clear();
        live.drafts.remove(widget.id);
      }
      _files.clear();
    });
    if (mounted) setState(() => _busy = false);
  }

  /// Enter sends on a keyboard and Shift+Enter starts a new line. An input method that still composes keeps the key.
  KeyEventResult _key(KeyEvent event, Json settings) {
    final enter = event.logicalKey == LogicalKeyboardKey.enter || event.logicalKey == LogicalKeyboardKey.numpadEnter;
    if (onPhone || !enter || event is! KeyDownEvent || HardwareKeyboard.instance.isShiftPressed) {
      return KeyEventResult.ignored;
    }
    if (_text.value.composing.isValid && !_text.value.composing.isCollapsed) return KeyEventResult.ignored;
    _send(settings);
    return KeyEventResult.handled;
  }

  /// What Codex may do and who approves the rest. Full access is as strong as a terminal, so it needs that permission.
  List<(String, String, String, Ico)> _modes() => [
    ('read', tr('Read only'), tr('Codex reads files. It asks you before anything else.'), Ico.lock),
    ('ask', tr('Ask me'), tr('Codex edits the project folder. It asks you before anything beyond that.'), Ico.edit),
    if (live.core?.has('codex_access') ?? false) ...[
      ('auto', tr('Approve for me'), tr('Like Ask me, but an AI reviewer of Codex approves or denies instead of you.'), Ico.check),
      if (api.can('terminal'))
        ('full', tr('Full access'), tr('Codex runs anything on the whole machine and never asks.'), Ico.warning),
    ],
  ];

  /// One setting on a sheet of its own, with what is in use marked.
  Future<String?> _choose(String title, Object? now, List<(String, String, String?, Ico?)> choices, {String? note}) =>
      sheet<String>(
        context,
        title: title,
        builder: (context) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final (value, text, detail, icon) in choices)
              Item(
                icon: icon,
                title: text,
                detail: detail,
                lines: 2,
                chosen: value == now,
                end: value == now ? const Icn(Ico.check) : null,
                onTap: () => Navigator.pop(context, value),
              ),
            if (note != null)
              Padding(padding: const EdgeInsets.fromLTRB(10, 10, 10, 4), child: Text(note, style: small)),
          ],
        ),
      );

  @override
  Widget build(BuildContext context) {
    final app = Scope.of(context), machine = api.machine.id;
    final prefs = app.chatSettings(machine), models = widget.models;
    // A conversation keeps its own model until another one is chosen here.
    final wanted = _picked ? prefs['model'] : widget.model ?? prefs['model'];
    final model =
        models.where((m) => m['id'] == wanted).firstOrNull ??
        models.where((m) => m['default'] == true).firstOrNull ??
        models.firstOrNull;
    final efforts = (model?['efforts'] as List? ?? const []).cast<String>();
    final thinking = _picked ? prefs['effort'] : widget.effort ?? prefs['effort'];
    final effort = efforts.contains(thinking) ? thinking : model?['default_effort'] ?? efforts.firstOrNull;
    final protected = widget.alertReadOnly && !_changeAccess;
    final modes = _modes();
    // A mode this machine does not offer falls back to asking.
    final access = protected ? 'read' : modes.map((m) => m.$1).firstWhere((m) => m == prefs['access'], orElse: () => 'ask');
    final mode = modes.firstWhere((m) => m.$1 == access);
    final settings = <String, dynamic>{'model': ?model?['id'], 'effort': ?effort, 'access': access};
    final empty = _text.text.trim().isEmpty && _files.isEmpty, stop = empty ? widget.stop : null;
    const quiet = TextStyle(fontSize: 13, height: 1.35);
    void keep(Object? model, Object? effort) {
      app.saveChatSettings(machine, {...prefs, 'model': ?model, 'effort': ?effort});
      if (mounted) setState(() => _picked = true);
    }

    Widget chip(String label, String text, Future<void> Function() onTap, {Ico? icon, Color? tint}) => Semantics(
      label: label,
      child: Flat(text, icon: icon, after: Ico.swap, height: 36, tint: tint, style: quiet, onTap: onTap),
    );
    final chips = Wrap(
      spacing: 5,
      runSpacing: 5,
      children: [
        chip(
          tr('Access'),
          mode.$2,
          () async {
            final value = await _choose(
              tr('Access'),
              access,
              modes,
              note: live.core?.has('codex_access') ?? true ? null : tr('Update the core of this machine for more modes.'),
            );
            if (value == null || value == access || !mounted || !context.mounted) return;
            if (value == 'full' &&
                !await confirm(
                  context,
                  tr('Give Codex full access?'),
                  tr(
                    'Codex can change or delete any file, run any command and use the internet on {machine} without asking you. This stays on for all chats on this machine until you change it.',
                    {'machine': api.machine.name},
                  ),
                  tr('Give full access'),
                )) {
              return;
            }
            if (!mounted) return;
            setState(() => _changeAccess = value != 'read');
            app.saveChatSettings(machine, {...prefs, 'access': value});
          },
          icon: wide(context) || access == 'full' ? mode.$4 : null,
          tint: access == 'full' ? const Color(0x66d9622b) : null,
        ),
        if (model != null)
          chip(tr('Model'), '${model['name']}'.replaceFirst('GPT-', ''), () async {
            final value = await _choose(tr('Model'), model['id'], [
              for (final m in models) (m['id'] as String, m['name'] as String, null, null),
            ]);
            final next = models.where((m) => m['id'] == value).firstOrNull;
            if (next == null) return;
            final levels = next['efforts'] as List;
            keep(value, levels.contains(effort) ? effort : next['default_effort'] ?? levels.firstOrNull);
          }),
        if (effort != null)
          chip(tr('Reasoning effort'), tr('Effort: {level}', {'level': _level('$effort')}), () async {
            final value = await _choose(tr('Reasoning effort'), effort, [
              for (final e in efforts) (e, _level(e), null, null),
            ], note: tr('Higher effort thinks longer and uses more of your plan.'));
            if (value != null) keep(model?['id'], value);
          }),
      ],
    );
    final field = Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) => _key(event, settings),
      child: TextField(
        controller: _text,
        minLines: 1,
        maxLines: 8,
        autocorrect: false,
        textCapitalization: TextCapitalization.sentences,
        style: const TextStyle(fontSize: 15, height: 1.45, color: Colors.white),
        decoration: InputDecoration(
          border: InputBorder.none,
          isDense: true,
          contentPadding: const EdgeInsets.fromLTRB(12, 11, 12, 9),
          hintText: widget.hint,
          hintStyle: const TextStyle(color: Color(0xffa3a3a3)),
        ),
        onChanged: (text) => setState(() => live.drafts[widget.id] = text),
      ),
    );
    final attach = api.can('files') && (!live.windows || api.can('control'))
        ? Quiet(Ico.plus, label: tr('Send a file or image'), onTap: _busy ? null : _attach)
        : null;
    final send = Tap(
      label: stop != null ? tr('Stop') : (_busy ? tr('Sending…') : tr('Send')),
      radius: 20,
      onTap: !widget.connected || _busy
          ? null
          : stop != null
          ? () => attempt(context, stop)
          : empty
          ? null
          : () => _send(settings),
      child: Padding(
        padding: const EdgeInsets.all(3),
        child: Container(
          width: 38,
          height: 38,
          decoration: BoxDecoration(color: Agent.codex.fill, shape: BoxShape.circle),
          child: Center(child: Icn(stop != null ? Ico.stop : Ico.up, size: 19, color: Agent.codex.ink)),
        ),
      ),
    );
    return Container(
      padding: const EdgeInsets.fromLTRB(6, 4, 6, 6),
      decoration: BoxDecoration(
        color: const Color(0xff2b2b2b),
        border: Border.all(color: const Color(0x24ffffff)),
        borderRadius: BorderRadius.circular(26),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_files.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(6, 6, 6, 0),
              child: Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final file in _files)
                    Flat(
                      baseName(file),
                      after: Ico.close,
                      height: 38,
                      style: quiet,
                      onTap: _busy ? null : () => setState(() => _files.remove(file)),
                    ),
                ],
              ),
            ),
          if (wide(context)) ...[
            field,
            Row(children: [?attach, Expanded(child: chips), const SizedBox(width: 4), send]),
          ] else ...[
            Row(crossAxisAlignment: CrossAxisAlignment.end, children: [?attach, Expanded(child: field), send]),
            Padding(padding: const EdgeInsets.fromLTRB(2, 4, 0, 2), child: chips),
          ],
        ],
      ),
    );
  }
}

/// Codex names its levels in lower case and may add more.
String _level(String name) => switch (name) {
  'low' => tr('Low'),
  'medium' => tr('Medium'),
  'high' => tr('High'),
  'xhigh' => tr('Very high'),
  'max' => tr('Maximum'),
  _ => name.isEmpty ? name : name[0].toUpperCase() + name.substring(1),
};

import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/app_state.dart';
import '../core/i18n.dart';
import '../core/live.dart';
import '../ui/agent.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/nav.dart';
import '../ui/words.dart';
import 'ai.dart' show lockedNote;
import 'files.dart';
import 'terminal.dart';

/// The folders where Claude Code listens to the Claude app. The conversations themselves stay in that app.
class ClaudeRoom extends StatefulWidget {
  const ClaudeRoom(this.live, {super.key});
  final Live live;

  @override
  State<ClaudeRoom> createState() => _ClaudeRoomState();
}

class _ClaudeRoomState extends State<ClaudeRoom> {
  Api get api => widget.live.api;
  Timer? _timer;
  bool _busy = false;
  late final AppLifecycleListener _lifecycle;
  Future<void> Function()? _reload;

  /// The project folders shared with Codex, with their names. Read once, the state of Claude every few seconds.
  List<Json>? _projects;

  void _refresh() => _reload?.call();

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onPause: () => _timer?.cancel(), onResume: _refresh);
  }

  @override
  void dispose() {
    _timer?.cancel();
    _lifecycle.dispose();
    super.dispose();
  }

  Future<Json> _status(bool ask) async {
    final data = await api.get('/claude/remote', ask: ask);
    if (_projects == null && widget.live.core?.has('projects') == true) {
      try {
        _projects = ((await api.get('/projects', ask: false))['projects'] as List).cast<Json>();
      } on ApiError {
        // The folders Claude knows are enough.
      }
    }
    _timer?.cancel();
    if (mounted && (data['folders'] as List).any((r) => r['wanted'] == true)) {
      _timer = Timer(const Duration(seconds: 5), _refresh);
    }
    return data;
  }

  String _key(Object? folder) => widget.live.windows ? '$folder'.toLowerCase() : '$folder';

  /// Projects Claude was never turned on for. Of those nobody saved, only the latest.
  List<Json> _others(List<Json> known) {
    final keys = {for (final row in known) _key(row['folder'])};
    return [
      for (final (i, p) in (_projects ?? const <Json>[]).indexed)
        if ((p['saved'] == true || i < 5) && !keys.contains(_key(p['folder'])))
          {'folder': p['folder'], 'wanted': false, 'state': 'off', 'new': true},
    ];
  }

  Future<void> _change(String folder, bool on, {bool first = false}) async {
    if (first &&
        !await confirm(
          context,
          tr('Turn on Claude Remote Control?'),
          tr('Anyone with your Claude account can control this folder.\n{folder}', {'folder': folder}),
          tr('Turn on'),
        )) {
      return;
    }
    if (!mounted || _busy) return;
    setState(() => _busy = true);
    await attempt(context, () async {
      await api.call('PUT', '/claude/remote', body: {'folder': folder, 'on': on});
      if (mounted) await _reload?.call();
    });
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _add() async {
    final path = await chooseAgentFolder(context, widget.live);
    if (path != null && mounted) await _change(path, true, first: true);
  }

  Widget _login([String? folder]) => Note(
    tr('Run claude auth login in a terminal on this machine.'),
    action: tr('New terminal'),
    onTap: () => newSession(context, widget.live, folder: folder),
  );

  Widget _folder(Json row) {
    final path = row['folder'] as String;
    final project = _projects?.where((p) => _key(p['folder']) == _key(path)).firstOrNull;
    final state = row['state'], session = row['terminal'] as String?;
    final (label, color) = switch (state) {
      'needs_answer' => (tr('Waiting for you'), Tint.edge),
      'needs_sign_in' => (tr('Sign in to Claude'), Tint.edge),
      'on' => (tr('Connected'), Tint.added),
      'off' => (tr('Off'), Tint.muted),
      'failed' => (tr('Stopped'), Tint.removed),
      _ => (tr('Starting…'), Hue.blue.light),
    };
    return Container(
      padding: const EdgeInsets.fromLTRB(6, 6, 6, 6),
      decoration: BoxDecoration(
        color: Agent.claude.card,
        border: Border.all(color: const Color(0x14ffffff)),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SwitchItem(
            title: project?['name'] as String? ?? baseName(path),
            detail: shortPath(path),
            on: row['wanted'] == true,
            onChange: _busy ? null : (on) => _change(path, on, first: row['new'] == true),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
            child: Row(
              spacing: 7,
              children: [
                Dot(color),
                Expanded(child: Text(label, style: small)),
              ],
            ),
          ),
          if (state == 'needs_sign_in') _login(path),
          for (final button in [
            if (state == 'needs_answer' || state == 'starting') ...[
              if (session == null && state == 'needs_answer')
                Text(tr('Run claude in this folder to review trust, then try again.'), style: small),
              Flat(
                state == 'needs_answer' ? tr('Answer in the terminal') : tr('Open terminal'),
                icon: Ico.terminal,
                agent: state == 'needs_answer' ? Agent.claude : null,
                onTap: () => session == null
                    ? newSession(context, widget.live, folder: path)
                    : enter(context, api.machine, Section.terminal, (n) => n.session = session),
              ),
            ],
            if (state == 'needs_sign_in' || state == 'failed' || state == 'needs_answer' && session == null)
              Flat(tr('Try again'), onTap: _busy ? null : () => _change(path, true)),
            if (state == 'on')
              Flat(
                tr('Chat in the Claude app'),
                after: Ico.right,
                agent: Agent.claude,
                onTap: () {
                  const home = 'https://claude.ai/code';
                  final url = row['url'] as String? ?? home;
                  final valid = url == home || url.startsWith('$home/') || url.startsWith('$home?');
                  attempt(context, () => Scope.read(context).device.open(valid ? url : home));
                },
              ),
          ])
            Padding(padding: const EdgeInsets.fromLTRB(8, 0, 8, 8), child: button),
        ],
      ),
    );
  }

  Widget _page(BuildContext context) {
    final roomy = wide(context);
    return ListView(
      padding: EdgeInsets.fromLTRB(16, roomy ? 36 : 10, 16, 24),
      children: [
        Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 660),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  tr('Which folder are we working in today?'),
                  style: TextStyle(
                    fontFamily: onPhone ? 'serif' : 'Cambria',
                    fontFamilyFallback: const ['BeVietnamPro'],
                    fontSize: roomy ? 36 : 29,
                    height: 1.25,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  tr(
                    'Claude runs on this machine. Talk to it in the Claude app. Anyone with your Claude account can control the folders you turn on.',
                  ),
                  style: small,
                ),
                const SizedBox(height: 16),
                Load<Json>(
                  api: api,
                  from: _status,
                  builder: (context, data, reload) {
                    _reload = reload;
                    final folders = (data['folders'] as List).cast<Json>();
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 10,
                      children: [
                        if (data['installed'] != true)
                          Note(
                            tr('Install Claude Code on this machine.'),
                            action: tr('Go to terminal'),
                            onTap: () => NavScope.read(context).open(Section.terminal),
                          )
                        else if (data['signed_in'] != true && !folders.any((r) => r['state'] == 'needs_sign_in'))
                          _login(),
                        ...folders.map(_folder),
                        if (data['installed'] == true && data['signed_in'] == true) ...[
                          ..._others(folders).map(_folder),
                          Flat(tr('Add project folder'), icon: Ico.plus, height: 50, onTap: _busy ? null : _add),
                        ] else
                          Flat(tr('Try again'), onTap: reload),
                      ],
                    );
                  },
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => Room(
    Agent.claude,
    child: Column(
      children: [
        RoomBar('Claude', detail: api.machine.name, onBack: NavScope.read(context).closeRoom),
        Expanded(
          child: Gate(
            api: api,
            permission: 'agents',
            builder: (context) => api.unlocked.value ? _page(context) : lockedNote(context, widget.live),
          ),
        ),
      ],
    ),
  );
}

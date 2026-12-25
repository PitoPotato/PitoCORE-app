import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/app_state.dart';
import '../core/i18n.dart';
import '../core/live.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/nav.dart';
import 'files.dart';
import 'terminal.dart';

class ClaudeRemote extends StatefulWidget {
  const ClaudeRemote(this.live, {super.key});
  final Live live;

  @override
  State<ClaudeRemote> createState() => _ClaudeRemoteState();
}

class _ClaudeRemoteState extends State<ClaudeRemote> {
  Api get api => widget.live.api;
  Timer? _timer;
  bool _busy = false;
  late final AppLifecycleListener _lifecycle;
  Future<void> Function()? _reload;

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
    _timer?.cancel();
    if (mounted && (data['folders'] as List).any((r) => r['wanted'] == true)) {
      _timer = Timer(const Duration(seconds: 5), _refresh);
    }
    return data;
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
    final path = row['folder'] as String, state = row['state'], session = row['terminal'] as String?;
    final label = switch (state) {
      'needs_answer' => tr('Waiting for you'),
      'needs_sign_in' => tr('Sign in to Claude'),
      'on' => tr('Connected'),
      'off' => tr('Off'),
      'failed' => tr('Stopped'),
      _ => tr('Starting…'),
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SwitchItem(
          title: path,
          detail: label,
          on: row['wanted'] == true,
          onChange: _busy ? null : (on) => _change(path, on),
        ),
        if (state == 'needs_sign_in') _login(path),
        if (state == 'needs_answer' || state == 'starting') ...[
          if (session == null && state == 'needs_answer')
            Text(tr('Run claude in this folder to review trust, then try again.'), style: small),
          Act(
            state == 'needs_answer' ? tr('Answer in the terminal') : tr('Open terminal'),
            icon: Ico.terminal,
            primary: state == 'needs_answer',
            onTap: () => session == null
                ? newSession(context, widget.live, folder: path)
                : enter(context, api.machine, Section.terminal, (n) => n.session = session),
          ),
        ],
        if (state == 'needs_sign_in' || state == 'failed' || state == 'needs_answer' && session == null)
          Act(tr('Try again'), onTap: _busy ? null : () => _change(path, true)),
        if (state == 'on')
          Act(
            tr('Open in Claude'),
            primary: true,
            onTap: () {
              const home = 'https://claude.ai/code';
              final url = row['url'] as String? ?? home;
              final valid = url == home || url.startsWith('$home/') || url.startsWith('$home?');
              attempt(context, () => Scope.read(context).device.open(valid ? url : home));
            },
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => Block(
    title: 'Claude',
    children: [
      Text(
        tr(
          'Claude runs on this machine. Talk to it in the Claude app. Anyone with your Claude account can control the folders you turn on.',
        ),
        style: small,
      ),
      const SizedBox(height: 12),
      Load<Json>(
        api: api,
        from: _status,
        builder: (context, data, reload) {
          _reload = reload;
          final folders = (data['folders'] as List).cast<Json>();
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (data['installed'] != true)
                Note(
                  tr('Install Claude Code on this machine.'),
                  action: tr('Go to terminal'),
                  onTap: () => NavScope.read(context).open(Section.terminal),
                )
              else if (data['signed_in'] != true && !folders.any((r) => r['state'] == 'needs_sign_in'))
                _login(),
              ...ruled(folders.map(_folder)),
              if (data['installed'] == true && data['signed_in'] == true)
                Act(tr('Add folder'), icon: Ico.plus, onTap: _busy ? null : _add)
              else
                Act(tr('Try again'), onTap: reload),
            ],
          );
        },
      ),
    ],
  );
}

import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/app_state.dart';
import '../core/app_updates.dart';
import '../core/i18n.dart';
import '../core/live.dart';
import '../core/updates.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/nav.dart';
import '../ui/words.dart';

const updatesPart = 6;

String get _androidAsks => tr('Android will ask you to confirm before installing.');

/// Downloads, checks and installs the newest app. On Windows the app closes and opens again by itself.
Future<void> installUpdate(BuildContext context) =>
    attempt(context, Scope.read(context).updates.install);

/// Offers a new version on top of the current page.
Future<void> offerUpdate(BuildContext context, AppRelease release) async {
  final yes = await confirm(
    context,
    tr('PitoCORE {version} is available', {'version': release.version}),
    [
      if (release.notes.isNotEmpty) release.notes.trim(),
      Platform.isAndroid
          ? _androidAsks
          : tr('The app will restart automatically. Your paired machines are kept.'),
    ].join('\n\n'),
    tr('Update now'),
  );
  if (yes && context.mounted) await installUpdate(context);
}

Widget? updateCard(BuildContext context, List<Live> all) {
  final updates = Scope.of(context).updates, app = updates.available;
  final cores = [
    for (final live in all)
      if (live.machine != null && live.core == null)
        tr('{machine} is running an older core', {'machine': live.api.machine.name})
      else if (live.updates?['core'] case {'available': final String version})
        tr('{machine} has core {version} available', {'machine': live.api.machine.name, 'version': version}),
  ];
  if (app == null && cores.isEmpty) return null;
  void open() {
    final nav = NavScope.read(context);
    nav.go(() {
      nav.section = Section.settings;
      nav.settings = updatesPart;
    });
  }

  return Block(
    children: [
      if (app != null) ...[
        Item(
          icon: Ico.down,
          lit: true,
          title: tr('PitoCORE {version} is available', {'version': app.version}),
          detail: tr('You’re running version {version}.', {'version': appVersion}),
          end: const Icn(Ico.next),
          onTap: open,
        ),
        const SizedBox(height: 8),
        _InstallButton(updates),
      ],
      if (cores.isNotEmpty)
        Item(
          icon: Ico.server,
          title: tr('Update core'),
          detail: cores.join('\n'),
          end: const Icn(Ico.next),
          onTap: open,
        ),
    ],
  );
}

class _InstallButton extends StatelessWidget {
  const _InstallButton(this.updates);

  final AppUpdates updates;

  @override
  Widget build(BuildContext context) {
    final progress = updates.progress;
    return Act(
      progress == null ? tr('Update now') : tr('Downloading {percent}%', {'percent': (100 * progress).round()}),
      icon: Ico.down,
      primary: true,
      onTap: progress == null ? () => installUpdate(context) : null,
    );
  }
}

class UpdatesPane extends StatefulWidget {
  const UpdatesPane({super.key});

  @override
  State<UpdatesPane> createState() => _UpdatesPaneState();
}

class _UpdatesPaneState extends State<UpdatesPane> {
  final _starting = <String>{};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final state = Scope.read(context);
      for (final machine in state.machines) {
        unawaited(state.liveOf(machine).loadUpdates());
      }
    });
  }

  Future<void> _updateCore(Live live, String version) async {
    if (!await confirm(
      context,
      tr('Update the core to {version}?', {'version': version}),
      tr('The connection to {machine} will drop for about a minute.', {'machine': live.api.machine.name}),
      tr('Update'),
    )) {
      return;
    }
    if (!mounted) return;
    setState(() => _starting.add(live.api.machine.id));
    try {
      await attempt(context, () => live.updateCore(version));
    } finally {
      if (mounted) setState(() => _starting.remove(live.api.machine.id));
    }
  }

  Future<void> _source(AppState state) async {
    final text = await askText(
      context,
      tr('Update source'),
      note:
          tr('HTTPS address for releases. The app only installs releases signed by PitoCORE, regardless of the source.'),
      hint: publicSource,
      initial: state.prefs.updateSource,
    );
    if (text == null || !mounted) return;
    final uri = sourceUri(text);
    if (uri == null) {
      say(context, tr('Enter an HTTPS address.'));
      return;
    }
    _setSource(state, '$uri');
  }

  void _setSource(AppState state, String source) {
    state.updates.sourceChanged();
    state.setPrefs((prefs) => prefs.updateSource = source);
    unawaited(state.updates.check());
  }

  @override
  Widget build(BuildContext context) {
    final state = Scope.of(context),
        all = [for (final m in Scope.of(context).machines) state.liveOf(m)];
    final updates = state.updates, available = updates.available;
    final online = state.prefs.updateSource.isNotEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 14,
      children: [
        Block(
          title: tr('App'),
          children: [
            Item(
              icon: Ico.screen,
              title: 'PitoCORE $appVersion',
              detail: updates.checking
                  ? tr('Checking for updates…')
                  : available != null
                  ? tr('Version {version} is ready.', {'version': available.version})
                  : updates.problem != null
                  ? tr('Couldn’t check for updates. {error}', {'error': updates.problem})
                  : tr('No newer version found.'),
            ),
            if (available != null) ...[
              if (available.notes.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(10, 4, 10, 12),
                  child: Text(available.notes),
                ),
              _InstallButton(updates),
              if (Platform.isAndroid) Text(_androidAsks, style: small),
            ] else if (online)
              Act(
                tr('Check for updates'),
                icon: Ico.restart,
                onTap: updates.checking
                    ? null
                    : () {
                        for (final live in all) {
                          if (live.core?.has('updates') == true) unawaited(live.loadUpdates(look: true));
                        }
                        updates.check();
                      },
              ),
            SwitchItem(
              title: tr('Check for updates online'),
              detail: online
                  ? tr('On startup and every few hours. No information about your machines is sent.')
                  : tr('Off. The app only checks with paired machines.'),
              on: online,
              onChange: (on) => _setSource(state, on ? publicSource : ''),
            ),
            if (online)
              Item(
                icon: Ico.tune,
                title: tr('Update source'),
                detail: Uri.parse(state.prefs.updateSource).host,
                end: const Icn(Ico.next),
                onTap: () => _source(state),
              ),
          ],
        ),
        for (final live in all)
          () {
            final info = live.updates?['core'] as Json?;
            final version = info?['available'] as String?;
            final busy =
                info?['state'] == 'updating' ||
                _starting.contains(live.api.machine.id);
            final permitted =
                live.api.can('control') && live.api.can('terminal');
            return Block(
              title: live.api.machine.name,
              children: [
                Item(
                  icon: Ico.server,
                  title: live.core == null
                      ? tr('PitoCORE core')
                      : tr('Core {version}', {'version': live.core!.version}),
                  detail: [
                    if (live.machine == null) tr('Couldn’t connect'),
                    if (live.machine != null && live.core == null)
                      tr('The core is old and needs a manual update'),
                    if (version != null) tr('Version {version} available', {'version': version}),
                    if (info != null &&
                        version == null &&
                        !busy &&
                        info['state'] == null)
                      tr('No update available'),
                  ].join('\n'),
                ),
                if (info?['notes'] case final String notes
                    when notes.isNotEmpty)
                  Text(notes),
                if (busy) Note(tr('Updating. The app will reconnect automatically.')),
                if (info?['state'] == 'done' && info?['finished'] is num)
                  Note(
                    tr('Updated on {date}', {'date': _finishedDate(info!['finished'] as num)}),
                    icon: Ico.check,
                  ),
                if (info?['state'] == 'rolled_back' ||
                    info?['state'] == 'failed')
                  Note(
                    info?['state'] == 'rolled_back'
                        ? tr('Rolled back to the previous version\n{error}', {'error': _failure(info?['error'])})
                        : tr('Update failed\n{error}', {'error': _failure(info?['error'])}),
                    icon: Ico.warning,
                  ),
                if (version != null && !busy)
                  if (info?['can_update'] == true && permitted)
                    Act(
                      tr('Update core'),
                      icon: Ico.down,
                      primary: true,
                      onTap: () => _updateCore(live, version),
                    )
                  else
                    Note(
                      !permitted
                          ? tr('This device needs control and terminal permissions.')
                          : tr('This core needs a manual update.'),
                    ),
              ],
            );
          }(),
      ],
    );
  }
}

String _finishedDate(num seconds) {
  final date = fromSeconds(seconds);
  final short = dayMonth(date);
  return switch (language) {
    'zh' || 'ja' => '${date.year}/$short',
    'de' || 'ru' => '$short${date.year}',
    _ => '$short/${date.year}',
  };
}

String _failure(Object? reason) {
  final value = '$reason';
  final text = switch (value) {
    _ when value.contains('running jobs') =>
      tr('Wait for the running jobs on this machine to finish.'),
    _ when value.contains('dependency') => tr('The machine is missing a required dependency.'),
    _ when value.contains('wheel has changed') => tr('The update file has changed.'),
    _ when value.contains('wheel could not be installed') =>
      tr('The machine couldn’t install the update package.'),
    _ when value.contains('pass its check') =>
      tr('The new version failed its check.'),
    _ when value.contains('interrupted') => tr('The updater was interrupted.'),
    _ when value.contains('read or write') =>
      tr('The machine couldn’t read or write the update file.'),
    _ => tr('The core failed to start reliably.'),
  };
  return value.contains('Rollback failed')
      ? tr('{error} The machine couldn’t roll back to the previous version.', {'error': text})
      : text;
}

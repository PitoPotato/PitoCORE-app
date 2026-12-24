import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/i18n.dart';
import '../core/api.dart';
import '../core/app_state.dart';
import '../core/live.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/nav.dart';
import '../ui/words.dart';
import 'backup_store.dart';

List<Json> _rows(Json data, String key) => (data[key] as List? ?? const []).cast<Json>();
List<String> _strings(Json data, String key) => (data[key] as List? ?? const []).cast<String>();
String _planPath(Json plan) => '/backups/plans/${segment(plan['id']!)}';
String _repoPath(Json repo) => '/backups/repositories/${segment(repo['id']!)}';
String _dated(num? seconds) =>
    seconds == null ? tr('None yet') : '${dayMonth(fromSeconds(seconds))}, ${clock(fromSeconds(seconds))}';

String get _diskWarning => tr('The repository and your data may share a disk. If it fails, you could lose both.');
String get _databaseWarning => tr('Files copied while a database is running may be unusable.');
String get _unknownDatabase => tr('The database type is unknown or no export tool was found.');
const _waiting = 'Waiting for the backup PC to come online';
String get _passwordWarning =>
    tr('Keep the password in a password manager or write it down. No one can open the backup without it, including us. If the server fails, its copy of the password is lost.');

class BackupsScreen extends StatelessWidget {
  const BackupsScreen(this.live, {super.key, this.initialContainer});

  final Live live;
  final String? initialContainer;

  @override
  Widget build(BuildContext context) {
    final api = live.api;
    final receives = live.core?.has('backup_store') == true;
    if (live.core?.has('backups') != true) {
      return receives
          ? Screen(title: tr('Backups'), narrow: true, children: [BackupStorePanel(api)])
          : const SizedBox.shrink();
    }
    return Gate(
      api: api,
      permission: 'files',
      builder: (context) => Load<Json>(
        api: api,
        from: (ask) => api.get('/backups', ask: ask),
        builder: (context, data, reload) => _page(context, data, reload),
      ),
    );
  }

  Widget _page(BuildContext context, Json data, Future<void> Function() reload) {
    final api = live.api;
    final repos = _rows(data, 'repositories');
    final plans = _rows(data, 'plans');
    final ready = repos.where((repo) => repo['ready'] == true).toList();
    final places = _strings(data, 'places');
    final available = data['available'] == true;
    final write = available && api.can('control');

    Future<void> addRepo() async {
      final result = await sheet<Json>(
        context,
        title: tr('Choose backup destination'),
        builder: (_) => _RepositoryForm(api, places, canChooseMachine: live.core?.has('backup_store_client') == true),
      );
      if (result != null && context.mounted) {
        await _confirmRepository(context, api, result['repository'] as Json, result['password'] as String?);
      }
      if (context.mounted) await reload();
    }

    Future<void> edit(Json repo, [Json? plan]) async {
      final saved = await sheet<bool>(
        context,
        title: plan == null ? tr('Choose what to back up') : tr('Edit backup schedule'),
        builder: (_) => _PlanForm(
          live,
          ready,
          repo,
          places,
          plan: plan,
          initialContainer: initialContainer,
          defaultExcludes: data['default_excludes'] == null ? null : _strings(data, 'default_excludes'),
        ),
      );
      if (saved == true && context.mounted) await reload();
    }

    return Screen(
      title: tr('Backups'),
      narrow: true,
      actions: [Round(Ico.restart, label: tr('Refresh backups'), onTap: reload)],
      onRefresh: reload,
      children: [
        if (live.core?.has('backup_store') == true) BackupStorePanel(api),
        if (!available)
          Block(
            children: [
              Note(tr('The server needs restic 0.17 or later. On Ubuntu, check the version after installing:'), icon: Ico.warning),
              Well('sudo apt install restic\nrestic version'),
            ],
          ),
        if (available && plans.isEmpty)
          Block(
            children: [
              Item(icon: Ico.backup, title: tr('Set up backups')),
              Item(
                icon: Ico.folder,
                title: tr('Choose backup destination'),
                end: repos.isNotEmpty ? const Icn(Ico.check) : null,
                onTap: write ? addRepo : null,
              ),
              Item(
                icon: Ico.lock,
                title: tr('Save and confirm the password'),
                end: ready.isNotEmpty ? const Icn(Ico.check) : null,
                onTap: !write || repos.every((repo) => repo['ready'] == true)
                    ? null
                    : () async {
                        final repo = repos.firstWhere((repo) => repo['ready'] != true);
                        await _confirmRepository(context, api, repo, null);
                        if (context.mounted) await reload();
                      },
              ),
              Item(
                icon: Ico.layers,
                title: tr('Choose what to back up'),
                onTap: write && ready.isNotEmpty ? () => edit(ready.first) : null,
              ),
            ],
          ),
        if (plans.isNotEmpty)
          Block(
            title: tr('Backup schedules'),
            end: write && ready.isNotEmpty
                ? Round(Ico.plus, label: tr('Add backup schedule'), onTap: () => edit(ready.first))
                : null,
            children: ruled([
              for (final plan in plans)
                _PlanCard(
                  api,
                  plan,
                  machineId:
                      repos.where((repo) => repo['id'] == plan['repository']).firstOrNull?['machine_id'] as String?,
                  write: write,
                  onDone: reload,
                  edit: () => edit(ready.firstWhere((repo) => repo['id'] == plan['repository']), plan),
                ),
            ]),
          ),
        if (repos.isNotEmpty)
          Block(
            title: tr('Backup repository'),
            end: write ? Round(Ico.plus, label: tr('Add backup repository'), onTap: addRepo) : null,
            children: ruled([
              for (final repo in repos)
                Item(
                  icon: repo['ready'] == true ? Ico.backup : Ico.lock,
                  title: '${repo['name']}',
                  detail: '${repo['location']}${repo['same_disk'] == true ? '\n$_diskWarning' : ''}',
                  lines: 3,
                  end: write
                      ? Round(
                          Ico.more,
                          label: tr('Repository options for {name}', {'name': repo['name']}),
                          onTap: () async {
                            await _repositoryMenu(context, api, repo, places);
                            if (context.mounted) await reload();
                          },
                        )
                      : null,
                  onTap: !available
                      ? null
                      : repo['ready'] == true
                      ? () => _showSnapshots(context, api, repo, places)
                      : !write
                      ? null
                      : () async {
                          await _confirmRepository(context, api, repo, null);
                          if (context.mounted) await reload();
                        },
                ),
            ]),
          ),
      ],
    );
  }
}

class _PlanCard extends StatelessWidget {
  const _PlanCard(
    this.api,
    this.plan, {
    required this.machineId,
    required this.write,
    required this.onDone,
    required this.edit,
  });

  final Api api;
  final Json plan;
  final String? machineId;
  final bool write;
  final Future<void> Function() onDone;
  final VoidCallback edit;

  @override
  Widget build(BuildContext context) {
    final id = plan['job'] as String?;
    final canChange = write && (_strings(plan, 'containers').isEmpty || api.can('terminal'));
    final last = plan['last_good'] as num?, next = plan['next'] as num?, bytes = plan['size'] as num?;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Item(
          icon: Ico.backup,
          lit: id != null,
          title: '${plan['name']}',
          detail: [
            if (plan['state'] == 'waiting')
              tr('Waiting for the PC to turn on. Latest backup: {date}', {'date': _dated(last)})
            else
              bytes == null
                  ? tr('Latest backup {date}', {'date': _dated(last)})
                  : tr('Latest backup {date} · {size}', {'date': _dated(last), 'size': size(bytes)}),
            tr('Next backup {date}', {'date': _dated(next)}),
            if (plan['warning'] == 'live_database_copy') _databaseWarning,
            if (plan['warning'] == 'unknown_database') _unknownDatabase,
          ].join('\n'),
          lines: 4,
          end: canChange && id == null
              ? Round(Ico.more, label: tr('Schedule options for {name}', {'name': plan['name']}), onTap: () => _menu(context))
              : null,
        ),
        if (canChange || id != null)
          Act(
            id == null ? tr('Back up now') : tr('View progress'),
            primary: id == null,
            icon: Ico.backup,
            onTap: () async {
              if (id == null) {
                await _runBackup(context, api, plan, machineId: machineId);
              } else {
                await _viewBackup(context, api, plan, id, cancel: canChange, machineId: machineId);
              }
              if (context.mounted) await onDone();
            },
          ),
        const SizedBox(height: 8),
      ],
    );
  }

  Future<void> _menu(BuildContext context) async {
    final action = await choose(context, tr('Schedule {name}', {'name': plan['name']}), [
      ('edit', tr('Edit schedule'), Ico.edit),
      ('remove', tr('Delete schedule'), Ico.trash),
    ]);
    if (!context.mounted) return;
    if (action == 'edit') edit();
    if (action == 'remove' &&
        await confirm(context, tr('Delete backup schedule?'), tr('Saved snapshots remain in the repository.'), tr('Delete schedule')) &&
        context.mounted) {
      await attempt(context, () async => api.call('DELETE', _planPath(plan)));
      if (context.mounted) await onDone();
    }
  }
}

/// Reuses a plan that already covers this container, or opens setup with the container selected.
Future<bool> backupBeforeUpdate(BuildContext context, Live live, String container) async {
  Json? data;
  if (!await attempt(context, () async => data = await live.api.get('/backups')) || !context.mounted) {
    return false;
  }
  final plans = _rows(data!, 'plans').where((plan) => _strings(plan, 'containers').contains(container)).toList();
  if (plans.isEmpty || data!['available'] != true) {
    await enter(context, live.api.machine, Section.backups, (nav) => nav.backupContainer = container);
    return false;
  }
  final picked = plans.length == 1
      ? plans.single
      : await choose(context, tr('Choose backup schedule'), [for (final p in plans) (p, '${p['name']}', Ico.backup)]);
  if (!context.mounted || picked == null) return false;
  final active = picked['job'] as String?;
  final machine =
      _rows(data!, 'repositories').where((repo) => repo['id'] == picked['repository']).firstOrNull?['machine_id']
          as String?;
  return active == null
      ? _runBackup(context, live.api, picked, machineId: machine)
      : _viewBackup(context, live.api, picked, active, cancel: true, machineId: machine);
}

Future<bool> _runBackup(BuildContext context, Api api, Json plan, {String? machineId}) async {
  Json? job;
  final ok = await attempt(context, () async => job = await api.call('POST', '${_planPath(plan)}/run') as Json);
  if (!ok || !context.mounted) return false;
  return _viewBackup(context, api, plan, job!['id'] as String, cancel: true, machineId: machineId);
}

Future<bool> _viewBackup(
  BuildContext context,
  Api api,
  Json plan,
  String id, {
  required bool cancel,
  String? machineId,
}) async =>
    await sheet<bool>(
      context,
      title: tr('Back up {name}', {'name': plan['name']}),
      builder: (context) {
        final mac = backupPcMac(context, machineId);
        return UpgradeJob(
          api,
          '/jobs/${segment(id)}',
          cancel: cancel ? () async => api.call('POST', '${_planPath(plan)}/cancel') : null,
          wake: mac == null ? null : (context) => wakeBackupPc(context, api, machineId, mac),
        );
      },
    ) ??
    false;

class _RepositoryForm extends StatefulWidget {
  const _RepositoryForm(this.api, this.places, {required this.canChooseMachine});

  final Api api;
  final List<String> places;
  final bool canChooseMachine;

  @override
  State<_RepositoryForm> createState() => _RepositoryFormState();
}

class _RepositoryFormState extends State<_RepositoryForm> {
  final _name = TextEditingController();
  final _location = TextEditingController();
  final _password = TextEditingController();
  var _kind = 'folder', _existing = false, _busy = false;
  Api? _receiver;

  @override
  void dispose() {
    _name.dispose();
    _location.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    setState(() => _busy = true);
    Json? result;
    await attempt(context, () async {
      if (_kind == 'pitocore') {
        result = await provisionBackupStore(widget.api, _receiver!, _name.text.trim());
        return;
      }
      result = await widget.api.call(
        'POST',
        '/backups/repositories',
        body: {
          'name': _name.text.trim(),
          'kind': _kind,
          'location': _location.text.trim(),
          if (_existing) 'password': _password.text,
        },
      ) as Json;
    });
    if (!mounted) return;
    setState(() => _busy = false);
    if (result != null) Navigator.pop(context, result);
  }

  Future<void> _chooseMachine() async {
    setState(() => _busy = true);
    final machine = await pickBackupStore(context, widget.api);
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (machine == null) return;
      _receiver = Scope.read(context).liveOf(machine).api;
      _kind = 'pitocore';
      _existing = false;
      _password.clear();
    });
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: 10,
    children: [
      Text(tr('Repository name'), style: small),
      Field(_name, onChange: (_) => setState(() {})),
      Item(
        icon: Ico.server,
        title: tr('Backup destination'),
        detail: _kind == 'folder' ? tr('Folder on the server') : _receiver?.machine.name ?? _kind,
        onTap: _busy
            ? null
            : () async {
                final kind = await choose(context, tr('Backup destination'), [
                  ('folder', tr('Folder on the server'), Ico.folder),
                  ('sftp', tr('Another machine over SFTP'), Ico.server),
                  ('rclone', tr('Configured rclone remote'), Ico.share),
                  if (widget.canChooseMachine) ('pitocore', tr('Choose machine'), Ico.server),
                ]);
                if (!mounted || kind == null) return;
                if (kind == 'pitocore') {
                  await _chooseMachine();
                } else if (kind != _kind) {
                  setState(() {
                    _kind = kind;
                    _receiver = null;
                    _location.clear();
                  });
                }
              },
      ),
      if (_receiver case final receiver?)
        Load<Json>(
          key: ValueKey(receiver.machine.id),
          api: receiver,
          from: (ask) => receiver.get('/backup-store', ask: false),
          builder: (context, data, _) =>
              Item(icon: Ico.backup, title: receiver.machine.name, detail: tr('{size} free', {'size': size(data['free'] as num)})),
        ),
      if (_kind != 'pitocore') ...[
        Text(tr('Repository path'), style: small),
        Field(
          _location,
          hint: switch (_kind) {
            'sftp' => 'sftp:may-sao-luu:/duong-dan',
            'rclone' => 'rclone:kho:duong-dan',
            _ => '/duong-dan/kho',
          },
          onChange: (_) => setState(() {}),
        ),
        if (_kind == 'folder' && widget.places.isNotEmpty)
          Act(
            tr('Browse folders'),
            icon: Ico.folder,
            onTap: _busy
                ? null
                : () async {
                    final folder = await _pickFolder(context, widget.api, widget.places);
                    if (folder != null && mounted) {
                      setState(() => _location.text = folder);
                    }
                  },
          ),
        SwitchItem(
          title: tr('Use an existing repository'),
          on: _existing,
          onChange: _busy
              ? null
              : (value) => setState(() {
                  _existing = value;
                  _password.clear();
                }),
        ),
        if (_existing)
          Field(_password, secret: true, hint: tr('Existing repository password'), onChange: (_) => setState(() {})),
      ],
      Act(
        tr('Continue'),
        primary: true,
        onTap:
            _busy ||
                _name.text.trim().isEmpty ||
                (_kind == 'pitocore' ? _receiver == null : _location.text.trim().isEmpty) ||
                _existing && _password.text.length < 4
            ? null
            : _save,
      ),
      if (_busy) const Busy(),
    ],
  );
}

Future<void> _confirmRepository(BuildContext context, Api api, Json repo, String? password) =>
    sheet<void>(context, title: tr('Save the repository password'), builder: (_) => _ConfirmPassword(api, repo, password));

class _ConfirmPassword extends StatefulWidget {
  const _ConfirmPassword(this.api, this.repo, this.password);

  final Api api;
  final Json repo;
  final String? password;

  @override
  State<_ConfirmPassword> createState() => _ConfirmPasswordState();
}

class _ConfirmPasswordState extends State<_ConfirmPassword> {
  final _last = TextEditingController();
  var _busy = false;

  @override
  void dispose() {
    _last.dispose();
    super.dispose();
  }

  Future<void> _confirm() async {
    setState(() => _busy = true);
    final ok = await attempt(context, () async {
      await widget.api.call('POST', '${_repoPath(widget.repo)}/confirm', body: {'last4': _last.text});
    });
    if (!mounted) return;
    if (ok) {
      Navigator.pop(context);
    } else {
      setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Column(
    spacing: 12,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text(_passwordWarning, style: small),
      if (widget.password != null) _Password(widget.password!),
      if (widget.repo['same_disk'] == true) Note(_diskWarning, icon: Ico.warning),
      Text(tr('Enter the last four characters of the password'), style: small),
      Field(_last, secret: true, onChange: (_) => setState(() {})),
      Act(tr('Confirm password'), primary: true, onTap: _busy || _last.text.runes.length != 4 ? null : _confirm),
      if (_busy) const Busy(),
    ],
  );
}

class _Password extends StatefulWidget {
  const _Password(this.value);

  final String value;

  @override
  State<_Password> createState() => _PasswordState();
}

class _PasswordState extends State<_Password> {
  var _copied = false;

  @override
  Widget build(BuildContext context) => Column(
    spacing: 10,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Well(widget.value),
      Act(
        _copied ? tr('Copied') : tr('Copy password'),
        icon: _copied ? Ico.check : Ico.clipboard,
        onTap: () async {
          await Clipboard.setData(ClipboardData(text: widget.value));
          if (mounted) setState(() => _copied = true);
        },
      ),
    ],
  );
}

Future<void> _repositoryMenu(BuildContext context, Api api, Json repo, List<String> places) async {
  final action = await choose(context, tr('Repository {name}', {'name': repo['name']}), [
    if (repo['ready'] == true) ('snapshots', tr('View and restore snapshots'), Ico.backup),
    ('password', tr('Show password'), Ico.lock),
    ('remove', tr('Forget repository on this machine'), Ico.trash),
  ]);
  if (action == null || !context.mounted) return;
  if (action == 'snapshots') return _showSnapshots(context, api, repo, places);
  final name = await askText(
    context,
    tr('Enter the repository name to confirm'),
    exact: repo['name'] as String,
    note: action == 'remove' ? tr('The app will forget this repository. Your data stays at the backup destination.') : _passwordWarning,
  );
  if (name == null || !context.mounted) return;
  if (action == 'remove') {
    await attempt(context, () async => api.call('DELETE', _repoPath(repo), body: {'confirm': name}));
  } else {
    Json? result;
    final ok = await attempt(context, () async {
      result = await api.call('POST', '${_repoPath(repo)}/password', body: {'confirm': name}) as Json;
    });
    if (ok && context.mounted) {
      await sheet<void>(context, title: tr('Repository password'), builder: (_) => _Password(result!['password'] as String));
    }
  }
}

class _PlanForm extends StatefulWidget {
  const _PlanForm(
    this.live,
    this.repositories,
    this.repository,
    this.places, {
    this.plan,
    this.initialContainer,
    this.defaultExcludes,
  });

  final Live live;
  final List<Json> repositories;
  final Json repository;
  final List<String> places;
  final Json? plan;
  final String? initialContainer;
  final List<String>? defaultExcludes;

  @override
  State<_PlanForm> createState() => _PlanFormState();
}

class _PlanFormState extends State<_PlanForm> {
  static List<String> get _week => [tr('Monday'), tr('Tuesday'), tr('Wednesday'), tr('Thursday'), tr('Friday'), tr('Saturday'), tr('Sunday')];
  static const _defaultName = 'Data';
  late final _name = TextEditingController(text: widget.plan?['name'] as String?);
  late final _schedule = widget.plan?['schedule'] as Json? ?? <String, dynamic>{};
  late final _time = TextEditingController(text: _schedule['time'] as String? ?? '02:30');
  late final _overdue = TextEditingController(text: '${widget.plan?['overdue_days'] ?? 3}');
  late final _excludes = TextEditingController(
    text: ((widget.plan?['excludes'] as List?) ?? widget.defaultExcludes ?? const []).join('\n'),
  );
  late final _retention = <String, TextEditingController>{
    for (final (key, fallback) in [('daily', 7), ('weekly', 4), ('monthly', 6)])
      key: TextEditingController(text: '${(widget.plan?['retention'] as Json?)?[key] ?? fallback}'),
  };
  late final _folders = _strings(widget.plan ?? {}, 'folders').toSet();
  late final _containers = {
    ..._strings(widget.plan ?? {}, 'containers'),
    if (widget.plan == null && widget.initialContainer != null) widget.initialContainer!,
  };
  late var _repo = widget.repository, _weekly = _schedule['frequency'] == 'weekly';
  late int _day = _schedule['weekday'] as int? ?? 0;
  var _options = false, _busy = false;

  @override
  void dispose() {
    _name.dispose();
    _time.dispose();
    _overdue.dispose();
    _excludes.dispose();
    for (final field in _retention.values) {
      field.dispose();
    }
    super.dispose();
  }

  Future<void> _save() async {
    final retention = {for (final entry in _retention.entries) entry.key: int.tryParse(entry.value.text)};
    final overdue = int.tryParse(_overdue.text);
    if (overdue == null || overdue < 1 || overdue > 30) {
      say(context, tr('Enter 1 to 30 days for the overdue alert.'));
      return;
    }
    if (!RegExp(r'^(?:[01][0-9]|2[0-3]):[0-5][0-9]$').hasMatch(_time.text) ||
        retention.values.any((n) => n == null || n < 0 || n > 365) ||
        retention.values.every((n) => n == 0)) {
      say(context, tr('Enter a time like 02:30 and retention counts from 0 to 365. Keep at least one type of snapshot.'));
      return;
    }
    setState(() => _busy = true);
    final plan = widget.plan;
    final ok = await attempt(context, () async {
      await widget.live.api.call(
        plan == null ? 'POST' : 'PUT',
        plan == null ? '/backups/plans' : _planPath(plan),
        body: {
          'name': plan == null && _name.text.trim().isEmpty ? _defaultName : _name.text.trim(),
          'repository': _repo['id'],
          'folders': _folders.toList(),
          'containers': _containers.toList(),
          'schedule': {'frequency': _weekly ? 'weekly' : 'daily', 'time': _time.text, 'weekday': _day},
          'retention': retention,
          if (widget.defaultExcludes != null) ...{
            'overdue_days': overdue,
            'excludes': _excludes.text.split('\n').map((line) => line.trim()).where((line) => line.isNotEmpty).toList(),
          },
        },
      );
    });
    if (!mounted) return;
    setState(() => _busy = false);
    if (ok) Navigator.pop(context, true);
  }

  @override
  Widget build(BuildContext context) {
    final canUseContainers = widget.live.api.can('terminal');
    final containers = <String, String>{
      for (final row in widget.live.containers) row['id'] as String: '${row['name']} · ${row['source']}',
      for (final id in _containers.where((id) => !widget.live.containers.any((row) => row['id'] == id))) id: id,
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 10,
      children: [
        Text(tr('Schedule name'), style: small),
        Field(_name, hint: widget.plan == null ? tr('Data') : null, onChange: (_) => setState(() {})),
        Item(
          icon: Ico.backup,
          title: tr('Backup repository'),
          detail: '${_repo['name']}',
          onTap: _busy || widget.repositories.length < 2
              ? null
              : () async {
                  final repo = await choose(context, tr('Choose repository'), [
                    for (final item in widget.repositories) (item, '${item['name']}', Ico.backup),
                  ]);
                  if (repo != null && mounted) setState(() => _repo = repo);
                },
        ),
        for (final folder in _folders)
          Item(
            icon: Ico.folder,
            title: folder,
            end: Round(
              Ico.close,
              label: tr('Exclude {folder}', {'folder': folder}),
              onTap: _busy ? null : () => setState(() => _folders.remove(folder)),
            ),
          ),
        Act(
          tr('Choose folder'),
          icon: Ico.folder,
          onTap: _busy || widget.places.isEmpty
              ? null
              : () async {
                  final folder = await _pickFolder(context, widget.live.api, widget.places);
                  if (folder != null && mounted) {
                    setState(() => _folders.add(folder));
                  }
                },
        ),
        if (canUseContainers)
          for (final entry in containers.entries)
            SwitchItem(
              title: entry.value,
              icon: Ico.layers,
              on: _containers.contains(entry.key),
              onChange: _busy
                  ? null
                  : (on) => setState(() {
                      if (on) {
                        _containers.add(entry.key);
                      } else {
                        _containers.remove(entry.key);
                      }
                    }),
            ),
        if (widget.defaultExcludes != null) ...[
          Text(tr('Exclude from backups (one pattern per line)'), style: small),
          Field(_excludes, lines: 4),
        ],
        SwitchItem(
          title: tr('Change schedule and retention'),
          detail: _weekly
              ? tr('Every {day} at {time} (server time)', {'day': _week[_day], 'time': _time.text})
              : tr('Daily at {time} (server time)', {'time': _time.text}),
          on: _options,
          onChange: (on) => setState(() => _options = on),
        ),
        if (_options) ...[
          SwitchItem(title: tr('Back up weekly'), on: _weekly, onChange: (on) => setState(() => _weekly = on)),
          if (_weekly)
            Item(
              icon: Ico.tune,
              title: _week[_day],
              onTap: () async {
                final day = await choose(context, tr('Backup day'), [
                  for (final (i, day) in _week.indexed) (i, day, Ico.tune),
                ]);
                if (day != null && mounted) setState(() => _day = day);
              },
            ),
          Text(tr('Server time (HH:MM)'), style: small),
          Field(_time, onChange: (_) => setState(() {})),
          if (widget.defaultExcludes != null) ...[Text(tr('Days before an overdue alert'), style: small), Field(_overdue)],
          for (final (key, title) in [
            ('daily', tr('Daily snapshots')),
            ('weekly', tr('Weekly snapshots')),
            ('monthly', tr('Monthly snapshots')),
          ]) ...[Text(title, style: small), Field(_retention[key]!)],
        ],
        Act(
          tr('Save schedule'),
          primary: true,
          onTap:
              _busy ||
                  widget.plan != null && _name.text.trim().isEmpty ||
                  _folders.isEmpty && _containers.isEmpty ||
                  !canUseContainers && _containers.isNotEmpty
              ? null
              : _save,
        ),
        if (_busy) const Busy(),
      ],
    );
  }
}

Future<String?> _pickFolder(BuildContext context, Api api, List<String> places) =>
    sheet<String>(context, title: tr('Choose a folder on the server'), builder: (_) => _FolderPicker(api, places));

class _FolderPicker extends StatefulWidget {
  const _FolderPicker(this.api, this.places);

  final Api api;
  final List<String> places;

  @override
  State<_FolderPicker> createState() => _FolderPickerState();
}

class _FolderPickerState extends State<_FolderPicker> {
  String? _path;

  @override
  Widget build(BuildContext context) {
    final path = _path;
    if (path == null) {
      return Column(
        children: [
          for (final root in widget.places)
            Item(icon: Ico.folder, title: root, end: const Icn(Ico.next), onTap: () => setState(() => _path = root)),
        ],
      );
    }
    return Load<Json>(
      key: ValueKey(path),
      api: widget.api,
      from: (ask) => widget.api.get('/files/list', query: {'path': path}, ask: ask),
      builder: (context, data, _) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Item(
            icon: Ico.back,
            title: tr('Go up one folder'),
            onTap: () => setState(() => _path = data['parent'] as String?),
          ),
          Text(path, style: small),
          for (final folder in _rows(data, 'entries'))
            if (folder['folder'] == true && folder['blocked'] == null && folder['sensitive'] != true)
              Item(
                icon: Ico.folder,
                title: '${folder['name']}',
                onTap: () => setState(() => _path = folder['path'] as String),
              ),
          const SizedBox(height: 10),
          Act(tr('Choose this folder'), primary: true, onTap: () => Navigator.pop(context, path)),
        ],
      ),
    );
  }
}

Future<void> _showSnapshots(BuildContext context, Api api, Json repo, List<String> places) => sheet<void>(
  context,
  title: tr('Snapshots in {name}', {'name': repo['name']}),
  width: 650,
  builder: (_) => Load<Json>(
    api: api,
    from: (ask) => api.get('${_repoPath(repo)}/snapshots', ask: ask),
    builder: (context, data, _) {
      final snapshots = _rows(data, 'snapshots');
      if (snapshots.isEmpty) {
        return Note(tr('This repository has no snapshots yet.'), icon: Ico.backup);
      }
      return Column(
        children: [
          for (final snapshot in snapshots)
            Item(
              icon: Ico.backup,
              title: _snapshotDate(snapshot['time']),
              detail: _snapshotDescription(snapshot),
              end: const Icn(Ico.next),
              onTap: () => sheet<void>(
                context,
                title: tr('Snapshot {date}', {'date': _snapshotDate(snapshot['time'])}),
                width: 650,
                builder: (_) => _Snapshot(api, repo, snapshot, places),
              ),
            ),
        ],
      );
    },
  ),
);

String _snapshotDate(Object? raw) {
  final date = DateTime.tryParse('$raw')?.toLocal();
  return date == null ? tr('Snapshot') : '${dayMonth(date)}, ${clock(date)}';
}

String _snapshotDescription(Json snapshot) => switch (snapshot['archive']) {
  'postgresql.sql' => tr('PostgreSQL export'),
  'mysql.sql' => tr('MySQL export'),
  'mariadb.sql' => tr('MariaDB export'),
  final String name => snapshot['mount'] == null
    ? tr('Volume archive {name}', {'name': name})
    : tr('Volume archive {name} · {mount}', {'name': name, 'mount': snapshot['mount']}),
  _ => _strings(snapshot, 'paths').join(', '),
};

class _Snapshot extends StatefulWidget {
  const _Snapshot(this.api, this.repo, this.snapshot, this.places);

  final Api api;
  final Json repo, snapshot;
  final List<String> places;

  @override
  State<_Snapshot> createState() => _SnapshotState();
}

class _SnapshotState extends State<_Snapshot> {
  var _path = '/';
  var _busy = false;
  String get _apiPath => '${_repoPath(widget.repo)}/snapshots/${segment(widget.snapshot['id']!)}';

  Future<void> _restore() async {
    final folder = await _pickFolder(context, widget.api, widget.places);
    if (folder == null || !mounted) return;
    if (!await confirm(
          context,
          tr('Restore to {folder}?', {'folder': folder}),
          tr('The server will create a new folder for the files. You can review and import them later.'),
          tr('Restore'),
        ) ||
        !mounted) {
      return;
    }
    setState(() => _busy = true);
    Json? job;
    final ok = await attempt(context, () async {
      job = await widget.api.call('POST', '$_apiPath/restore', body: {'folder': folder}) as Json;
    });
    if (!mounted) return;
    setState(() => _busy = false);
    if (ok) {
      await sheet<bool>(
        context,
        title: tr('Restore files'),
        builder: (_) => UpgradeJob(widget.api, '/jobs/${segment(job!['id']!)}', restored: true),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final archive = widget.snapshot['archive'] as String?;
    final command = switch (archive) {
      'postgresql.sql' => 'psql -X -v ON_ERROR_STOP=1 -U TEN_NGUOI_DUNG -d postgres < postgresql.sql',
      'mysql.sql' => 'mysql -u root -p < mysql.sql',
      'mariadb.sql' => 'mariadb -u root -p < mariadb.sql',
      final String name when RegExp(r'^mount-[0-9]+\.tar$').hasMatch(name) => 'tar -xf $name -C THU_MUC_TRONG',
      _ => null,
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 10,
      children: [
        Text(_snapshotDescription(widget.snapshot), style: small),
        if (widget.snapshot['warning'] == 'live_database_copy') Note(_databaseWarning, icon: Ico.warning),
        if (widget.snapshot['warning'] == 'unknown_database') Note(_unknownDatabase, icon: Ico.warning),
        if (widget.snapshot['warning'] == 'backup_unverified')
          Note(tr('This snapshot is incomplete or unverified. Some data may be missing.'), icon: Ico.warning),
        if (_path != '/')
          Item(
            icon: Ico.back,
            title: _path,
            onTap: () => setState(() {
              final last = _path.lastIndexOf('/');
              _path = last <= 0 ? '/' : _path.substring(0, last);
            }),
          ),
        Load<Json>(
          key: ValueKey(_path),
          api: widget.api,
          from: (ask) => widget.api.get('$_apiPath/files', query: {'path': _path}, ask: ask),
          builder: (context, data, _) => Column(
            children: [
              if (_rows(data, 'files').isEmpty) Note(tr('This folder is empty.'), icon: Ico.folder),
              for (final entry in _rows(data, 'files'))
                Item(
                  icon: entry['type'] == 'dir' ? Ico.folder : Ico.file,
                  title: '${entry['name']}',
                  detail: entry['size'] is num ? size(entry['size'] as num) : null,
                  onTap: entry['type'] == 'dir' ? () => setState(() => _path = entry['path'] as String) : null,
                ),
            ],
          ),
        ),
        if (widget.api.can('control') && widget.places.isNotEmpty)
          Act(tr('Restore snapshot'), icon: Ico.down, primary: true, onTap: _busy ? null : _restore),
        if (command != null) ...[
          Text(
            tr('After restoring, run this command from the folder containing the file. Check the target data before importing.'),
            style: small,
          ),
          Well(command),
        ],
      ],
    );
  }
}

/// Shows only translated progress and an authorized restore path.
class UpgradeJob extends StatefulWidget {
  const UpgradeJob(this.api, this.path, {super.key, this.cancel, this.wake, this.restored = false});

  final Api api;
  final String path;
  final Future<void> Function()? cancel;
  final Future<void> Function(BuildContext)? wake;
  final bool restored;

  @override
  State<UpgradeJob> createState() => _UpgradeJobState();
}

class _UpgradeJobState extends State<UpgradeJob> {
  Json? _job;
  ApiError? _error;
  Timer? _timer;
  var _cancelling = false;
  var _waking = false;

  @override
  void initState() {
    super.initState();
    _fetch();
  }

  Future<void> _fetch() async {
    try {
      final job = await widget.api.get(widget.path, ask: false);
      if (!mounted) return;
      setState(() {
        _job = job;
        _error = null;
      });
      if (job['state'] == 'running') {
        _timer = Timer(const Duration(seconds: 1), _fetch);
      }
    } on ApiError catch (error) {
      if (mounted) setState(() => _error = error);
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  static String? _step(String line) => switch (line) {
    'Validating Compose' => tr('Validating Compose'),
    'Saving rollback image' => tr('Saving rollback image'),
    'Pulling the service image' => tr('Pulling the service image'),
    'Recreating the service' => tr('Recreating the service'),
    'Checking the new container' => tr('Checking the new container'),
    'Restoring the previous image' => tr('Restoring the previous image'),
    'Checking the previous container' => tr('Checking the previous container'),
    'The image is unchanged. The container was not recreated.' => tr('The image is unchanged. The container was not recreated.'),
    'The container passed its health check.' => tr('The container passed its health check.'),
    'The container ran for 30 seconds without restarting.' => tr('The container ran for 30 seconds without restarting.'),
    'Docker did not answer before the health deadline.' => tr('Docker did not answer before the health deadline.'),
    'Docker reported that the expected container was missing or changed.' => tr('Docker reported that the expected container was missing or changed.'),
    'Docker reported that the container had stopped.' => tr('Docker reported that the container had stopped.'),
    'Docker reported that the container had restarted.' => tr('Docker reported that the container had restarted.'),
    'Docker reported no passing health check by the deadline.' => tr('Docker reported no passing health check by the deadline.'),
    'Compose could not recreate the service.' => tr('Compose could not recreate the service.'),
    'The previous image is running again' => tr('The previous image is running again'),
    'The previous image could not be restored' => tr('The previous image could not be restored'),
    'The previous image could not be restored.' => tr('The previous image could not be restored.'),
    'Image check finished' => tr('Image check finished'),
    'Some Docker sources could not be checked' => tr('Some Docker sources could not be checked'),
    'Saving folders' => tr('Saving folders'),
    'Saving a database dump' => tr('Saving a database dump'),
    'Saving a container mount' => tr('Saving a container mount'),
    'Warning: files copied from a running database may be unusable' => _databaseWarning,
    'Warning: the database type or dump tool could not be verified' => _unknownDatabase,
    'The database type or dump tool could not be verified' => _unknownDatabase,
    'Applying the retention policy' => tr('Applying the retention policy'),
    'Cleaning unused backup data' => tr('Cleaning unused backup data'),
    'Checking backup data' => tr('Checking backup data'),
    'Backup finished' => tr('Backup finished'),
    'Backup finished with live database copy warnings' => tr('Backup finished with live database copy warnings'),
    'Backup finished with database copy warnings' => tr('Backup finished with database copy warnings'),
    'The backup PC identity could not be verified' => tr('The backup PC identity could not be verified'),
    'The backup PC refused access' => tr('The backup PC refused access'),
    'The backup PC is out of space' => tr('The backup PC is out of space'),
    'Restic reported a partial backup' => tr('Restic reported a partial backup'),
    'Restic could not complete the operation' => tr('Restic could not complete the operation'),
    'There is not enough free space to restore this snapshot' => tr('There is not enough free space to restore this snapshot'),
    'Checking restore size and free space' => tr('Checking restore size and free space'),
    'Restoring files to a new folder' => tr('Restoring files to a new folder'),
    'The job was cancelled' => tr('The job was cancelled'),
    'The core stopped' => tr('The core stopped'),
    'The service image could not be pulled' => tr('The service image could not be pulled'),
    'Services with multiple replicas cannot be updated here' => tr('Services with multiple replicas cannot be updated here'),
    'The Compose service no longer uses this image tag' => tr('The Compose service no longer uses this image tag'),
    'The backup operation timed out' => tr('The backup operation timed out'),
    'The job timed out' => tr('The job timed out'),
    'The Docker job timed out' => tr('The Docker job timed out'),
    _ when line.startsWith('The previous image is running again.') => tr('The previous image is running again'),
    _ => null,
  };

  @override
  Widget build(BuildContext context) {
    if (_error != null) {
      return Note('$_error', icon: Ico.warning, action: tr('Try again'), onTap: _fetch);
    }
    if (_job == null) return const Busy();
    final state = _job!['state'], output = '${_job!['output'] ?? ''}'.trim();
    final lines = output.split('\n');
    final cancelled = lines.last == 'The job was cancelled';
    final waiting = lines.last == _waiting;
    final done = state == 'done' && !cancelled && !waiting, running = state == 'running';
    final progress = [
      for (final line in lines)
        ?_step(line),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8,
      children: [
        Item(
          icon: cancelled
              ? Ico.close
              : done
              ? Ico.check
              : running || waiting
              ? Ico.backup
              : Ico.warning,
          lit: running,
          title: cancelled
              ? tr('Job stopped')
              : done
              ? tr('Finished')
              : waiting
              ? tr('Waiting for the PC to turn on')
              : running
              ? tr('Working…')
              : tr('Operation failed'),
          detail: running ? tr('The server keeps working if you close this window.') : null,
        ),
        if (progress.isNotEmpty) Well(progress.join('\n')),
        if (done && widget.restored && lines.isNotEmpty) Well(lines.last),
        if (waiting && widget.wake != null)
          Act(
            tr('Wake PC'),
            onTap: _waking
                ? null
                : () async {
                    setState(() => _waking = true);
                    await widget.wake!(context);
                    if (mounted) setState(() => _waking = false);
                  },
          ),
        if (waiting && widget.wake == null)
          Note(tr('This PC cannot be woken yet. Turn it on to resume scheduled backups.'), icon: Ico.warning),
        if (running && widget.cancel != null)
          Act(
            _cancelling ? tr('Stopping…') : tr('Stop backup'),
            onTap: _cancelling
                ? null
                : () async {
                    if (!await confirm(
                          context,
                          tr('Stop backup?'),
                          tr('Completed snapshots remain in the repository.'),
                          tr('Stop backup'),
                        ) ||
                        !mounted) {
                      return;
                    }
                    setState(() => _cancelling = true);
                    final ok = await attempt(this.context, widget.cancel!);
                    if (!ok && mounted) setState(() => _cancelling = false);
                  },
          ),
        if (!running) Act(tr('Close'), primary: true, onTap: () => Navigator.pop(context, done)),
      ],
    );
  }
}

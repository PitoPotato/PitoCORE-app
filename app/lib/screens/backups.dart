import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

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
    seconds == null ? 'Chưa có' : '${dayMonth(fromSeconds(seconds))}, ${clock(fromSeconds(seconds))}';

const _diskWarning = 'Kho và dữ liệu có thể nằm trên cùng một đĩa. Nếu đĩa hỏng, bạn có thể mất cả hai.';
const _databaseWarning = 'File chép khi cơ sở dữ liệu đang chạy có thể không dùng được.';
const _unknownDatabase = 'Chưa xác định được loại cơ sở dữ liệu hoặc không tìm được công cụ xuất.';
const _waiting = 'Waiting for the backup PC to come online';
const _passwordWarning =
    'Không có mật khẩu thì không ai mở được bản sao, kể cả chúng tôi. '
    'Nếu máy chủ hỏng, bản mật khẩu trên đó cũng mất. Hãy cất mật khẩu trong trình quản lý mật khẩu hoặc ghi ra giấy.';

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
          ? Screen(title: 'Sao lưu', narrow: true, children: [BackupStorePanel(api)])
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
        title: 'Chọn nơi lưu',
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
        title: plan == null ? 'Chọn dữ liệu sao lưu' : 'Sửa lịch sao lưu',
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
      title: 'Sao lưu',
      narrow: true,
      actions: [Round(Ico.restart, label: 'Tải lại sao lưu', onTap: reload)],
      onRefresh: reload,
      children: [
        if (live.core?.has('backup_store') == true) BackupStorePanel(api),
        if (!available)
          const Block(
            children: [
              Note('Máy chủ cần restic 0.17 trở lên. Trên Ubuntu, kiểm tra phiên bản sau khi cài:', icon: Ico.warning),
              Well('sudo apt install restic\nrestic version'),
            ],
          ),
        if (available && plans.isEmpty)
          Block(
            children: [
              const Item(icon: Ico.backup, title: 'Bắt đầu sao lưu'),
              Item(
                icon: Ico.folder,
                title: 'Chọn nơi lưu',
                end: repos.isNotEmpty ? const Icn(Ico.check) : null,
                onTap: write ? addRepo : null,
              ),
              Item(
                icon: Ico.lock,
                title: 'Cất và xác nhận mật khẩu',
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
                title: 'Chọn dữ liệu sao lưu',
                onTap: write && ready.isNotEmpty ? () => edit(ready.first) : null,
              ),
            ],
          ),
        if (plans.isNotEmpty)
          Block(
            title: 'Lịch sao lưu',
            end: write && ready.isNotEmpty
                ? Round(Ico.plus, label: 'Thêm lịch sao lưu', onTap: () => edit(ready.first))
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
            title: 'Kho sao lưu',
            end: write ? Round(Ico.plus, label: 'Thêm kho sao lưu', onTap: addRepo) : null,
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
                          label: 'Tùy chọn kho ${repo['name']}',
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
              'Đang chờ PC bật, bản sao gần nhất: ${_dated(last)}'
            else
              'Lần gần nhất ${_dated(last)}${bytes == null ? '' : ' · ${size(bytes)}'}',
            'Lần tới ${_dated(next)}',
            if (plan['warning'] == 'live_database_copy') _databaseWarning,
            if (plan['warning'] == 'unknown_database') _unknownDatabase,
          ].join('\n'),
          lines: 4,
          end: canChange && id == null
              ? Round(Ico.more, label: 'Tùy chọn lịch ${plan['name']}', onTap: () => _menu(context))
              : null,
        ),
        if (canChange || id != null)
          Act(
            id == null ? 'Sao lưu ngay' : 'Xem tiến độ',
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
    final action = await choose(context, 'Lịch ${plan['name']}', const [
      ('edit', 'Sửa lịch', Ico.edit),
      ('remove', 'Xóa lịch', Ico.trash),
    ]);
    if (!context.mounted) return;
    if (action == 'edit') edit();
    if (action == 'remove' &&
        await confirm(context, 'Xóa lịch sao lưu?', 'Các bản sao đã lưu vẫn còn trong kho.', 'Xóa lịch') &&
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
      : await choose(context, 'Chọn lịch sao lưu', [for (final p in plans) (p, '${p['name']}', Ico.backup)]);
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
      title: 'Sao lưu ${plan['name']}',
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
      const Text('Tên kho', style: small),
      Field(_name, onChange: (_) => setState(() {})),
      Item(
        icon: Ico.server,
        title: 'Nơi lưu',
        detail: _kind == 'folder' ? 'Thư mục trên máy chủ' : _receiver?.machine.name ?? _kind,
        onTap: _busy
            ? null
            : () async {
                final kind = await choose(context, 'Nơi lưu', [
                  ('folder', 'Thư mục trên máy chủ', Ico.folder),
                  ('sftp', 'Máy khác qua SFTP', Ico.server),
                  ('rclone', 'Kho rclone đã cấu hình', Ico.share),
                  if (widget.canChooseMachine) ('pitocore', 'Chọn máy', Ico.server),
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
              Item(icon: Ico.backup, title: receiver.machine.name, detail: 'Còn trống ${size(data['free'] as num)}'),
        ),
      if (_kind != 'pitocore') ...[
        const Text('Đường dẫn kho', style: small),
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
            'Duyệt thư mục',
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
          title: 'Dùng kho đã có',
          on: _existing,
          onChange: _busy
              ? null
              : (value) => setState(() {
                  _existing = value;
                  _password.clear();
                }),
        ),
        if (_existing)
          Field(_password, secret: true, hint: 'Mật khẩu kho đã có', onChange: (_) => setState(() {})),
      ],
      Act(
        'Tiếp tục',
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
    sheet<void>(context, title: 'Cất mật khẩu kho', builder: (_) => _ConfirmPassword(api, repo, password));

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
      const Text(_passwordWarning, style: small),
      if (widget.password != null) _Password(widget.password!),
      if (widget.repo['same_disk'] == true) const Note(_diskWarning, icon: Ico.warning),
      const Text('Gõ 4 ký tự cuối của mật khẩu', style: small),
      Field(_last, secret: true, onChange: (_) => setState(() {})),
      Act('Xác nhận mật khẩu', primary: true, onTap: _busy || _last.text.runes.length != 4 ? null : _confirm),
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
        _copied ? 'Đã chép' : 'Chép mật khẩu',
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
  final action = await choose(context, 'Kho ${repo['name']}', [
    if (repo['ready'] == true) ('snapshots', 'Xem bản sao và khôi phục', Ico.backup),
    ('password', 'Xem lại mật khẩu', Ico.lock),
    ('remove', 'Quên kho trên máy này', Ico.trash),
  ]);
  if (action == null || !context.mounted) return;
  if (action == 'snapshots') return _showSnapshots(context, api, repo, places);
  final name = await askText(
    context,
    'Gõ tên kho để xác nhận',
    exact: repo['name'] as String,
    note: action == 'remove' ? 'App sẽ quên kho này. Dữ liệu vẫn còn ở nơi lưu.' : _passwordWarning,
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
      await sheet<void>(context, title: 'Mật khẩu kho', builder: (_) => _Password(result!['password'] as String));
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
  static const _week = ['Thứ Hai', 'Thứ Ba', 'Thứ Tư', 'Thứ Năm', 'Thứ Sáu', 'Thứ Bảy', 'Chủ nhật'];
  late final _name = TextEditingController(text: widget.plan?['name'] as String? ?? 'Dữ liệu');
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
      say(context, 'Nhập số ngày báo quá hạn từ 1 đến 30.');
      return;
    }
    if (!RegExp(r'^(?:[01][0-9]|2[0-3]):[0-5][0-9]$').hasMatch(_time.text) ||
        retention.values.any((n) => n == null || n < 0 || n > 365) ||
        retention.values.every((n) => n == 0)) {
      say(context, 'Nhập giờ theo dạng 02:30 và số bản giữ lại từ 0 đến 365. Hãy giữ ít nhất một loại bản sao.');
      return;
    }
    setState(() => _busy = true);
    final plan = widget.plan;
    final ok = await attempt(context, () async {
      await widget.live.api.call(
        plan == null ? 'POST' : 'PUT',
        plan == null ? '/backups/plans' : _planPath(plan),
        body: {
          'name': _name.text.trim(),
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
        const Text('Tên lịch', style: small),
        Field(_name, onChange: (_) => setState(() {})),
        Item(
          icon: Ico.backup,
          title: 'Kho sao lưu',
          detail: '${_repo['name']}',
          onTap: _busy || widget.repositories.length < 2
              ? null
              : () async {
                  final repo = await choose(context, 'Chọn kho', [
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
              label: 'Bỏ $folder',
              onTap: _busy ? null : () => setState(() => _folders.remove(folder)),
            ),
          ),
        Act(
          'Chọn thư mục',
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
          const Text('Bỏ qua khi sao lưu (mỗi dòng một mẫu)', style: small),
          Field(_excludes, lines: 4),
        ],
        SwitchItem(
          title: 'Đổi lịch và số bản giữ lại',
          detail: '${_weekly ? '${_week[_day]} hằng tuần' : 'Hằng ngày'} lúc ${_time.text} theo giờ máy chủ',
          on: _options,
          onChange: (on) => setState(() => _options = on),
        ),
        if (_options) ...[
          SwitchItem(title: 'Sao lưu hằng tuần', on: _weekly, onChange: (on) => setState(() => _weekly = on)),
          if (_weekly)
            Item(
              icon: Ico.tune,
              title: _week[_day],
              onTap: () async {
                final day = await choose(context, 'Ngày sao lưu', [
                  for (final (i, day) in _week.indexed) (i, day, Ico.tune),
                ]);
                if (day != null && mounted) setState(() => _day = day);
              },
            ),
          const Text('Giờ trên máy chủ (HH:MM)', style: small),
          Field(_time, onChange: (_) => setState(() {})),
          if (widget.defaultExcludes != null) ...[const Text('Báo quá hạn sau số ngày', style: small), Field(_overdue)],
          for (final (key, title) in [
            ('daily', 'Bản theo ngày'),
            ('weekly', 'Bản theo tuần'),
            ('monthly', 'Bản theo tháng'),
          ]) ...[Text(title, style: small), Field(_retention[key]!)],
        ],
        Act(
          'Lưu lịch',
          primary: true,
          onTap:
              _busy ||
                  _name.text.trim().isEmpty ||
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
    sheet<String>(context, title: 'Chọn thư mục trên máy chủ', builder: (_) => _FolderPicker(api, places));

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
            title: 'Lùi một thư mục',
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
          Act('Chọn thư mục này', primary: true, onTap: () => Navigator.pop(context, path)),
        ],
      ),
    );
  }
}

Future<void> _showSnapshots(BuildContext context, Api api, Json repo, List<String> places) => sheet<void>(
  context,
  title: 'Bản sao trong kho ${repo['name']}',
  width: 650,
  builder: (_) => Load<Json>(
    api: api,
    from: (ask) => api.get('${_repoPath(repo)}/snapshots', ask: ask),
    builder: (context, data, _) {
      final snapshots = _rows(data, 'snapshots');
      if (snapshots.isEmpty) {
        return const Note('Kho này chưa có bản sao.', icon: Ico.backup);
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
                title: 'Bản sao ${_snapshotDate(snapshot['time'])}',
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
  return date == null ? 'Bản sao' : '${dayMonth(date)}, ${clock(date)}';
}

String _snapshotDescription(Json snapshot) => switch (snapshot['archive']) {
  'postgresql.sql' => 'Bản xuất PostgreSQL',
  'mysql.sql' => 'Bản xuất MySQL',
  'mariadb.sql' => 'Bản xuất MariaDB',
  final String name => 'Tệp nén volume $name${snapshot['mount'] == null ? '' : ' · ${snapshot['mount']}'}',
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
          'Khôi phục vào $folder?',
          'Máy chủ sẽ tạo thư mục mới cho các file. Bạn có thể xem và nạp chúng sau.',
          'Khôi phục',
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
        title: 'Khôi phục file',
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
        if (widget.snapshot['warning'] == 'live_database_copy') const Note(_databaseWarning, icon: Ico.warning),
        if (widget.snapshot['warning'] == 'unknown_database') const Note(_unknownDatabase, icon: Ico.warning),
        if (widget.snapshot['warning'] == 'backup_unverified')
          const Note('Bản sao này chưa hoàn tất hoặc chưa được xác nhận. Dữ liệu có thể thiếu.', icon: Ico.warning),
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
              if (_rows(data, 'files').isEmpty) const Note('Thư mục trống.', icon: Ico.folder),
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
          Act('Khôi phục bản sao', icon: Ico.down, primary: true, onTap: _busy ? null : _restore),
        if (command != null) ...[
          const Text(
            'Sau khi khôi phục, chạy lệnh này từ thư mục chứa file. Kiểm tra dữ liệu đích trước khi nạp.',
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

  static const _steps = {
    'Validating Compose': 'Kiểm tra cấu hình Compose',
    'Saving rollback image': 'Giữ lại image cũ',
    'Pulling the service image': 'Tải image của dịch vụ',
    'Recreating the service': 'Tạo lại container',
    'Checking the new container': 'Kiểm tra container mới',
    'Restoring the previous image': 'Đưa image cũ trở lại',
    'Checking the previous container': 'Kiểm tra container cũ',
    'The image is unchanged. The container was not recreated.': 'Image vẫn như cũ. Container được giữ nguyên.',
    'The container passed its health check.': 'Container đã qua kiểm tra sức khỏe.',
    'The container ran for 30 seconds without restarting.': 'Container đã chạy 30 giây liền.',
    'Docker did not answer before the health deadline.': 'Docker chưa trả lời khi hết thời gian kiểm tra.',
    'Docker reported that the expected container was missing or changed.': 'Docker báo container đã mất hoặc thay đổi.',
    'Docker reported that the container had stopped.': 'Docker báo container đã dừng.',
    'Docker reported that the container had restarted.': 'Docker báo container đã chạy lại.',
    'Docker reported no passing health check by the deadline.': 'Khi hết giờ, Docker báo container chưa qua kiểm tra sức khỏe.',
    'Compose could not recreate the service.': 'Compose không tạo lại được dịch vụ.',
    'The previous image is running again': 'Image cũ đã chạy lại.',
    'The previous image could not be restored': 'Không đưa được image cũ trở lại.',
    'The previous image could not be restored.': 'Không đưa được image cũ trở lại.',
    'Image check finished': 'Đã kiểm tra image.',
    'Some Docker sources could not be checked': 'Một số nguồn Docker chưa kiểm tra được.',
    'Saving folders': 'Đang sao lưu thư mục',
    'Saving a database dump': 'Đang xuất cơ sở dữ liệu',
    'Saving a container mount': 'Đang sao lưu volume hoặc thư mục gắn vào container',
    'Warning: files copied from a running database may be unusable': _databaseWarning,
    'Warning: the database type or dump tool could not be verified': _unknownDatabase,
    'The database type or dump tool could not be verified': _unknownDatabase,
    'Applying the retention policy': 'Áp dụng số bản giữ lại',
    'Cleaning unused backup data': 'Dọn dữ liệu sao lưu cũ',
    'Checking backup data': 'Kiểm tra dữ liệu sao lưu',
    'Backup finished': 'Đã sao lưu.',
    'Backup finished with live database copy warnings': 'Đã sao lưu. $_databaseWarning',
    'Backup finished with database copy warnings': 'Đã sao lưu. Kiểm tra cảnh báo cơ sở dữ liệu.',
    'The backup PC identity could not be verified': 'Không xác minh được đúng PC nhận sao lưu.',
    'The backup PC refused access': 'PC nhận sao lưu từ chối kết nối.',
    'The backup PC is out of space': 'PC nhận sao lưu không còn đủ chỗ trống.',
    'Restic reported a partial backup': 'Chỉ sao lưu được một phần dữ liệu.',
    'Restic could not complete the operation': 'Restic không hoàn tất thao tác.',
    'There is not enough free space to restore this snapshot': 'Không đủ chỗ trống để khôi phục.',
    'Checking restore size and free space': 'Kiểm tra dung lượng trống',
    'Restoring files to a new folder': 'Đang khôi phục file vào thư mục mới',
    'The job was cancelled': 'Đã yêu cầu dừng.',
    'The core stopped': 'Lõi đã dừng.',
    'The service image could not be pulled': 'Không tải được image của dịch vụ.',
    'Services with multiple replicas cannot be updated here': 'Hãy cập nhật các bản chạy của dịch vụ qua Compose.',
    'The Compose service no longer uses this image tag':
        'Image trong cấu hình Compose đã đổi. Hãy kiểm tra lại cấu hình.',
    'The backup operation timed out': 'Thao tác sao lưu đã quá giờ.',
    'The job timed out': 'Thao tác đã quá giờ.',
    'The Docker job timed out': 'Thao tác Docker đã quá giờ.',
  };

  @override
  Widget build(BuildContext context) {
    if (_error != null) {
      return Note('$_error', icon: Ico.warning, action: 'Thử lại', onTap: _fetch);
    }
    if (_job == null) return const Busy();
    final state = _job!['state'], output = '${_job!['output'] ?? ''}'.trim();
    final lines = output.split('\n');
    final cancelled = lines.last == 'The job was cancelled';
    final waiting = lines.last == _waiting;
    final done = state == 'done' && !cancelled && !waiting, running = state == 'running';
    final progress = [
      for (final line in lines)
        if (_steps[line] != null)
          _steps[line]!
        else if (line.startsWith('The previous image is running again.'))
          _steps['The previous image is running again']!,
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
              ? 'Đã dừng'
              : done
              ? 'Đã xong'
              : waiting
              ? 'Đang chờ PC bật'
              : running
              ? 'Đang làm…'
              : 'Không thành công',
          detail: running ? 'Đóng cửa sổ này thì máy chủ vẫn làm tiếp.' : null,
        ),
        if (progress.isNotEmpty) Well(progress.join('\n')),
        if (done && widget.restored && lines.isNotEmpty) Well(lines.last),
        if (waiting && widget.wake != null)
          Act(
            'Bật PC',
            onTap: _waking
                ? null
                : () async {
                    setState(() => _waking = true);
                    await widget.wake!(context);
                    if (mounted) setState(() => _waking = false);
                  },
          ),
        if (waiting && widget.wake == null)
          const Note('Chưa biết cách bật PC này. Hãy bật máy để lịch sao lưu chạy tiếp.', icon: Ico.warning),
        if (running && widget.cancel != null)
          Act(
            _cancelling ? 'Đang dừng…' : 'Dừng sao lưu',
            onTap: _cancelling
                ? null
                : () async {
                    if (!await confirm(
                          context,
                          'Dừng sao lưu?',
                          'Các bản sao đã hoàn tất vẫn còn trong kho.',
                          'Dừng sao lưu',
                        ) ||
                        !mounted) {
                      return;
                    }
                    setState(() => _cancelling = true);
                    final ok = await attempt(this.context, widget.cancel!);
                    if (!ok && mounted) setState(() => _cancelling = false);
                  },
          ),
        if (!running) Act('Đóng', primary: true, onTap: () => Navigator.pop(context, done)),
      ],
    );
  }
}

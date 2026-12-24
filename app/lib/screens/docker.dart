import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/app_state.dart';
import '../core/live.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/nav.dart';
import '../ui/words.dart';
import 'docker_updates.dart';
import 'services.dart';

final _name = RegExp(r'^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$');

/// What `/docker` says about one server, read only while a Docker page is open.
class DockerData extends ChangeNotifier {
  DockerData(this.live) : updates = DockerImageUpdates(live) {
    _tick();
    _timer = Timer.periodic(const Duration(seconds: 4), (_) => _tick());
  }

  final Live live;
  final DockerImageUpdates updates;
  late final Timer _timer;
  var _updateTicks = 0;
  Future<void>? _reading;
  var _measuring = false, _over = false;

  /// Null until the first answer.
  List<Json>? containers;
  List<Json> sources = const [], projects = const [];
  Map<Object?, Json> stats = const {};
  Set<Object?> failed = const {};

  /// The source whose images, volumes and networks are on screen.
  var shown = 0;
  ApiError? problem;

  /// An older core only lists, starts and stops containers.
  var old = false;

  bool get changes => !old && live.api.can('control');
  bool manages(Object? source) => changes && sources.any((s) => s['name'] == source && s['manage'] == true);

  /// Sources in which this device may create things.
  List<String> get creatable =>
      live.api.can('terminal') ? [for (final s in sources) if (manages(s['name'])) s['name'] as String] : const [];

  /// What this device cannot do here, and what would change that. Null when everything works.
  (String, String)? get limit {
    if (containers == null) return null;
    if (old) {
      return (
        'Cần cập nhật lõi trên máy chủ để quản lý Docker',
        'Bản lõi đang chạy chỉ cho xem, chạy và dừng container. Phần tạo, xóa, tự bật, image, volume và mạng cần lõi mới.',
      );
    }
    if (!live.api.can('control')) {
      return ('Thiết bị này chỉ được xem Docker', 'Ghép lại thiết bị với quyền control để điều khiển và quản lý container.');
    }
    final locked = [for (final s in sources) if (s['manage'] != true) '${s['name']}'];
    if (sources.isNotEmpty && locked.length == sources.length) {
      return (
        'Máy chủ chưa cho app quản lý Docker',
        'Thêm manage = true vào nguồn ${locked.join(', ')} trong file cấu hình của lõi, rồi khởi động lại lõi.',
      );
    }
    if (!live.api.can('terminal')) {
      return ('Thiết bị này chưa tạo được container', 'Việc tạo mới cần quyền terminal. Ghép lại thiết bị với quyền đó để dùng.');
    }
    return null;
  }

  Json? find(String? id) => containers?.where((c) => c['id'] == id).firstOrNull;

  Future<void> _tick() async {
    await _read();
    if (!_over && !old && _updateTicks++ % 15 == 0) unawaited(updates.refresh());
    await _measure();
  }

  /// Docker takes seconds to measure, so nothing waits for the numbers.
  Future<void> _measure() async {
    if (_measuring || _over || old) return;
    _measuring = true;
    try {
      final use = (await live.api.get('/docker/stats', ask: false))['stats'] as List;
      stats = {for (final s in use.cast<Json>()) s['id']: s};
      if (!_over) notifyListeners();
    } on ApiError {
      // The last numbers stay.
    } finally {
      _measuring = false;
    }
  }

  Future<void> _read() => _reading ??= _readNow().whenComplete(() => _reading = null);

  Future<void> _readNow() async {
    if (_over) return;
    final api = live.api;
    try {
      final results = await Future.wait([api.get('/docker', ask: false), api.get('/docker/containers', ask: false)]);
      sources = (results[0]['sources'] as List).cast<Json>();
      projects = (results[0]['projects'] as List).cast<Json>();
      // A source that failed this once, such as while a container is replaced, keeps its last rows.
      failed = {for (final e in (results[1]['errors'] as List? ?? const []).cast<Json>()) e['source']};
      containers = [
        ...(results[1]['containers'] as List).cast<Json>(),
        for (final c in containers ?? const <Json>[])
          if (failed.contains(c['source'])) c,
      ];
      problem = null;
      old = false;
    } on ApiError catch (error) {
      if (error.code == 'not_found' && containers == null || old) {
        old = true;
        containers = live.containers;
      } else {
        problem = error;
      }
    }
    if (!_over) notifyListeners();
  }

  Future<void> refresh() async {
    // An answer already on its way may predate the change.
    await _reading;
    unawaited(updates.refresh());
    await Future.wait([_read(), live.refreshServices().catchError((_) {})]);
  }

  @override
  void dispose() {
    _over = true;
    _timer.cancel();
    updates.dispose();
    super.dispose();
  }
}

(String, Color) containerState(Json c) => switch (c['state']) {
      _ when c['health'] == 'unhealthy' => ('Không khỏe', Tint.removed),
      'running' => (c['health'] == 'healthy' ? 'Khỏe' : 'Đang chạy', Tint.added),
      'restarting' => ('Đang mở lại', Tint.edge),
      'paused' => ('Tạm dừng', Tint.edge),
      'dead' => ('Bị lỗi', Tint.removed),
      _ => ('Đang dừng', Tint.muted),
    };

class DockerScreen extends StatefulWidget {
  const DockerScreen(this.live, {super.key});

  final Live live;

  @override
  State<DockerScreen> createState() => _DockerScreenState();
}

class _DockerScreenState extends State<DockerScreen> {
  late final _data = DockerData(widget.live);
  final _search = TextEditingController();
  var _tab = 0, _lists = 0;

  @override
  void dispose() {
    _data.dispose();
    _search.dispose();
    super.dispose();
  }

  Future<void> _add() async {
    final picked = await choose(context, 'Tạo mới', const [
      ('container', 'Container từ image', Ico.plus),
      ('project', 'Nhóm từ file compose', Ico.layers),
      ('pull', 'Tải image về', Ico.down),
    ]);
    if (picked == null || !mounted) return;
    if (picked == 'container') {
      await sheet<void>(context, title: 'Container mới', width: 560, builder: (_) => _Create(_data, page: context));
    } else {
      final source = await _source();
      if (source == null || !mounted) return;
      if (picked == 'pull') {
        final image = await askText(context, 'Tải image', hint: 'nginx:alpine', action: 'Tải');
        if (image == null || !mounted) return;
        await _job(context, _data, 'Tải $image', 'POST', '/docker/${segment(source)}/images', {'image': image});
      } else {
        final file = await askText(context, 'Nhóm từ file compose',
            note: 'Đường dẫn file compose trên máy chủ, trong những thư mục app được mở.',
            hint: '/home/ban/ung-dung/compose.yml',
            action: 'Chạy');
        if (file == null || !mounted) return;
        await _job(context, _data, 'Chạy ${baseName(file)}', 'POST', '/docker/${segment(source)}/projects', {'file': file});
      }
    }
    if (mounted) setState(() => _lists++);
  }

  Future<String?> _source() async => _data.creatable.length == 1
      ? _data.creatable.single
      : choose(context, 'Tạo ở đâu?', [for (final s in _data.creatable) (s, s, Ico.server)]);

  Widget _containers(BuildContext context, {String? chosen}) {
    final nav = NavScope.read(context), all = _data.containers;
    if (all == null) {
      return _data.problem == null
          ? const Busy()
          : Note('${_data.problem}', icon: Ico.warning, action: 'Thử lại', onTap: _data.refresh);
    }
    final query = plain(_search.text);
    final shown = [for (final c in all) if (plain('${c['name']} ${c['project'] ?? ''} ${c['image'] ?? ''}').contains(query)) c];
    final broken = [
      for (final s in _data.sources)
        if (s['ok'] == false && _data.failed.contains(s['name']))
          Padding(
              padding: const EdgeInsets.fromLTRB(10, 0, 10, 10),
              child: Text('Chưa đọc được Docker "${s['name']}".', style: small.copyWith(color: Tint.edge))),
    ];
    if (shown.isEmpty) {
      if (broken.isNotEmpty && query.isEmpty) return Column(children: broken);
      return Note(query.isEmpty ? 'Chưa có container nào.' : 'Không có container nào tên như vậy.', icon: Ico.layers);
    }
    final groups = <(Object?, String), List<Json>>{};
    for (final c in shown) {
      groups.putIfAbsent((c['source'], '${c['project'] ?? ''}'), () => []).add(c);
    }
    final keys = groups.keys.toList()
      ..sort((a, b) => a.$2.isEmpty != b.$2.isEmpty ? (a.$2.isEmpty ? 1 : -1) : a.$2.compareTo(b.$2));
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      ...broken,
      for (final (i, key) in keys.indexed) ...[
        if (i > 0) const SizedBox(height: 14),
        _GroupHead(_data, key, groups[key]!),
        for (final c in groups[key]!..sort((a, b) => '${a['name']}'.compareTo('${b['name']}'))) _row(nav, c, c['id'] == chosen),
      ],
    ]);
  }

  Widget _row(Nav nav, Json c, bool chosen) {
    final (state, color) = containerState(c);
    final (icon, hue) = serviceLook(c);
    final use = _data.stats[c['id']];
    final cpu = use?['cpu'] as num?, memory = use?['memory'] as num?;
    return Item(
        icon: icon,
        hue: hue,
        lit: isUp(c),
        beat: c['state'] == 'restarting',
        chosen: chosen,
        title: '${c['name']}',
        detail: isUp(c) && cpu != null
            ? 'CPU ${cpu.toStringAsFixed(cpu < 10 ? 1 : 0).replaceAll('.', ',')}%, RAM ${size(memory ?? 0)}'
            : '${c['detail'] ?? c['image'] ?? ''}',
        end: Row(mainAxisSize: MainAxisSize.min, spacing: 6, children: [
          if (_data.updates.supported) DockerUpdateMark(_data.updates, c['id']),
          Pill(state, color: color),
        ]),
        onTap: () => nav.go(() => nav.service = c['id'] as String));
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
      listenable: _data,
      builder: (context, _) {
        final nav = NavScope.of(context), big = wide(context), all = _data.containers ?? const [];
        final up = all.where(isUp).length;
        final count = _data.containers == null ? 'Đang tải…' : '$up đang chạy, ${all.length - up} đang dừng';
        final chosen = _data.find(nav.service);
        final view = chosen == null
            ? null
            : _data.old
                ? ServiceDetail(widget.live, chosen, tall: big, key: ValueKey(chosen['id']))
                : ContainerView(_data, chosen, key: ValueKey(chosen['id']));
        final add = _data.creatable.isEmpty
            ? null
            : big
                ? Act('Tạo mới', icon: Ico.plus, primary: true, height: 44, onTap: _add)
                : Round(Ico.plus, label: 'Tạo mới', on: true, onTap: _add);
        final updates = !_data.old && _data.updates.supported ? DockerUpdateControls(_data.updates) : null;
        final tabs = _data.old
            ? null
            : Segments(const ['Container', 'Image', 'Volume', 'Mạng'], scroll: !big, index: _tab, onChange: (i) => setState(() => _tab = i));
        final search = Field(_search, hint: 'Tìm container', icon: Ico.search, onChange: (_) => setState(() {}));
        final limit = switch (_data.limit) {
          (final title, final text) => Block(children: [Item(icon: Ico.warning, lines: 2, title: title, detail: text)]),
          _ => null,
        };
        if (big) {
          return Column(children: [
            Row(children: [
              if (tabs != null) SizedBox(width: 460, child: tabs),
              const Spacer(),
              if (updates != null) ...[updates, const SizedBox(width: 10)],
              ?add,
            ]),
            if (tabs != null || add != null) const SizedBox(height: 16),
            if (limit != null) ...[limit, const SizedBox(height: 16)],
            Expanded(
                child: _tab > 0
                    ? _Things(_data, _tab, key: ValueKey((_tab, _lists)))
                    : Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                        Expanded(
                            flex: 5,
                            child: Panel(
                                title: 'Container',
                                detail: count,
                                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                                  search,
                                  const SizedBox(height: 10),
                                  Expanded(child: SingleChildScrollView(child: _containers(context, chosen: nav.service))),
                                ]))),
                        const SizedBox(width: 16),
                        Expanded(
                            flex: 6,
                            child: Glass(
                                padding: const EdgeInsets.all(18),
                                child: view ??
                                    const Note('Chọn một container để xem log, điều khiển và cài đặt.', icon: Ico.layers))),
                      ])),
          ]);
        }
        if (view != null) {
          return Screen(
              title: '${chosen!['name']}',
              detail: '${chosen['image'] ?? chosen['detail'] ?? ''}',
              onBack: nav.back,
              children: [Block(children: [view])]);
        }
        return Screen(title: 'Docker', detail: count, actions: [?updates, ?add], onRefresh: _data.refresh, children: [
          ?limit,
          ?tabs,
          if (_tab > 0)
            _Things(_data, _tab, key: ValueKey((_tab, _lists)))
          else ...[
            search,
            Block(children: [_containers(context)]),
          ],
        ]);
      });
}

/// Why Compose cannot apply the files of a project again.
String? upProblem(Json? project) => switch (project?['up_problem']) {
      'files_differ' => 'Chưa áp dụng lại file compose được từ app: các container trong nhóm được chạy với danh sách '
          'file compose khác nhau. Chạy lại cả nhóm một lần trên máy chủ với đủ các file thì nút này sẽ có.',
      'files_missing' => 'Chưa áp dụng lại file compose được từ app: không còn tìm thấy file compose của nhóm trên máy chủ.',
      'outside_roots' => 'Chưa áp dụng lại file compose được từ app: file compose nằm ngoài các thư mục app được mở.',
      _ => null,
    };

class _GroupHead extends StatelessWidget {
  const _GroupHead(this.data, this.group, this.rows);

  final DockerData data;
  final (Object?, String) group;
  final List<Json> rows;

  Future<void> _menu(BuildContext context) async {
    final (source, name) = group;
    final project = data.projects.where((p) => p['source'] == source && p['name'] == name).firstOrNull;
    final shell = data.creatable.contains(source), up = project?['can_up'] == true;
    final picked = await choose(context, 'Nhóm $name', [
      ('start', 'Chạy cả nhóm', Ico.power),
      ('restart', 'Chạy lại cả nhóm', Ico.restart),
      ('stop', 'Dừng cả nhóm', Ico.close),
      if (up && shell) ('up', 'Áp dụng lại file compose', Ico.up),
      if (up) ('pull', 'Tải bản image mới', Ico.down),
      ('down', 'Gỡ cả nhóm', Ico.trash),
    ], note: upProblem(project));
    if (picked == null || !context.mounted) return;
    const names = {'start': 'Chạy', 'restart': 'Chạy lại', 'stop': 'Dừng', 'up': 'Áp dụng', 'pull': 'Tải image cho', 'down': 'Gỡ'};
    String? typed;
    if (picked == 'down') {
      typed = await askText(context, 'Gỡ nhóm $name?',
          note: 'Mất: ${rows.length} container và mạng riêng của nhóm.\n'
              'Còn lại: file compose, image và mọi volume. Volume xóa riêng ở mục Volume.\n\nGõ đúng tên $name để tiếp tục.',
          exact: name,
          action: 'Gỡ');
      if (typed == null) return;
    } else if (project?['protected'] == true && const {'stop', 'restart', 'up'}.contains(picked)) {
      typed = await askText(context, '${names[picked]} nhóm $name?',
          note: 'Nhóm này được bảo vệ. Gõ đúng tên $name để tiếp tục.', exact: name, action: names[picked]!);
      if (typed == null) return;
    } else if (picked == 'stop') {
      if (!await confirm(context, 'Dừng nhóm $name?', '${rows.length} container sẽ ngừng cho tới khi bạn chạy lại.', 'Dừng')) {
        return;
      }
    }
    if (!context.mounted) return;
    await _job(context, data, '${names[picked]} $name', 'POST',
        '/docker/${segment(source!)}/projects/${segment(name)}/$picked', {'confirm': ?typed});
  }

  @override
  Widget build(BuildContext context) {
    final (source, name) = group;
    return Padding(
        padding: const EdgeInsets.fromLTRB(10, 0, 4, 2),
        child: Row(children: [
          Expanded(
              child: Text.rich(
                  TextSpan(children: [
                    TextSpan(text: name.isEmpty ? 'Container lẻ' : name, style: strong.copyWith(color: Look.hueOf(context).light)),
                    TextSpan(text: '   ${rows.where(isUp).length}/${rows.length} chạy${data.sources.length > 1 ? ', $source' : ''}', style: small),
                  ]),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis)),
          SizedBox(
              height: 44,
              child: name.isNotEmpty && data.manages(source)
                  ? Tap(
                      onTap: () => _menu(context),
                      label: 'Tùy chọn nhóm $name',
                      child: const SizedBox(width: 44, child: Center(child: Icn(Ico.more))))
                  : null),
        ]));
  }
}

/// One container: control, settings, ports, storage and log.
class ContainerView extends StatefulWidget {
  const ContainerView(this.data, this.row, {super.key});

  final DockerData data;
  final Json row;

  @override
  State<ContainerView> createState() => _ContainerViewState();
}

class _ContainerViewState extends State<ContainerView> {
  String? _doing;
  var _tab = 0;

  Json get _row => widget.row;
  Live get _live => widget.data.live;
  String get _path => '/docker/containers/${segment(_row['id'] as String)}';

  Future<void> _run(String doing, Future<void> Function() work) async {
    setState(() => _doing = doing);
    await attempt(context, work);
    await widget.data.refresh();
    if (mounted) setState(() => _doing = null);
  }

  Future<String?> _typed(String verb) => askText(context, '$verb ${_row['name']}?',
      note: 'Container này được bảo vệ. Gõ đúng tên ${_row['name']} để tiếp tục.', exact: '${_row['name']}', action: verb);

  /// Changes a setting of the container.
  Future<void> _patch(String verb, String doing, Json change, [void Function()? then]) async {
    String? typed;
    if (_row['protected'] == true) {
      typed = await _typed(verb);
      if (typed == null || !mounted) return;
    }
    await _run(doing, () async {
      await _live.api.call('PATCH', _path, body: {'instance': _row['instance'], ...change, 'confirm': ?typed});
      then?.call();
    });
  }

  /// Stopping asks first. A protected container asks for its name.
  Future<void> _act(String action, String verb) async {
    final name = _row['name'] as String, instance = _row['instance'];
    String? typed;
    if (_row['protected'] == true && action != 'start') {
      typed = await _typed(verb);
      if (typed == null) return;
    } else if (action == 'stop' || action == 'kill') {
      final text = action == 'kill'
          ? 'Container bị ngắt ngay, dữ liệu đang ghi dở có thể mất.'
          : 'Container sẽ ngừng cho tới khi bạn chạy lại.';
      if (!await confirm(context, '$verb $name?', text, verb)) return;
    }
    if (!mounted) return;
    await _run('Đang ${verb.toLowerCase()}…',
        () => _live.api.call('POST', '$_path/$action', body: {'instance': instance, 'confirm': ?typed}));
  }

  Future<void> _rename() async {
    final next = await askText(context, 'Đổi tên container', initial: '${_row['name']}', allow: _name);
    if (next == null || next == _row['name'] || !mounted) return;
    final nav = NavScope.read(context), id = _row['id'] as String;
    // The name is part of the id.
    await _patch('Đổi tên', 'Đang đổi tên…', {'name': next},
        () => nav.service = '${id.substring(0, id.lastIndexOf(':') + 1)}$next');
  }

  Future<void> _delete() async {
    final name = _row['name'] as String, project = _row['project'], instance = _row['instance'];
    if (isUp(_row) || _row['state'] == 'paused') {
      if (await confirm(context, '$name đang chạy', 'Phải dừng container trước rồi mới xóa được.', 'Dừng')) {
        await _act('stop', 'Dừng');
      }
      return;
    }
    var volumes = const <String>[];
    try {
      final full = await _live.api.get(_path);
      volumes = [for (final m in (full['mounts'] as List? ?? const []).cast<Json>()) if (m['type'] == 'volume') '${m['name'] ?? m['source']}'];
    } on ApiError {
      // The general sentence below still holds.
    }
    if (!mounted) return;
    final typed = await askText(context, 'Xóa container $name?',
        note: 'Mất hẳn: container và những gì ghi bên trong nó.\n'
            'Còn lại: image${volumes.isEmpty ? ' và mọi volume' : ', volume ${volumes.join(', ')}'}. Volume xóa riêng ở mục Volume.'
            '${project == null ? '' : '\n\nContainer thuộc nhóm compose $project. Lần sau chạy nhóm, compose có thể tạo lại nó.'}'
            '\n\nGõ đúng tên $name để xóa.',
        exact: name,
        action: 'Xóa');
    if (typed == null || !mounted) return;
    final nav = NavScope.read(context);
    await _run('Đang xóa…', () async {
      await _live.api.call('DELETE', _path,
          body: {'instance': instance, 'confirm': typed, if (project != null) 'compose': true});
      await nav.go(() => nav.service = null);
    });
  }

  Future<void> _menu() async {
    final paused = _row['state'] == 'paused', up = isUp(_row);
    final picked = await choose(context, '${_row['name']}', [
      if (up && !paused) ('pause', 'Tạm dừng', Ico.lock),
      if (up) ('kill', 'Buộc dừng ngay', Ico.warning),
      ('rename', 'Đổi tên', Ico.edit),
      ('delete', 'Xóa container', Ico.trash),
    ]);
    if (picked == null || !mounted) return;
    await switch (picked) {
      'pause' => _act('pause', 'Tạm dừng'),
      'kill' => _act('kill', 'Buộc dừng'),
      'rename' => _rename(),
      _ => _delete(),
    };
  }

  Widget _overview(bool allowed) {
    final use = widget.data.stats[_row['id']], limit = use?['memory_limit'] as num?, memory = use?['memory'] as num?;
    final policy = _row['restart'], state = Scope.of(context);
    final ports = (_row['ports'] as List? ?? const []).cast<Json>().where((p) => p['host'] != null).toList();
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 14, children: [
      if (widget.data.updates.supported)
        DockerContainerUpdate(widget.data.updates, _row, onChanged: widget.data.refresh),
      if (use != null) ...[
        Row(children: [
          Expanded(child: Meter('CPU', (use['cpu'] as num?)?.toDouble(), hue: Hue.orange)),
          const SizedBox(width: 18),
          Expanded(
              child: Meter('RAM ${size(memory ?? 0)}',
                  limit == null || limit == 0 || memory == null ? null : 100 * memory / limit, hue: Hue.blue)),
        ]),
        Text(
            'Mạng nhận ${size(use['net_in'] as num? ?? 0)}, gửi ${size(use['net_out'] as num? ?? 0)}. '
            'Đĩa đọc ${size(use['disk_read'] as num? ?? 0)}, ghi ${size(use['disk_write'] as num? ?? 0)}.',
            style: small),
      ],
      SwitchItem(
          icon: Ico.power,
          title: 'Tự bật cùng máy chủ',
          detail: [
            if (policy == 'on-failure') 'Đang đặt: chỉ chạy lại khi lỗi.',
            if (_row['project'] != null) 'Giữ tới lần compose tạo lại container này. Muốn giữ luôn thì sửa trong file compose.'
            else 'Chạy lại sau khi máy chủ khởi động, trừ khi bạn tự dừng nó.',
          ].join(' '),
          on: policy == 'always' || policy == 'unless-stopped',
          onChange: !allowed || _doing != null
              ? null
              : (on) => _patch('Đổi cách tự bật', 'Đang lưu…', {'restart': on ? 'unless-stopped' : 'no'})),
      for (final port in ports)
        Item(
            icon: Ico.share,
            hue: Hue.indigo,
            title: 'Cổng ${port['host']}',
            detail: 'vào cổng ${port['container']} của container'
                '${const {'127.0.0.1', '::1'}.contains(port['host_ip']) ? '' : ', máy khác trong mạng cũng vào được'}',
            end: port['protocol'] == 'udp' || !_live.api.can('ports')
                ? null
                : Act('Mở',
                    height: 40,
                    onTap: () => attempt(context, () async {
                          final opened = await state.openTunnel(_live, (port['host'] as num).toInt());
                          await state.device.open(opened.url);
                        }))),
      Load<Json>(
          api: _live.api,
          ask: false,
          from: (ask) => _live.api.get(_path, ask: ask),
          builder: (context, full, _) => Column(crossAxisAlignment: CrossAxisAlignment.start, spacing: 8, children: [
                for (final (name, value) in [
                  ('Image', '${full['image'] ?? ''}'),
                  ('Lệnh', full['command'] is List ? (full['command'] as List).join(' ') : '${full['command'] ?? ''}'),
                  ('Mạng', (full['networks'] as List? ?? const []).join(', ')),
                  ('Biến môi trường', (full['env_names'] as List? ?? const []).join(', ')),
                  for (final m in (full['mounts'] as List? ?? const []).cast<Json>())
                    (m['type'] == 'volume' ? 'Volume' : 'Thư mục', '${m['name'] ?? m['source']} vào ${m['target'] ?? m['destination']}'),
                  if (!isUp(_row) && _row['state'] != 'paused' && full['exit_code'] != null) ('Mã thoát', '${full['exit_code']}'),
                ])
                  if (value.isNotEmpty)
                    Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      SizedBox(width: 120, child: Text(name, style: small)),
                      Expanded(child: SelectableText(value, minLines: 1, maxLines: 4, style: const TextStyle(fontSize: 13, height: 1.4))),
                    ]),
              ])),
    ]);
  }

  Widget _log(bool tall) => Load<Json>(
      api: _live.api,
      ask: false,
      every: const Duration(seconds: 4),
      from: (ask) => _live.api.get('/services/${segment(_row['id'] as String)}/logs', query: {'lines': '400'}, ask: ask),
      builder: (context, data, _) {
        final text = (data['text'] as String).trimRight();
        return Well(text.isEmpty ? 'Log trống.' : text, maxHeight: tall ? double.infinity : 380, end: true);
      });

  @override
  Widget build(BuildContext context) {
    final big = wide(context), up = isUp(_row), paused = _row['state'] == 'paused', busy = _doing != null;
    final allowed = _row['can_control'] == true && _live.api.can('control');
    final (state, color) = containerState(_row);
    final body = _tab == 0 ? _overview(widget.data.manages(_row['source'])) : _log(big);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(children: [
        Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (big) Text('${_row['name']}', maxLines: 1, overflow: TextOverflow.ellipsis, style: heading),
          Text(
              [
                '${_row['detail'] ?? ''}',
                if (_row['project'] != null) 'nhóm ${_row['project']}',
                if (_row['protected'] == true) 'được bảo vệ',
              ].where((t) => t.isNotEmpty).join(', '),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: small),
        ])),
        const SizedBox(width: 10),
        Pill(state, color: color),
      ]),
      const SizedBox(height: 14),
      if (allowed)
        Row(children: [
          Expanded(
              child: Act(_doing ?? (paused ? 'Chạy tiếp' : up ? 'Chạy lại' : 'Chạy'),
                  icon: up && !paused ? Ico.restart : Ico.power,
                  primary: true,
                  onTap: busy
                      ? null
                      : () => paused ? _act('unpause', 'Chạy tiếp') : up ? _act('restart', 'Chạy lại') : _act('start', 'Chạy'))),
          if (up) ...[
            const SizedBox(width: 10),
            Expanded(child: Act('Dừng', onTap: busy ? null : () => _act('stop', 'Dừng'))),
          ],
          if (widget.data.manages(_row['source'])) ...[
            const SizedBox(width: 10),
            Round(Ico.more, label: 'Việc khác', onTap: busy ? null : _menu),
          ],
        ])
      else
        const Text('Chỉ được xem, theo cài đặt trên máy chủ.', style: small),
      const SizedBox(height: 14),
      Segments(const ['Thông tin', 'Log'], index: _tab, onChange: (i) => setState(() => _tab = i)),
      const SizedBox(height: 14),
      if (big) Expanded(child: _tab == 0 ? SingleChildScrollView(child: body) : body) else body,
    ]);
  }
}

/// Images, volumes or networks of every daemon.
class _Things extends StatefulWidget {
  const _Things(this.data, this.tab, {super.key});

  final DockerData data;
  final int tab;

  @override
  State<_Things> createState() => _ThingsState();
}

class _ThingsState extends State<_Things> {
  static const _kinds = ['', 'images', 'volumes', 'networks'], _icons = [Ico.layers, Ico.image, Ico.folder, Ico.share];
  var _round = 0;

  String get _kind => _kinds[widget.tab];

  Future<void> _delete(String source, Json thing, String title) async {
    final id = '${thing['id'] ?? thing['name']}', name = '${thing['name'] ?? thing['id']}';
    // What cannot be fetched again asks for its name.
    final volume = _kind == 'volumes';
    if (volume) {
      final typed = await askText(context, 'Xóa volume $name?',
          note: 'Mọi dữ liệu trong volume này sẽ mất hẳn và không lấy lại được.\n\nGõ đúng tên $name để xóa.',
          exact: name,
          action: 'Xóa');
      if (typed == null) return;
    } else if (!await confirm(context, 'Xóa $title?',
        _kind == 'images' ? 'Cần dùng lại thì phải tải lại image.' : 'Mạng này sẽ bị gỡ khỏi Docker.', 'Xóa')) {
      return;
    }
    if (!mounted) return;
    await attempt(
        context,
        () => widget.data.live.api.call('DELETE', '/docker/${segment(source)}/$_kind/${segment(volume || thing['id'] == null ? name : id)}',
            body: {'confirm': volume || thing['id'] == null ? name : id}));
    if (mounted) setState(() => _round++);
  }

  Future<void> _prune(String source, String target, String title, String text) async {
    if (!await confirm(context, '$title?', text, 'Dọn') || !mounted) return;
    await _job(context, widget.data, title, 'POST', '/docker/${segment(source)}/prune', {'target': target});
    if (mounted) setState(() => _round++);
  }

  Widget _usage(String source) => Load<Json>(
      key: ValueKey(('usage', _round)),
      api: widget.data.live.api,
      ask: false,
      from: (ask) => widget.data.live.api.get('/docker/${segment(source)}/usage', ask: ask),
      builder: (context, data, _) {
        // Docker may not know a size.
        String part(String key, String field) => switch ((data[key] as Json?)?[field]) { num n => size(n), _ => 'chưa rõ' };
        String of(String key) => part(key, 'size');
        String free(String key) => part(key, 'reclaimable');
        return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              child: Text('Image ${of('images')}, volume ${of('volumes')}, bộ đệm build ${of('build_cache')}.', style: small)),
          if (widget.data.manages(source)) ...[
            const SizedBox(height: 10),
            Row(children: [
              Expanded(
                  child: Act('Dọn bộ đệm build',
                      height: 44,
                      onTap: () => _prune(source, 'build_cache', 'Dọn bộ đệm build',
                          'Phần dọn được: ${free('build_cache')}. Lần build sau sẽ lâu hơn.'))),
              const SizedBox(width: 10),
              Expanded(
                  child: Act('Dọn image không tên',
                      height: 44,
                      onTap: () => _prune(source, 'dangling_images', 'Dọn image không tên',
                          'Chỉ xóa những image không còn tên và không container nào dùng.'))),
            ]),
          ],
          const SizedBox(height: 10),
        ]);
      });

  @override
  Widget build(BuildContext context) {
    final sources = widget.data.sources, at = widget.data.shown < sources.length ? widget.data.shown : 0;
    final blocks = [
      if (sources.length > 1)
        Segments([for (final s in sources) '${s['name']}'], index: at, onChange: (i) => setState(() => widget.data.shown = i)),
      for (final s in sources.skip(at).take(1))
        if (s['ok'] == false)
          Block(title: '${s['name']}', children: [Note('${s['message'] ?? 'Docker không trả lời.'}', icon: Ico.warning)])
        else
          Block(key: ValueKey(s['name']), children: [
            if (_kind == 'images') _usage(s['name'] as String),
            if (_kind == 'volumes')
              _VolumeList(widget.data.live.api, s['name'] as String,
                  key: ValueKey(_round), builder: (rows) => _rows(s['name'] as String, rows))
            else Load<Json>(
                key: ValueKey(_round),
                api: widget.data.live.api,
                ask: false,
                from: (ask) => widget.data.live.api.get('/docker/${segment(s['name'] as String)}/$_kind', ask: ask),
                builder: (context, data, _) => _rows(s['name'] as String, (data[_kind] as List).cast<Json>())),
          ]),
    ];
    if (!wide(context)) return Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 14, children: blocks);
    return ListView(children: [for (final block in blocks) ...[block, const SizedBox(height: 14)]]);
  }

  Widget _rows(String source, List<Json> rows) => rows.isEmpty
      ? const Note('Chưa có gì ở đây.')
      : Column(children: ruled([for (final thing in rows) _row(source, thing)]));

  Widget _row(String source, Json thing) {
    final used = (thing['used_by'] as List? ?? const []).join(', '), bytes = thing['size'] as num?;
    final tags = (thing['tags'] as List? ?? const []).join(', ');
    final title = tags.isNotEmpty
        ? tags
        : _kind == 'images'
            ? 'Image không tên ${'${thing['id']}'.replaceFirst('sha256:', '').characters.take(12)}'
            : '${thing['name']}';
    // Docker's own networks cannot go.
    final fixed = _kind == 'networks' && const {'bridge', 'host', 'none'}.contains(thing['name']);
    return Item(
        icon: _icons[widget.tab],
        title: title,
        detail: '${used.isEmpty ? 'Không container nào dùng' : 'Đang dùng: $used'}'
            '${bytes != null ? ', ${size(bytes)}' : _kind == 'volumes' ? ', chưa rõ dung lượng' : ''}',
        end: fixed || used.isNotEmpty || !widget.data.manages(source)
            ? null
            : Round(Ico.trash, size: 40, label: 'Xóa $title', onTap: () => _delete(source, thing, title)));
  }
}

class _VolumeList extends StatefulWidget {
  const _VolumeList(this.api, this.source, {super.key, required this.builder});

  final Api api;
  final String source;
  final Widget Function(List<Json>) builder;

  @override
  State<_VolumeList> createState() => _VolumeListState();
}

class _VolumeListState extends State<_VolumeList> {
  Timer? _retry;
  var _measuring = false;
  var _remaining = 65;

  Future<Json> _load(bool ask) async {
    _measuring = false;
    final data = await widget.api.get('/docker/${segment(widget.source)}/volumes', ask: ask);
    _measuring = data['measuring'] == true;
    return data;
  }

  @override
  void dispose() {
    _retry?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Load<Json>(
      api: widget.api,
      ask: false,
      from: _load,
      builder: (context, data, reload) {
        if (_measuring && _remaining > 0) {
          _retry ??= Timer(const Duration(seconds: 2), () {
            _retry = null;
            _remaining--;
            unawaited(reload());
          });
        }
        return widget.builder((data['volumes'] as List).cast<Json>());
      });
}

class _Create extends StatefulWidget {
  const _Create(this.data, {required this.page});

  final DockerData data;
  final BuildContext page;

  @override
  State<_Create> createState() => _CreateState();
}

class _CreateState extends State<_Create> {
  final _image = TextEditingController(), _title = TextEditingController(), _ports = TextEditingController();
  final _volumes = TextEditingController(), _env = TextEditingController(), _command = TextEditingController();
  late var _source = widget.data.creatable.first;
  var _public = false, _restart = true;
  String? _problem;

  @override
  void dispose() {
    for (final c in [_image, _title, _ports, _volumes, _env, _command]) {
      c.dispose();
    }
    super.dispose();
  }

  void _create() {
    try {
      final body = createBody(
          image: _image.text,
          name: _title.text,
          ports: _ports.text,
          volumes: _volumes.text,
          env: _env.text,
          command: _command.text,
          public: _public,
          restart: _restart);
      Navigator.pop(context);
      _job(widget.page, widget.data, 'Tạo ${body['name']}', 'POST', '/docker/${segment(_source)}/containers', body);
    } on FormatException catch (error) {
      setState(() => _problem = error.message);
    }
  }

  @override
  Widget build(BuildContext context) {
    Widget field(String name, TextEditingController text, String hint, {int lines = 1}) =>
        Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 6, children: [
          Padding(padding: const EdgeInsets.symmetric(horizontal: 6), child: Text(name, style: strong)),
          Field(text, hint: hint, lines: lines, onChange: (_) => setState(() => _problem = null)),
        ]);
    final sources = widget.data.creatable;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 14, children: [
      if (sources.length > 1)
        Segments(sources, index: sources.indexOf(_source), onChange: (i) => setState(() => _source = sources[i])),
      field('Image', _image, 'nginx:alpine'),
      field('Tên', _title, 'web'),
      field('Cổng, mỗi dòng một cổng', _ports, '8080:80', lines: 4),
      SwitchItem(
          icon: Ico.share,
          title: 'Cho máy khác vào các cổng này',
          detail: _public ? 'Ai tới được máy chủ đều vào được.' : 'Chỉ mở trên máy chủ. App vẫn mở được cho bạn.',
          on: _public,
          onChange: (on) => setState(() => _public = on)),
      field('Lưu dữ liệu, mỗi dòng một chỗ', _volumes, 'du-lieu:/data', lines: 4),
      field('Biến môi trường, mỗi dòng một biến', _env, 'TZ=Asia/Ho_Chi_Minh', lines: 6),
      field('Lệnh chạy (có thể bỏ trống)', _command, 'npm start'),
      SwitchItem(
          icon: Ico.power,
          title: 'Tự bật cùng máy chủ',
          on: _restart,
          onChange: (on) => setState(() => _restart = on)),
      if (_problem != null) Text(_problem!, style: const TextStyle(color: Tint.removed)),
      Act('Tạo và chạy', primary: true, onTap: _image.text.trim().isEmpty || _title.text.trim().isEmpty ? null : _create),
    ]);
  }
}

/// Turns the lines of the form into a request. Throws a [FormatException] that the person can read.
Json createBody(
    {required String image,
    required String name,
    String ports = '',
    String volumes = '',
    String env = '',
    String command = '',
    bool public = false,
    bool restart = true}) {
  Iterable<String> lines(String text) => text.split('\n').map((l) => l.trim()).where((l) => l.isNotEmpty);
  if (!_name.hasMatch(name.trim())) throw const FormatException('Tên chỉ gồm chữ không dấu, số, chấm, - và _.');
  return {
    'image': image.trim(),
    'name': name.trim(),
    'restart': restart ? 'unless-stopped' : 'no',
    if (lines(ports).isNotEmpty)
      'ports': [
        for (final line in lines(ports))
          () {
            final m = RegExp(r'^(\d{1,5}):(\d{1,5})(?:/(tcp|udp))?$').firstMatch(line);
            final host = int.tryParse(m?[1] ?? '') ?? 0, inside = int.tryParse(m?[2] ?? '') ?? 0;
            if (host < 1 || host > 65535 || inside < 1 || inside > 65535) {
              throw FormatException('Cổng "$line" chưa đúng. Viết như 8080:80, cổng máy chủ trước.');
            }
            return {'host': host, 'container': inside, 'protocol': m![3] ?? 'tcp', 'public': public};
          }(),
      ],
    if (lines(volumes).isNotEmpty)
      'volumes': [
        for (final line in lines(volumes))
          () {
            final m = RegExp(r'^([^:]+):(/[^:]*)(:ro)?$').firstMatch(line);
            if (m == null) throw FormatException('Chỗ lưu "$line" chưa đúng. Viết như du-lieu:/data.');
            return {'source': m[1], 'target': m[2], 'read_only': m[3] != null};
          }(),
      ],
    if (lines(env).isNotEmpty)
      'env': {
        for (final line in lines(env))
          if (line.indexOf('=') case final at when at > 0 && RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$').hasMatch(line.substring(0, at)))
            line.substring(0, at): line.substring(at + 1)
          else
            '': throw FormatException('Biến "${line.split('=').first}" chưa đúng. Viết như TEN=giá trị.'),
      },
    if (command.trim().isNotEmpty)
      'command': [
        for (final m in RegExp('"([^"]*)"|\'([^\']*)\'|(\\S+)').allMatches(command)) m[1] ?? m[2] ?? m[3]!,
      ],
  };
}

/// Starts long work on the server and shows how it goes. Closing the sheet does not stop it.
Future<void> _job(BuildContext context, DockerData data, String title, String method, String path, Json body) async {
  Json? job;
  final ok = await attempt(context, () async => job = await data.live.api.call(method, path, body: body) as Json);
  if (ok && context.mounted) {
    await sheet<void>(context, title: title, width: 640, builder: (_) => _JobView(data.live.api, job!['id'] as Object));
  }
  await data.refresh();
}

class _JobView extends StatelessWidget {
  const _JobView(this.api, this.id);

  final Api api;
  final Object id;

  @override
  Widget build(BuildContext context) => Load<Json>(
      api: api,
      every: const Duration(seconds: 1),
      from: (ask) => api.get('/docker/jobs/${segment(id)}', ask: ask),
      builder: (context, job, _) {
        final state = job['state'], output = '${job['output'] ?? ''}'.trimRight();
        return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Item(
              icon: state == 'done' ? Ico.check : state == 'failed' ? Ico.warning : Ico.layers,
              lit: state == 'running',
              beat: state == 'running',
              title: state == 'done' ? 'Đã xong' : state == 'failed' ? 'Không thành công' : 'Đang làm…',
              detail: state == 'running' ? 'Đóng cửa sổ này thì máy chủ vẫn làm tiếp.' : null),
          if (output.isNotEmpty) ...[const SizedBox(height: 10), Well(output, maxHeight: 320, end: true)],
          if (state != 'running') ...[
            const SizedBox(height: 14),
            Act('Đóng', primary: true, onTap: () => Navigator.pop(context)),
          ],
        ]);
      });
}

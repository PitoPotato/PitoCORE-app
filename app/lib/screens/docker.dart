import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/app_state.dart';
import '../core/i18n.dart';
import '../core/live.dart';
import '../core/page_work.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/layouts.dart';
import '../ui/nav.dart';
import '../ui/words.dart';
import 'docker_updates.dart';
import 'files.dart' show chooseAgentFolder;
import 'logs.dart';
import 'notices.dart' show noticeNumber;
import 'services.dart';

part 'docker_apps.dart';

final _name = RegExp(r'^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$');

/// What `/docker` says about one server, read only while a Docker page is open.
class DockerData extends ChangeNotifier {
  DockerData(this.live, ValueListenable<bool>? visibility) : updates = DockerImageUpdates(live) {
    _work = PageWork(visibility, resume: _tick, every: const Duration(seconds: 4));
    _work.start();
  }

  final Live live;
  final DockerImageUpdates updates;
  late final PageWork _work;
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
        tr('Update the server core to manage Docker'),
        tr('The current core can view, start, and stop containers. Creating and deleting containers and managing automatic startup, images, volumes, and networks require a newer core.'),
      );
    }
    if (!live.api.can('control')) {
      return (tr('This device has read-only Docker access'), tr('Pair this device again with control permission to manage containers.'));
    }
    final locked = [for (final s in sources) if (s['manage'] != true) '${s['name']}'];
    if (sources.isNotEmpty && locked.length == sources.length) {
      return (
        tr('The server hasn’t enabled Docker management'),
        tr('Add manage = true to {sources} in the core configuration file, then restart the core.', {'sources': locked.join(', ')}),
      );
    }
    if (!live.api.can('terminal')) {
      return (tr('This device can’t create containers'), tr('Creating containers requires terminal permission. Pair this device again with that permission.'));
    }
    return null;
  }

  Json? find(String? id) => containers?.where((c) => c['id'] == id).firstOrNull;

  Future<void> _tick() async {
    await _read();
    if (!_work.visible) return;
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
    _work.dispose();
    updates.dispose();
    super.dispose();
  }
}

(String, Color) containerState(Json c) => switch (c['state']) {
      _ when c['health'] == 'unhealthy' => (tr('Unhealthy'), Tint.removed),
      'running' => (c['health'] == 'healthy' ? tr('Healthy') : tr('Running'), Tint.added),
      'restarting' => (tr('Restarting'), Tint.edge),
      'paused' => (tr('Paused'), Tint.edge),
      'dead' => (tr('Error'), Tint.removed),
      _ => (tr('Not running'), Tint.muted),
    };

class DockerScreen extends StatefulWidget {
  const DockerScreen(this.live, {super.key});

  final Live live;

  @override
  State<DockerScreen> createState() => _DockerScreenState();
}

class _DockerScreenState extends State<DockerScreen> {
  late final DockerData _data;
  final _search = TextEditingController();
  var _tab = 0, _lists = 0;
  int _filter = 0;

  @override
  void initState() {
    super.initState();
    _data = DockerData(widget.live, Scope.pageVisibilityOf(context));
  }

  int _group(Json c) => switch (c['state']) {
    'running' when c['health'] != 'unhealthy' => 1,
    'exited' || 'created' => 2,
    'paused' => 3,
    _ => 4,
  };

  @override
  void dispose() {
    _data.dispose();
    _search.dispose();
    super.dispose();
  }

  Future<void> _add() async {
    final picked = await choose(context, tr('Create new'), [
      if (widget.live.core?.has('apps') == true) ('apps', tr('Docker apps'), Ico.layers),
      ('container', tr('Container from an image'), Ico.plus),
      ('project', tr('Project from a Compose file'), Ico.layers),
      ('pull', tr('Pull an image'), Ico.down),
    ]);
    if (picked == null || !mounted) return;
    if (picked == 'container') {
      await sheet<void>(context, title: tr('New container'), width: 560, builder: (_) => _Create(_data, page: context));
    } else {
      final source = await _source();
      if (source == null || !mounted) return;
      if (picked == 'apps') {
        await sheet<void>(context, title: tr('Docker apps'), width: 620, builder: (_) => _Apps(_data, source));
        await _data.refresh();
      } else if (picked == 'pull') {
        final image = await askText(context, tr('Pull image'), hint: 'nginx:alpine', action: tr('Pull'));
        if (image == null || !mounted) return;
        await _job(context, _data, tr('Pull {image}', {'image': image}), 'POST', '/docker/${segment(source)}/images', {'image': image});
      } else {
        final file = await askText(context, tr('Project from a Compose file'),
            note: tr('Path to the Compose file on the server, inside a folder the app can access.'),
            hint: '/home/ban/ung-dung/compose.yml',
            action: tr('Start'));
        if (file == null || !mounted) return;
        await _job(context, _data, tr('Run {file}', {'file': baseName(file)}), 'POST', '/docker/${segment(source)}/projects', {'file': file});
      }
    }
    if (mounted) setState(() => _lists++);
  }

  Future<String?> _source() async => _data.creatable.length == 1
      ? _data.creatable.single
      : choose(context, tr('Where do you want to create it?'), [for (final s in _data.creatable) (s, s, Ico.server)]);

  Widget _containers(BuildContext context, {String? chosen}) {
    final nav = NavScope.read(context), all = _data.containers;
    if (all == null) {
      return _data.problem == null
          ? const Busy()
          : Note('${_data.problem}', icon: Ico.warning, action: tr('Try again'), onTap: _data.refresh);
    }
    final query = plain(_search.text);
    final shown = [for (final c in all)
      if ((_filter == 0 || _group(c) == _filter) && plain('${c['name']} ${c['project'] ?? ''} ${c['image'] ?? ''}').contains(query)) c];
    final broken = [
      for (final s in _data.sources)
        if (s['ok'] == false && _data.failed.contains(s['name']))
          Padding(
              padding: const EdgeInsets.fromLTRB(10, 0, 10, 10),
              child: Text(tr('Couldn’t read Docker source "{source}".', {'source': s['name']}), style: small.copyWith(color: Tint.edge))),
    ];
    if (shown.isEmpty) {
      if (broken.isNotEmpty && query.isEmpty) return Column(children: broken);
      return Note(query.isEmpty ? tr('No containers yet.') : tr('No containers match that name.'), icon: Ico.layers);
    }
    final layout = layoutOf(context, Part.docker);
    if (layout == Layout.bars) {
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        ...broken,
        ServiceRows(shown,
            memory: {for (final s in _data.stats.values) s['id']: s['memory'] as num? ?? 0},
            look: ServiceLook.bars,
            chosen: chosen,
            onPick: (c) => nav.go(() => nav.service = c['id'] as String)),
      ]);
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
        if (groups[key]!..sort((a, b) => '${a['name']}'.compareTo('${b['name']}')) case final rows)
          if (layout == Layout.grid)
            _grid(nav, rows, chosen)
          else
            for (final c in rows) _row(nav, c, c['id'] == chosen),
      ],
    ]);
  }

  Widget _grid(Nav nav, List<Json> rows, String? chosen) => LayoutBuilder(builder: (context, box) {
        final columns = (box.maxWidth / 190).floor().clamp(2, 8), width = ((box.maxWidth - 10 * (columns - 1)) / columns).floorToDouble();
        return Wrap(spacing: 10, runSpacing: 10, children: [
          for (final c in rows) SizedBox(width: width, child: _card(nav, c, c['id'] == chosen)),
        ]);
      });

  Widget _card(Nav nav, Json c, bool chosen) {
    final (state, color) = containerState(c);
    final (icon, hue) = serviceLook(c);
    final use = _data.stats[c['id']], memory = use?['memory'] as num?, face = SizedBox.square(dimension: 38, child: Center(child: Icn(icon, size: 19)));
    return Tap(
        onTap: () => nav.go(() => nav.service = c['id'] as String),
        selected: chosen,
        radius: 20,
        child: Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
                color: chosen ? const Color(0x33ffffff) : const Color(0x12ffffff),
                border: Border.all(color: chosen ? Colors.white : const Color(0x24ffffff)),
                borderRadius: BorderRadius.circular(Look.corner(context, 20))),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Beat(
                    on: c['state'] == 'restarting',
                    color: Look.hueOf(context, hue).light,
                    child: isUp(c)
                        ? Lit(hue: hue, radius: 19, child: face)
                        : DecoratedBox(decoration: const BoxDecoration(color: Color(0x1fffffff), shape: BoxShape.circle), child: face)),
                const Spacer(),
                if (_data.updates.supported) DockerUpdateMark(_data.updates, c['id']),
              ]),
              const SizedBox(height: 10),
              Text('${c['name']}', maxLines: 1, overflow: TextOverflow.ellipsis, style: strong),
              Row(children: [
                Dot(color),
                const SizedBox(width: 6),
                Expanded(
                    child: Text(isUp(c) && memory != null ? size(memory) : state,
                        maxLines: 1, overflow: TextOverflow.ellipsis, style: small)),
              ]),
            ])));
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
            ? 'CPU ${decimal(cpu, cpu < 10 ? 1 : 0)}%, RAM ${size(memory ?? 0)}'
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
        final count = _data.containers == null ? tr('Loading…') : tr('{running} running, {stopped} stopped', {'running': up, 'stopped': all.length - up});
        final chosen = _data.find(nav.service);
        final view = chosen == null
            ? null
            : _data.old
                ? ServiceDetail(widget.live, chosen, tall: big, key: ValueKey(chosen['id']))
                : ContainerView(_data, chosen, key: ValueKey(chosen['id']));
        final add = _data.creatable.isEmpty
            ? null
            : big
                ? Act(tr('Create new'), icon: Ico.plus, primary: true, height: 44, onTap: _add)
                : Round(Ico.plus, label: tr('Create new'), on: true, onTap: _add);
        final updates = !_data.old && _data.updates.supported ? DockerUpdateControls(_data.updates) : null;
        final tabs = _data.old
            ? null
            : Segments([tr('Containers'), tr('Images'), tr('Volumes'), tr('Networks')], scroll: !big, index: _tab, onChange: (i) => setState(() => _tab = i));
        final filters = [tr('All'), tr('Running'), tr('Stopped'), tr('Paused'), tr('Needs attention')];
        final search = Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 8, children: [
          if (widget.live.core?.has('logs') == true)
            Act(tr('Logs'), icon: Ico.file, onTap: () => openLogs(context, widget.live)),
          Field(_search, hint: tr('Find a container'), icon: Ico.search, onChange: (_) => setState(() {})),
          Segments([for (final (i, name) in filters.indexed)
            tr('{state} ({count})', {'state': name, 'count': i == 0 ? all.length : all.where((c) => _group(c) == i).length})],
            scroll: true, index: _filter, onChange: (i) => setState(() => _filter = i)),
        ]);
        final limit = switch (_data.limit) {
          (final title, final text) => Block(children: [Item(icon: Ico.warning, lines: 2, title: title, detail: text)]),
          _ => null,
        };
        if (big) {
          // The list leaves half of the page to the container. The others use all of it until one is opened.
          final split = layoutOf(context, Part.docker) == Layout.list;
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
                                title: tr('Containers'),
                                detail: count,
                                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                                  search,
                                  const SizedBox(height: 10),
                                  Expanded(child: SingleChildScrollView(child: _containers(context, chosen: nav.service))),
                                ]))),
                        if (split || view != null) const SizedBox(width: 16),
                        if (split || view != null) Expanded(
                            flex: 6,
                            child: Glass(
                                pane: true,
                                padding: const EdgeInsets.all(18),
                                child: view != null && !split
                                    ? Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                                        Align(
                                            alignment: AlignmentDirectional.centerEnd,
                                            child: Round(Ico.close, size: 40, label: tr('Close'), onTap: () => nav.go(() => nav.service = null))),
                                        Expanded(child: view),
                                      ])
                                    : view ??
                                    Note(tr('Select a container to view logs, control it, and change settings.'), icon: Ico.layers))),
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
      'files_differ' => tr('Can’t reapply the Compose files: the project’s containers use different file lists. Run the entire project once on the server with all the files to enable this action.'),
      'files_missing' => tr('Can’t reapply the Compose files: the project’s Compose files are missing from the server.'),
      'outside_roots' => tr('Can’t reapply the Compose files: they’re outside the folders the app can access.'),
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
    final picked = await choose(context, tr('Project {name}', {'name': name}), [
      ('start', tr('Start entire project'), Ico.power),
      ('restart', tr('Restart entire project'), Ico.restart),
      ('stop', tr('Stop entire project'), Ico.close),
      if (up && shell) ('up', tr('Reapply Compose file'), Ico.up),
      if (up) ('pull', tr('Pull newer images'), Ico.down),
      ('down', tr('Remove entire project'), Ico.trash),
    ], note: upProblem(project));
    if (picked == null || !context.mounted) return;
    String? typed;
    if (picked == 'down') {
      typed = await askText(context, tr('Remove project {name}?', {'name': name}),
          note: [
            if (project?['folder'] != null) "${tr('Folder')}: ${project!['folder']}",
            trn(rows.length, 'Removes {n} container and the project’s private network.\nKeeps the Compose file, images, and all volumes. Delete volumes separately under Volumes.\n\nEnter the exact name {name} to continue.', 'Removes {n} containers and the project’s private network.\nKeeps the Compose file, images, and all volumes. Delete volumes separately under Volumes.\n\nEnter the exact name {name} to continue.', {'name': name}),
          ].join('\n'),
          exact: name,
          action: tr('Remove'));
      if (typed == null) return;
    } else if (project?['protected'] == true && const {'stop', 'restart', 'up'}.contains(picked)) {
      final (title, action) = switch (picked) {
        'stop' => (tr('Stop project {name}?', {'name': name}), tr('Stop')),
        'restart' => (tr('Restart project {name}?', {'name': name}), tr('Restart')),
        _ => (tr('Reapply Compose file for {name}?', {'name': name}), tr('Apply')),
      };
      typed = await askText(context, title,
          note: tr('This project is protected. Enter the exact name {name} to continue.', {'name': name}), exact: name, action: action);
      if (typed == null) return;
    } else if (picked == 'stop') {
      if (!await confirm(context, tr('Stop project {name}?', {'name': name}), trn(rows.length, '{n} container will stay stopped until you start it again.', '{n} containers will stay stopped until you start them again.'), tr('Stop'))) {
        return;
      }
    }
    if (!context.mounted) return;
    final title = switch (picked) {
      'start' => tr('Start {name}', {'name': name}),
      'restart' => tr('Restart {name}', {'name': name}),
      'stop' => tr('Stop {name}', {'name': name}),
      'up' => tr('Apply changes to {name}', {'name': name}),
      'pull' => tr('Pull images for {name}', {'name': name}),
      _ => tr('Remove {name}', {'name': name}),
    };
    await _job(context, data, title, 'POST',
        '/docker/${segment(source!)}/projects/${segment(name)}/$picked', {'confirm': ?typed});
  }

  @override
  Widget build(BuildContext context) {
    final (source, name) = group;
    return Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(10, 0, 4, 2),
        child: Row(children: [
          Expanded(
              child: Text.rich(
                  TextSpan(children: [
                    TextSpan(text: name.isEmpty ? tr('Standalone containers') : name, style: strong.copyWith(color: Look.hueOf(context).light)),
                    TextSpan(text: data.sources.length > 1
                        ? tr('   {running}/{total} running, {source}', {'running': rows.where(isUp).length, 'total': rows.length, 'source': source})
                        : tr('   {running}/{total} running', {'running': rows.where(isUp).length, 'total': rows.length}), style: small),
                  ]),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis)),
          SizedBox(
              height: 44,
              child: name.isNotEmpty && data.manages(source)
                  ? Tap(
                      onTap: () => _menu(context),
                      label: tr('Options for project {name}', {'name': name}),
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
  String Function()? _doing;
  var _tab = 0;
  bool _timestamps = true, _hour = false;
  int _lines = 400;

  Json get _row => widget.row;
  Live get _live => widget.data.live;
  String get _path => '/docker/containers/${segment(_row['id'] as String)}';

  Future<void> _run(String Function() doing, Future<void> Function() work) async {
    setState(() => _doing = doing);
    await attempt(context, work);
    await widget.data.refresh();
    if (mounted) setState(() => _doing = null);
  }

  Future<String?> _typed(String title, String verb) => askText(context, title,
      note: tr('This container is protected. Enter the exact name {name} to continue.', {'name': _row['name']}), exact: '${_row['name']}', action: verb);

  /// Changes a setting of the container.
  Future<void> _patch(String title, String verb, String Function() doing, Json change, [void Function()? then]) async {
    String? typed;
    if (_row['protected'] == true) {
      typed = await _typed(title, verb);
      if (typed == null || !mounted) return;
    }
    await _run(doing, () async {
      await _live.api.call('PATCH', _path, body: {'instance': _row['instance'], ...change, 'confirm': ?typed});
      then?.call();
    });
  }

  /// Stopping asks first. A protected container asks for its name.
  Future<void> _act(String action) async {
    final name = _row['name'] as String, instance = _row['instance'];
    final (title, verb) = switch (action) {
      'pause' => (tr('Pause {name}?', {'name': name}), tr('Pause')),
      'unpause' => (tr('Resume {name}?', {'name': name}), tr('Resume')),
      'restart' => (tr('Restart {name}?', {'name': name}), tr('Restart')),
      'kill' => (tr('Force stop {name}?', {'name': name}), tr('Force stop')),
      'stop' => (tr('Stop {name}?', {'name': name}), tr('Stop')),
      _ => (name, tr('Start')),
    };
    String? typed;
    if (_row['protected'] == true && action != 'start') {
      typed = await _typed(title, verb);
      if (typed == null) return;
    } else if (action == 'stop' || action == 'kill') {
      final text = action == 'kill'
          ? tr('The container will stop immediately. Data being written may be lost.')
          : tr('The container will stop until you start it again.');
      if (!await confirm(context, title, text, verb)) return;
    }
    if (!mounted) return;
    await _run(() => switch (action) {
          'pause' => tr('Pausing…'),
          'unpause' => tr('Resuming…'),
          'restart' => tr('Restarting…'),
          'kill' => tr('Force stopping…'),
          'stop' => tr('Stopping…'),
          _ => tr('Starting…'),
        },
        () => _live.api.call('POST', '$_path/$action', body: {'instance': instance, 'confirm': ?typed}));
  }

  Future<void> _rename() async {
    final next = await askText(context, tr('Rename container'), initial: '${_row['name']}', allow: _name);
    if (next == null || next == _row['name'] || !mounted) return;
    final nav = NavScope.read(context), id = _row['id'] as String;
    // The name is part of the id.
    await _patch(tr('Rename {name}?', {'name': _row['name']}), tr('Rename'), () => tr('Renaming…'), {'name': next},
        () => nav.service = '${id.substring(0, id.lastIndexOf(':') + 1)}$next');
  }

  Future<void> _delete() async {
    final name = _row['name'] as String, project = _row['project'], instance = _row['instance'];
    if (isUp(_row) || _row['state'] == 'paused') {
      if (await confirm(context, tr('{name} is running', {'name': name}), tr('Stop the container before deleting it.'), tr('Stop'))) {
        await _act('stop');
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
    final typed = await askText(context, tr('Delete container {name}?', {'name': name}),
        note: [
          tr('Permanently deletes the container and everything written inside it.'),
          volumes.isEmpty
              ? tr('Keeps the image and all volumes. Volumes can be deleted separately under Volumes.')
              : tr('Keeps the image and these volumes: {volumes}. Volumes can be deleted separately under Volumes.', {'volumes': volumes.join(', ')}),
          if (project != null) ...[
            '',
            tr('This container belongs to the {project} Compose project. Compose may recreate it the next time the project starts.', {'project': project}),
          ],
          '',
          tr('Enter the exact name {name} to delete it.', {'name': name}),
        ].join('\n'),
        exact: name,
        action: tr('Delete'));
    if (typed == null || !mounted) return;
    final nav = NavScope.read(context);
    await _run(() => tr('Deleting…'), () async {
      await _live.api.call('DELETE', _path,
          body: {'instance': instance, 'confirm': typed, if (project != null) 'compose': true});
      await nav.go(() => nav.service = null);
    });
  }

  Future<void> _menu() async {
    final paused = _row['state'] == 'paused', up = isUp(_row);
    final picked = await choose(context, '${_row['name']}', [
      if (up && !paused) ('pause', tr('Pause'), Ico.lock),
      if (up) ('kill', tr('Force stop now'), Ico.warning),
      ('rename', tr('Rename'), Ico.edit),
      ('delete', tr('Delete container'), Ico.trash),
    ]);
    if (picked == null || !mounted) return;
    await switch (picked) {
      'pause' => _act('pause'),
      'kill' => _act('kill'),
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
        if (use['pids'] != null) Text(tr('PIDs {count}', {'count': use['pids']}), style: small),
        Row(children: [
          Expanded(child: Meter('CPU', (use['cpu'] as num?)?.toDouble(), hue: Hue.orange)),
          const SizedBox(width: 18),
          Expanded(
              child: Meter('RAM ${size(memory ?? 0)}',
                  limit == null || limit == 0 || memory == null ? null : 100 * memory / limit, hue: Hue.blue)),
        ]),
        Text(
            tr('Network received {received}, sent {sent}. Disk read {read}, wrote {written}.', {'received': size(use['net_in'] as num? ?? 0), 'sent': size(use['net_out'] as num? ?? 0), 'read': size(use['disk_read'] as num? ?? 0), 'written': size(use['disk_write'] as num? ?? 0)}),
            style: small),
      ],
      SwitchItem(
          icon: Ico.power,
          title: tr('Start with the server'),
          detail: [
            if (policy == 'on-failure') tr('Currently set to restart on failure only.'),
            if (_row['project'] != null) tr('This lasts until Compose recreates the container. Edit the Compose file to make the change permanent.')
            else tr('Restart when the server starts unless you stopped the container yourself.'),
          ].join(' '),
          on: policy == 'always' || policy == 'unless-stopped',
          onChange: !allowed || _doing != null
              ? null
              : (on) => _patch(tr('Change startup policy for {name}?', {'name': _row['name']}), tr('Change startup policy'), () => tr('Saving…'), {'restart': on ? 'unless-stopped' : 'no'})),
      for (final port in ports)
        Item(
            icon: Ico.share,
            hue: Hue.indigo,
            title: tr('Port {port}', {'port': port['host']}),
            detail: const {'127.0.0.1', '::1'}.contains(port['host_ip'])
                ? tr('Maps to container port {port}', {'port': port['container']})
                : tr('Maps to container port {port} and is reachable from other machines on the network', {'port': port['container']}),
            end: port['protocol'] == 'udp' || !_live.api.can('ports')
                ? null
                : Act(tr('Open in browser'),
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
                  (tr('Image'), '${full['image'] ?? ''}'),
                  if (full['instance'] case final String id) (tr('ID'), id),
                  if (full['started'] case final num ts) (tr('Started'), noticeTime(ts)),
                  if (full['restart'] case final String policy) (tr('Restart policy'), policy),
                  if (full['restart_count'] case final int count) (tr('Restarts'), '$count'),
                  (tr('Command'), full['command'] is List ? (full['command'] as List).join(' ') : '${full['command'] ?? ''}'),
                  (tr('Networks'), (full['networks'] as List? ?? const []).join(', ')),
                  (tr('Environment variables'), (full['env_names'] as List? ?? const []).join(', ')),
                  for (final m in (full['mounts'] as List? ?? const []).cast<Json>())
                    (m['type'] == 'volume' ? tr('Volume') : tr('Folder'), tr('{source} mounted at {target}', {'source': m['name'] ?? m['source'], 'target': m['target'] ?? m['destination']})),
                  if (!isUp(_row) && _row['state'] != 'paused' && full['exit_code'] != null) (tr('Exit code'), '${full['exit_code']}'),
                ])
                  if (value.isNotEmpty)
                    Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      SizedBox(width: 120, child: Text(name, style: small)),
                      Expanded(child: SelectableText(value, textDirection: TextDirection.ltr, minLines: 1, maxLines: 4, style: const TextStyle(fontSize: 13, height: 1.4))),
                    ]),
              ])),
    ]);
  }

  Widget _log(bool tall) => Load<Json>(
      key: ValueKey((_timestamps, _hour, _lines)),
      api: _live.api,
      ask: false,
      every: const Duration(seconds: 4),
      from: (ask) => _live.api.get('/services/${segment(_row['id'] as String)}/logs', query: {
        'lines': '$_lines',
        if (_live.core?.has('alert_events') == true) 'timestamps': '$_timestamps',
        if (_hour) 'since': '3600',
      }, ask: ask),
      builder: (context, data, _) {
        final text = (data['text'] as String).trimRight();
        return Well(text.isEmpty ? tr('The log is empty.') : text, maxHeight: tall ? double.infinity : 380, end: true);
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
                if (_row['project'] != null) tr('Compose project {project}', {'project': _row['project']}),
                if (_row['protected'] == true) tr('protected'),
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
              child: Act(_doing?.call() ?? (paused ? tr('Resume') : up ? tr('Restart') : tr('Start')),
                  icon: up && !paused ? Ico.restart : Ico.power,
                  primary: true,
                  onTap: busy
                      ? null
                      : () => paused ? _act('unpause') : up ? _act('restart') : _act('start'))),
          if (up) ...[
            const SizedBox(width: 10),
            Expanded(child: Act(tr('Stop'), onTap: busy ? null : () => _act('stop'))),
          ],
          if (widget.data.manages(_row['source'])) ...[
            const SizedBox(width: 10),
            Round(Ico.more, label: tr('More actions'), onTap: busy ? null : _menu),
          ],
        ])
      else
        Text(tr('Server settings allow read-only access.'), style: small),
      const SizedBox(height: 14),
      Segments([tr('Information'), tr('Log')], index: _tab, onChange: (i) => setState(() => _tab = i)),
      if (_tab == 1 && _live.core?.has('alert_events') == true) ...[
        Row(children: [
          Expanded(child: SwitchItem(title: tr('Timestamps'), on: _timestamps, onChange: (on) => setState(() => _timestamps = on))),
          Act(trn(_lines, '{n} line', '{n} lines'), height: 40, onTap: () async {
            final lines = await noticeNumber(context, tr('Log lines'), _lines, 2000);
            if (mounted && lines != null) setState(() => _lines = lines);
          }),
        ]),
        SwitchItem(title: tr('Last hour only'), on: _hour, onChange: (on) => setState(() => _hour = on)),
      ],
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
      final typed = await askText(context, tr('Delete volume {name}?', {'name': name}),
          note: tr('All data in this volume will be permanently lost.\n\nEnter the exact name {name} to delete it.', {'name': name}),
          exact: name,
          action: tr('Delete'));
      if (typed == null) return;
    } else if (!await confirm(context, tr('Delete {name}?', {'name': title}),
        _kind == 'images' ? tr('You’ll need to pull the image again to reuse it.') : tr('This network will be removed from Docker.'), tr('Delete'))) {
      return;
    }
    if (!mounted) return;
    await attempt(
        context,
        () => widget.data.live.api.call('DELETE', '/docker/${segment(source)}/$_kind/${segment(volume || thing['id'] == null ? name : id)}',
            body: {'confirm': volume || thing['id'] == null ? name : id}));
    if (mounted) setState(() => _round++);
  }

  Future<void> _prune(String source, String target, String title, String question, String text) async {
    if (!await confirm(context, question, text, tr('Clean up')) || !mounted) return;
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
        String part(String key, String field) => switch ((data[key] as Json?)?[field]) { num n => size(n), _ => tr('unknown') };
        String of(String key) => part(key, 'size');
        String free(String key) => part(key, 'reclaimable');
        return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              child: Text(tr('Images {images}, volumes {volumes}, build cache {buildCache}.', {'images': of('images'), 'volumes': of('volumes'), 'buildCache': of('build_cache')}), style: small)),
          if (widget.data.manages(source)) ...[
            const SizedBox(height: 10),
            Row(children: [
              Expanded(
                  child: Act(tr('Clear build cache'),
                      height: 44,
                      onTap: () => _prune(source, 'build_cache', tr('Clear build cache'), tr('Clear build cache?'),
                          tr('Reclaimable: {size}. The next build will take longer.', {'size': free('build_cache')})))),
              const SizedBox(width: 10),
              Expanded(
                  child: Act(tr('Remove dangling images'),
                      height: 44,
                      onTap: () => _prune(source, 'dangling_images', tr('Remove dangling images'), tr('Remove dangling images?'),
                          tr('Deletes only untagged images that no containers use.')))),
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
          Block(title: '${s['name']}', children: [Note(s['message']?.toString() ?? tr('Docker didn’t respond.'), icon: Ico.warning)])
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
      ? Note(tr('Nothing here yet.'))
      : Column(children: ruled([for (final thing in rows) _row(source, thing)]));

  Widget _row(String source, Json thing) {
    final used = (thing['used_by'] as List? ?? const []).join(', '), bytes = thing['size'] as num?;
    final tags = (thing['tags'] as List? ?? const []).join(', ');
    final title = tags.isNotEmpty
        ? tags
        : _kind == 'images'
            ? tr('Untagged image {id}', {'id': '${thing['id']}'.replaceFirst('sha256:', '').characters.take(12)})
            : '${thing['name']}';
    // Docker's own networks cannot go.
    final fixed = _kind == 'networks' && const {'bridge', 'host', 'none'}.contains(thing['name']);
    return Item(
        icon: _icons[widget.tab],
        title: title,
        detail: [
          if (used.isEmpty) tr('No containers use this')
          else tr('Used by: {containers}', {'containers': used}),
          if (bytes != null) size(bytes)
          else if (_kind == 'volumes') tr('unknown size'),
        ].join(', '),
        end: fixed || used.isNotEmpty || !widget.data.manages(source)
            ? null
            : Round(Ico.trash, size: 40, label: tr('Delete {name}', {'name': title}), onTap: () => _delete(source, thing, title)));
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
  late final PageWork _work;
  var _measuring = false;
  var _remaining = 65;

  @override
  void initState() {
    super.initState();
    _work = PageWork(Scope.pageVisibilityOf(context))..start();
  }

  Future<Json> _load(bool ask) async {
    _measuring = false;
    final data = await widget.api.get('/docker/${segment(widget.source)}/volumes', ask: ask);
    _measuring = data['measuring'] == true;
    return data;
  }

  @override
  void dispose() {
    _work.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Load<Json>(
      api: widget.api,
      ask: false,
      from: _load,
      builder: (context, data, reload) {
        if (_measuring && _remaining > 0) {
          _work.after(const Duration(seconds: 2), () {
            _remaining--;
            unawaited(reload());
          }, replace: false);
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
  FormatException? _problem;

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
      _job(widget.page, widget.data, tr('Create {name}', {'name': body['name']}), 'POST', '/docker/${segment(_source)}/containers', body);
    } on FormatException catch (error) {
      setState(() => _problem = error);
    }
  }

  @override
  Widget build(BuildContext context) {
    Widget field(String name, TextEditingController text, String hint, {int lines = 1}) =>
        Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 6, children: [
          Padding(padding: const EdgeInsets.symmetric(horizontal: 6), child: Text(name, style: strong)),
          Directionality(
            textDirection: TextDirection.ltr,
            child: Field(text, hint: hint, lines: lines, onChange: (_) => setState(() => _problem = null)),
          ),
        ]);
    final sources = widget.data.creatable;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 14, children: [
      if (sources.length > 1)
        Segments(sources, index: sources.indexOf(_source), onChange: (i) => setState(() => _source = sources[i])),
      field(tr('Image'), _image, 'nginx:alpine'),
      field(tr('Name'), _title, 'web'),
      field(tr('Ports, one per line'), _ports, '8080:80', lines: 4),
      SwitchItem(
          icon: Ico.share,
          title: tr('Allow other machines to access these ports'),
          detail: _public ? tr('Anyone who can reach the server can access them.') : tr('Only open on the server. The app can still open them for you.'),
          on: _public,
          onChange: (on) => setState(() => _public = on)),
      field(tr('Data mounts, one per line'), _volumes, 'du-lieu:/data', lines: 4),
      field(tr('Environment variables, one per line'), _env, 'TZ=Asia/Ho_Chi_Minh', lines: 6),
      field(tr('Command (optional)'), _command, 'npm start'),
      SwitchItem(
          icon: Ico.power,
          title: tr('Start with the server'),
          on: _restart,
          onChange: (on) => setState(() => _restart = on)),
      if (_problem != null) Text(_problem!.message, style: const TextStyle(color: Tint.removed)),
      Act(tr('Create and start'), primary: true, onTap: _image.text.trim().isEmpty || _title.text.trim().isEmpty ? null : _create),
    ]);
  }
}

class _ContainerFormatException extends FormatException {
  const _ContainerFormatException(this._text);

  final String Function() _text;

  @override
  String get message => _text();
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
  if (!_name.hasMatch(name.trim())) {
    throw _ContainerFormatException(() => tr('Use unaccented letters, numbers, periods, hyphens, and underscores.'));
  }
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
              throw _ContainerFormatException(() => tr('Invalid port mapping "{line}". Use 8080:80, with the server port first.', {'line': line}));
            }
            return {'host': host, 'container': inside, 'protocol': m![3] ?? 'tcp', 'public': public};
          }(),
      ],
    if (lines(volumes).isNotEmpty)
      'volumes': [
        for (final line in lines(volumes))
          () {
            final m = RegExp(r'^([^:]+):(/[^:]*)(:ro)?$').firstMatch(line);
            if (m == null) throw _ContainerFormatException(() => tr('Invalid mount "{line}". Use a format like du-lieu:/data.', {'line': line}));
            return {'source': m[1], 'target': m[2], 'read_only': m[3] != null};
          }(),
      ],
    if (lines(env).isNotEmpty)
      'env': {
        for (final line in lines(env))
          if (line.indexOf('=') case final at when at > 0 && RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$').hasMatch(line.substring(0, at)))
            line.substring(0, at): line.substring(at + 1)
          else
            '': throw _ContainerFormatException(() => tr('Invalid variable "{name}". Use NAME=value.', {'name': line.split('=').first})),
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
  const _JobView(this.api, this.id, {this.done});

  final Widget? done;

  final Api api;
  final Object id;

  @override
  Widget build(BuildContext context) => Load<Json>(
      api: api,
      every: const Duration(seconds: 1),
      whileHidden: true,
      from: (ask) => api.get('/docker/jobs/${segment(id)}', ask: ask),
      builder: (context, job, _) {
        final state = job['state'], output = '${job['output'] ?? ''}'.trimRight();
        return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Item(
              icon: state == 'done' ? Ico.check : state == 'failed' ? Ico.warning : Ico.layers,
              lit: state == 'running',
              beat: state == 'running',
              title: state == 'done' ? tr('Finished') : state == 'failed' ? tr('Unsuccessful') : tr('Working…'),
              detail: state == 'running' ? tr('The server will keep working if you close this window.') : null),
          if (output.isNotEmpty) ...[const SizedBox(height: 10), Well(output, maxHeight: 320, end: true)],
          if (state != 'running') ...[
            const SizedBox(height: 14),
            if (state == 'done') ?done,
            Act(tr('Close'), primary: true, onTap: () => Navigator.pop(context)),
          ],
        ]);
      });
}

import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/i18n.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/words.dart';

Future<void> remedies(BuildContext context, Api api, {String? focus}) =>
    sheet<void>(
      context,
      title: tr('Automatic fixes'),
      width: 560,
      builder: (_) => Load<Json>(
        api: api,
        from: (_) => api.get('/remedies', ask: false),
        builder: (_, data, _) => Rules(api, data, focus: focus),
      ),
    );

class Rules extends StatefulWidget {
  const Rules(this.api, this.data, {this.focus, super.key});

  final Api api;
  final Json data;
  final String? focus;

  @override
  State<Rules> createState() => _RulesState();
}

class _RulesState extends State<Rules> {
  late Json data = widget.data;
  late Json disk = {...data['disk'] as Json};
  bool busy = false;
  bool get control => widget.api.can('control');

  Future<void> save(Json body) async {
    if (busy || !control) return;
    setState(() => busy = true);
    await attempt(context, () async {
      final next =
          await widget.api.call('PUT', '/remedies', body: body) as Json;
      if (mounted) setState(() => data = next);
    });
    if (mounted) setState(() => busy = false);
  }

  Future<void> change(Json row, bool on) async {
    final id = row['id'] as String;
    String? confirm;
    if (on && row['protected'] == true) {
      final name = id.split(':').last;
      confirm = await askText(
        context,
        tr('Type {name} to confirm', {'name': name}),
        exact: name,
        action: tr('Turn on'),
      );
      if (confirm == null || !mounted) return;
    }
    await save({'id': id, 'enabled': on, 'confirm': ?confirm});
  }

  String? status(Json row) => row['missing'] == true
      ? tr('Missing. Turn off to remove this rule.')
      : row['failed'] == true
      ? tr('Automatic fixes stopped')
      : row['last']?['result'] == 'unknown'
      ? tr('Could not tell whether it was stopped on purpose.')
      : row['last']?['result'] == 'manual'
      ? tr('Stopped on purpose')
      : row['last']?['result'] == 'running'
      ? tr('Last fix succeeded')
      : row['last']?['result'] == 'failed'
      ? tr('Last attempt failed. Attempts left this hour: {n}', {
          'n': row['left'],
        })
      : row['can_control'] != true
      ? tr('View only')
      : row['enabled'] != true
      ? null
      : trn(row['left'], '{n} attempt left', '{n} attempts left');

  Widget containers() {
    final rows = (data['containers'] as List).cast<Json>();
    final multiple =
        rows.map((row) => (row['id'] as String).split(':')[1]).toSet().length >
        1;
    return Block(
      title: tr('Containers'),
      children: [
        Text(
          tr(
            'Start after a crash or restart after a failed health check. Skip manual stops and restart loops. Try up to three times in an hour.',
          ),
          style: small,
        ),
        for (final row in [
          ...rows.where((r) => r['id'] == widget.focus),
          ...rows.where((r) => r['id'] != widget.focus),
        ])
          SwitchItem(
            title: (row['id'] as String).split(':').last,
            detail: multiple
                ? [
                    (row['id'] as String).split(':')[1],
                    ?status(row),
                  ].join(' · ')
                : status(row),
            on: row['enabled'],
            onChange:
                control &&
                    !busy &&
                    (row['can_control'] == true || row['enabled'] == true)
                ? (on) => change(row, on)
                : null,
          ),
      ],
    );
  }

  Widget choice(String key, String title, String detail, String? estimate) =>
      SwitchItem(
        title: title,
        detail: [detail, ?estimate].join(' · '),
        on: disk[key],
        onChange: control && !busy
            ? (on) => setState(() => disk[key] = on)
            : null,
      );

  String estimate(Json? row) => row == null
      ? tr('Estimate unavailable')
      : trn(row['count'], '{n} item · {size}', '{n} items · {size}', {
          'size': size(row['bytes']),
        });

  Widget saveDisk() => Act(
    tr('Save disk rule'),
    primary: true,
    onTap:
        busy ||
            disk['enabled'] &&
                ![
                  'build_cache',
                  'dangling_images',
                  'trash',
                ].any((key) => disk[key] == true)
        ? null
        : () => save({'disk': disk}),
  );

  Widget choices(Json? preview) {
    final unknown = (disk['unknown'] as List).cast<String>().toSet();
    final sources = (preview?['sources'] as List? ?? []).cast<Json>();
    final selected = sources.where(
      (s) => s['known'] == true || unknown.contains(s['name']),
    );
    final cache = selected.map((s) => s['build_cache'] as int?);
    final images = selected.map((s) => s['dangling_images'] as Json?);
    int sum(Iterable<int?> values) => values.nonNulls.fold(0, (a, b) => a + b);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        choice(
          'build_cache',
          tr('Build cache'),
          tr('Unused for seven days'),
          preview == null
              ? null
              : cache.contains(null)
              ? tr('Estimate unavailable')
              : tr('Up to {size} before checking age', {
                  'size': size(sum(cache)),
                }),
        ),
        choice(
          'dangling_images',
          tr('Untagged images'),
          tr('Older than seven days'),
          preview == null
              ? null
              : estimate(
                  images.contains(null)
                      ? null
                      : {
                          'bytes': sum(images.map((i) => i?['bytes'] as int?)),
                          'count': sum(images.map((i) => i?['count'] as int?)),
                        },
                ),
        ),
        choice(
          'trash',
          tr('Files in the trash'),
          tr(
            'Only files trashed through PitoCORE over 30 days ago. Folders stay.',
          ),
          preview == null ? null : estimate(preview['trash']),
        ),
        for (final source in sources.where((s) => s['known'] == false))
          SwitchItem(
            title: tr('Allow cleanup when the Docker disk is unknown'),
            detail: tr('{source} may clean a different disk.', {
              'source': source['name'],
            }),
            on: unknown.contains(source['name']),
            onChange: busy
                ? null
                : (on) => setState(() {
                    on
                        ? unknown.add(source['name'])
                        : unknown.remove(source['name']);
                    disk['unknown'] = unknown.toList();
                  }),
          ),
        if (control) saveDisk(),
      ],
    );
  }

  Widget space() {
    final limit = tr('Disk limit {n}%', {'n': disk['limit']});
    return Block(
      title: tr('Disk space'),
      children: [
        Text(
          tr(
            'After two readings above the limit, clean in this order until usage falls five points below it. Run at most once every six hours. Never remove volumes, containers, tagged images or backups.',
          ),
          style: small,
        ),
        if (data['last'] case {'freed': final num freed})
          Text(
            tr('Last cleanup freed {size}', {'size': size(freed)}),
            style: small,
          ),
        SwitchItem(
          title: tr('Clean automatically'),
          on: disk['enabled'],
          onChange: !control || busy
              ? null
              : (on) => setState(() {
                  disk['enabled'] = on;
                  disk['unknown'] = [];
                  if (on) {
                    disk.addAll({
                      'build_cache': true,
                      'dangling_images': true,
                      'trash': false,
                    });
                  }
                }),
        ),
        if (disk['enabled']) ...[
          Text(limit, style: strong),
          if (control)
            Semantics(
              label: limit,
              child: Slider(
                value: (disk['limit'] as num).toDouble(),
                min: 50,
                max: 99,
                divisions: 49,
                activeColor: Look.hueOf(context).light,
                inactiveColor: Tint.line,
                onChanged: busy
                    ? null
                    : (n) => setState(() => disk['limit'] = n.round()),
              ),
            ),
          if (control)
            Load<Json>(
              api: widget.api,
              from: (ask) => widget.api.get('/remedies/disk/preview', ask: ask),
              builder: (_, value, _) => choices(value),
            )
          else
            choices(null),
        ] else if (control && data['disk']['enabled'] == true)
          saveDisk(),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: 12,
    children: [
      Text(widget.api.machine.name, style: strong),
      if (!control) Text(tr('View only'), style: small),
      if (widget.focus != 'disk') containers(),
      space(),
      if (widget.focus == 'disk') containers(),
    ],
  );
}

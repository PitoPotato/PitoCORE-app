import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show mapEquals, setEquals;
import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/app_state.dart';
import '../core/i18n.dart';
import '../core/live.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/nav.dart';
import '../ui/words.dart';
import 'updates.dart' show updatesPart;
import 'remedies.dart';

const noticesPart = 3;

Future<void> openNotices(Nav nav) => nav.go(() {
  nav.section = Section.settings;
  nav.settings = noticesPart;
});

Future<void> askNotifications(BuildContext context, AppState app) async {
  final yes = await confirm(
    context,
    tr('Get notifications when PitoCORE is closed?'),
    tr(
      'PitoCORE keeps a private connection to your machines. Android shows a silent notification while connected. You can change this in Settings.',
    ),
    tr('Turn on'),
  );
  if (!context.mounted) return;
  await attempt(context, () async {
    await reach(() => app.setBackground(yes));
    if (!yes || !app.background) return;
    final status = await reach(app.device.notificationStatus);
    if (context.mounted && (status['unrestricted'] == false || status['xiaomi'] == true)) {
      await openNotices(NavScope.read(context));
    }
  });
}

Future<void> openNotification(BuildContext context, Machine machine, String place) {
  if (place.startsWith('alerts:')) {
    final live = Scope.read(context).liveOf(machine);
    return sheet<void>(context, title: machine.name, builder: (_) => Load<Json>(
      api: live.api, from: (_) => live.api.get('/alerts', ask: false),
      builder: (context, data, _) {
        final row = [...data['active'], ...data['recent']].cast<Json>()
            .where((r) => 'alerts:${r['id']}' == place).firstOrNull;
        if (row == null) return Note(tr('No active alerts'));
        final alert = serverAlert(row, machine);
        return Item(title: alert.title, detail: alert.detail, lines: 4, onTap: () {
          Navigator.pop(context);
          openNotification(context, machine, alert.place!);
        });
      },
    ));
  }
  final section = switch (place.split(':').first) {
    'docker' => Section.docker,
    'backups' => Section.backups,
    'battery' => Section.battery,
    'ai' => Section.ai,
    'updates' => Section.settings,
    'alerts' => Section.alerts,
    _ => Section.overview,
  };
  return enter(context, machine, section, (nav) {
    nav.service = place.startsWith('docker:') ? place : null;
    nav.history = place == 'report';
    if (section == Section.ai) {
      nav
        ..thread = place.startsWith('ai:') ? place.substring(3) : null
        ..drafting = false
        ..agent = null;
    }
    if (place == 'updates') nav.settings = updatesPart;
  });
}

class NoticeSummary extends StatelessWidget {
  const NoticeSummary(this.live, {super.key});
  final Live live;

  @override
  Widget build(BuildContext context) {
    final active = live.coreAlerts ?? const <Json>[];
    final battery = live.machine?['battery']?['percent'] as num?;
    final until = live.muteUntil;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (battery != null)
          Text(
            live.machine?['on_mains'] == true
                ? tr('Plugged in · battery {n}%', {'n': battery.round()})
                : tr('On battery · {n}%', {'n': battery.round()}),
            style: small,
          ),
        if (until != null)
          Item(
            icon: Ico.bell,
            title: tr('Muted until {time}', {'time': _date(until)}),
            onTap: () => machineNotices(context, live.api.machine),
          ),
        if (wide(context))
          Item(icon: Ico.chart, title: tr('24-hour report'), end: const Icn(Ico.next),
              onTap: () => openNotification(context, live.api.machine, 'report')),
        if (active.isNotEmpty)
          Item(
            icon: Ico.warning,
            title: trn(active.length, '{n} active alert', '{n} active alerts'),
            detail: serverAlert(active.first, live.api.machine).title,
            end: const Icn(Ico.next),
            onTap: () => sheet<void>(
              context,
              title: live.api.machine.name,
              builder: (context) => Column(
                children: [
                  for (final row in active)
                    Item(
                      title: serverAlert(row, live.api.machine).title,
                      lines: 2,
                      onTap: () {
                        Navigator.pop(context);
                        openNotification(context, live.api.machine, serverAlert(row, live.api.machine).place!);
                      },
                    ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

class Notices extends StatefulWidget {
  const Notices({super.key});

  @override
  State<Notices> createState() => _NoticesState();
}

class _NoticesState extends State<Notices> {
  Json _status = {};
  AppLifecycleListener? _life;
  bool _testing = false;

  @override
  void initState() {
    super.initState();
    if (Platform.isAndroid) {
      _life = AppLifecycleListener(onResume: _check);
      _check();
    }
  }

  @override
  void dispose() {
    _life?.dispose();
    super.dispose();
  }

  Future<void> _check() async {
    final state = Scope.read(context);
    final status = await state.device.notificationStatus();
    if (!mounted) return;
    state.permissionChanged(status['permission'] == true);
    setState(() => _status = status);
  }

  Future<void> _test(List<Live> machines) async {
    final live = machines.length == 1
        ? machines.single
        : await choose(context, tr('Send a test from'), [
            for (final live in machines) (live, live.api.machine.name, Ico.server),
          ]);
    if (!mounted || live == null) return;
    setState(() => _testing = true);
    await attempt(context, () async {
      final received = await live.testNotification();
      if (!mounted) return;
      say(
        context,
        received
            ? tr('Test received from {machine}.', {'machine': live.api.machine.name})
            : tr('No test event arrived within 10 seconds.'),
      );
    });
    if (mounted) setState(() => _testing = false);
  }

  @override
  Widget build(BuildContext context) {
    final state = Scope.of(context), device = state.device;
    final all = [for (final m in state.machines) state.liveOf(m)];
    final testable = [
      for (final live in all)
        if (live.core?.has('alert_events') == true) live,
    ];
    Widget check(String title, bool ok, Future<void> Function() fix) => Item(
      icon: ok ? Ico.check : Ico.warning,
      title: title,
      lines: 2,
      end: ok ? null : Act(tr('Check'), height: 40, onTap: () => attempt(context, () => reach(fix))),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 14,
      children: [
        Block(
          title: tr('This device'),
          children: ruled([
            if (Platform.isAndroid) ...[
              SwitchItem(
                icon: Ico.bell,
                title: tr('Notify me when the app is closed'),
                detail: tr('Android shows a silent notification while connected.'),
                on: state.background,
                onChange: (on) async {
                  await attempt(context, () => reach(() => state.setBackground(on)));
                  if (mounted) await _check();
                },
              ),
              if (_status.isNotEmpty) ...[
                check(
                  tr('Notification permission'),
                  _status['permission'] == true,
                  () => device.notificationSettings('permission'),
                ),
                if ((_status['blocked'] as Map).isEmpty)
                  Item(icon: Ico.check, title: tr('Notification channels enabled'), lines: 2),
                for (final channel in (_status['blocked'] as Map).entries)
                  check(
                    tr('Blocked channel · {name}', {'name': channel.value}),
                    false,
                    () => device.notificationSettings(channel.key as String),
                  ),
                check(tr('Unrestricted battery use'), _status['unrestricted'] == true, device.batterySettings),
                if (_status['xiaomi'] == true)
                  check(tr('Please check Xiaomi autostart'), false, () => device.notificationSettings('autostart')),
              ],
            ] else
              SwitchItem(
                icon: Ico.bell,
                title: tr('Windows notifications'),
                detail: tr('While another window is in front.'),
                on: state.prefs.notify,
                onChange: (on) => state.setPrefs((p) => p.notify = on),
              ),
            if (testable.isNotEmpty)
              Act(
                _testing ? tr('Waiting for the test…') : tr('Send test'),
                icon: Ico.send,
                onTap: _testing ? null : () => _test(testable),
              ),
          ]),
        ),
        if (all.isNotEmpty)
          Block(
            title: tr('Machines'),
            children: ruled([
              for (final live in all)
                Item(
                  icon: Ico.server,
                  title: live.api.machine.name,
                  end: const Icn(Ico.next),
                  onTap: () => machineNotices(context, live.api.machine),
                ),
            ]),
          ),
      ],
    );
  }
}

Future<void> machineNotices(BuildContext context, Machine machine) {
  final live = Scope.read(context).liveOf(machine);
  return sheet<void>(
    context,
    title: machine.name,
    width: 560,
    builder: (context) {
      final state = Scope.of(context), core = live.core;
      final choices = state.noticesFor(machine.id).choices;
      final modern = core?.has('alert_events') == true;
      final docker = core?.has('docker') == true || live.containers.isNotEmpty;
      final temperature = !live.windows && live.readings?.temperature != null;
      final battery = live.machine?['battery'] != null;
      final names = {
        if (temperature) 'temperature': tr('Temperature'),
        'cpu': tr('CPU'),
        'ram': tr('RAM'),
        'disk': tr('Disk'),
        if (modern && battery) 'power': tr('Power and battery'),
        if (modern && docker) 'changes': tr('Docker changes'),
        if (docker) 'faults': tr('Docker faults'),
        if (core?.has('updates') == true) 'updates': tr('Core updates'),
        if (core?.has('image_updates') == true) 'images': tr('Image updates'),
        if (core?.has('backups') == true) 'backups': tr('Backups'),
        if (core?.has('agents') == true || core?.has('codex_chat') == true) 'agent': tr('AI'),
        'offline': modern ? tr('Lost connection and machine starts') : tr('Lost connection'),
        if (modern) 'report': tr('Daily report'),
        if (core?.has('remedies') == true) 'remedies': tr('Automatic fixes'),
        if (core?.has('alerts') == true) 'recovery': tr('Notify me when things return to normal'),
      };
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 12,
        children: [
          if (modern) _Monitor(live),
          if (core?.has('remedies') == true)
            Item(icon: Ico.tune, title: tr('Automatic fixes'), onTap: () => remedies(context, live.api)),
          Block(
            title: tr('Notifications from this machine'),
            children: [
              Text(tr('Saved on this device.'), style: small),
              for (final entry in names.entries)
                SwitchItem(
                  title: entry.value,
                  on: choices.contains(entry.key),
                  onChange: (on) => state.chooseNotice(machine, entry.key, on),
                ),
            ],
          ),
          if (live.machine != null && !temperature)
            Text(tr('This machine reports no temperature readings.'), style: small),
          if (modern && !battery) Text(tr('This machine reports no battery.'), style: small),
          if (core?.has('alert_settings') == true)
            Load<Json>(
              api: live.api,
              ask: false,
              from: (_) => live.api.get('/alerts/settings', ask: false),
              builder: (_, data, _) => _Thresholds(live, data, names, modern, docker),
            ),
        ],
      );
    },
  );
}

String _date(num? value) {
  if (value == null) return '–';
  return noticeTime(value);
}

class _Monitor extends StatelessWidget {
  const _Monitor(this.live);
  final Live live;

  @override
  Widget build(BuildContext context) => Load<Json>(
    api: live.api,
    ask: false,
    from: (_) => live.api.get('/monitor', ask: false),
    builder: (context, data, reload) {
      final sources = (data['sources'] as List).cast<Json>();
      final ok = data['problem'] == null && sources.every((s) => s['ok'] == true);
      return Item(
        title: ok ? tr('Monitoring is running') : tr('Check monitoring'),
        icon: ok ? Ico.check : Ico.warning,
        end: const Icn(Ico.next),
        onTap: () => sheet<void>(
          context,
          title: tr('Monitoring'),
          builder: (context) => Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 10,
            children: [
              Text(tr('Started {time}', {'time': _date(data['started'])})),
              Text(tr('Last sample {time}', {'time': _date(data['last_sample'])})),
              Text(trn(data['interval'] as int, 'Every {n} second', 'Every {n} seconds')),
              if (data['problem'] != null)
                Text(data['problem'] == 'stale' ? tr('No recent sample.') : tr('Sampling failed.')),
              for (final s in sources)
                Item(icon: s['ok'] == true ? Ico.check : Ico.warning, title: s['source'] as String),
              Act(
                tr('Refresh'),
                icon: Ico.restart,
                onTap: () {
                  Navigator.pop(context);
                  reload();
                },
              ),
            ],
          ),
        ),
      );
    },
  );
}

class _Thresholds extends StatefulWidget {
  const _Thresholds(this.live, this.settings, this.names, this.modern, this.docker);
  final Live live;
  final Json settings;
  final Map<String, String> names;
  final bool modern, docker;

  @override
  State<_Thresholds> createState() => _ThresholdsState();
}

class _ThresholdsState extends State<_Thresholds> {
  late final values = Json.of(widget.settings);
  late final clear = Json.of(values['clear'] as Json? ?? {});
  late final lists = {
    for (final key in ['ignore', 'required', 'containers'])
      key: (values[key] as List? ?? const []).cast<String>().toSet(),
  };
  bool busy = false;
  bool get edit => widget.live.api.can('control') && !busy;

  Future<void> _save() async {
    final body = <String, dynamic>{};
    for (final key in values.keys) {
      if (key == 'mute_until') continue;
      if (lists.containsKey(key)) {
        if (!setEquals(lists[key], (values[key] as List).cast<String>().toSet())) body[key] = lists[key]!.toList();
      } else if (key == 'clear') {
        if (!mapEquals(clear, values[key] as Json)) body[key] = clear;
      } else if (values[key] != widget.settings[key]) {
        body[key] = values[key];
      }
    }
    setState(() => busy = true);
    final ok = await attempt(context, () async {
      if (body.isNotEmpty) await widget.live.api.call('PUT', '/alerts/settings', body: body);
    });
    if (!mounted) return;
    setState(() => busy = false);
    if (ok) Navigator.pop(context);
  }

  Future<void> _mute() async {
    final preset = await choose(context, tr('Mute resource alerts'), [
      for (final n in [15, 30]) (n, trn(n, '{n} minute', '{n} minutes'), Ico.bell),
      for (final n in [1, 2, 4, 8, 12]) (60 * n, trn(n, '{n} hour', '{n} hours'), Ico.bell),
      for (final n in [1, 2, 3, 7]) (1440 * n, trn(n, '{n} day', '{n} days'), Ico.bell),
      (-1, tr('Custom duration'), Ico.edit),
      (0, tr('Turn back on'), Ico.power),
    ]);
    if (!mounted || preset == null) return;
    final minutes = preset == -1 ? await noticeNumber(context, tr('Mute for how many minutes?'), 90, 43200) : preset;
    if (!mounted || minutes == null) return;
    setState(() => busy = true);
    await attempt(context, () async {
      final until = minutes == 0 ? null : DateTime.now().millisecondsSinceEpoch ~/ 1000 + minutes * 60;
      final result = await widget.live.api.call('PUT', '/alerts/settings', body: {'mute_until': until}) as Json;
      values['mute_until'] = result['mute_until'];
    });
    if (mounted) setState(() => busy = false);
  }

  Widget _step(String label, num n, int max, ValueChanged<num> change, {String? resource}) {
    final name = resource == null ? label : tr('{resource} · {setting}', {'resource': resource, 'setting': label});
    void update(num value) => setState(() => change(value.clamp(0, max)));
    return Column(children: [
      Row(children: [
        Expanded(child: Text(label, style: small)),
        if (edit)
          Round(
            Ico.minus,
            size: 44,
            label: tr('Decrease {name}', {'name': name}),
            onTap: n <= 0 ? null : () => update(n - 1),
          ),
        SizedBox(width: 56, child: Text('$n', textAlign: TextAlign.center, style: strong)),
        if (edit)
          Round(
            Ico.plus,
            size: 44,
            label: tr('Increase {name}', {'name': name}),
            onTap: n >= max ? null : () => update(n + 1),
          ),
      ]),
      if (edit && resource != null && max > 0)
        MergeSemantics(
          child: Semantics(
            label: name,
            child: Slider(
              value: n.clamp(0, max).toDouble(),
              max: max.toDouble(),
              divisions: max,
              activeColor: Look.hueOf(context).light,
              inactiveColor: Tint.line,
              semanticFormatterCallback: (value) => '${value.round()}',
              onChanged: (value) => update(value.round()),
            ),
          ),
        ),
    ]);
  }

  List<Widget> _limit(String key, String title, int defaultValue) {
    final temperature = key == 'temperature', resource = resources.contains(key);
    final limit = values[key] as num?;
    return [
      SwitchItem(
        title: title,
        on: limit != null,
        onChange: !edit
            ? null
            : (on) => setState(() {
                values[key] = on ? defaultValue : null;
                if (resource && widget.modern) clear[key] = null;
              }),
      ),
      if (limit != null) ...[
        _step(temperature ? tr('Limit (°C)') : tr('Limit (%)'), limit, temperature ? 200 : 100, (n) {
          values[key] = n;
          if (resource && widget.modern && (clear[key] ?? -1) >= n) clear[key] = null;
        }, resource: title),
        if (resource && widget.modern && limit >= 1)
          _step(
            temperature ? tr('Recovery (°C)') : tr('Recovery (%)'),
            clear[key] ?? limit - 5,
            limit.ceil() - 1,
            (n) => clear[key] = n,
            resource: title,
          ),
      ],
    ];
  }

  Widget _listChoice(String key, String id, String title, {String? source, String? instance}) {
    final list = lists[key]!;
    return SwitchItem(
      title: title,
      detail: source,
      on: list.contains(id) || list.contains(instance),
      onChange: !edit
          ? null
          : (on) => setState(() {
              list.remove(instance);
              on ? list.add(id) : list.remove(id);
            }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final modern = widget.modern, containers = widget.live.containers, hour = values['report_hour'] as int?;
    final until = values['mute_until'] as num?;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 12,
      children: [
        Text(tr('Machine thresholds'), style: heading),
        Text(tr('Applies to every device.'), style: small),
        if (!widget.live.api.can('control')) Text(tr('View only'), style: small),
        if (modern)
          Item(
            icon: Ico.bell,
            title: tr('Mute resource alerts'),
            detail: until == null || fromSeconds(until).isBefore(DateTime.now())
                ? tr('Not muted')
                : tr('Muted until {time}', {'time': _date(until)}),
            onTap: edit ? _mute : null,
          ),
        Block(
          children: [
            for (final key in resources)
              if (widget.names[key] case final title?) ..._limit(key, title, key == 'temperature' ? 85 : 90),
            _step(tr('Minutes above limit'), values['minutes'], 1440, (n) => values['minutes'] = n),
            if (widget.names.containsKey('power')) ...[
              SwitchItem(
                title: tr('Running on battery'),
                on: values['power'] == true,
                onChange: !edit ? null : (on) => setState(() => values['power'] = on),
              ),
              ..._limit('battery_low', tr('Low battery'), 20),
              ..._limit('battery_critical', tr('Critical battery'), 10),
            ],
          ],
        ),
        if (modern && widget.docker)
          Block(
            title: tr('Docker changes'),
            children: [
              _listChoice('containers', 'started', tr('Started')),
              _listChoice('containers', 'stopped', tr('Stopped')),
              _listChoice('containers', 'restarted', tr('Restarted')),
              _listChoice('containers', 'paused', tr('Paused')),
              _listChoice('containers', 'removed', tr('Removed')),
            ],
          ),
        if (widget.docker)
          for (final key in ['ignore', if (modern) 'required'])
            if (containers.isNotEmpty || lists[key]!.isNotEmpty)
              Block(
                title: key == 'ignore' ? tr('Ignore containers') : tr('Must always run'),
                children: [
                  for (final row in containers)
                    _listChoice(
                      key,
                      row['id'],
                      row['name'],
                      source: row['source'],
                      instance: key == 'ignore' ? row['instance'] : null,
                    ),
                  for (final id in lists[key]!)
                    if (!containers.any((c) => c['id'] == id || c['instance'] == id)) _listChoice(key, id, id),
                ],
              ),
        if (modern)
          Block(
            children: [
              SwitchItem(
                title: tr('Daily report'),
                on: hour != null,
                onChange: !edit ? null : (on) => setState(() => values['report_hour'] = on ? 8 : null),
              ),
              if (hour != null) _step(tr('Hour on this machine (0–23)'), hour, 23, (n) => values['report_hour'] = n),
            ],
          ),
        if (widget.live.api.can('control')) Act(tr('Save'), primary: true, onTap: edit ? _save : null),
      ],
    );
  }
}

Future<int?> noticeNumber(BuildContext context, String title, int initial, int max) async {
  final input = await askText(context, title, initial: '$initial', action: tr('Apply'),
      allow: RegExp(r'^[0-9]+$'), note: tr('Enter a whole number from 1 to {max}.', {'max': max}));
  if (input == null || !context.mounted) return null;
  final value = int.tryParse(input);
  if (value != null && value >= 1 && value <= max) return value;
  say(context, tr('Enter a whole number from 1 to {max}.', {'max': max}));
  return null;
}

import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/i18n.dart';
import '../core/live.dart';
import '../ui/chart.dart';
import '../ui/common.dart';
import '../ui/details.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/nav.dart';
import '../ui/readings.dart';
import '../ui/words.dart';
import 'notices.dart';

/// "82% · On battery" for places that only point at the page.
String batteryLine(Live live) => [
      if (live.machine?['battery']?['percent'] case final num percent) '${percent.round()}%',
      switch (live.machine?['on_mains']) { true => tr('Plugged in'), false => tr('On battery'), _ => null },
    ].nonNulls.join(' · ');

class BatteryScreen extends StatelessWidget {
  const BatteryScreen(this.live, {super.key});

  final Live live;

  @override
  Widget build(BuildContext context) {
    final big = wide(context);
    final page = Load<Json>(
        api: live.api,
        ask: false,
        every: const Duration(seconds: 15),
        from: (ask) => live.api.get('/battery', ask: ask),
        builder: (context, data, reload) {
          final battery = data['battery'] as Json?;
          if (battery == null) return Note(tr('This machine reports no battery.'), icon: Ico.battery);
          final cuts = (data['outages'] as List).cast<Json>();
          final health = [for (final h in (data['health'] as List).cast<Json>()) if (h['health'] != null) h];
          final open = cuts.where((c) => c['ended'] == null).firstOrNull;
          final shutdown = data['shutdown'] as Json;
          final first = [
            if (open != null) _Out(live, open, shutdown, reload),
            _Now(battery, data['on_mains'] as bool?),
            if (health.isNotEmpty) _Health(health),
          ];
          final second = [
            _Level(live),
            _Cuts(cuts, (data['months'] as List).cast<Json>()),
            // Windows has no safe shutdown.
            if (!live.windows) _Shutdown(live, shutdown, reload),
            Block(hue: Hue.rose, children: [
              Item(
                  icon: Ico.bell,
                  title: tr('Notifications and limits'),
                  detail: tr('Power cuts, low battery and what this device tells you'),
                  end: const Icn(Ico.next),
                  onTap: () => machineNotices(context, live.api.machine)),
            ]),
          ];
          final gap = Look.space(context, 14, 9);
          Widget column(List<Widget> parts) =>
              Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: gap, children: parts);
          return RefreshIndicator(
              onRefresh: reload,
              child: SingleChildScrollView(
                  physics: const AlwaysScrollableScrollPhysics(),
                  padding: EdgeInsets.fromLTRB(big ? 0 : 20, 0, big ? 0 : 20, big ? 20 : 112),
                  child: big
                      ? Row(crossAxisAlignment: CrossAxisAlignment.start, spacing: 16, children: [
                          Expanded(flex: 5, child: column(first)),
                          Expanded(flex: 7, child: column(second)),
                        ])
                      : column([...first, ...second])));
        });
    return Screen(title: tr('Battery'), detail: live.api.machine.name, onBack: big ? null : NavScope.read(context).back, body: page);
  }
}

/// A cut that goes on now, and the shutdown it may lead to.
class _Out extends StatelessWidget {
  const _Out(this.live, this.cut, this.shutdown, this.reload);

  final Live live;
  final Json cut, shutdown;
  final Future<void> Function() reload;

  @override
  Widget build(BuildContext context) {
    final at = shutdown['at'] as num?;
    return Block(edge: Tint.edge, children: [
      Item(
          icon: Ico.warning,
          title: tr('Power cut since {time}', {'time': noticeTime(cut['began'] as num)}),
          detail: at == null ? null : tr('The machine shuts down at {time}', {'time': clock(fromSeconds(at))}),
          lines: 2),
      if (at != null && live.api.can('control')) ...[
        const SizedBox(height: 4),
        Act(tr('Keep it running'),
            primary: true,
            onTap: () => attempt(context, () async {
                  await live.api.call('POST', '/battery/shutdown/cancel');
                  await reload();
                })),
      ],
    ]);
  }
}

class _Now extends StatelessWidget {
  const _Now(this.battery, this.mains);

  final Json battery;
  final bool? mains;

  @override
  Widget build(BuildContext context) {
    num? n(String key) => battery[key] as num?;
    final state = switch (battery['state']) {
      'charging' => tr('Charging'),
      'full' => tr('Fully charged'),
      'discharging' => tr('On battery'),
      'idle' => mains == true ? tr('Plugged in, not charging') : tr('Idle'),
      _ => mains == true ? tr('Plugged in') : mains == false ? tr('On battery') : null,
    };
    String wh(num value) => '${decimal(value, 1)} Wh';
    // A machine that does not report a value gets no row for it.
    final facts = [
      if (n('seconds_left') case final v?) (tr('Time left'), tr('about {duration}', {'duration': lasted(v ~/ 60 * 60)})),
      if (n('seconds_to_full') case final v?) (tr('Full in'), tr('about {duration}', {'duration': lasted(v ~/ 60 * 60)})),
      if (n('watts') case final v? when v > 0) (battery['state'] == 'charging' ? tr('Charging power') : tr('Power draw'), '${decimal(v, 1)} W'),
      if (n('health') case final v?) (tr('Battery health'), '${v.round()}%'),
      if (n('full_wh') case final v?)
        (tr('Holds now'), n('design_wh') == null ? wh(v) : tr('{now} of {design}', {'now': wh(v), 'design': wh(n('design_wh')!)})),
      if (n('cycles') case final v?) (tr('Charge cycles'), '$v'),
      if (n('volts') case final v?) (tr('Voltage'), '${decimal(v, 1)} V'),
      if (n('celsius') case final v?) (tr('Temperature'), '${v.round()}°C'),
    ];
    final percent = n('percent')?.toDouble(), form = detailOf(context, Detail.overviewReadings);
    // The page has a chart of the past below, and one number needs no second one.
    final shape = form == Kind.trace || form == Kind.numbers ? Kind.bars : form;
    final low = percent != null && percent <= 20 && mains != true;
    return Block(children: [
      Padding(
          padding: const EdgeInsets.all(8),
          child: Gauge((name: tr('Battery'), icon: Ico.battery, hue: low ? Hue.rose : Hue.cyan, value: percent, unit: '%', detail: state), shape,
              size: 148, figure: 54)),
      const SizedBox(height: 6),
      for (final (name, value) in facts) ...[
        const Rule(),
        Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
            child: Row(children: [
              Expanded(flex: 4, child: Text(name, style: small.copyWith(fontSize: 14))),
              const SizedBox(width: 10),
              Expanded(flex: 5, child: Text(value, textAlign: TextAlign.end, style: strong)),
            ])),
      ],
    ]);
  }
}

class _Health extends StatelessWidget {
  const _Health(this.days);

  final List<Json> days;

  @override
  Widget build(BuildContext context) {
    final sorted = [...days]..sort((a, b) => (a['day'] as String).compareTo(b['day'] as String));
    final now = (sorted.last['health'] as num).toDouble(), then = (sorted.first['health'] as num).toDouble();
    final since = DateTime.parse(sorted.first['day'] as String);
    return Block(title: tr('Wear over time'), children: [
      if (sorted.length > 2) ...[
        SizedBox(height: 90, child: Trace([for (final d in sorted) (d['health'] as num).toDouble()], hue: Hue.cyan, top: 100)),
        const SizedBox(height: 8),
      ],
      Padding(
          padding: const EdgeInsets.symmetric(horizontal: 3),
          child: Text(
              sorted.length > 2
                  ? tr('{then}% on {date}, {now}% now. 100% is a new battery.',
                      {'then': decimal(then, 1, trimZero: true), 'date': when(since, daily: true), 'now': decimal(now, 1, trimZero: true)})
                  : tr('{now}% of a new battery. The chart starts after three days.', {'now': decimal(now, 1, trimZero: true)}),
              style: small)),
    ]);
  }
}

class _Level extends StatefulWidget {
  const _Level(this.live);

  final Live live;

  @override
  State<_Level> createState() => _LevelState();
}

class _LevelState extends State<_Level> {
  var _range = 0;

  @override
  Widget build(BuildContext context) {
    final ranges = [(tr('24 hours'), 1), (tr('7 days'), 7), (tr('30 days'), 30), (tr('1 year'), 365)];
    final days = ranges[_range].$2;
    return Block(title: tr('Battery level'), children: [
      Segments([for (final r in ranges) r.$1], index: _range, onChange: (i) => setState(() => _range = i)),
      const SizedBox(height: 10),
      SizedBox(
          height: 230,
          child: Load<Json>(
              key: ValueKey(days),
              api: widget.live.api,
              ask: false,
              every: const Duration(minutes: 2),
              from: (ask) {
                final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
                return widget.live.api.get('/machine/history',
                    query: {'from': '${now - days * 86400}', 'to': '$now', 'points': '200'}, ask: ask);
              },
              builder: (context, data, _) => HistoryChart(History.battery(data)))),
    ]);
  }
}

class _Cuts extends StatefulWidget {
  const _Cuts(this.cuts, this.months);

  /// The newest cut comes first, the newest month last.
  final List<Json> cuts, months;

  @override
  State<_Cuts> createState() => _CutsState();
}

class _CutsState extends State<_Cuts> {
  var _all = false;

  @override
  Widget build(BuildContext context) {
    final cuts = widget.cuts, months = [for (final m in widget.months.reversed) if ((m['count'] as num) > 0) m];
    String percent(Object? value) => value is num ? '${value.round()}%' : '–';
    Widget row(Json cut) {
      final began = cut['began'] as num, ended = cut['ended'] as num?;
      final exact = cut['began_exact'] == true && (ended == null || cut['ended_exact'] == true);
      final long = lasted((ended ?? DateTime.now().millisecondsSinceEpoch / 1000) - began);
      return Item(
          icon: Ico.power,
          hue: ended == null ? Hue.rose : null,
          title: ended == null
              ? tr('{time} · still going on', {'time': noticeTime(began)})
              : tr('{time} · {duration}', {'time': noticeTime(began), 'duration': exact ? long : tr('at most {duration}', {'duration': long})}),
          detail: [
            tr('Battery {from} to {to}', {'from': percent(cut['start_percent']), 'to': percent(cut['end_percent'])}),
            if (cut['machine_off'] == true) tr('the machine was off for part of it') else if (!exact) tr('times are not exact'),
          ].join(' · '),
          lines: 2);
    }

    return Block(hue: Hue.orange, title: tr('Power cuts'), children: [
      if (cuts.isEmpty)
        Padding(
            padding: const EdgeInsets.fromLTRB(3, 0, 3, 6),
            child: Text(tr('None recorded yet.'), style: small))
      else ...[
        for (final m in months.take(3))
          Padding(
              padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 4),
              child: Row(children: [
                SizedBox(width: 76, child: Text(_month(m['month'] as String), style: strong)),
                Expanded(
                    child: Text(
                        tr('{count}, {total} in all, longest {longest}', {
                          'count': trn((m['count'] as num).toInt(), '{n} cut', '{n} cuts'),
                          'total': lasted(m['seconds'] as num),
                          'longest': lasted(m['longest'] as num),
                        }),
                        style: small)),
              ])),
        const SizedBox(height: 6),
        ...ruled([for (final cut in _all ? cuts : cuts.take(5)) row(cut)]),
        if (!_all && cuts.length > 5) ...[
          const SizedBox(height: 8),
          Act(tr('Show all'), height: 44, onTap: () => setState(() => _all = true)),
        ],
      ],
    ]);
  }

  /// "2026-12" as the language writes it.
  String _month(String value) => switch (language) {
        'zh' || 'ja' => value.replaceFirst('-', '/'),
        'de' || 'ru' => value.split('-').reversed.join('.'),
        _ => value.split('-').reversed.join('/'),
      };
}

class _Shutdown extends StatelessWidget {
  const _Shutdown(this.live, this.settings, this.reload);

  final Live live;
  final Json settings;
  final Future<void> Function() reload;

  @override
  Widget build(BuildContext context) {
    final on = settings['enabled'] == true, percent = settings['percent'] as num, delay = settings['delay'] as num;
    final ready = settings['available'] == true, edit = live.api.can('control');
    Future<void> save(Json change) => attempt(context, () async {
          await live.api.call('PUT', '/battery/shutdown', body: {'enabled': on, 'percent': percent, 'delay': delay, ...change});
          await reload();
        });
    Widget pick(String title, List<num> choices, num now, String Function(num) name, String key) {
      final all = {...choices, now}.toList()..sort();
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Padding(padding: const EdgeInsets.fromLTRB(3, 10, 3, 6), child: Text(title, style: small)),
        Segments([for (final c in all) name(c)], index: all.indexOf(now), onChange: (i) => edit ? save({key: all[i]}) : null),
      ]);
    }

    return Block(hue: Hue.slate, children: [
      SwitchItem(
          icon: Ico.power,
          title: tr('Shut down safely'),
          detail: ready || on
              ? tr('During a power cut, before the battery is empty')
              : tr('This machine does not let PitoCORE shut it down yet. The setup guide says how to allow it.'),
          on: on,
          onChange: !edit || (!ready && !on)
              ? null
              : (next) async {
                  if (next &&
                      !await confirm(
                          context,
                          tr('Shut down safely'),
                          tr('At {percent}% on battery the machine warns you and then shuts down with everything on it. It may need its power button to start again.',
                              {'percent': percent}),
                          tr('Turn on'))) {
                    return;
                  }
                  await save({'enabled': next});
                }),
      if (on) ...[
        pick(tr('When the battery is down to'), const [10, 15, 20, 30], percent, (v) => '$v%', 'percent'),
        pick(tr('Time to cancel'), const [60, 120, 300, 600], delay, took, 'delay'),
      ],
    ]);
  }
}

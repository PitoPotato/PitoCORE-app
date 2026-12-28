import 'package:material_ui/material_ui.dart';

import '../core/app_state.dart';
import '../core/i18n.dart';
import '../core/api.dart';
import '../core/live.dart';
import '../ui/agent.dart';
import '../ui/chart.dart';
import '../ui/common.dart';
import '../ui/details.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/layouts.dart';
import '../ui/nav.dart';
import '../ui/readings.dart';
import '../ui/words.dart';
import 'ai.dart';
import 'battery.dart';
import 'machines.dart';
import 'services.dart';
import 'terminal.dart';
import 'notices.dart';

class HomeScreen extends StatelessWidget {
  const HomeScreen(this.live, {super.key});

  final Live live;

  @override
  Widget build(BuildContext context) {
    if (NavScope.of(context).history) return HistoryScreen(live);
    return wide(context) ? _Wide(live) : _Phone(live);
  }
}

String uptime(Live live) {
  if (live.problem != null) return '${live.problem}';
  final seconds = live.machine?['uptime_seconds'] as num?;
  return seconds == null
      ? tr('Connecting…')
      : live.core == null
          ? tr('Up for {duration}, older PitoCORE', {'duration': span(seconds)})
          : tr('Up for {duration}', {'duration': span(seconds)});
}

class WaitingCard extends StatelessWidget {
  const WaitingCard(this.live, {super.key});

  final Live live;

  @override
  Widget build(BuildContext context) {
    final first = live.firstWaiting;
    final more = live.waitingCount - 1;
    final question = first['kind'] == 'question' || first['state'] == 'waiting_answer';
    return Block(hue: Hue.fuchsia, edge: Tint.edge, children: [
      Item(
          icon: Ico.spark,
          lit: true,
          beat: true,
          title: tr('{agent} is waiting for you', {'agent': agentName(first['agent'])}),
          detail: first['state'] == 'waiting' ? tr('Waiting for you') : more == 0
              ? (question ? tr('Has a question') : tr('Requests permission'))
              : tr('{request}, {more}', {'request': question ? tr('Has a question') : tr('Requests permission'), 'more': trn(more, 'and {n} more item', 'and {n} more items')})),
      const SizedBox(height: 6),
      Act(tr('Review and respond'), primary: true, onTap: () => _review(context, live)),
    ]);
  }
}

class _Phone extends StatelessWidget {
  const _Phone(this.live);

  final Live live;

  @override
  Widget build(BuildContext context) {
    final nav = NavScope.read(context), layout = layoutOf(context, Part.overview);
    final prefs = Scope.of(context).prefs, sections = sectionsOf(live), form = Detail.overviewReadings.of(prefs);
    void history() => nav.go(() => nav.history = true);
    final now = Opacity(
        opacity: live.problem == null ? 1 : .5,
        child: switch (layout) {
          Layout.tiles => _Tiles(live, form, days: 1),
          Layout.charts => Block(children: [
              Gauges(live, form, gap: 10, one: (r, points) => Gauge(r, form, size: 66, figure: 26, points: points)),
              const SizedBox(height: 12),
              Tap(onTap: history, label: tr('View details'), tip: false, radius: 14, child: SizedBox(height: 210, child: HistoryLoad(live, days: 1, small: true))),
              const SizedBox(height: 8),
              const Legend(),
            ]),
          _ => Block(children: [
              Padding(
                  padding: const EdgeInsets.all(6),
                  child: Gauges(live, form, pairs: true, gap: 18, one: (r, points) => Gauge(r, form, size: 112, figure: 46, points: points))),
            ]),
        });
    return Screen(
        title: tr('Overview'),
        detail: uptime(live),
        onRefresh: live.refresh,
        children: [
          now,
          NoticeSummary(live),
          if (live.problem?.code == 'offline') WakeButton(live),
          if (live.core?.has('remote_screen') == true) RemoteScreenButton(live),
          if (sections.contains(Section.ai) && live.waitingCount > 0) WaitingCard(live),
          if (layout != Layout.charts)
            Block(title: tr('Past 30 days'), end: _More(tr('View details'), history), children: [
              SizedBox(height: 130, child: HistoryLoad(live, days: 30, small: true, only: layout == Layout.numbers)),
              if (layout != Layout.numbers) ...[const SizedBox(height: 8), const Legend()],
            ]),
          if (Detail.overviewDocker.shown(prefs) && sections.contains(Section.docker) && live.containers.isNotEmpty)
            Block(hue: Hue.cyan, title: tr('Docker'), children: [
              if (Detail.overviewDocker.of(prefs) == Kind.marks)
                ServiceGrid(live, live.containers, limit: 4, onPick: (s) => _container(nav, s))
              else
                _DockerRows(live, limit: 6),
            ]),
          if (sections.contains(Section.battery))
            Block(hue: Hue.cyan, children: [
              Item(
                  icon: Ico.battery,
                  title: tr('Battery'),
                  detail: batteryLine(live),
                  end: const Icn(Ico.next),
                  onTap: () => nav.open(Section.battery)),
            ]),
          Block(hue: Hue.indigo, children: [
            Item(
                icon: Section.system.icon,
                title: tr('System'),
                detail: live.windows ? tr('Processes and logs') : tr('System services, processes, ports and logs'),
                end: const Icn(Ico.next),
                onTap: () => nav.open(Section.system)),
          ]),
        ]);
  }
}

Future<void> _container(Nav nav, Json service) => nav.go(() {
      nav.section = Section.docker;
      nav.service = service['id'] as String;
    });

/// A pane for each reading, with its past where the form shows it. A phone puts them in pairs.
class _Tiles extends StatelessWidget {
  const _Tiles(this.live, this.form, {required this.days, this.figure = 44});

  final Live live;
  final Kind form;
  final int days;
  final double figure;

  @override
  Widget build(BuildContext context) {
    final big = wide(context), gap = big ? 14.0 : 12.0;
    return Past(live, days: days, builder: (context, past) {
      final tiles = [
        for (final (i, r) in readingsOf(live).indexed)
          Expanded(
              child: Block(hue: r.hue, children: [
            Padding(
                padding: const EdgeInsets.symmetric(horizontal: 3),
                child: Gauge(r, form,
                    icon: true,
                    size: big ? 112 : 104,
                    figure: big ? figure : 38,
                    points: past?.series[i].points,
                    note: past?.series[i].peak == null
                        ? null
                        : tr('Peak {value}{unit}', {'value': past!.series[i].peak!.round(), 'unit': r.unit}))),
          ])),
      ];
      return Column(mainAxisSize: MainAxisSize.min, spacing: gap, children: [
        for (var i = 0; i < 4; i += big ? 4 : 2)
          IntrinsicHeight(
              child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: gap, children: tiles.sublist(i, i + (big ? 4 : 2)))),
      ]);
    });
  }
}

/// The containers of the machine with the memory each one uses.
class _DockerRows extends StatelessWidget {
  const _DockerRows(this.live, {this.limit});

  final Live live;
  final int? limit;

  @override
  Widget build(BuildContext context) {
    final nav = NavScope.read(context);
    return Quietly(live.api, [if (live.core?.has('docker') == true) '/docker/stats'], builder: (context, answers) {
      final stats = (answers.firstOrNull?['stats'] as List? ?? const []).cast<Json>();
      return ServiceRows(live.containers,
          memory: {for (final s in stats) s['id']: s['memory'] as num? ?? 0},
          look: switch (detailOf(context, Detail.overviewDocker)) {
            Kind.marks => ServiceLook.marks,
            Kind.bars => ServiceLook.bars,
            _ => ServiceLook.dots,
          },
          limit: limit,
          onPick: (s) => _container(nav, s));
    });
  }
}

class _More extends StatelessWidget {
  const _More(this.text, this.onTap);

  final String text;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Tap(
      onTap: onTap,
      child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
          child: Row(children: [
            Text(text, style: strong.copyWith(color: Look.hueOf(context).light)),
            const SizedBox(width: 4),
            Icn(Ico.next, size: 16, color: Look.hueOf(context).light),
          ])));
}

List<(String, int)> get _ranges => [(tr('24 hours'), 1), (tr('7 days'), 7), (tr('30 days'), 30), (tr('1 year'), 365)];

class HistoryLoad extends StatelessWidget {
  const HistoryLoad(this.live, {super.key, required this.days, this.small = false, this.table = false, this.only = false});

  final Live live;
  final int days;
  final bool small;
  final bool table;

  /// Only the CPU, on a calm page.
  final bool only;

  @override
  Widget build(BuildContext context) => Load<Json>(
      key: ValueKey((live.api.machine.id, days, only)),
      api: live.api,
      ask: false,
      every: const Duration(minutes: 2),
      from: (ask) {
        final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        return live.api.get('/machine/history',
            query: {'from': '${now - days * 86400}', 'to': '$now', 'points': small ? '90' : '200'}, ask: ask);
      },
      builder: (context, data, reload) {
        final history = History(data, disk: live.readings?.disk?['device'] as String?);
        if (only) history.series.removeRange(1, history.series.length);
        final chart = HistoryChart(history, small: small);
        if (!table) return chart;
        return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Block(children: [
            SizedBox(height: 290, child: chart),
            const SizedBox(height: 6),
            Text(tr('Vertical axis: % for CPU, RAM and disk, °C for temperature'), textAlign: TextAlign.center, style: TextStyle(fontSize: 12.5, color: Tint.muted)),
          ]),
          const SizedBox(height: 14),
          Block(children: [_Table(history, live)]),
        ]);
      });
}

class _Table extends StatelessWidget {
  const _Table(this.history, this.live);

  final History history;
  final Live live;

  @override
  Widget build(BuildContext context) {
    final now = live.readings;
    final current = [now?.cpu, now?.ram, now?.diskPercent, now?.temperature];
    TableRow row(List<Widget> cells, {bool first = false}) => TableRow(
        decoration: first ? null : const BoxDecoration(border: Border(top: BorderSide(color: Tint.line))),
        children: [
          for (final cell in cells) Padding(padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 3), child: cell)
        ]);
    Text number(double? value, String unit) =>
        Text(value == null ? '–' : '${value.round()}$unit', textAlign: TextAlign.end, style: strong);
    return Table(
        columnWidths: const {0: FlexColumnWidth(1.5), 1: FlexColumnWidth(), 2: FlexColumnWidth(1.2), 3: FlexColumnWidth(1.1)},
        defaultVerticalAlignment: TableCellVerticalAlignment.middle,
        children: [
          row(first: true, [
            Text(tr('Metric'), style: small),
            Text(tr('Avg.'), textAlign: TextAlign.end, style: small),
            Text(tr('Peak'), textAlign: TextAlign.end, style: small),
            Text(tr('Now'), textAlign: TextAlign.end, style: small),
          ]),
          for (final (i, s) in history.series.indexed)
            row([
              Row(children: [Dot(s.color), const SizedBox(width: 8), Flexible(child: Text(s.name, style: strong))]),
              number(s.mean, s.unit),
              number(s.peak, s.unit),
              number(current[i], s.unit),
            ]),
        ]);
  }
}

class HistoryScreen extends StatefulWidget {
  const HistoryScreen(this.live, {super.key});

  final Live live;

  @override
  State<HistoryScreen> createState() => _HistoryScreenState();
}

class _HistoryScreenState extends State<HistoryScreen> {
  var _range = 0;

  @override
  Widget build(BuildContext context) {
    final nav = NavScope.read(context);
    final ranges = _ranges;
    final now = DateTime.now(), days = ranges[_range].$2;
    return Screen(
        title: tr('Monitoring'),
        detail: tr('{machine}, {start} to {end}', {'machine': widget.live.api.machine.name, 'start': dayMonth(now.subtract(Duration(days: days))), 'end': dayMonth(now)}),
        onBack: nav.back,
        children: [
          Segments([for (final r in ranges) r.$1], index: _range, onChange: (i) => setState(() => _range = i)),
          HistoryLoad(widget.live, days: days, table: true),
        ]);
  }
}

class _Wide extends StatefulWidget {
  const _Wide(this.live);

  final Live live;

  @override
  State<_Wide> createState() => _WideState();
}

class _WideState extends State<_Wide> {
  var _range = 2;

  Live get _live => widget.live;

  Widget get _pick => SizedBox(
      width: 360,
      child: Segments([for (final r in _ranges) r.$1], index: _range, onChange: (i) => setState(() => _range = i)));

  Widget get _refresh => Round(Ico.restart, size: 44, label: tr('Refresh'), onTap: _live.refresh);

  Widget get _head => ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 54),
      child: Row(children: [
        Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(_live.api.machine.name,
              maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w600, height: 1.25)),
          Text(_os, maxLines: 1, overflow: TextOverflow.ellipsis, style: small),
        ])),
        const SizedBox(width: 12),
        _pick,
        const SizedBox(width: 10),
        _refresh,
      ]));

  String get _os => [if (_live.machine?['os'] != null && _live.problem == null) '${_live.machine!['os']}', uptime(_live)].join(' · ');

  Kind get _form => detailOf(context, Detail.overviewReadings);
  bool get _docker => sectionsOf(_live).contains(Section.docker) && Detail.overviewDocker.shown(Scope.of(context).prefs);
  bool get _asked => sectionsOf(_live).contains(Section.ai) && _live.waitingCount > 0;

  Widget _containers() => Panel(
      hue: Hue.cyan,
      title: tr('Docker'),
      detail: tr('{running} running, {stopped} stopped',
          {'running': _live.containers.where(isUp).length, 'stopped': _live.containers.where((c) => !isUp(c)).length}),
      end: Act(tr('All'), height: 44, onTap: () => NavScope.read(context).open(Section.docker)),
      child: SingleChildScrollView(child: _DockerRows(_live)));

  Widget _sessions() => Panel(
      hue: Hue.violet,
      title: tr('Terminal'),
      end: Round(Ico.plus, size: 44, label: tr('New terminal'), onTap: () => newSession(context, _live)),
      child: Gate(
          api: _live.api,
          permission: 'terminal',
          ask: false,
          builder: (context) => _live.sessions.isEmpty
              ? Note(tr('No sessions yet.'), icon: Ico.terminal)
              : ListView(padding: EdgeInsets.zero, children: sessionItems(context, _live, _live.sessions))));

  Widget _preview() {
    final nav = NavScope.read(context), session = newest(_live);
    // Below this height only the frame of the preview would show.
    return LayoutBuilder(
        builder: (context, box) => box.maxHeight < 130
            ? const SizedBox.shrink()
            : Panel(
                hue: Hue.violet,
                dark: true,
                title: session == null ? tr('Terminal') : tr('Terminal, {name}', {'name': session['name']}),
                end: Act(tr('Expand'),
                    height: 44,
                    onTap: () => nav.go(() {
                          nav.section = Section.terminal;
                          nav.session = session?['id'] as String?;
                        })),
                child: Gate(
                    api: _live.api,
                    permission: 'terminal',
                    ask: false,
                    builder: (context) => session == null
                        ? Note(tr('No sessions yet.'),
                            icon: Ico.terminal, action: tr('New terminal'), onTap: () => newSession(context, _live))
                        : SessionTerm(_live, session['id'] as String, key: ValueKey(session['id'])))));
  }

  @override
  Widget build(BuildContext context) {
    final layout = layoutOf(context, Part.overview), days = _ranges[_range].$2;
    return LayoutBuilder(builder: (context, box) {
      // A low window scrolls instead of squeezing the lower half.
      final least = MediaQuery.textScalerOf(context).scale(layout == Layout.numbers ? 780 : 700), height = box.maxHeight < least ? least : box.maxHeight;
      return SingleChildScrollView(
          child: SizedBox(
              height: height,
              child: switch (layout) {
                Layout.tiles => _tiles(days),
                Layout.charts => _charts(days),
                Layout.numbers => _numbers(days),
                _ => _orbs(days, height),
              }));
    });
  }

  Widget _faded(Widget child) => Opacity(opacity: _live.problem == null ? 1 : .5, child: child);

  Widget _orbs(int days, double height) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      SizedBox(
          height: (height * .55).clamp(400.0, 520.0),
          child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Expanded(
                flex: 4,
                child: Panel(
                    title: _live.api.machine.name,
                    detail: _os,
                    end: _refresh,
                    child: LayoutBuilder(builder: (context, box) {
                      final size = ((box.maxHeight - 118) / 2).clamp(80.0, 132.0);
                      return _faded(SingleChildScrollView(
                          child: ConstrainedBox(
                              constraints: BoxConstraints(minHeight: box.maxHeight),
                              child: Center(
                                  child: Gauges(_live, _form,
                                      pairs: true,
                                      days: days,
                                      gap: 20,
                                      one: (r, points) => Gauge(r, _form, size: size, figure: 38, points: points))))));
                    }))),
            const SizedBox(width: 16),
            Expanded(flex: 7, child: Panel(title: tr('Long-term monitoring'), end: _pick, child: HistoryLoad(_live, days: days))),
          ])),
      const SizedBox(height: 16),
      Expanded(
          child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (_docker) ...[Expanded(flex: 6, child: _containers()), const SizedBox(width: 16)],
        Expanded(flex: 5, child: _beside(_sessions())),
      ])),
    ]);

  /// What waits for the person and what the machine reports, above [below].
  Widget _beside(Widget below) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Block(hue: _asked ? Hue.fuchsia : Hue.slate, edge: _asked ? Tint.edge : null, children: [
          if (_asked)
            Item(
                icon: Ico.spark,
                lit: true,
                beat: true,
                title: tr('{agent} is waiting for you', {'agent': agentName(_live.firstWaiting['agent'])}),
                end: Act(tr('Answer'), primary: true, height: 44, onTap: () => _review(context, _live)),
                onTap: () => _review(context, _live)),
          NoticeSummary(_live),
        ]),
        const SizedBox(height: 14),
        Expanded(child: below),
      ]);

  Widget _tiles(int days) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        _head,
        const SizedBox(height: 14),
        _faded(_Tiles(_live, _form, days: days)),
        const SizedBox(height: 16),
        Expanded(
            child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          if (_docker) ...[Expanded(flex: 4, child: _containers()), const SizedBox(width: 16)],
          Expanded(flex: 7, child: _beside(_preview())),
        ])),
      ]);

  Widget _charts(int days) {
    final agents = sectionsOf(_live).contains(Section.ai);
    // A small window has no room for the terminal in a pane of its own.
    final three = MediaQuery.sizeOf(context).width >= 1100 * MediaQuery.textScalerOf(context).scale(1);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      _head,
      const SizedBox(height: 12),
      _faded(Gauges(_live, _form,
          days: days, gap: 24, one: (r, points) => Gauge(r, _form, size: 88, figure: 34, dot: true, points: points))),
      const SizedBox(height: 8),
      Expanded(flex: 5, child: HistoryLoad(_live, days: days)),
      const SizedBox(height: 14),
      Expanded(
          flex: 6,
          child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 16, children: [
            if (_docker) Expanded(child: _containers()),
            Expanded(
                child: Panel(
                    hue: Hue.fuchsia,
                    title: agents ? tr('AI') : tr('Alerts'),
                    child: ListView(padding: EdgeInsets.zero, children: [
                      if (_asked) ...[
                        Act(tr('Review and respond'), primary: true, height: 44, onTap: () => _review(context, _live)),
                        const SizedBox(height: 8),
                      ],
                      ...agentItems(context, [_live]),
                      if (!three) ...sessionItems(context, _live, _live.sessions),
                      NoticeSummary(_live),
                    ]))),
            if (three) Expanded(child: _sessions()),
          ])),
    ]);
  }

  Widget _numbers(int days) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        _head,
        const SizedBox(height: 14),
        _faded(_Tiles(_live, _form, days: days, figure: 54)),
        const SizedBox(height: 14),
        Expanded(flex: 4, child: Glass(pane: true, radius: 26, padding: const EdgeInsets.all(14), child: HistoryLoad(_live, days: days, only: true))),
        const SizedBox(height: 16),
        Expanded(
            flex: 7,
            child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              if (_docker) ...[Expanded(child: _containers()), const SizedBox(width: 16)],
              Expanded(child: _beside(_sessions())),
            ])),
      ]);
}

void _review(BuildContext context, Live live) {
  final nav = NavScope.read(context), first = live.firstWaiting;
  nav.go(() {
    nav.section = Section.ai;
    nav.thread = first['state'] == 'waiting' ? first['id'] as String : null;
    nav.drafting = false;
    nav.agent = null;
  });
}

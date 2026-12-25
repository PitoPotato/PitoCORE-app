import 'package:material_ui/material_ui.dart';

import '../core/i18n.dart';
import '../core/api.dart';
import '../core/live.dart';
import '../ui/chart.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/nav.dart';
import '../ui/words.dart';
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

class Levels extends StatelessWidget {
  const Levels(this.live, {super.key, this.height = 150, this.details = false});

  final Live live;
  final double height;
  final bool details;

  @override
  Widget build(BuildContext context) {
    final now = live.readings;
    final ram = live.machine?['ram'] as Json?;
    String? pair(Json? m) {
      if (!details || m?['used'] == null) return null;
      final used = size(m!['used'] as num), total = size(m['total'] as num);
      // "298 / 480 GB" when both share a unit.
      return '${used.split(' ').last == total.split(' ').last ? used.split(' ').first : used} / $total';
    }
    return Opacity(
        opacity: live.problem == null ? 1 : .5,
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          for (final (i, level) in [
            Level(name: tr('CPU'), color: Tint.cpu, hue: Hue.orange, value: now?.cpu, height: height),
            Level(name: tr('RAM'), color: Tint.ram, hue: Hue.blue, value: now?.ram, height: height, detail: pair(ram)),
            Level(name: tr('Disk'), color: Tint.disk, hue: Hue.teal, value: now?.diskPercent, height: height, detail: pair(now?.disk)),
            Level(name: tr('Temp.'), color: Tint.heat, hue: Hue.rose, value: now?.temperature, unit: '°', height: height),
          ].indexed) ...[if (i > 0) const SizedBox(width: 12), Expanded(child: level)],
        ]));
  }
}

class WaitingCard extends StatelessWidget {
  const WaitingCard(this.live, {super.key});

  final Live live;

  @override
  Widget build(BuildContext context) {
    final nav = NavScope.read(context);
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
      Act(tr('Review and respond'), primary: true, onTap: () => nav.go(() {
        nav.section = Section.ai;
        nav.thread = first['state'] == 'waiting' ? first['id'] as String : null;
        nav.drafting = false;
        nav.agent = null;
      })),
    ]);
  }
}

class _Phone extends StatelessWidget {
  const _Phone(this.live);

  final Live live;

  @override
  Widget build(BuildContext context) {
    final nav = NavScope.read(context);
    final sections = sectionsOf(live);
    return Screen(
        title: tr('Overview'),
        detail: uptime(live),
        onRefresh: live.refresh,
        children: [
          Levels(live),
          NoticeSummary(live),
          if (live.problem?.code == 'offline') WakeButton(live),
          if (live.core?.has('remote_screen') == true) RemoteScreenButton(live),
          if (sections.contains(Section.ai) && live.waitingCount > 0) WaitingCard(live),
          Block(
              title: tr('Past 30 days'),
              end: _More(tr('View details'), () => nav.go(() => nav.history = true)),
              children: [SizedBox(height: 130, child: HistoryLoad(live, days: 30, small: true)), const SizedBox(height: 8), const Legend()]),
          if (sections.contains(Section.docker) && live.containers.isNotEmpty)
            Block(hue: Hue.cyan, children: [
              Padding(padding: EdgeInsetsDirectional.fromSTEB(3, 0, 3, 8), child: Text(tr('Docker'), style: heading)),
              ServiceGrid(live, live.containers, limit: 4, onPick: (s) => nav.go(() {
                    nav.section = Section.docker;
                    nav.service = s['id'] as String;
                  })),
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
  const HistoryLoad(this.live, {super.key, required this.days, this.small = false, this.table = false});

  final Live live;
  final int days;
  final bool small;
  final bool table;

  @override
  Widget build(BuildContext context) => Load<Json>(
      key: ValueKey((live.api.machine.id, days)),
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

  @override
  Widget build(BuildContext context) {
    final live = widget.live, nav = NavScope.read(context);
    final sections = sectionsOf(live);
    return LayoutBuilder(builder: (context, box) {
      final left = (box.maxWidth * .365).clamp(340.0, 460.0);
      final top = (box.maxHeight * .5).clamp(330.0, 460.0);
      final session = newest(live);
      return Column(children: [
        SizedBox(
            height: top,
            child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              SizedBox(
                  width: left,
                  child: Panel(
                      title: tr('Overview'),
                      detail: uptime(live),
                      end: Round(Ico.restart, size: 44, label: tr('Refresh'), onTap: live.refresh),
                      child: LayoutBuilder(
                          builder: (context, box) => SingleChildScrollView(
                              child: Column(children: [
                                Levels(live, height: (box.maxHeight - 82).clamp(90, 260), details: true),
                                NoticeSummary(live),
                              ]))))),
              const SizedBox(width: 16),
              Expanded(
                  child: Panel(
                      title: tr('Long-term monitoring'),
                      end: SizedBox(
                          width: 360,
                          child: Segments([for (final r in _ranges) r.$1],
                              index: _range, onChange: (i) => setState(() => _range = i))),
                      child: HistoryLoad(live, days: _ranges[_range].$2))),
            ])),
        const SizedBox(height: 16),
        Expanded(
            child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          if (sections.contains(Section.docker)) ...[
            SizedBox(
                width: left,
                child: Panel(
                    hue: Hue.cyan,
                    title: tr('Docker'),
                    end: live.containers.length > 8
                        ? Act(tr('All'), height: 44, onTap: () => nav.open(Section.docker))
                        : null,
                    child: SingleChildScrollView(
                        child: ServiceGrid(live, live.containers, limit: 8, onPick: (s) => nav.go(() {
                              nav.section = Section.docker;
                              nav.service = s['id'] as String;
                            }))))),
            const SizedBox(width: 16),
          ],
          Expanded(
              child: Column(children: [
            if (sections.contains(Section.ai) && live.waitingCount > 0) ...[WaitingCard(live), const SizedBox(height: 16)],
            // Below this height only the frame of the preview would show.
            Expanded(
                child: LayoutBuilder(builder: (context, box) => box.maxHeight < 130 ? const SizedBox.shrink() : Panel(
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
                        api: live.api,
                        permission: 'terminal',
                        ask: false,
                        builder: (context) => session == null
                            ? Note(tr('No sessions yet.'),
                                icon: Ico.terminal, action: tr('New terminal'), onTap: () => newSession(context, live))
                            : SessionTerm(live, session['id'] as String, key: ValueKey(session['id']))))))
          ])),
        ])),
      ]);
    });
  }
}

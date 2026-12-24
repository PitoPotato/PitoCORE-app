import 'package:material_ui/material_ui.dart';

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

class HomeScreen extends StatelessWidget {
  const HomeScreen(this.live, {super.key});

  final Live live;

  @override
  Widget build(BuildContext context) {
    if (wide(context)) return _Wide(live);
    return NavScope.of(context).history ? HistoryScreen(live) : _Phone(live);
  }
}

String uptime(Live live) {
  if (live.problem != null) return '${live.problem}';
  final seconds = live.machine?['uptime_seconds'] as num?;
  return seconds == null
      ? 'Đang kết nối…'
      : 'Chạy ổn suốt ${span(seconds)}${live.core == null ? ', PitoCORE cũ' : ''}';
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
            Level(name: 'CPU', color: Tint.cpu, hue: Hue.orange, value: now?.cpu, height: height),
            Level(name: 'RAM', color: Tint.ram, hue: Hue.blue, value: now?.ram, height: height, detail: pair(ram)),
            Level(name: 'Ổ đĩa', color: Tint.disk, hue: Hue.teal, value: now?.diskPercent, height: height, detail: pair(now?.disk)),
            Level(name: 'Nhiệt', color: Tint.heat, hue: Hue.rose, value: now?.temperature, unit: '°', height: height),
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
    final first = live.notices.firstOrNull ?? live.waitingAgents.first;
    final more = live.waitingCount - 1;
    return Block(hue: Hue.fuchsia, edge: Tint.edge, children: [
      Item(
          icon: Ico.spark,
          lit: true,
          beat: true,
          title: '${agentName(first['agent'])} đang chờ bạn',
          detail: '${first['kind'] == 'question' || first['state'] == 'waiting_answer' ? 'Có câu hỏi cần trả lời' : 'Xin phép chạy một việc'}'
              '${more > 0 ? ', và $more việc khác' : ''}'),
      const SizedBox(height: 6),
      Act('Xem và trả lời', primary: true, onTap: () => nav.open(Section.ai)),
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
        title: 'Tổng quan',
        detail: uptime(live),
        onRefresh: live.refresh,
        children: [
          Levels(live),
          if (live.problem?.code == 'offline') WakeButton(live),
          if (live.core?.has('remote_screen') == true) RemoteScreenButton(live),
          if (sections.contains(Section.ai) && live.waitingCount > 0) WaitingCard(live),
          Block(
              title: '30 ngày qua',
              end: _More('Chi tiết', () => nav.go(() => nav.history = true)),
              children: [SizedBox(height: 130, child: HistoryLoad(live, days: 30, small: true)), const SizedBox(height: 8), const Legend()]),
          if (sections.contains(Section.docker) && live.containers.isNotEmpty)
            Block(hue: Hue.cyan, children: [
              const Padding(padding: EdgeInsets.fromLTRB(3, 0, 3, 8), child: Text('Docker', style: heading)),
              ServiceGrid(live, live.containers, limit: 4, onPick: (s) => nav.go(() {
                    nav.section = Section.docker;
                    nav.service = s['id'] as String;
                  })),
            ]),
          Block(hue: Hue.indigo, children: [
            Item(
                icon: Section.system.icon,
                title: 'Hệ thống',
                detail: live.windows ? 'Tiến trình, nhật ký' : 'Dịch vụ hệ thống, tiến trình, cổng, nhật ký',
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

const _ranges = [('24 giờ', 1), ('7 ngày', 7), ('30 ngày', 30), ('1 năm', 365)];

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
            const Text('Trục đứng: % với CPU, RAM, ổ đĩa và °C với nhiệt độ', textAlign: TextAlign.center, style: TextStyle(fontSize: 12.5, color: Tint.muted)),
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
        Text(value == null ? '–' : '${value.round()}$unit', textAlign: TextAlign.right, style: strong);
    return Table(
        columnWidths: const {0: FlexColumnWidth(1.5), 1: FlexColumnWidth(), 2: FlexColumnWidth(1.2), 3: FlexColumnWidth(1.1)},
        defaultVerticalAlignment: TableCellVerticalAlignment.middle,
        children: [
          row(first: true, const [
            Text('Thông số', style: small),
            Text('TB', textAlign: TextAlign.right, style: small),
            Text('Cao nhất', textAlign: TextAlign.right, style: small),
            Text('Lúc này', textAlign: TextAlign.right, style: small),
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
  var _range = 2;

  @override
  Widget build(BuildContext context) {
    final nav = NavScope.read(context);
    final now = DateTime.now(), days = _ranges[_range].$2;
    return Screen(
        title: 'Theo dõi',
        detail: '${widget.live.api.machine.name}, ${dayMonth(now.subtract(Duration(days: days)))} đến ${dayMonth(now)}',
        onBack: nav.back,
        children: [
          Segments([for (final r in _ranges) r.$1], index: _range, onChange: (i) => setState(() => _range = i)),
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
                      title: 'Tổng quan',
                      detail: uptime(live),
                      end: Round(Ico.restart, size: 44, label: 'Tải lại', onTap: live.refresh),
                      child: LayoutBuilder(
                          builder: (context, box) => SingleChildScrollView(
                              child: Levels(live, height: (box.maxHeight - 82).clamp(90, 260), details: true))))),
              const SizedBox(width: 16),
              Expanded(
                  child: Panel(
                      title: 'Theo dõi dài hạn',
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
                    title: 'Docker',
                    end: live.containers.length > 8
                        ? Act('Tất cả', height: 44, onTap: () => nav.open(Section.docker))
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
                    title: session == null ? 'Terminal' : 'Terminal, ${session['name']}',
                    end: Act('Mở lớn',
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
                            ? Note('Chưa có phiên nào.',
                                icon: Ico.terminal, action: 'Terminal mới', onTap: () => newSession(context, live))
                            : SessionTerm(live, session['id'] as String, key: ValueKey(session['id']))))))
          ])),
        ])),
      ]);
    });
  }
}

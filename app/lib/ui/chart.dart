import 'dart:math';

import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/i18n.dart';
import 'glass.dart';
import 'words.dart';

class Series {
  Series(this._name, this.color, this.unit, this.points, this.peaks);

  final String _name;
  String get name => switch (_name) {
      'CPU' => tr('CPU'),
      'RAM' => tr('RAM'),
      'Disk' => tr('Disk'),
      'Temp' => tr('Temp'),
      'Battery' => tr('Battery'),
      _ => _name,
    };
  final Color color;
  final String unit;

  /// Null where the server has no reading. Those places stay empty.
  final List<double?> points;
  final List<double?> peaks;

  double? get last => points.lastWhere((v) => v != null, orElse: () => null);
  double? get mean {
    final known = points.nonNulls;
    return known.isEmpty ? null : known.reduce((a, b) => a + b) / known.length;
  }

  double? get peak => peaks.nonNulls.fold(null, (a, b) => a == null || b > a ? b : a);
}

class History {
  History(Json data, {String? disk})
      : from = data['from'] as num,
        to = data['to'] as num,
        oldest = data['oldest'] as num? {
    final samples = (data['samples'] as List).cast<Json>();
    times = [for (final s in samples) s['ts'] as num];
    double? read(Object? metric, String field) => metric is Json ? (metric[field] as num?)?.toDouble() : null;
    // Without the root disk's name, the first one the samples mention is as good.
    disk = samples.any((s) => (s['disks'] as Json).containsKey(disk))
        ? disk
        : samples.map((s) => (s['disks'] as Json).keys.firstOrNull).nonNulls.firstOrNull;
    double? hottest(Json s, String field) {
      final values = (s['temperature'] as Json).values.map((m) => read(m, field)).nonNulls;
      return values.isEmpty ? null : values.reduce(max);
    }

    series = [
      Series(tr('CPU'), Tint.cpu, '%', [for (final s in samples) read(s['cpu'], 'avg')],
          [for (final s in samples) read(s['cpu'], 'max')]),
      Series(tr('RAM'), Tint.ram, '%', [for (final s in samples) read(s['ram'], 'avg')],
          [for (final s in samples) read(s['ram'], 'max')]),
      Series('Disk', Tint.disk, '%', [for (final s in samples) read((s['disks'] as Json)[disk], 'avg')],
          [for (final s in samples) read((s['disks'] as Json)[disk], 'max')]),
      Series('Temp', Tint.heat, '°', [for (final s in samples) hottest(s, 'avg')],
          [for (final s in samples) hottest(s, 'max')]),
    ];
  }

  /// Only the battery. Its lowest reading in each step matters, not the highest.
  History.battery(Json data)
      : from = data['from'] as num,
        to = data['to'] as num,
        oldest = data['oldest'] as num? {
    final samples = (data['samples'] as List).cast<Json>();
    times = [for (final s in samples) s['ts'] as num];
    final points = [for (final s in samples) ((s['battery'] as Json?)?['min'] as num?)?.toDouble()];
    series = [Series('Battery', Tint.disk, '%', points, points)];
  }

  final num from;
  final num to;
  final num? oldest;
  late final List<num> times;
  late final List<Series> series;

  bool get empty => series.every((s) => s.points.every((v) => v == null));
  bool get short => to - from <= 2 * 86400;
  String label(num ts) => short ? clock(fromSeconds(ts)) : dayMonth(fromSeconds(ts));
  String full(num ts) {
    final time = fromSeconds(ts);
    return to - from <= 8 * 86400 ? '${dayMonth(time)} ${clock(time)}' : dayMonth(time);
  }
}

class HistoryChart extends StatefulWidget {
  const HistoryChart(this.history, {super.key, this.small = false});

  final History history;

  /// Without names at the line ends and without the reading line.
  final bool small;

  @override
  State<HistoryChart> createState() => _HistoryChartState();
}

class _HistoryChartState extends State<HistoryChart> {
  int? _index;

  static const _left = 36.0;
  double get _right => widget.small ? 6 : 62;

  void _pick(double x, double width) {
    if (widget.small || widget.history.times.isEmpty) return;
    final part = ((x - _left) / (width - _left - _right)).clamp(0.0, 1.0);
    final count = widget.history.times.length;
    setState(() => _index = (part * (count - 1)).round());
  }

  @override
  void didUpdateWidget(HistoryChart old) {
    super.didUpdateWidget(old);
    if (old.history.times.length != widget.history.times.length) _index = null;
  }

  @override
  Widget build(BuildContext context) {
    final history = widget.history, index = _index;
    if (history.empty) {
      return Center(child: Text(tr('No readings in this time range'), style: small));
    }
    return Semantics(
        label: tr('Chart. {readings}', {'readings': [
          for (final s in history.series)
            if (s.last != null)
              tr('{name} now {value}{unit}, peak {peak}{unit}', {'name': s.name, 'value': s.last!.round(), 'peak': s.peak?.round() ?? '–', 'unit': s.unit})
        ].join('. ')}),
        child: LayoutBuilder(builder: (context, box) {
          final locale = Localizations.maybeLocaleOf(context);
          final direction = Directionality.of(context);
          // The lines are drawn from left to right when the chart first shows.
          final chart = TweenAnimationBuilder(
              tween: Tween<double>(begin: 0, end: 1),
              duration: Look.time(context, 900),
              curve: Curves.easeOutCubic,
              builder: (context, shown, _) => CustomPaint(
                  size: box.biggest, painter: _Painter(history, index, _left, _right, widget.small, shown, locale, direction)));
          if (widget.small) return chart;
          return MouseRegion(
              onHover: (event) => _pick(event.localPosition.dx, box.maxWidth),
              onExit: (_) => setState(() => _index = null),
              child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTapDown: (event) => _pick(event.localPosition.dx, box.maxWidth),
                  onHorizontalDragUpdate: (event) => _pick(event.localPosition.dx, box.maxWidth),
                  child: Stack(children: [
                    Positioned.fill(child: chart),
                    if (index != null && index < history.times.length)
                      Positioned(
                          top: 0,
                          left: 0,
                          right: 0,
                          child: Align(
                              alignment: Alignment(
                                  history.times.length < 2 ? 0 : 2 * index / (history.times.length - 1) - 1, 0),
                              child: _Reading(history, index))),
                  ])));
        }));
  }
}

class _Reading extends StatelessWidget {
  const _Reading(this.history, this.index);

  final History history;
  final int index;

  @override
  Widget build(BuildContext context) => Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
      decoration: BoxDecoration(
          color: const Color(0xf0121213),
          borderRadius: BorderRadius.circular(17),
          border: Border.all(color: const Color(0x4dffffff))),
      child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Text(history.full(history.times[index]), style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
            for (final s in history.series) ...[
              const SizedBox(width: 12),
              Dot(s.color),
              const SizedBox(width: 4),
              Text(tr('{name} {reading}', {'name': s.name, 'reading': s.points[index] == null ? '–' : '${s.points[index]!.round()}${s.unit}'}),
                  style: const TextStyle(fontSize: 13)),
            ],
          ])));
}

class _Painter extends CustomPainter {
  _Painter(this.history, this.index, this.left, this.right, this.compact, this.shown, this.locale, this.direction);

  /// The drawn part of the lines, from 0 to 1.
  final double shown;
  final Locale? locale;
  final TextDirection direction;

  final History history;
  final int? index;
  final double left, right;
  final bool compact;

  @override
  void paint(Canvas canvas, Size size) {
    final top = compact ? 8.0 : 44.0, bottom = size.height - 24, end = size.width - right;
    double y(double value) => bottom - (bottom - top) * value.clamp(0, 100) / 100;
    double x(int i) => history.times.length < 2 ? left : left + (end - left) * i / (history.times.length - 1);

    TextPainter words(String text, {Color color = Tint.muted, FontWeight? weight}) => TextPainter(
        text: TextSpan(
            text: text, style: TextStyle(fontFamily: 'BeVietnamPro', fontSize: 12.5, color: color, fontWeight: weight)),
        textDirection: direction)
      ..layout();

    final grid = Paint()..color = const Color(0x1fffffff);
    for (var level = 0; level <= 100; level += compact ? 50 : 25) {
      final at = y(level.toDouble());
      canvas.drawLine(Offset(left, at), Offset(end, at), grid);
      final text = words('$level');
      text.paint(canvas, Offset(left - 8 - text.width, at - text.height / 2));
    }
    final ticks = end - left < 260 ? 4 : 5;
    for (var i = 0; i < ticks; i++) {
      final part = i / (ticks - 1);
      final text = words(history.label(history.from + (history.to - history.from) * part));
      final at = left + (end - left) * part - text.width / 2;
      text.paint(canvas, Offset(min(max(at, left - 10), size.width - text.width), bottom + 7));
    }

    canvas.save();
    if (shown < 1) canvas.clipRect(Rect.fromLTRB(0, 0, left + (end - left) * shown, size.height));
    for (final s in history.series.reversed) {
      final line = Paint()
        ..color = s.color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2
        ..strokeJoin = StrokeJoin.round
        ..strokeCap = StrokeCap.round;
      final path = Path();
      for (var i = 0; i < s.points.length; i++) {
        final value = s.points[i];
        if (value == null) continue;
        final before = i > 0 ? s.points[i - 1] : null, after = i + 1 < s.points.length ? s.points[i + 1] : null;
        if (before == null) {
          path.moveTo(x(i), y(value));
          if (after == null) canvas.drawCircle(Offset(x(i), y(value)), 1.6, Paint()..color = s.color);
        } else {
          path.lineTo(x(i), y(value));
        }
      }
      canvas.drawPath(path, line);
    }
    canvas.restore();
    if (compact || shown < 1) return;

    // Names sit at the line ends, pushed apart so that close values stay readable.
    final ends = [
      for (final s in history.series)
        if (s.last != null) (s, y(s.last!))
    ]..sort((a, b) => a.$2.compareTo(b.$2));
    final places = [for (final e in ends) e.$2];
    for (var i = 1; i < places.length; i++) {
      places[i] = max(places[i], places[i - 1] + 16);
    }
    final over = places.isEmpty ? 0.0 : max(0.0, places.last - bottom);
    for (var i = 0; i < ends.length; i++) {
      final (s, at) = ends[i];
      if (s.points.last != null) canvas.drawCircle(Offset(end, at), 4, Paint()..color = s.color);
      final text = words(s.name, color: Colors.white, weight: FontWeight.w600);
      text.paint(canvas, Offset(end + 9, places[i] - over - text.height / 2));
    }

    final chosen = index;
    if (chosen == null || chosen >= history.times.length) return;
    canvas.drawLine(Offset(x(chosen), top - 10), Offset(x(chosen), bottom), Paint()..color = const Color(0x99ffffff));
    for (final s in history.series) {
      final value = s.points[chosen];
      if (value == null) continue;
      canvas.drawCircle(Offset(x(chosen), y(value)), 6, Paint()..color = Tint.ground);
      canvas.drawCircle(Offset(x(chosen), y(value)), 4.5, Paint()..color = s.color);
    }
  }

  @override
  bool shouldRepaint(_Painter old) => old.history != history || old.index != index || old.shown != shown || old.locale != locale || old.direction != direction;
}

class Legend extends StatelessWidget {
  const Legend({super.key});

  @override
  Widget build(BuildContext context) => Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
        for (final (name, color) in [
          (tr('CPU'), Tint.cpu),
          (tr('RAM'), Tint.ram),
          (tr('Disk'), Tint.disk),
          (tr('Temp °C'), Tint.heat)
        ])
          Row(children: [Dot(color), const SizedBox(width: 6), Text(name, style: const TextStyle(fontSize: 13))]),
      ]);
}

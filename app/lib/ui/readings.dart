import 'dart:math';

import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/app_state.dart';
import '../core/i18n.dart';
import '../core/live.dart';
import '../core/page_work.dart';
import 'chart.dart';
import 'details.dart';
import 'glass.dart';
import 'icons.dart';
import 'words.dart';

/// One number of a machine, the same in every layout.
typedef Reading = ({String name, Ico icon, Hue hue, double? value, String unit, String? detail});

List<Reading> readingsOf(Live live, {bool heat = true}) {
  final now = live.readings;
  String? pair(Json? m) {
    if (m?['used'] == null) return null;
    final used = size(m!['used'] as num), total = size(m['total'] as num);
    // "298 / 480 GB" when both share a unit.
    return '\u2066${used.split(' ').last == total.split(' ').last ? used.split(' ').first : used} / $total\u2069';
  }

  return [
    (name: tr('CPU'), icon: Ico.chip, hue: Hue.orange, value: now?.cpu, unit: '%', detail: null),
    (name: tr('RAM'), icon: Ico.layers, hue: Hue.blue, value: now?.ram, unit: '%', detail: pair(live.machine?['ram'] as Json?)),
    (name: tr('Disk'), icon: Ico.server, hue: Hue.teal, value: now?.diskPercent, unit: '%', detail: pair(now?.disk)),
    if (heat) (name: tr('Temp.'), icon: Ico.chart, hue: Hue.rose, value: now?.temperature, unit: '°', detail: null),
  ];
}

/// Says a reading once, however it is drawn.
class _Said extends StatelessWidget {
  const _Said(this.reading, this.child);

  final Reading reading;
  final Widget child;

  @override
  Widget build(BuildContext context) => Semantics(
      label: reading.value == null
          ? tr('{name}: no reading', {'name': reading.name})
          : tr('{name}: {value}{unit}', {'name': reading.name, 'value': reading.value!.round(), 'unit': reading.unit}),
      excludeSemantics: true,
      child: child);
}

/// One reading in the form the person likes, see [Detail]. The round forms and the column are [size] high,
/// the others are lines below a number as large as [figure].
class Gauge extends StatelessWidget {
  const Gauge(this.reading, this.form,
      {super.key, this.size = 104, this.figure = 40, this.named = true, this.icon = false, this.dot = false, this.points, this.note});

  final Reading reading;
  final Kind form;
  final double size, figure;

  /// Whether the name stands next to it. The table of machines has it above the column.
  final bool named;
  final bool icon, dot;

  /// The past, for [Kind.trace].
  final List<double?>? points;
  final String? note;

  @override
  Widget build(BuildContext context) {
    if (const [Kind.orbs, Kind.rings, Kind.ticks, Kind.columns].contains(form)) return _picture(context);
    final line = switch (form) {
      Kind.segments => Cells(reading.value, hue: reading.hue, height: figure > 30 ? 10 : 7),
      Kind.bars => Bar(reading.value, hue: reading.hue, height: figure > 30 ? 8 : 5),
      Kind.trace => SizedBox(height: figure + 6, child: points == null ? null : Trace(points!, hue: reading.hue)),
      _ => null,
    };
    return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (named)
        // The words below follow the line, so that the lines of all readings are level.
        Stat(line == null ? reading : _bare, size: figure, icon: icon, dot: dot, note: line == null ? note : null)
      else
        _Said(reading, Figure.of(reading, size: figure)),
      if (line != null) ...[SizedBox(height: figure > 30 ? 10 : 6), ExcludeSemantics(child: line)],
      if (line != null && named)
        if (reading.detail ?? note case final String detail) ...[
          const SizedBox(height: 5),
          FittedBox(
              fit: BoxFit.scaleDown, alignment: AlignmentDirectional.centerStart, child: Text(detail, maxLines: 1, style: small)),
        ],
    ]);
  }

  Reading get _bare =>
      (name: reading.name, icon: reading.icon, hue: reading.hue, value: reading.value, unit: reading.unit, detail: null);

  Widget _picture(BuildContext context) {
    final hue = Look.signOf(context, reading.hue), level = ((reading.value ?? 0) / 100).clamp(0.0, 1.0), column = form == Kind.columns;
    final number = FittedBox(
        child: Count(reading.value,
            unit: reading.unit,
            style: TextStyle(
                fontSize: size * (column ? .24 : .27),
                fontWeight: FontWeight.w700,
                height: 1.2,
                shadows: form == Kind.orbs ? const [Shadow(color: Color(0xb3000000), blurRadius: 6, offset: Offset(0, 1))] : null)));
    return _Said(
        reading,
        Column(mainAxisSize: MainAxisSize.min, children: [
          TweenAnimationBuilder(
              tween: Tween<double>(begin: 0, end: level),
              duration: Look.time(context, form == Kind.orbs ? 1500 : 900),
              curve: Curves.easeOutCubic,
              builder: (context, now, child) => CustomPaint(
                  painter: switch (form) {
                    Kind.orbs => _Water(now, level - now, hue),
                    Kind.rings => _Arc(now, hue.light, size * .085),
                    Kind.ticks => _Ticks(now, hue),
                    _ => _Column(now, hue, size * .3, Look.corner(context, 10)),
                  },
                  child: SizedBox.square(dimension: size, child: child)),
              child: column
                  ? Align(alignment: Alignment.topCenter, child: SizedBox(height: size * .29, child: number))
                  : Center(child: Padding(padding: EdgeInsets.all(form == Kind.orbs ? 6 : size * .2), child: number))),
          if (named) ...[
            const SizedBox(height: 8),
            Text(reading.name,
                maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, height: 1.3)),
            if (reading.detail ?? note case final String detail)
              FittedBox(fit: BoxFit.scaleDown, child: Text(detail, maxLines: 1, style: small)),
          ],
        ]));
  }
}

/// All readings of a machine next to each other, or in pairs.
class Gauges extends StatelessWidget {
  const Gauges(this.live, this.form, {super.key, this.heat = true, this.pairs = false, this.days = 1, this.gap = 14, required this.one});

  final Live live;
  final Kind form;
  final bool heat, pairs;
  final int days;
  final double gap;
  final Widget Function(Reading reading, List<double?>? points) one;

  @override
  Widget build(BuildContext context) {
    Widget rows(History? past) {
      final cells = [
        for (final (i, r) in readingsOf(live, heat: heat).indexed) Expanded(child: one(r, past?.series[i].points)),
      ];
      return Column(mainAxisSize: MainAxisSize.min, spacing: gap, children: [
        for (var i = 0; i < cells.length; i += pairs ? 2 : cells.length)
          Row(crossAxisAlignment: CrossAxisAlignment.start, spacing: gap, children: pairs ? cells.sublist(i, i + 2) : cells),
      ]);
    }

    // Only this form needs to ask for the past.
    return form == Kind.trace ? Past(live, days: days, builder: (context, past) => rows(past)) : rows(null);
  }
}

/// A bar of small cells, as many lit as the reading is high.
class Cells extends StatelessWidget {
  const Cells(this.value, {super.key, required this.hue, this.height = 8});

  final double? value;

  /// White without one.
  final Hue? hue;
  final double height;

  @override
  Widget build(BuildContext context) => TweenAnimationBuilder(
      tween: Tween<double>(begin: 0, end: ((value ?? 0) / 100).clamp(0.0, 1.0)),
      duration: Look.time(context, 700),
      curve: Curves.easeOutCubic,
      builder: (context, level, _) => CustomPaint(
          size: Size(double.infinity, height),
          painter: _Cells(level, hue == null ? Colors.white : Look.signOf(context, hue).light, Directionality.of(context))));
}

class _Cells extends CustomPainter {
  _Cells(this.level, this.color, this.direction);

  final double level;
  final Color color;
  final TextDirection direction;

  @override
  void paint(Canvas canvas, Size size) {
    final count = (size.width / 9).floor().clamp(6, 40), step = (size.width + 3) / count;
    final lit = level == 0 ? 0 : max(1, (level * count).round());
    for (var i = 0; i < count; i++) {
      final at = direction == TextDirection.rtl ? count - 1 - i : i;
      canvas.drawRRect(RRect.fromRectAndRadius(Rect.fromLTWH(at * step, 0, step - 3, size.height), const Radius.circular(2)),
          Paint()..color = i < lit ? color : const Color(0x26ffffff));
    }
  }

  @override
  bool shouldRepaint(_Cells old) => old.level != level || old.color != color || old.direction != direction;
}

/// A dial of small strokes. The last lit one is longer.
class _Ticks extends CustomPainter {
  _Ticks(this.level, this.hue);

  final double level;
  final Hue hue;

  @override
  void paint(Canvas canvas, Size size) {
    const count = 41, sweep = 1.5 * pi;
    final middle = size.center(Offset.zero), r = size.width / 2, last = (level * (count - 1)).round();
    for (var i = 0; i < count; i++) {
      final angle = .75 * pi + sweep * i / (count - 1), way = Offset(cos(angle), sin(angle));
      canvas.drawLine(
          middle + way * (r - (i == last ? r * .26 : r * .17)),
          middle + way * (r - 1),
          Paint()
            ..strokeWidth = i == last ? 3 : 2
            ..strokeCap = StrokeCap.round
            ..color = i == last
                ? Colors.white
                : i < last
                    ? Color.lerp(hue.deep, hue.light, i / count)!
                    : const Color(0x2effffff));
    }
  }

  @override
  bool shouldRepaint(_Ticks old) => old.level != level || old.hue != hue;
}

/// A column that stands under its number.
class _Column extends CustomPainter {
  _Column(this.level, this.hue, this.top, this.radius);

  final double level, top, radius;
  final Hue hue;

  @override
  void paint(Canvas canvas, Size size) {
    final width = size.width * .46, corner = Radius.circular(min(radius, width / 2));
    final room = Rect.fromLTWH((size.width - width) / 2, top, width, size.height - top);
    canvas.drawRRect(RRect.fromRectAndRadius(room, corner), Paint()..color = const Color(0x1fffffff));
    if (level == 0) return;
    canvas.save();
    canvas.clipRRect(RRect.fromRectAndRadius(room, corner));
    final full = Rect.fromLTRB(room.left, room.bottom - room.height * level, room.right, room.bottom);
    canvas.drawRect(
        full,
        Paint()
          ..shader = LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [hue.light, hue.deep])
              .createShader(full));
    canvas.restore();
  }

  @override
  bool shouldRepaint(_Column old) => old.level != level || old.hue != hue || old.top != top || old.radius != radius;
}

class _Water extends CustomPainter {
  _Water(this.level, this.left, this.hue);

  final double level;

  /// How far the level still has to go, which is how much the water moves.
  final double left;
  final Hue hue;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size, r = size.width / 2;
    canvas.save();
    canvas.clipPath(Path()..addOval(rect));
    canvas.drawRect(
        rect,
        Paint()
          ..shader = const RadialGradient(center: Alignment(0, -1), radius: .95, colors: [Color(0x8cffffff), Color(0x0dffffff)])
              .createShader(rect));
    if (level > 0) {
      final top = size.height * (1 - level), swing = size.height * (.025 + min(left.abs(), .5) * .18) * (level < .06 ? .4 : 1);
      for (final (phase, colors) in [
        (2.4 + left * 14, [hue.light.withValues(alpha: .55), hue.light.withValues(alpha: .55)]),
        (left * 20, [Color.lerp(hue.deep, hue.light, .25)!, hue.deep]),
      ]) {
        final water = Path()..moveTo(0, size.height);
        for (var i = 0; i <= 24; i++) {
          water.lineTo(size.width * i / 24, top + swing * sin(phase + i / 24 * 2 * pi));
        }
        water.lineTo(size.width, size.height);
        canvas.drawPath(
            water,
            Paint()
              ..shader = LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: colors)
                  .createShader(Rect.fromLTRB(0, top - swing, size.width, size.height)));
      }
    }
    canvas.restore();
    canvas.drawCircle(
        rect.center,
        r - .5,
        Paint()
          ..style = PaintingStyle.stroke
          ..color = const Color(0x80ffffff));
  }

  @override
  bool shouldRepaint(_Water old) => old.level != level || old.left != left || old.hue != hue;
}

/// A large number with a quiet unit.
class Figure extends StatelessWidget {
  const Figure(this.value, {super.key, this.unit = '', this.size = 40});

  Figure.of(Reading reading, {super.key, this.size = 40})
      : value = reading.value,
        unit = reading.unit;

  final double? value;
  final String unit;
  final double size;

  @override
  Widget build(BuildContext context) => FittedBox(
      fit: BoxFit.scaleDown,
      alignment: AlignmentDirectional.centerStart,
      child: Row(
          mainAxisSize: MainAxisSize.min,
          textDirection: TextDirection.ltr,
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [
            Count(value, style: TextStyle(fontSize: size, fontWeight: FontWeight.w700, height: 1.15)),
            if (value != null) Text(unit, style: TextStyle(fontSize: size * .52, fontWeight: FontWeight.w600, color: const Color(0xa6ffffff))),
          ]));
}

/// A name, a large number and a word below it.
class Stat extends StatelessWidget {
  const Stat(this.reading, {super.key, this.size = 40, this.icon = false, this.dot = false, this.below = false, this.note});

  final Reading reading;
  final double size;
  final bool icon, dot;

  /// Puts the name under the number.
  final bool below;
  final String? note;

  @override
  Widget build(BuildContext context) {
    final hue = Look.signOf(context, reading.hue), detail = reading.detail ?? note;
    final name = Row(children: [
      if (icon) ...[Icn(reading.icon, size: 18, color: hue.light), const SizedBox(width: 8)],
      if (dot) ...[Dot(hue.light), const SizedBox(width: 7)],
      Flexible(
          child: Text(reading.name,
              maxLines: 1, overflow: TextOverflow.ellipsis, style: icon ? strong : small.copyWith(fontSize: size > 30 ? 14 : 13))),
    ]);
    return _Said(
        reading,
        Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (!below) name,
          Figure.of(reading, size: size),
          if (below) name,
          if (detail != null) Text(detail, maxLines: 1, overflow: TextOverflow.ellipsis, style: small),
        ]));
  }
}

/// Follows the past of one machine without a word when it cannot.
class Past extends StatefulWidget {
  Past(this.live, {required this.days, required this.builder}) : super(key: ValueKey((live.api.machine.id, days)));

  final Live live;
  final int days;
  final Widget Function(BuildContext context, History? past) builder;

  @override
  State<Past> createState() => _PastState();
}

class _PastState extends State<Past> {
  History? _past;
  late final PageWork _work;

  @override
  void initState() {
    super.initState();
    _work = PageWork(Scope.pageVisibilityOf(context), resume: _read, every: const Duration(minutes: 5));
    _work.start();
  }

  Future<void> _read() async {
    final live = widget.live, now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    try {
      final data = await live.api.get('/machine/history',
          query: {'from': '${now - widget.days * 86400}', 'to': '$now', 'points': '60'}, ask: false);
      if (mounted) setState(() => _past = History(data, disk: live.readings?.disk?['device'] as String?));
    } on ApiError {
      // The number next to it still tells the present.
    }
  }

  @override
  void dispose() {
    _work.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _past);
}

/// One line without words. It starts at zero, and small changes stay visible unless [top] fixes the scale.
class Trace extends StatelessWidget {
  const Trace(this.points, {super.key, required this.hue, this.top, this.form});

  final List<double?> points;
  final Hue hue;
  final double? top;

  /// Instead of the one the person chose for all small charts.
  final Kind? form;

  @override
  Widget build(BuildContext context) => TweenAnimationBuilder(
      tween: Tween<double>(begin: 0, end: 1),
      duration: Look.time(context, 900),
      curve: Curves.easeOutCubic,
      builder: (context, shown, _) => CustomPaint(
          size: Size.infinite,
          painter: _Trace(points, Look.signOf(context, hue).light, top ?? max(40, points.nonNulls.fold(0.0, max) * 1.15),
              form ?? detailOf(context, Detail.past), shown)));
}

class _Trace extends CustomPainter {
  _Trace(this.points, this.color, this.top, this.form, this.shown);

  final List<double?> points;
  final Color color;
  final double top, shown;
  final Kind form;

  @override
  void paint(Canvas canvas, Size size) {
    if (points.length < 2) return;
    canvas.clipRect(Rect.fromLTRB(0, 0, size.width * shown, size.height));
    if (form == Kind.steps) return _steps(canvas, size);
    Offset at(int i) =>
        Offset(size.width * i / (points.length - 1), size.height - 2 - (size.height - 4) * (points[i]! / top).clamp(0.0, 1.0));
    final line = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2
      ..strokeJoin = StrokeJoin.round;
    // Hours without a reading stay empty.
    for (var from = 0; from < points.length; from++) {
      if (points[from] == null) continue;
      var to = from;
      while (to + 1 < points.length && points[to + 1] != null) {
        to++;
      }
      final path = Path()..moveTo(at(from).dx, at(from).dy);
      for (var i = from; i < to; i++) {
        final a = at(i), b = at(i + 1), middle = (a.dx + b.dx) / 2;
        path.cubicTo(middle, a.dy, middle, b.dy, b.dx, b.dy);
      }
      if (form == Kind.area) {
        canvas.drawPath(
            Path.from(path)
              ..lineTo(at(to).dx, size.height)
              ..lineTo(at(from).dx, size.height)
              ..close(),
            Paint()
              ..shader = LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [color.withValues(alpha: .28), color.withValues(alpha: 0)]).createShader(Offset.zero & size));
      }
      canvas.drawPath(path, line);
      from = to;
    }
  }

  /// Columns, with the highest one lit.
  void _steps(Canvas canvas, Size size) {
    final count = min(points.length, max(6, size.width ~/ 7)), step = size.width / count;
    final high = [
      for (var i = 0; i < count; i++)
        points.sublist(i * points.length ~/ count, (i + 1) * points.length ~/ count).nonNulls.fold<double?>(null, (a, b) => max(a ?? 0, b)),
    ];
    final peak = high.nonNulls.fold(0.0, max), first = high.indexOf(peak);
    for (final (i, value) in high.indexed) {
      if (value == null) continue;
      final height = max(2.0, size.height * (value / top).clamp(0.0, 1.0));
      canvas.drawRRect(
          RRect.fromRectAndRadius(Rect.fromLTWH(i * step, size.height - height, step - 2, height), const Radius.circular(2)),
          Paint()..color = i == first ? color : color.withValues(alpha: .42));
    }
  }

  @override
  bool shouldRepaint(_Trace old) =>
      old.points != points || old.color != color || old.top != top || old.form != form || old.shown != shown;
}

/// A ring that is as full as what is left.
class Ring extends StatelessWidget {
  const Ring(this.left, {super.key, required this.name, this.detail, required this.hue});

  final double left;
  final String name;
  final String? detail;
  final Hue hue;

  @override
  Widget build(BuildContext context) => Semantics(
      label: '$name, ${tr('{n}% left', {'n': left.round()})}',
      excludeSemantics: true,
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        SizedBox.square(
            dimension: 78,
            child: TweenAnimationBuilder(
                tween: Tween<double>(begin: 0, end: left / 100),
                duration: Look.time(context, 900),
                curve: Curves.easeOutCubic,
                builder: (context, level, child) => CustomPaint(painter: _Arc(level, Look.signOf(context, hue).light, 8), child: child),
                child: Center(child: Text('${left.round()}%', style: strong)))),
        const SizedBox(height: 8),
        Text(name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
        if (detail != null) Text(detail!, maxLines: 1, overflow: TextOverflow.ellipsis, style: small),
      ]));
}

class _Arc extends CustomPainter {
  _Arc(this.level, this.color, this.width);

  final double level, width;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = (Offset.zero & size).deflate(width / 2 + 1);
    final pen = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = width
      ..strokeCap = StrokeCap.round
      ..color = const Color(0x2effffff);
    canvas.drawOval(rect, pen);
    if (level > 0) canvas.drawArc(rect, -pi / 2, 2 * pi * level, false, pen..color = color);
  }

  @override
  bool shouldRepaint(_Arc old) => old.level != level || old.color != color || old.width != width;
}

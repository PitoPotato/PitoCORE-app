import 'dart:math';

import 'package:material_ui/material_ui.dart';

import '../core/app_state.dart';
import '../core/i18n.dart';
import 'glass.dart';

/// One way to arrange a part of the app.
enum Layout {
  orbs,
  tiles,
  charts,
  numbers,
  table,
  list,
  grid,
  bars,
  icons,
  names,
  dock,
  side,
  tabs,
  cards,
  rows,
  timeline,
  compact,
  all,
  one;

  String get title => switch (this) {
      orbs => tr('Orbs'),
      tiles => tr('Large tiles'),
      charts => tr('Large chart'),
      numbers => tr('Numbers'),
      table => tr('Table'),
      list => tr('List'),
      grid => tr('Grid'),
      bars => tr('RAM bars'),
      icons => tr('Icons only'),
      names => tr('Icons with names'),
      dock => tr('Bar at the bottom'),
      side => tr('Sessions at the side'),
      tabs => tr('Sessions as tabs'),
      cards => tr('Two large cards'),
      rows => tr('Conversations first'),
      timeline => tr('Timeline'),
      compact => tr('Compact'),
      all => tr('Everything at once'),
      one => tr('One part at a time'),
    };
}

/// A part of the app whose layout the person chooses. The defaults follow the order of [Style].
enum Part {
  main([Layout.orbs, Layout.tiles, Layout.table, Layout.list], [Layout.orbs, Layout.tiles, Layout.table, Layout.list]),
  overview([Layout.orbs, Layout.tiles, Layout.charts, Layout.numbers],
      [Layout.orbs, Layout.tiles, Layout.charts, Layout.numbers]),
  docker([Layout.list, Layout.grid, Layout.bars], [Layout.list, Layout.grid, Layout.bars, Layout.list]),
  side([Layout.icons, Layout.names, Layout.dock], [Layout.icons, Layout.icons, Layout.icons, Layout.names], big: true),
  files([Layout.list, Layout.grid], [Layout.list, Layout.grid, Layout.list, Layout.list]),
  terminal([Layout.side, Layout.tabs], [Layout.side, Layout.side, Layout.tabs, Layout.tabs], big: true),
  ai([Layout.cards, Layout.rows], [Layout.cards, Layout.cards, Layout.rows, Layout.rows]),
  alerts([Layout.list, Layout.timeline, Layout.compact],
      [Layout.list, Layout.list, Layout.compact, Layout.timeline]),
  system([Layout.all, Layout.one], [Layout.all, Layout.all, Layout.all, Layout.one], big: true);

  const Part(this.layouts, this.defaults, {this.big = false});

  final List<Layout> layouts, defaults;

  /// Only a wide window has room for a choice.
  final bool big;

  static List<Part> on({required bool wide}) => [for (final p in values) if (wide || !p.big) p];

  String get title => switch (this) {
      main => tr('Home'),
      overview => tr('Overview'),
      docker => tr('Docker'),
      side => tr('Sidebar'),
      files => tr('Files'),
      terminal => tr('Terminal'),
      ai => tr('AI'),
      alerts => tr('Alerts'),
      system => tr('System'),
    };

  /// The chosen layout, or the one that goes with the style.
  Layout of(Prefs prefs) =>
      layouts.where((l) => l.name == prefs.layouts[name]).firstOrNull ?? defaults[Style.named(prefs.style).index];
}

Layout layoutOf(BuildContext context, Part part) => part.of(Scope.of(context).prefs);

/// A small drawing of a layout, made of the shapes of the real page.
class Sketch extends StatelessWidget {
  const Sketch(this.part, this.layout, {super.key, this.style, this.side, this.radius = 16});

  final Part part;
  final Layout layout;

  /// The current one when null.
  final Style? style;

  /// The side bar next to the page, or null to leave it out.
  final Layout? side;
  final double radius;

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
      child: AspectRatio(
          aspectRatio: 1.6,
          child: RepaintBoundary(
              child: CustomPaint(
                  painter: _SketchPainter(part, layout, style ?? Look.styleOf(context),
                      part == Part.side ? layout : side, radius, Look.onlyOf(context))))));
}

class _SketchPainter extends CustomPainter {
  _SketchPainter(this.part, this.layout, this.style, this.side, this.radius, this.only);

  final Part part;
  final Layout layout;
  final Style style;
  final Layout? side;
  final double radius;
  final Hue? only;

  late Canvas _canvas;

  static const _words = Color(0xa6ffffff), _faint = Color(0x47ffffff);
  static const _hues = [Hue.orange, Hue.blue, Hue.teal, Hue.rose];

  Color _color(Hue hue) => style == Style.plain ? (only ?? hue).light : (only ?? hue).deep;

  void _pane(Rect rect, [Hue hue = Hue.blue]) {
    if (style.flat) {
      _canvas.drawRect(Rect.fromLTWH(rect.left, rect.top, rect.width, 1), Paint()..color = const Color(0x33ffffff));
      return;
    }
    final shape = RRect.fromRectAndRadius(rect, const Radius.circular(12));
    if (style == Style.plain) {
      _canvas.drawRRect(shape, Paint()..color = const Color(0xff26262b));
      return;
    }
    final deep = (only ?? hue).deep;
    _canvas.drawRRect(
        shape,
        Paint()
          ..shader = LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: style == Style.tiles
                  ? [Color.lerp(Tint.ground, deep, .5)!, Color.lerp(Tint.ground, deep, .25)!]
                  : const [Color(0x2effffff), Color(0x12ffffff)]).createShader(rect));
    _canvas.drawRRect(
        shape.deflate(.5),
        Paint()
          ..style = PaintingStyle.stroke
          ..color = const Color(0x40ffffff));
  }

  void _bar(double x, double y, double width, {Color color = _words, double height = 5}) => _canvas.drawRRect(
      RRect.fromRectAndRadius(Rect.fromLTWH(x, y - height / 2, width, height), Radius.circular(height / 2)),
      Paint()..color = color);

  void _dot(double x, double y, double r, Color color) => _canvas.drawCircle(Offset(x, y), r, Paint()..color = color);

  void _orb(double x, double y, double r, double level, Hue hue) {
    final circle = Rect.fromCircle(center: Offset(x, y), radius: r);
    _canvas.save();
    _canvas.clipPath(Path()..addOval(circle));
    _canvas.drawOval(circle, Paint()..color = const Color(0x1fffffff));
    _canvas.drawRect(Rect.fromLTRB(x - r, y + r - 2 * r * level, x + r, y + r), Paint()..color = _color(hue));
    _canvas.restore();
    _canvas.drawOval(
        circle,
        Paint()
          ..style = PaintingStyle.stroke
          ..color = const Color(0x73ffffff));
  }

  void _wave(Rect rect, Hue hue, int seed, {double width = 2}) {
    final path = Path();
    for (var i = 0; i <= 40; i++) {
      final p = i / 40, peak = .5 * exp(-pow((p - .6 + seed * .04) * 14, 2));
      final y = rect.bottom - rect.height * (.28 + .12 * sin(p * 11 + seed * 2) + peak);
      i == 0 ? path.moveTo(rect.left, y) : path.lineTo(rect.left + rect.width * p, y);
    }
    _canvas.drawPath(
        path,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = width
          ..strokeJoin = StrokeJoin.round
          ..color = _color(hue));
  }

  void _number(double x, double y, double size, int value) => TextPainter(
      text: TextSpan(
          text: '$value',
          style: TextStyle(fontFamily: 'BeVietnamPro', fontSize: size, fontWeight: FontWeight.w700, color: const Color(0xffffffff))),
      textDirection: TextDirection.ltr)
    ..layout()
    ..paint(_canvas, Offset(x, y - size * .66));

  /// Rows with a mark, a name and something at the end.
  void _rows(Rect rect, int count, void Function(double y, int i)? end, {double r = 6, Hue? hue}) {
    final step = rect.height / count;
    for (var i = 0; i < count; i++) {
      final y = rect.top + step * (i + .5);
      _dot(rect.left + r, y, r, _color(hue ?? _hues[i % 4]));
      _bar(rect.left + r * 2 + 8, y, min(rect.width * (.3 + .08 * (i % 3)), 92));
      end == null ? _bar(rect.right - 26, y, 26, color: _faint) : end(y, i);
    }
  }

  void _side(Size size, Layout side) {
    if (side == Layout.dock) {
      _pane(Rect.fromLTWH(size.width / 2 - 108, size.height - 34, 216, 24), Hue.slate);
      for (var i = 0; i < 9; i++) {
        _dot(size.width / 2 - 92 + i * 23, size.height - 22, i == 1 ? 8 : 4, i == 1 ? (style == Style.plain ? Colors.white : _color(Hue.orange)) : _faint);
      }
      return;
    }
    final names = side == Layout.names, width = names ? 66.0 : 24.0;
    for (final (top, count, hue) in [(10.0, 3, Hue.orange), (76.0, 1, Hue.blue), (106.0, 5, Hue.slate)]) {
      final height = count * 17 + 7.0;
      _pane(Rect.fromLTWH(10, top, width, height), Hue.slate);
      for (var i = 0; i < count; i++) {
        final y = top + 12 + i * 17, on = count == 1 || count == 3 && i == 1;
        _dot(22, y, on ? 7 : 3.5, on ? (style == Style.plain ? Colors.white : _color(hue)) : _faint);
        if (names) _bar(33, y, 34, height: 4, color: on ? _words : _faint);
      }
    }
  }

  @override
  void paint(Canvas canvas, Size full) {
    _canvas = canvas;
    canvas.save();
    canvas.clipRRect(RRect.fromRectAndRadius(Offset.zero & full, Radius.circular(radius)));
    canvas.scale(full.width / 320);
    final size = Size(320, 320 * full.height / full.width);
    canvas.drawRect(
        Offset.zero & size,
        Paint()
          ..shader = RadialGradient(center: const Alignment(.4, -1.2), radius: 1.3, colors: [
            switch (style) { Style.water => const Color(0xff34343e), Style.sheet => const Color(0xff222226), _ => Tint.ground },
            Tint.ground,
          ]).createShader(Offset.zero & size));
    if (side case final side?) _side(size, side);
    final area = Rect.fromLTRB(
        switch (side) { null || Layout.dock => 12, Layout.names => 86, _ => 44 }, 10, 310, size.height - (side == Layout.dock ? 42 : 10));
    if (style == Style.sheet) {
      canvas.drawRRect(RRect.fromRectAndRadius(area.inflate(3), const Radius.circular(12)), Paint()..color = const Color(0x14ffffff));
    }
    _page(style == Style.sheet ? area.deflate(5) : area);
    canvas.restore();
  }

  void _page(Rect a) {
    final w = a.width, h = a.height, half = (w - 8) / 2;
    Rect box(double x, double y, double width, double height) => Rect.fromLTWH(a.left + x, a.top + y, width, height);
    switch ((part, layout)) {
      case (Part.main || Part.side, Layout.orbs || Layout.icons || Layout.names || Layout.dock):
        for (final (i, x) in [0.0, half + 8].indexed) {
          final card = box(x, 0, half, h * .66);
          _pane(card, i == 0 ? Hue.blue : Hue.violet);
          _bar(card.left + 9, card.top + 13, half * .4);
          for (final (j, level) in [.24, .42, .62].indexed) {
            _orb(card.left + half * (.2 + .3 * j), card.top + card.height * .5, half * .115, level, _hues[j]);
          }
          for (var j = 0; j < 4; j++) {
            _dot(card.left + half * (.17 + .22 * j), card.bottom - 13, 5, _faint);
          }
          final low = box(x, h * .66 + 8, half, h * .34 - 8);
          _pane(low, i == 0 ? Hue.fuchsia : Hue.orange);
          _rows(low.deflate(7), 2, null, r: 5, hue: i == 0 ? Hue.fuchsia : Hue.orange);
        }
      case (Part.main, Layout.tiles):
        for (final (i, x) in [0.0, half + 8].indexed) {
          final card = box(x, 0, half, h * .58);
          _pane(card, i == 0 ? Hue.blue : Hue.violet);
          for (final (j, value) in [23, 41, 62].indexed) {
            _number(card.left + 9 + j * half * .3, card.top + 24, 17, value + (i == 0 ? 0 : -9));
          }
          _wave(Rect.fromLTRB(card.left + 2, card.top + 36, card.right - 2, card.bottom - 6), i == 0 ? Hue.blue : Hue.violet, i);
        }
        final third = (w - 16) / 3;
        for (final (i, hue) in [Hue.cyan, Hue.fuchsia, Hue.orange].indexed) {
          final tile = box(i * (third + 8), h * .58 + 8, third, h * .42 - 8);
          _pane(tile, hue);
          _bar(tile.left + 8, tile.top + 13, third * .4);
          for (var j = 0; j < 3; j++) {
            _dot(tile.left + 14 + j * 18, tile.top + 34, 6, _color(hue));
          }
        }
      case (Part.main, Layout.table):
        _pane(box(0, 0, w, h));
        for (var i = 0; i < 3; i++) {
          final y = a.top + 18 + i * h * .17;
          _dot(a.left + 14, y, 7, _color([Hue.blue, Hue.orange, Hue.violet][i]));
          _bar(a.left + 27, y, w * .16);
          for (final (j, part) in [.24, .42, .62].indexed) {
            final x = a.left + w * (.34 + .13 * j);
            _bar(x, y, w * .1, color: _faint, height: 4);
            _bar(x, y, w * .1 * part, color: _color(_hues[j]), height: 4);
          }
        }
        _wave(box(10, h * .55, w * .64, h * .4), Hue.blue, 0);
        _wave(box(10, h * .65, w * .64, h * .3), Hue.orange, 3);
        _rows(box(w * .75, 8, w * .22, h * .7), 4, (_, _) {}, r: 5, hue: Hue.fuchsia);
      case (Part.main, _):
        _pane(box(0, 0, w, h * .6));
        for (var i = 0; i < 2; i++) {
          final y = a.top + h * (.15 + .3 * i);
          _dot(a.left + 13, y, 3.5, Tint.added);
          _bar(a.left + 24, y, w * .17);
          for (final (j, value) in [23, 41, 62].indexed) {
            _number(a.left + w * (.38 + .2 * j), y - 5, 14, value - i * 7);
            _segments(a.left + w * (.38 + .2 * j), y + 9, w * .16, (value - i * 7) / 100, _hues[j]);
          }
        }
        for (final (i, hue) in [Hue.fuchsia, Hue.orange].indexed) {
          final low = box(i * (half + 8), h * .6 + 8, half, h * .4 - 8);
          _pane(low, hue);
          _rows(low.deflate(8), 2, null, r: 4, hue: hue);
        }
      case (Part.overview, Layout.orbs):
        _pane(box(0, 0, w * .36, h * .56));
        for (final (i, level) in [.24, .42, .62, .48].indexed) {
          _orb(a.left + w * (.1 + .16 * (i % 2)), a.top + h * (.15 + .26 * (i ~/ 2)), h * .1, level, _hues[i]);
        }
        final chart = box(w * .36 + 8, 0, w * .64 - 8, h * .56);
        _pane(chart);
        for (var i = 0; i < 3; i++) {
          _wave(chart.deflate(10), _hues[i], i, width: 1.6);
        }
        _pane(box(0, h * .56 + 8, half, h * .44 - 8), Hue.cyan);
        _rows(box(8, h * .56 + 12, half - 16, h * .44 - 16), 3, null, r: 5);
        _pane(box(half + 8, h * .56 + 8, half, h * .44 - 8), Hue.violet);
        _rows(box(half + 16, h * .56 + 12, half - 16, h * .44 - 16), 3, null, r: 5, hue: Hue.violet);
      case (Part.overview, Layout.tiles):
        final quarter = (w - 18) / 4;
        for (var i = 0; i < 4; i++) {
          final tile = box(i * (quarter + 6), 0, quarter, h * .46);
          _pane(tile, _hues[i]);
          _number(tile.left + 8, tile.top + 22, 18, [23, 41, 62, 48][i]);
          _wave(Rect.fromLTRB(tile.left + 2, tile.top + 34, tile.right - 2, tile.bottom - 4), _hues[i], i, width: 1.6);
        }
        _pane(box(0, h * .46 + 8, w * .36, h * .54 - 8), Hue.cyan);
        _memory(box(8, h * .46 + 12, w * .36 - 16, h * .54 - 16), 4);
        _well(box(w * .36 + 8, h * .46 + 8, w * .64 - 8, h * .54 - 8));
      case (Part.overview, Layout.charts):
        for (var i = 0; i < 4; i++) {
          _number(a.left + 8 + i * w * .25, a.top + 16, 17, [23, 41, 62, 48][i]);
          _wave(box(8, 26, w - 16, h * .42), _hues[i], i);
        }
        for (var i = 0; i < 3; i++) {
          _pane(box(i * (w / 3 + 2), h * .66, w / 3 - 5, h * .34), [Hue.cyan, Hue.fuchsia, Hue.violet][i]);
          _rows(box(i * (w / 3 + 2) + 6, h * .69, w / 3 - 18, h * .28), 2, null, r: 4, hue: [Hue.cyan, Hue.fuchsia, Hue.violet][i]);
        }
      case (Part.overview, _):
        for (var i = 0; i < 4; i++) {
          final quarter = (w - 18) / 4, card = box(i * (quarter + 6), 0, quarter, h * .34);
          _pane(card, _hues[i]);
          _number(card.left + 8, card.top + 20, 21, [23, 41, 62, 48][i]);
          _segments(card.left + 8, card.bottom - 11, quarter - 16, [.23, .41, .62, .48][i], _hues[i]);
        }
        _pane(box(0, h * .34 + 6, w, h * .28));
        _wave(box(6, h * .34 + 10, w - 12, h * .28 - 8), Hue.orange, 0);
        for (final (i, hue) in [Hue.cyan, Hue.violet].indexed) {
          final low = box(i * (half + 8), h * .62 + 12, half, h * .38 - 12);
          _pane(low, hue);
          i == 0 ? _memory(low.deflate(7), 3) : _rows(low.deflate(7), 2, null, r: 4, hue: hue);
        }
      case (Part.docker, Layout.grid):
        final cell = (w - 18) / 4;
        for (var i = 0; i < 12; i++) {
          final card = box(i % 4 * (cell + 6), i ~/ 4 * (h / 3 + 1), cell, h / 3 - 5);
          _pane(card, _hues[i * 3 % 4]);
          _dot(card.left + 14, card.top + 14, 7, _color(_hues[i * 3 % 4]));
          _bar(card.left + 8, card.bottom - 11, cell * .6);
        }
      case (Part.docker, Layout.bars):
        _pane(box(0, 0, w, h), Hue.cyan);
        _memory(box(10, 6, w - 20, h - 12), 7);
      case (Part.docker || Part.files, Layout.list):
        _pane(box(0, 0, w * .44, h), Hue.cyan);
        _rows(box(8, 8, w * .44 - 16, h - 16), 6, null, hue: part == Part.files ? Hue.teal : null);
        part == Part.files ? _well(box(w * .44 + 8, 0, w * .56 - 8, h)) : _pane(box(w * .44 + 8, 0, w * .56 - 8, h), Hue.cyan);
        if (part == Part.docker) {
          _bar(a.left + w * .44 + 20, a.top + 18, w * .24);
          _well(box(w * .44 + 18, h * .36, w * .56 - 28, h * .58));
        }
      case (Part.files, _):
        _pane(box(0, 0, w, h), Hue.teal);
        for (var i = 0; i < 15; i++) {
          final x = a.left + w * (.1 + .2 * (i % 5)), y = a.top + h * (.13 + .32 * (i ~/ 5));
          _canvas.drawRRect(RRect.fromRectAndRadius(Rect.fromCenter(center: Offset(x, y), width: 28, height: 20), const Radius.circular(5)),
              Paint()..color = i < 5 ? _color(Hue.teal) : _faint);
          _bar(x - 15, y + 18, 30, height: 4);
        }
      case (Part.terminal, Layout.side):
        _pane(box(0, 0, w * .3, h), Hue.violet);
        _rows(box(8, 8, w * .3 - 12, h * .7), 4, (_, _) {}, hue: Hue.violet);
        _well(box(w * .3 + 8, 0, w * .7 - 8, h));
      case (Part.terminal, _):
        for (var i = 0; i < 4; i++) {
          _bar(a.left + i * w * .2, a.top + 9, w * .18, height: 15, color: i == 0 ? _color(Hue.violet) : const Color(0x29ffffff));
        }
        _well(box(0, 24, w, h - 24));
      case (Part.ai, Layout.cards):
        for (final (i, x) in [0.0, half + 8].indexed) {
          final hue = i == 0 ? Hue.orange : Hue.indigo, card = box(x, 0, half, h * .52);
          _canvas.drawRRect(RRect.fromRectAndRadius(card, const Radius.circular(14)), Paint()..color = Color.lerp(Tint.ground, hue.deep, .55)!);
          _dot(card.left + 18, card.top + 18, 9, const Color(0xd9ffffff));
          _bar(card.left + 34, card.top + 18, half * .4, height: 7);
          for (var j = 0; j < 2; j++) {
            _bar(card.left + 9, card.top + 42 + j * 17, half - 18, color: _faint);
            _bar(card.left + 9, card.top + 42 + j * 17, (half - 18) * (.72 - .3 * j));
          }
        }
        _pane(box(0, h * .52 + 8, w, h * .48 - 8), Hue.fuchsia);
        _lines(box(10, h * .52 + 12, w - 20, h * .48 - 16), 4);
      case (Part.ai, _):
        _pane(box(0, 0, w * .62, h), Hue.fuchsia);
        _lines(box(10, 8, w * .62 - 20, h - 16), 8);
        for (final (i, hue) in [Hue.orange, Hue.indigo].indexed) {
          final card = box(w * .62 + 8, i * (h * .3 + 8), w * .38 - 8, h * .3);
          _pane(card, hue);
          _dot(card.left + 15, card.top + 17, 8, (only ?? hue).deep);
          _bar(card.left + 29, card.top + 17, card.width * .4);
          _bar(card.left + 9, card.top + 37, card.width * .7, color: _faint);
        }
      case (Part.alerts, Layout.timeline):
        _bar(a.left + 57, a.top + h / 2, 1.5, height: h, color: _faint);
        for (var i = 0; i < 5; i++) {
          final y = a.top + h * (.1 + .2 * i);
          _bar(a.left + 8, y, 28, color: _faint);
          _dot(a.left + 58, y, 7, _color(_hues[i % 4]));
          _bar(a.left + 74, y - 5, w * .4);
          _bar(a.left + 74, y + 6, w * .26, color: _faint, height: 4);
        }
      case (Part.alerts, Layout.compact):
        _lines(box(4, 2, w - 8, h - 4), 10);
      case (Part.alerts, _):
        _pane(box(0, 0, w, h), Hue.rose);
        _rows(box(10, 6, w - 20, h - 12), 5, null, r: 9);
      case (Part.system, Layout.all):
        _pane(box(0, 0, half, h), Hue.indigo);
        _lines(box(8, 8, half - 16, h - 16), 8);
        for (final (i, hue) in [Hue.indigo, Hue.teal, Hue.slate].indexed) {
          final pane = box(half + 8, i * (h / 3 + 2), half, h / 3 - 5);
          _pane(pane, hue);
          _lines(pane.deflate(7), 2);
        }
      case (Part.system, _):
        for (var i = 0; i < 4; i++) {
          _bar(a.left + i * w * .22, a.top + 9, w * .2, height: 15, color: i == 0 ? _color(Hue.indigo) : const Color(0x29ffffff));
        }
        _pane(box(0, 26, w, h - 26), Hue.indigo);
        _lines(box(10, 32, w - 20, h - 38), 7);
      case _:
        break;
    }
  }

  void _segments(double x, double y, double width, double level, Hue hue) {
    const count = 10;
    for (var i = 0; i < count; i++) {
      _bar(x + i * width / count, y, width / count - 1.5, color: i < level * count ? _color(hue) : _faint, height: 5);
    }
  }

  void _lines(Rect rect, int count) {
    for (var i = 0; i < count; i++) {
      final y = rect.top + rect.height * (i + .5) / count;
      _bar(rect.left, y, rect.width * (.34 + .11 * (i * 2 % 3)));
      _bar(rect.right - 24, y, 24, color: _faint);
    }
  }

  void _memory(Rect rect, int count) {
    for (var i = 0; i < count; i++) {
      final y = rect.top + rect.height * (i + .5) / count, x = rect.left + rect.width * .42, width = rect.width * .56;
      _bar(rect.left, y, rect.width * (.24 + .05 * (i % 3)));
      _bar(x, y, width, color: _faint);
      _bar(x, y, width * (.92 - i * .8 / count), color: _color(Hue.cyan));
    }
  }

  void _well(Rect rect) {
    _canvas.drawRRect(RRect.fromRectAndRadius(rect, const Radius.circular(12)), Paint()..color = const Color(0xff0a0a0b));
    final lines = (rect.height / 15).floor() - 1;
    for (var i = 0; i < lines; i++) {
      _bar(rect.left + 10, rect.top + 14 + i * 15, rect.width * (.2 + .13 * (i * 2 % 4)),
          height: 3.5, color: i.isEven ? _color(Hue.teal).withValues(alpha: .8) : _faint);
    }
  }

  @override
  bool shouldRepaint(_SketchPainter old) =>
      old.part != part || old.layout != layout || old.style != style || old.side != side || old.radius != radius || old.only != only;
}

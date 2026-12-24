import 'dart:math';
import 'dart:ui';

import 'package:material_ui/material_ui.dart';

import 'icons.dart';
import 'look.dart';

import '../core/i18n.dart';

export 'look.dart';

abstract final class Tint {
  static const ground = Color(0xff1b1b1d);
  static const hill = Color(0xff2a2a2d);
  static const nearHill = Color(0xff3a3a3e);
  static const muted = Color(0xffc9c7c4);
  /// Something waits for the person.
  static const edge = Color(0xffffc857);
  static const well = Color(0xb80c0c0d);
  static const line = Color(0x24ffffff);
  static const removed = Color(0xffffb9ab);
  static const added = Color(0xff9fe3bf);
  static const cpu = Color(0xfff07318);
  static const ram = Color(0xff4a9df0);
  static const disk = Color(0xff1fae95);
  static const heat = Color(0xffe0709f);
}

const mono = TextStyle(
    fontFamily: 'JetBrainsMono',
    fontSize: 13,
    height: 1.6,
    color: Color(0xfff6f3f0),
    fontFamilyFallback: ['Symbols']);
const small = TextStyle(fontSize: 13, color: Tint.muted, height: 1.35);
const strong = TextStyle(fontSize: 15, fontWeight: FontWeight.w600, height: 1.3);
const heading = TextStyle(fontSize: 17, fontWeight: FontWeight.w600, height: 1.3);

ThemeData theme(Hue hue) => ThemeData(
    brightness: Brightness.dark,
    fontFamily: 'BeVietnamPro',
    // Windows picks letters of mixed fonts for these by itself. Android chooses by the locale.
    fontFamilyFallback: switch (language) {
      'zh' => const ['Microsoft YaHei UI', 'Microsoft YaHei'],
      'ja' => const ['Yu Gothic UI', 'Meiryo UI'],
      'hi' => const ['Nirmala UI'],
      _ => const ['Segoe UI'],
    },
    scaffoldBackgroundColor: Tint.ground,
    colorScheme: ColorScheme.dark(
        primary: hue.light, onPrimary: hue.ink, secondary: hue.light, surface: Tint.hill, error: Tint.removed),
    textSelectionTheme: TextSelectionThemeData(
        cursorColor: hue.light, selectionColor: hue.deep.withValues(alpha: .4), selectionHandleColor: hue.light),
    textTheme: const TextTheme(
        bodyMedium: TextStyle(fontSize: 15, height: 1.4, color: Colors.white),
        bodyLarge: TextStyle(fontSize: 15, height: 1.4, color: Colors.white)));

/// The graphite ground with its two hills.
class Backdrop extends StatelessWidget {
  const Backdrop({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => ColoredBox(
      color: Tint.ground,
      child: Stack(fit: StackFit.expand, children: [
        const RepaintBoundary(child: CustomPaint(painter: _Hills())),
        child,
      ]));
}

class _Hills extends CustomPainter {
  const _Hills();

  @override
  void paint(Canvas canvas, Size size) {
    void hill(double left, double a, double b, double right, Color color) {
      final w = size.width, h = size.height;
      canvas.drawPath(
          Path()
            ..moveTo(0, h * left)
            ..cubicTo(w * .4, h * a, w * .6, h * b, w, h * right)
            ..lineTo(w, h)
            ..lineTo(0, h),
          Paint()..color = color);
    }

    hill(.3, .12, .5, .25, Tint.hill);
    hill(.62, .5, .85, .6, Tint.nearHill);
  }

  @override
  bool shouldRepaint(_Hills old) => false;
}

/// A pane of glass. The ground behind it is already smooth, so only [blur] panes that float over content filter it.
class Glass extends StatelessWidget {
  const Glass(
      {super.key,
      required this.child,
      this.radius = 28,
      this.padding = EdgeInsets.zero,
      this.edge,
      this.dark = false,
      this.blur = false});

  final Widget child;
  final double radius;
  final EdgeInsets padding;
  final Color? edge;
  final bool dark;
  final bool blur;

  @override
  Widget build(BuildContext context) {
    Widget pane = CustomPaint(painter: _Pane(radius, edge, dark, Look.hueOf(context).light), child: Padding(padding: padding, child: child));
    if (blur) {
      pane = Stack(children: [
        Positioned.fill(
            child: ClipRRect(
                borderRadius: BorderRadius.circular(radius),
                child: BackdropFilter(
                    filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
                    child: const ColoredBox(color: Color(0x99303034))))),
        pane,
      ]);
    }
    return pane;
  }
}

class _Pane extends CustomPainter {
  _Pane(this.radius, this.edge, this.dark, this.tint);

  /// A breath of the colour of its area.
  final Color tint;

  final double radius;
  final Color? edge;
  final bool dark;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final shape = RRect.fromRectAndRadius(rect, Radius.circular(min(radius, size.shortestSide / 2)));
    // The shadow must not show through the glass itself.
    canvas.save();
    canvas.clipPath(Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(rect.inflate(60))
      ..addRRect(shape));
    canvas.drawRRect(
        shape.shift(const Offset(0, 12)),
        Paint()
          ..color = const Color(0x42000000)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 14));
    canvas.restore();
    canvas.drawRRect(
        shape,
        Paint()
          ..shader = LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: dark
                  ? const [Color(0xf0161617), Color(0xf01a1a1b)]
                  : [Color.lerp(Colors.white, tint, .75)!.withValues(alpha: .19), const Color(0x0effffff)]).createShader(rect));
    final light = min(1.0, 60 / max(size.height, 1));
    canvas.drawRRect(
        shape.deflate(.5),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1
          ..shader = LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              stops: [0, light],
              colors: edge != null
                  ? [edge!, edge!]
                  : dark
                      ? const [Color(0x66ffffff), Color(0x26ffffff)]
                      : const [Color(0x80ffffff), Color(0x33ffffff)]).createShader(rect));
  }

  @override
  bool shouldRepaint(_Pane old) => old.radius != radius || old.edge != edge || old.dark != dark || old.tint != tint;
}

/// The logo.
class Mark extends StatelessWidget {
  const Mark(this.size, {super.key});

  final double size;

  @override
  Widget build(BuildContext context) =>
      Image.asset('assets/logo.png', width: size, height: size, filterQuality: FilterQuality.medium, excludeFromSemantics: true);
}

/// The lit surface of whatever is on or chosen, in the colour of its area.
class Lit extends StatelessWidget {
  const Lit({super.key, required this.child, this.radius = 100, this.rim = false, this.hue});

  final Widget child;
  final double radius;
  final bool rim;
  final Hue? hue;

  @override
  Widget build(BuildContext context) {
    final hue = Look.hueOf(context, this.hue);
    return AnimatedContainer(
        duration: Look.time(context, 260),
        decoration: BoxDecoration(
            gradient: hue.gradient,
            borderRadius: BorderRadius.circular(radius),
            border: Border.all(color: rim ? const Color(0xe6ffffff) : const Color(0x73ffffff), width: rim ? 1.5 : .8),
            boxShadow: [BoxShadow(color: hue.deep.withValues(alpha: .3), blurRadius: 22, offset: const Offset(0, 8))]),
        child: DefaultTextStyle.merge(style: TextStyle(color: hue.ink), child: child));
  }
}

/// Anything that can be pressed: reachable by keyboard, announced as a button, and at least 44 high where it matters.
class Tap extends StatefulWidget {
  const Tap(
      {super.key, required this.onTap, required this.child, this.label, this.selected, this.onLongPress, this.radius = 24, this.tip = true});

  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final Widget child;
  final String? label;
  final bool? selected;
  final double radius;

  /// Whether the label also shows as a hint. A button with words does not need one.
  final bool tip;

  @override
  State<Tap> createState() => _TapState();
}

class _TapState extends State<Tap> {
  var _down = false, _hover = false, _focus = false;
  final _pointer = ValueNotifier<Offset?>(null);

  @override
  void dispose() {
    _pointer.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null, motion = Look.motionOf(context);
    Widget result = FocusableActionDetector(
        enabled: enabled,
        mouseCursor: enabled ? SystemMouseCursors.click : MouseCursor.defer,
        onShowHoverHighlight: (on) => setState(() => _hover = on),
        onShowFocusHighlight: (on) => setState(() => _focus = on),
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) => widget.onTap?.call()),
        },
        child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            onLongPress: widget.onLongPress,
            onSecondaryTap: widget.onLongPress,
            onTapDown: enabled ? (_) => setState(() => _down = true) : null,
            onTapUp: enabled ? (_) => setState(() => _down = false) : null,
            onTapCancel: enabled ? () => setState(() => _down = false) : null,
            child: AnimatedOpacity(
                duration: const Duration(milliseconds: 90),
                opacity: !enabled
                    ? .45
                    : _down
                        ? .65
                        : _hover && motion < 2
                            ? .88
                            : 1,
                child: AnimatedScale(
                    duration: const Duration(milliseconds: 110),
                    curve: Curves.easeOut,
                    scale: _down && motion > 0 ? .97 : 1,
                    child: DecoratedBox(
                    position: DecorationPosition.foreground,
                    decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(widget.radius),
                        border: _focus ? Border.all(color: Colors.white, width: 2) : null),
                    child: CustomPaint(foregroundPainter: _Sheen(_pointer, widget.radius), child: widget.child))))));
    if (enabled && motion == 2) {
      result = MouseRegion(
          onHover: (event) => _pointer.value = event.localPosition,
          onExit: (_) => _pointer.value = null,
          child: result);
    }
    if (widget.label != null && widget.tip) {
      result = Tooltip(message: widget.label, excludeFromSemantics: true, child: result);
    }
    return Semantics(
        button: true,
        enabled: enabled,
        selected: widget.selected,
        label: widget.label,
        onTap: widget.onTap,
        excludeSemantics: widget.label != null,
        child: result);
  }
}

/// Light on the glass that follows the mouse.
class _Sheen extends CustomPainter {
  _Sheen(this.pointer, this.radius) : super(repaint: pointer);

  final ValueNotifier<Offset?> pointer;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    final at = pointer.value;
    if (at == null) return;
    final reach = (size.longestSide * .6).clamp(50.0, 170.0);
    canvas.drawRRect(
        RRect.fromRectAndRadius(Offset.zero & size, Radius.circular(min(radius, size.shortestSide / 2))),
        Paint()
          ..shader = const RadialGradient(colors: [Color(0x33ffffff), Color(0x00ffffff)])
              .createShader(Rect.fromCircle(center: at, radius: reach)));
  }

  @override
  bool shouldRepaint(_Sheen old) => old.pointer != pointer || old.radius != radius;
}

/// A wide button with words. The main action of a card is [primary].
class Act extends StatelessWidget {
  const Act(this.text, {super.key, this.icon, required this.onTap, this.primary = false, this.height = 48});

  final String text;
  final Ico? icon;
  final VoidCallback? onTap;
  final bool primary;
  final double height;

  @override
  Widget build(BuildContext context) {
    final content = SizedBox(
        height: height,
        child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(mainAxisSize: MainAxisSize.min, mainAxisAlignment: MainAxisAlignment.center, children: [
              if (icon != null) ...[Icn(icon!, size: 18), const SizedBox(width: 7)],
              Flexible(child: Text(text, maxLines: 1, overflow: TextOverflow.ellipsis, style: strong)),
            ])));
    return Tap(
        onTap: onTap,
        radius: height / 2,
        child: primary ? Lit(radius: height / 2, child: content) : Glass(radius: height / 2, child: content));
  }
}

/// A round button with an icon only.
class Round extends StatelessWidget {
  const Round(this.icon, {super.key, required this.label, required this.onTap, this.on = false, this.size = 48, this.badge = 0});

  final Ico icon;
  final String label;
  final VoidCallback? onTap;
  final bool on;
  final double size;
  final int badge;

  @override
  Widget build(BuildContext context) {
    final face = SizedBox.square(dimension: size, child: Center(child: Icn(icon, size: size > 56 ? 24 : 20)));
    return Tap(
        onTap: onTap,
        label: label,
        radius: size / 2,
        child: Stack(clipBehavior: Clip.none, children: [
          on ? Lit(child: face) : Glass(radius: size / 2, child: face),
          if (badge > 0)
            PositionedDirectional(
                end: -2,
                top: -2,
                child: Container(
                    constraints: const BoxConstraints(minWidth: 20),
                    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                    decoration: BoxDecoration(color: Tint.edge, borderRadius: BorderRadius.circular(10)),
                    child: Text('$badge',
                        textAlign: TextAlign.center,
                        style: const TextStyle(fontSize: 12, height: 1.3, fontWeight: FontWeight.w700, color: Tint.ground)))),
        ]));
  }
}

/// The round switch with its name below.
class Switcher extends StatelessWidget {
  const Switcher(this.icon, this.name, {super.key, this.detail, required this.on, required this.onTap, this.chosen = false, this.bad = false, this.hue});

  final Ico icon;
  final String name;
  final String? detail;
  final bool on;
  final bool chosen;
  final bool bad;
  final Hue? hue;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final face = SizedBox.square(dimension: 64, child: Center(child: Icn(icon, size: 24)));
    return Tap(
        onTap: onTap,
        label: detail == null ? name : '$name, $detail',
        selected: chosen,
        radius: 20,
        child: Column(children: [
          on ? Lit(rim: chosen, hue: hue, child: face) : Glass(radius: 32, edge: chosen ? Colors.white : (bad ? Tint.removed : null), child: face),
          const SizedBox(height: 7),
          Text(name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, height: 1.35)),
          if (detail != null) Text(detail!,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: bad ? small.copyWith(color: Tint.removed) : small),
        ]));
  }
}

class Segments extends StatelessWidget {
  const Segments(this.names, {super.key, required this.index, required this.onChange, this.onHold, this.icons, this.scroll = false});

  final List<String> names;
  final List<Ico>? icons;
  final int index;
  final ValueChanged<int> onChange;
  final ValueChanged<int>? onHold;

  /// For names that can be many, such as terminal windows.
  final bool scroll;

  @override
  Widget build(BuildContext context) {
    Widget item(int i) {
      final face = Container(
          height: 44,
          alignment: Alignment.center,
          padding: EdgeInsets.symmetric(horizontal: scroll ? 20 : 6),
          child: Row(mainAxisSize: MainAxisSize.min, mainAxisAlignment: MainAxisAlignment.center, children: [
            if (icons != null) ...[Icn(icons![i], size: 18), const SizedBox(width: 8)],
            Flexible(
                child: Text(names[i],
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontWeight: i == index ? FontWeight.w600 : FontWeight.w500))),
          ]));
      return Tap(
          onTap: () => onChange(i),
          onLongPress: onHold == null ? null : () => onHold!(i),
          selected: i == index,
          radius: 22,
          child: i != index
              ? face
              : scroll
                  ? _Shown(key: ValueKey(i), child: Lit(radius: 22, child: face))
                  : DefaultTextStyle.merge(style: TextStyle(color: Look.hueOf(context).ink), child: face));
    }

    return Glass(
        radius: 27,
        padding: const EdgeInsets.all(4),
        child: scroll
            ? SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(children: [for (var i = 0; i < names.length; i++) item(i)]))
            : Stack(children: [
                // The lit part slides under the names.
                Positioned.fill(
                    child: AnimatedAlign(
                        duration: Look.time(context, 260),
                        curve: Curves.easeOutCubic,
                        alignment: AlignmentDirectional(names.length < 2 ? 0 : 2 * index / (names.length - 1) - 1, 0),
                        child: FractionallySizedBox(
                            widthFactor: 1 / names.length,
                            heightFactor: 1,
                            child: const Lit(radius: 22, child: SizedBox.expand())))),
                Row(children: [for (var i = 0; i < names.length; i++) Expanded(child: item(i))]),
              ]));
  }
}

/// Scrolls itself into view when it first shows.
class _Shown extends StatefulWidget {
  const _Shown({super.key, required this.child});

  final Widget child;

  @override
  State<_Shown> createState() => _ShownState();
}

class _ShownState extends State<_Shown> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final row = mounted ? Scrollable.maybeOf(context, axis: Axis.horizontal) : null;
      if (row == null) return;
      row.position.ensureVisible(context.findRenderObject()!,
          alignment: .5, duration: Look.time(context, 220), curve: Curves.easeOut);
    });
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class Pill extends StatelessWidget {
  const Pill(this.text, {super.key, this.on = false, this.color});

  final String text;

  /// For a state, such as running or failed.
  final Color? color;
  final bool on;

  @override
  Widget build(BuildContext context) {
    final label = Padding(
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 4),
        child: Text(text, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, height: 1.35, color: color)));
    return on
        ? Lit(radius: 14, child: label)
        : DecoratedBox(
            decoration: BoxDecoration(
                color: color?.withValues(alpha: .18) ?? const Color(0x2effffff), borderRadius: BorderRadius.circular(14)),
            child: label);
  }
}

/// A filled column for one reading.
class Level extends StatelessWidget {
  const Level({super.key, required this.name, required this.color, required this.hue, required this.value, this.unit = '%', this.detail, this.height = 150});

  final String name;
  final Color color;
  final Hue hue;
  final double? value;
  final String unit;
  final String? detail;
  final double height;

  @override
  Widget build(BuildContext context) => Semantics(
      label: value == null
          ? tr('{name}: no reading', {'name': name})
          : tr('{name}: {value}{unit}', {'name': name, 'value': value!.round(), 'unit': unit}),
      excludeSemantics: true,
      child: Column(children: [
        Glass(
            radius: 28,
            child: SizedBox(
                height: height,
                width: double.infinity,
                child: ClipRRect(
                    borderRadius: BorderRadius.circular(28),
                    child: Align(
                        alignment: Alignment.bottomCenter,
                        child: TweenAnimationBuilder(
                            tween: Tween(begin: 0.0, end: ((value ?? 0) / 100).clamp(0.0, 1.0)),
                            duration: Look.time(context, 700),
                            curve: Curves.easeOutCubic,
                            builder: (context, level, _) => FractionallySizedBox(
                                heightFactor: level,
                                widthFactor: 1,
                                child: DecoratedBox(
                                    decoration: BoxDecoration(
                                        gradient: LinearGradient(
                                            begin: Alignment.topCenter,
                                            end: Alignment.bottomCenter,
                                            colors: [hue.light, hue.deep]),
                                        border: const Border(top: BorderSide(color: Color(0xb3ffffff), width: 2)))))))))),
        const SizedBox(height: 8),
        Count(value, unit: unit, style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w600, height: 1.2)),
        Row(mainAxisAlignment: MainAxisAlignment.center, children: [
          Dot(color),
          const SizedBox(width: 5),
          Flexible(child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13))),
        ]),
        if (detail != null) FittedBox(fit: BoxFit.scaleDown, child: Text(detail!, maxLines: 1, style: small)),
      ]));
}

class Dot extends StatelessWidget {
  const Dot(this.color, {super.key});

  final Color color;

  @override
  Widget build(BuildContext context) =>
      Container(width: 9, height: 9, decoration: BoxDecoration(color: color, shape: BoxShape.circle));
}

/// A thin level bar with a name and a number above it.
class Meter extends StatelessWidget {
  const Meter(this.name, this.value, {super.key, this.hue});

  final String name;
  final double? value;
  final Hue? hue;

  @override
  Widget build(BuildContext context) => Column(children: [
        Row(children: [
          Expanded(child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13))),
          Count(value, unit: '%', style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
        ]),
        const SizedBox(height: 5),
        ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: Container(
                height: 8,
                color: const Color(0x2effffff),
                alignment: AlignmentDirectional.centerStart,
                child: TweenAnimationBuilder(
                    tween: Tween(begin: 0.0, end: ((value ?? 0) / 100).clamp(0.0, 1.0)),
                    duration: Look.time(context, 700),
                    curve: Curves.easeOutCubic,
                    child: DecoratedBox(
                        decoration: BoxDecoration(
                            gradient: LinearGradient(colors: [
                          Look.hueOf(context, hue).light,
                          Look.hueOf(context, hue).deep,
                        ])),
                        child: const SizedBox.expand()),
                    builder: (context, level, child) => FractionallySizedBox(widthFactor: level, child: child)))),
      ]);
}

/// One line of a list: a round mark, two lines of words and something at the end.
class Item extends StatelessWidget {
  const Item({super.key, this.icon, this.picture, this.lit = false, required this.title, this.detail, this.end, this.onTap, this.onLongPress, this.chosen = false, this.hue, this.beat = false, this.lines = 1});

  /// Of the title. The words below it get one more.
  final int lines;

  final Ico? icon;

  /// Instead of an icon.
  final Widget? picture;
  final Hue? hue;

  /// Whether the mark beats, for something at work or waiting.
  final bool beat;
  final bool lit;
  final String title;
  final String? detail;
  final Widget? end;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final bool chosen;

  @override
  Widget build(BuildContext context) {
    final hue = Look.hueOf(context, this.hue);
    final face = SizedBox.square(
        dimension: 44, child: icon == null ? null : Center(child: Icn(icon!, color: lit ? null : hue.light)));
    final row = Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
        decoration: BoxDecoration(
            color: chosen ? const Color(0x29ffffff) : null, borderRadius: BorderRadius.circular(18)),
        child: Row(children: [
          if (picture != null) ...[picture!, const SizedBox(width: 12)],
          if (icon != null) ...[
            Beat(
                on: beat,
                color: hue.light,
                child: lit
                    ? Lit(hue: hue, child: face)
                    : DecoratedBox(
                        decoration: BoxDecoration(color: hue.deep.withValues(alpha: .26), shape: BoxShape.circle),
                        child: face)),
            const SizedBox(width: 12),
          ],
          Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title, maxLines: lines, overflow: TextOverflow.ellipsis, style: strong),
            if (detail != null) Text(detail!, maxLines: lines == 1 ? 2 : 4, overflow: TextOverflow.ellipsis, style: small),
          ])),
          if (end != null) ...[const SizedBox(width: 10), end!],
        ]));
    return onTap == null && onLongPress == null
        ? row
        : Tap(onTap: onTap, onLongPress: onLongPress, radius: 18, child: row);
  }
}

/// A line that is on or off.
class SwitchItem extends StatelessWidget {
  const SwitchItem({super.key, this.icon, required this.title, this.detail, required this.on, required this.onChange, this.hue});

  final Ico? icon;
  final Hue? hue;
  final String title;
  final String? detail;
  final bool on;
  final ValueChanged<bool>? onChange;

  @override
  Widget build(BuildContext context) => Semantics(
      toggled: on,
      child: Item(
          icon: icon,
          hue: hue,
          lines: 2,
          title: title,
          detail: detail,
          onTap: onChange == null ? null : () => onChange!(!on),
          end: AnimatedContainer(
              duration: const Duration(milliseconds: 120),
              width: 48,
              height: 28,
              padding: const EdgeInsets.all(3),
              alignment: on ? AlignmentDirectional.centerEnd : AlignmentDirectional.centerStart,
              decoration: BoxDecoration(
                  gradient: on ? Look.hueOf(context).gradient : null,
                  color: on ? null : const Color(0x2effffff),
                  border: Border.all(color: const Color(0x73ffffff), width: .8),
                  borderRadius: BorderRadius.circular(14)),
              child: Container(
                  width: 20,
                  height: 20,
                  decoration: const BoxDecoration(color: Colors.white, shape: BoxShape.circle)))));
}

class Rule extends StatelessWidget {
  const Rule({super.key});

  @override
  Widget build(BuildContext context) => Container(height: 1, color: Tint.line, margin: const EdgeInsets.symmetric(horizontal: 10));
}

/// The dark box for commands and logs. A log starts at its [end].
class Well extends StatelessWidget {
  const Well(this.text, {super.key, this.maxHeight = 220, this.color, this.end = false});

  final String text;
  final double maxHeight;
  final Color? color;
  final bool end;

  @override
  Widget build(BuildContext context) => Container(
      width: double.infinity,
      alignment: end && maxHeight == double.infinity ? Alignment.topLeft : null,
      constraints: BoxConstraints(maxHeight: maxHeight),
      decoration: BoxDecoration(color: Tint.well, borderRadius: BorderRadius.circular(16)),
      child: SingleChildScrollView(
          reverse: end,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          child: SelectableText(text, textDirection: TextDirection.ltr, style: mono.copyWith(color: color))));
}

class Field extends StatelessWidget {
  const Field(this.controller, {super.key, this.hint, this.icon, this.onSubmit, this.onChange, this.autofocus = false, this.lines = 1, this.focus, this.secret = false});

  final TextEditingController controller;
  final String? hint;
  final Ico? icon;
  final ValueChanged<String>? onSubmit;
  final ValueChanged<String>? onChange;
  final bool autofocus;
  final int lines;
  final FocusNode? focus;
  final bool secret;

  @override
  Widget build(BuildContext context) => Glass(
      radius: 24,
      padding: const EdgeInsets.symmetric(horizontal: 18),
      child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 48),
          child: Row(children: [
            if (icon != null) ...[Icn(icon!, size: 20), const SizedBox(width: 12)],
            Expanded(
                child: TextField(
                    controller: controller,
                    focusNode: focus,
                    autofocus: autofocus,
                    minLines: 1,
                    maxLines: lines,
                    onSubmitted: onSubmit,
                    onChanged: onChange,
                    autocorrect: false,
                    obscureText: secret,
                    enableSuggestions: !secret,
                    enableIMEPersonalizedLearning: !secret,
                    style: const TextStyle(fontSize: 15, color: Colors.white),
                    decoration: InputDecoration(
                        border: InputBorder.none,
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(vertical: 12),
                        hintText: hint,
                        hintStyle: const TextStyle(color: Tint.muted)))),
          ])));
}

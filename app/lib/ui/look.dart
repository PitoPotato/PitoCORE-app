import 'dart:async';

import 'package:flutter/widgets.dart';

import '../core/i18n.dart';

/// The colours of areas and machines. Green, yellow and red are kept for states.
enum Hue {
  orange(Color(0xffffa552), Color(0xffff6a00)),
  rose(Color(0xffffa3ba), Color(0xffff5f8a)),
  fuchsia(Color(0xfffbb0f2), Color(0xffe069dc)),
  violet(Color(0xffccb3ff), Color(0xff9b78ff)),
  indigo(Color(0xffb3bbff), Color(0xff8089ff)),
  blue(Color(0xff86c8ff), Color(0xff4a9bff)),
  cyan(Color(0xff86ebfa), Color(0xff22bcd8)),
  teal(Color(0xff84ecd6), Color(0xff1fb59c)),
  slate(Color(0xffd3d9e6), Color(0xff98a3bd));

  const Hue(this.light, this.deep);

  String get title => switch (this) {
      orange => tr('Orange'),
      rose => tr('Pink'),
      fuchsia => tr('Fuchsia'),
      violet => tr('Violet'),
      indigo => tr('Indigo'),
      blue => tr('Blue'),
      cyan => tr('Cyan'),
      teal => tr('Teal'),
      slate => tr('Silver'),
    };
  final Color light, deep;

  /// Text on the lit surface.
  Color get ink => Color.lerp(deep, const Color(0xff000000), .87)!;

  LinearGradient get gradient => LinearGradient(
      begin: const Alignment(-.35, -1), end: const Alignment(.35, 1), colors: [light, deep]);

  static Hue? named(String? name) => values.where((h) => h.name == name).firstOrNull;
}

/// The colour of this part of the app and how much of it moves.
class Look extends InheritedWidget {
  const Look({super.key, required this.hue, this.only, this.motion = 2, required super.child});

  final Hue hue;

  /// The one colour of the whole app, when the person wants that.
  final Hue? only;

  /// 0 is still, 1 only fades, 2 is everything.
  final int motion;

  static const _plain = Look(hue: Hue.orange, child: SizedBox.shrink());

  static Look _of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<Look>() ?? _plain;

  /// The colour to draw with. A person's single colour wins over [asked].
  static Hue hueOf(BuildContext context, [Hue? asked]) {
    final look = _of(context);
    return look.only ?? asked ?? look.hue;
  }

  static int motionOf(BuildContext context) => MediaQuery.disableAnimationsOf(context) ? 0 : _of(context).motion;

  static Duration time(BuildContext context, int milliseconds) =>
      motionOf(context) == 0 ? Duration.zero : Duration(milliseconds: milliseconds);

  @override
  bool updateShouldNotify(Look old) => old.hue != hue || old.only != only || old.motion != motion;
}

/// Gives a part of the app its colour.
class Tinted extends StatelessWidget {
  const Tinted(this.hue, {super.key, required this.child});

  final Hue? hue;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final look = Look._of(context);
    return hue == null ? child : Look(hue: hue!, only: look.only, motion: look.motion, child: child);
  }
}

/// Brings a page in. Its [Appear] parts follow one after another. Nothing runs once it is there.
class Enter extends StatefulWidget {
  const Enter({super.key, required this.child});

  final Widget child;

  @override
  State<Enter> createState() => _EnterState();
}

class _EnterState extends State<Enter> with SingleTickerProviderStateMixin {
  late final _run = AnimationController(vsync: this, duration: const Duration(milliseconds: 520));
  late final _fade = CurvedAnimation(parent: _run, curve: const Interval(0, .4, curve: Curves.easeOut));
  late final _rise = CurvedAnimation(parent: _run, curve: const Interval(0, .7, curve: Curves.easeOutCubic));

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (Look.motionOf(context) == 0) {
      _run.value = 1;
    } else if (_run.isDismissed) {
      _run.forward();
    }
  }

  @override
  void dispose() {
    _fade.dispose();
    _rise.dispose();
    _run.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final still = Look.motionOf(context) < 2;
    return _Entering(
        run: _run,
        child: FadeTransition(
            opacity: _fade,
            child: AnimatedBuilder(
                animation: _rise,
                builder: (context, child) =>
                    Transform.translate(offset: Offset(0, still ? 0 : 14 * (1 - _rise.value)), child: child),
                child: widget.child)));
  }
}

class _Entering extends InheritedWidget {
  const _Entering({required this.run, required super.child});

  final Animation<double> run;

  @override
  bool updateShouldNotify(_Entering old) => old.run != run;
}

/// One part of a page that comes in a little after the part before it.
class Appear extends StatelessWidget {
  const Appear(this.index, {super.key, required this.child});

  final int index;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final run = context.dependOnInheritedWidgetOfExactType<_Entering>()?.run;
    if (run == null || Look.motionOf(context) < 2) return child;
    final start = index.clamp(0, 6) * .08;
    final curve = Interval(start, start + .5, curve: Curves.easeOutCubic);
    return AnimatedBuilder(
        animation: run,
        child: child,
        builder: (context, child) {
          final at = curve.transform(run.value);
          return Opacity(opacity: at, child: Transform.translate(offset: Offset(0, 18 * (1 - at)), child: child));
        });
  }
}

/// A ring that spreads now and then around something that is working or waiting.
/// It rests between two beats and while the window is not in front, so that an idle app stays idle.
class Beat extends StatefulWidget {
  const Beat({super.key, this.on = true, required this.color, this.radius, required this.child});

  final bool on;
  final Color color;
  final double? radius;
  final Widget child;

  @override
  State<Beat> createState() => _BeatState();
}

class _BeatState extends State<Beat> with SingleTickerProviderStateMixin {
  late final _run = AnimationController(vsync: this, duration: const Duration(milliseconds: 800));
  Timer? _timer;

  void _set() {
    final on = widget.on && Look.motionOf(context) == 2;
    if (!on) {
      _timer?.cancel();
      _timer = null;
      _run.value = 0;
    } else {
      _timer ??= Timer.periodic(const Duration(seconds: 6), (_) {
        final life = WidgetsBinding.instance.lifecycleState;
        if (life == null || life == AppLifecycleState.resumed) _run.forward(from: 0);
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _set();
  }

  @override
  void didUpdateWidget(Beat old) {
    super.didUpdateWidget(old);
    _set();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _run.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      RepaintBoundary(child: CustomPaint(painter: _Ring(_run, widget.color, widget.radius), child: widget.child));
}

class _Ring extends CustomPainter {
  _Ring(this.run, this.color, this.radius) : super(repaint: run);

  final Animation<double> run;
  final Color color;
  final double? radius;

  @override
  void paint(Canvas canvas, Size size) {
    final at = run.value;
    if (at == 0 || at == 1) return;
    final shape = RRect.fromRectAndRadius(Offset.zero & size, Radius.circular(radius ?? size.shortestSide / 2));
    canvas.drawRRect(
        shape.inflate(9 * Curves.easeOut.transform(at)),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.5 * (1 - at)
          ..color = color.withValues(alpha: .8 * (1 - at)));
  }

  @override
  bool shouldRepaint(_Ring old) => old.color != color || old.radius != radius;
}

/// A number that runs to its new value.
class Count extends StatelessWidget {
  const Count(this.value, {super.key, this.unit = '', this.style});

  final double? value;
  final String unit;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) => value == null
      ? Text('–', style: style)
      : TweenAnimationBuilder(
          tween: Tween<double>(begin: Look.motionOf(context) == 0 ? value : 0, end: value),
          duration: Look.time(context, 700),
          curve: Curves.easeOutCubic,
          builder: (context, now, _) => Text('${now.round()}$unit', style: style));
}

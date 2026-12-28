import 'package:flutter/widgets.dart';

/// The line icons of the approved design, on a 24 by 24 grid.
enum Ico {
  bell('M6 16V11a6 6 0 0 1 12 0v5l2 2H4zM10 21h4'),
  server('M4 4h16v7H4zM4 13h16v7H4zM8 7.5h.01M8 16.5h.01'),
  backup('M4 5h16v4H4zM5 9v11h14V9M10 13h4'),
  qr('M4 4h6v6H4zM14 4h6v6h-6zM4 14h6v6H4zM14 14h2v2h-2zM18 14h2M14 19v1M18 18h2v2h-2z'),
  backtab('M4 5v14M20 12H8M13 7l-5 5 5 5'),
  screen('M3 4h18v12H3zM8 21h8M12 16v5'),
  next('M9 5l7 7-7 7'),
  back('M15 5l-7 7 7 7'),
  layers('M12 3l9 5-9 5-9-5zM3 13l9 5 9-5'),
  bot('M5 8h14v10H5zM12 4v4M9 13h.01M15 13h.01'),
  share('M3.5 12a2.5 2.5 0 1 0 5 0a2.5 2.5 0 1 0-5 0M15.5 6a2.5 2.5 0 1 0 5 0a2.5 2.5 0 1 0-5 0'
      'M15.5 18a2.5 2.5 0 1 0 5 0a2.5 2.5 0 1 0-5 0M8.3 11l7.4-4M8.3 13l7.4 4'),
  restart('M4 12a8 8 0 1 0 3-6M4 4v5h5'),
  home('M3 11l9-8 9 8v9a1 1 0 0 1-1 1h-5v-6H9v6H4a1 1 0 0 1-1-1z'),
  folder('M3 6a1 1 0 0 1 1-1h5l2 3h9a1 1 0 0 1 1 1v9a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1z'),
  terminal('M4 6l6 6-6 6M12 18h8'),
  spark('M11 3l2 6 6 2-6 2-2 6-2-6-6-2 6-2zM19 16v5M16.5 18.5h5'),
  search('M5 11a6 6 0 1 0 12 0a6 6 0 1 0-12 0M16 16l5 5'),
  lock('M6 11h12v9H6zM8 11V8a4 4 0 0 1 8 0v3'),
  unlock('M6 11h12v9H6zM8 11V8a4 4 0 0 1 8 0'),
  image('M4 5h16v14H4zM4 16l5-5 4 4 3-3 4 4'),
  file('M6 3h8l4 4v14H6zM14 3v5h4'),
  up('M12 19V5M6 11l6-6 6 6'),
  down('M12 5v14M6 13l6 6 6-6'),
  left('M19 12H5M11 6l-6 6 6 6'),
  right('M5 12h14M13 6l6 6-6 6'),
  split('M3 4h18v16H3zM3 12h18'),
  clipboard('M8 5H5v16h14V5h-3M8 3h8v4H8z'),
  clip('M20 11l-8 8a5 5 0 0 1-7-7l8-8a3.3 3.3 0 0 1 5 5l-8 8a1.7 1.7 0 0 1-2.5-2.5L14 8'),
  keyboard('M3 6h18v12H3zM7 10h.01M12 10h.01M17 10h.01M8 14h8'),
  send('M21 3L10 14M21 3l-7 18-4-7-7-4z'),
  code('M8 7l-5 5 5 5M16 7l5 5-5 5'),
  power('M12 3v9M6 7a8 8 0 1 0 12 0'),
  close('M6 6l12 12M18 6L6 18'),
  stop('M7 7h10v10H7z'),
  tune('M4 7h10M18 7h2M4 17h2M10 17h10M14 7a2 2 0 1 0 4 0a2 2 0 1 0-4 0M6 17a2 2 0 1 0 4 0a2 2 0 1 0-4 0'),
  plus('M12 5v14M5 12h14'),
  swap('M8 9l4-5 4 5M8 15l4 5 4-5'),
  minus('M5 12h14'),
  gear('M12 8.8a3.2 3.2 0 1 0 0 6.4a3.2 3.2 0 1 0 0-6.4M12 3v3M12 18v3M3 12h3M18 12h3M5.6 5.6l2.1 2.1M16.3 16.3l2.1 2.1M5.6 18.4l2.1-2.1M16.3 7.7l2.1-2.1'),
  warning('M12 3L2 20h20zM12 10v4M12 17v.5'),
  check('M4 12l5 6L20 6'),
  battery('M3 7h15v10H3zM21 10.5v3M6.5 10v4M10 10v4'),
  chip('M6 6h12v12H6zM10 2v4M14 2v4M10 18v4M14 18v4M2 10h4M2 14h4M18 10h4M18 14h4'),
  chart('M4 4v16h16M8 14l4-5 3 3 5-6'),
  edit('M4 20l1-5L16 4l4 4L9 19z'),
  trash('M4 7h16M9 7V4h6v3M6 7l1 14h10l1-14'),
  more('M5 12h.01M12 12h.01M19 12h.01');

  const Ico(this.data);

  final String data;

  static final _paths = <Ico, Path>{};
  Path get path => _paths[this] ??= parsePath(data);
}

/// Reads the few SVG commands the icons use.
Path parsePath(String data) {
  final tokens = RegExp(r'[a-zA-Z]|-?(?:\d+\.?\d*|\.\d+)').allMatches(data).map((m) => m[0]!).toList();
  final path = Path();
  var i = 0, command = '';
  var at = Offset.zero, start = Offset.zero;
  double next() => double.parse(tokens[i++]);
  Offset point(bool relative) {
    final p = Offset(next(), next());
    return relative ? at + p : p;
  }

  while (i < tokens.length) {
    if (RegExp('[a-zA-Z]').hasMatch(tokens[i])) command = tokens[i++];
    final relative = command == command.toLowerCase();
    switch (command.toUpperCase()) {
      case 'M':
        at = start = point(relative);
        path.moveTo(at.dx, at.dy);
        command = relative ? 'l' : 'L';
      case 'L':
        at = point(relative);
        path.lineTo(at.dx, at.dy);
      case 'H':
        at = Offset(next() + (relative ? at.dx : 0), at.dy);
        path.lineTo(at.dx, at.dy);
      case 'V':
        at = Offset(at.dx, next() + (relative ? at.dy : 0));
        path.lineTo(at.dx, at.dy);
      case 'A':
        final radius = Radius.elliptical(next(), next()), turn = next();
        final large = next() == 1, clockwise = next() == 1;
        at = point(relative);
        path.arcToPoint(at, radius: radius, rotation: turn, largeArc: large, clockwise: clockwise);
      case 'Z':
        path.close();
        at = start;
      default:
        throw FormatException('Unknown path command $command');
    }
  }
  return path;
}

class Icn extends StatelessWidget {
  const Icn(this.icon, {super.key, this.size = 20, this.color});

  final Ico icon;
  final double size;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final paint = CustomPaint(
        size: Size.square(size), painter: _IconPainter(icon, color ?? DefaultTextStyle.of(context).style.color!));
    final mirror = (icon == Ico.back || icon == Ico.next) && Directionality.of(context) == TextDirection.rtl;
    return mirror ? Transform.flip(flipX: true, child: paint) : paint;
  }
}

class _IconPainter extends CustomPainter {
  _IconPainter(this.icon, this.color);

  final Ico icon;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(size.width / 24);
    canvas.drawPath(
        icon.path,
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.8
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round);
  }

  @override
  bool shouldRepaint(_IconPainter old) => old.icon != icon || old.color != color;
}

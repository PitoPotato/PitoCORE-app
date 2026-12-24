import 'package:material_ui/material_ui.dart';

import '../core/i18n.dart';

/// Dark squares on white with the quiet border that scanners need.
class QrCode extends StatelessWidget {
  const QrCode(this.rows, {super.key});

  final List<String> rows;

  @override
  Widget build(BuildContext context) => Semantics(
    label: tr('Pairing QR code'),
    child: Container(
      width: 264,
      height: 264,
      decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(18)),
      child: CustomPaint(painter: _QrPainter(rows)),
    ),
  );
}

class _QrPainter extends CustomPainter {
  const _QrPainter(this.rows);

  final List<String> rows;

  @override
  void paint(Canvas canvas, Size size) {
    final cell = size.width / (rows.length + 8), ink = Paint()..color = Colors.black;
    final squares = Path();
    for (final (y, row) in rows.indexed) {
      for (var x = 0; x < row.length; x++) {
        if (row[x] == '1') squares.addRect(Rect.fromLTWH((x + 4) * cell, (y + 4) * cell, cell, cell));
      }
    }
    canvas.drawPath(squares, ink);
  }

  @override
  bool shouldRepaint(_QrPainter old) => old.rows != rows;
}

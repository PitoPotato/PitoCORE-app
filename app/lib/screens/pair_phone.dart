import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/this_pc.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';

/// Tests put their own in place.
ThisPc Function() thisPc = ThisPc.new;

Future<void> pairPhone(BuildContext context) =>
    sheet<void>(context, title: 'Cho điện thoại điều khiển PC này', builder: (_) => const PhoneForm());

/// Opens the form. Null where the app does not run on a PC.
Widget? phoneItem(BuildContext context) => defaultTargetPlatform != TargetPlatform.windows
    ? null
    : Item(
        icon: Ico.qr,
        title: 'Cho điện thoại điều khiển PC này',
        detail: 'Hiện mã QR để ghép ngay trong app.',
        lines: 2,
        end: const Icn(Ico.next),
        onTap: () => pairPhone(context));

/// Pairs a phone with the core on this PC: what it may do, the QR code, then the six digits.
class PhoneForm extends StatefulWidget {
  const PhoneForm({super.key});

  @override
  State<PhoneForm> createState() => _PhoneFormState();
}

class _PhoneFormState extends State<PhoneForm> {
  final _pc = thisPc();
  final _allowed = {'control', 'files', 'terminal'};
  StreamSubscription<PairStep>? _steps;
  PairStep? _step;

  /// What the app is busy with.
  String? _busy, _problem;
  var _copied = false;

  @override
  void dispose() {
    _steps?.cancel();
    _pc.close();
    super.dispose();
  }

  void _pair({bool patient = false}) {
    final since = Stopwatch()..start();
    void open() {
      _steps = _pc.pair(_allowed).listen((step) {
        if (!mounted) return;
        // The core needs a moment after it was started.
        if (patient && step is PairFailed && step.reason == PairProblem.stopped && since.elapsed.inSeconds < 20) {
          Timer(const Duration(seconds: 1), () => mounted ? open() : null);
          return;
        }
        setState(() {
          _busy = null;
          _step = step;
        });
      });
    }

    setState(() {
      _busy = 'Đang tạo mã…';
      _step = _problem = null;
      _copied = false;
    });
    open();
  }

  void _again() {
    _steps?.cancel();
    _pc.close();
    setState(() => _step = _busy = _problem = null);
  }

  Future<void> _work(String text, Future<void> Function() work) async {
    setState(() {
      _busy = text;
      _problem = null;
    });
    try {
      await work();
      if (mounted) _pair(patient: true);
    } on Exception catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = null;
        _problem = '$error';
      });
    }
  }

  Widget _page(List<Widget> children) =>
      Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 12, children: children);

  Widget _choose() => _page([
        const Text('Điện thoại và PC phải cùng đăng nhập một mạng Tailscale. Chọn việc điện thoại được làm:'),
        Column(children: ruled([
          for (final (name, icon, title, detail) in const [
            ('control', Ico.tune, 'Điều khiển', 'Đổi cài đặt lõi, sao lưu, cập nhật.'),
            ('files', Ico.folder, 'File', 'Xem, sửa, tải lên và xóa file của bạn.'),
            ('terminal', Ico.terminal, 'Terminal', 'Chạy lệnh bằng tài khoản Windows của bạn.'),
          ])
            SwitchItem(
                icon: icon,
                title: title,
                detail: detail,
                on: _allowed.contains(name),
                onChange: (on) => setState(() => on ? _allowed.add(name) : _allowed.remove(name))),
        ])),
        const Text('Điện thoại luôn xem được tình trạng của PC.', style: small),
        Act('Hiện mã QR', icon: Ico.qr, primary: true, onTap: _pair),
      ]);

  Widget _shown(PairShown step) => _page([
        const Text('Mở PitoCORE trên điện thoại, bấm "Ghép với PC hoặc máy chủ" rồi quét mã này. Mã dùng được 5 phút.'),
        Center(child: QrCode(step.qr)),
        Act(_copied ? 'Đã chép' : 'Chép liên kết', icon: _copied ? Ico.check : Ico.clipboard, onTap: () async {
          await Clipboard.setData(ClipboardData(text: step.link));
          if (mounted) setState(() => _copied = true);
        }),
        const Text('Liên kết dùng cho PC khác. Đừng gửi mã hay liên kết cho người khác.', style: small),
        Act('Hủy', onTap: _again),
      ]);

  Widget _claimed(PairClaimed step) => _page([
        Text('${step.name} muốn ghép với PC này. So sáu số này với số trên thiết bị đó:'),
        Semantics(
            label: 'Mã ${step.code.split('').join(' ')}',
            excludeSemantics: true,
            child: Text(step.code.length == 6 ? '${step.code.substring(0, 3)} ${step.code.substring(3)}' : step.code,
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 42, fontWeight: FontWeight.w700, letterSpacing: 4, height: 1.2))),
        Act('Giống nhau, cho ghép', icon: Ico.check, primary: true, onTap: () {
          setState(() => _busy = 'Đang ghép…');
          _pc.answer(true);
        }),
        Act('Không giống, từ chối', onTap: () {
          _pc.answer(false);
          _again();
        }),
      ]);

  Widget _failed(PairProblem reason) => switch (reason) {
        PairProblem.missing => _page([
            const Text('PC này chưa cài lõi PitoCORE, phần để thiết bị khác điều khiển được nó.'),
            if (_pc.canInstall) ...[
              const Text('Một cửa sổ sẽ mở ra, nói rõ từng thứ sắp cài rồi hỏi bạn.', style: small),
              Act('Cài lõi', icon: Ico.down, primary: true,
                  onTap: () => _work('Hãy làm theo cửa sổ vừa mở. App chờ ở đây.', _pc.install)),
            ] else
              const Text('Hãy chạy lại PitoCORE-Setup.exe và chọn "Điều khiển chính PC này".', style: small),
          ]),
        PairProblem.old => _page([
            const Text('Lõi trên PC này là bản cũ, chưa ghép được từ app.'),
            if (_pc.canInstall) ...[
              const Text('Thiết bị đã ghép và cài đặt được giữ. Lõi tạm dừng khoảng một phút, terminal đang mở qua lõi sẽ đóng.',
                  style: small),
              Act('Cập nhật lõi', icon: Ico.down, primary: true, onTap: () => _work('Đang cập nhật lõi…', _pc.update)),
            ] else
              const Text('Hãy chạy lại PitoCORE-Setup.exe và chọn "Điều khiển chính PC này".', style: small),
          ]),
        PairProblem.stopped => _page([
            const Text('Lõi PitoCORE trên PC này đang tắt.'),
            Act('Bật lõi', icon: Ico.power, primary: true, onTap: () => _work('Đang bật lõi…', _pc.start)),
          ]),
        PairProblem.noAddress => _page([
            const Text('Lõi trên PC này chưa có địa chỉ Tailscale nên điện thoại chưa vào được.'),
            const Text('Cách đặt có trong hướng dẫn cài, mục "Điều khiển chính PC này".', style: small),
          ]),
        PairProblem.expired => _page([
            const Text('Mã đã hết hạn.'),
            Act('Tạo mã mới', icon: Ico.restart, primary: true, onTap: _pair),
          ]),
        PairProblem.failed => _page([
            const Text('Chưa ghép được. Lõi trên PC này không trả lời đúng.'),
            Act('Thử lại', icon: Ico.restart, primary: true, onTap: _pair),
          ]),
      };

  @override
  Widget build(BuildContext context) {
    final step = _step, busy = _busy, problem = _problem;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (busy != null)
        Semantics(
            liveRegion: true,
            child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 28), child: Text(busy, textAlign: TextAlign.center)))
      else
        switch (step) {
          null => _choose(),
          PairShown() => _shown(step),
          PairClaimed() => _claimed(step),
          PairFailed() => _failed(step.reason),
          PairDone() => _page([
              const Item(icon: Ico.check, lit: true, title: 'Đã ghép xong', detail: 'PC này đã có trong app trên thiết bị kia.', lines: 2),
              Act('Xong', primary: true, onTap: () => Navigator.pop(context)),
            ]),
        },
      if (problem != null) ...[
        const SizedBox(height: 12),
        Text(problem, style: const TextStyle(color: Tint.removed)),
      ],
    ]);
  }
}

/// Dark squares on white with the quiet border that scanners need.
class QrCode extends StatelessWidget {
  const QrCode(this.rows, {super.key});

  final List<String> rows;

  @override
  Widget build(BuildContext context) => Semantics(
      label: 'Mã QR để ghép',
      child: Container(
          width: 264,
          height: 264,
          decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(18)),
          child: CustomPaint(painter: _QrPainter(rows))));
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

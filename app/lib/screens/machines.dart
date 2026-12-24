import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/app_state.dart';
import '../core/app_updates.dart' show publicSource;
import '../core/live.dart';
import '../core/pairing.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/nav.dart';
import 'pair_phone.dart';

const _wakeGuide = 'https://github.com/PitoPotato/PitoCORE-app/blob/main/docs/core-windows.md#wake-on-lan';

class WakeButton extends StatelessWidget {
  const WakeButton(this.live, {super.key});

  final Live live;

  @override
  Widget build(BuildContext context) {
    final addresses = live.api.machine.network.where((row) => row['wired'] == true).toList();
    if (live.problem?.code != 'offline' || addresses.isEmpty) return const SizedBox.shrink();
    final state = Scope.read(context);
    final target = (addresses.where((row) => row['up'] == true).firstOrNull ?? addresses.first)['mac'] as String;
    return Act('Bật máy', icon: Ico.power, onTap: () => sheet<void>(context,
        title: 'Bật ${live.api.machine.name}',
        builder: (_) => _WakePrompt(state, live, target)));
  }
}

class _WakePrompt extends StatefulWidget {
  const _WakePrompt(this.app, this.target, this.mac);

  final AppState app;
  final Live target;
  final String mac;

  @override
  State<_WakePrompt> createState() => _WakePromptState();
}

class _WakePromptState extends State<_WakePrompt> {
  Timer? _poll, _deadline;
  var _busy = false, _probing = false;
  String? _status;

  @override
  void dispose() {
    _cancel();
    super.dispose();
  }

  void _cancel() {
    _poll?.cancel();
    _deadline?.cancel();
  }

  void _finish(String status) {
    _cancel();
    if (mounted) {
      setState(() {
        _busy = false;
        _status = status;
      });
    }
  }

  Future<void> _send() async {
    setState(() {
      _busy = true;
      _status = 'Đang gửi tín hiệu…';
    });
    final target = widget.target, machine = target.api.machine;
    final candidates = [
      for (final peer in widget.app.machines)
        if (peer.id != machine.id) widget.app.liveOf(peer),
    ].where((peer) =>
        peer.problem == null && peer.core?.has('wake') == true && peer.api.can('control')).toList();
    final previous = candidates.indexWhere((peer) => peer.api.machine.id == machine.wakeRelay);
    if (previous > 0) candidates.insert(0, candidates.removeAt(previous));
    String? failure;
    for (final peer in candidates) {
      if (!mounted) return;
      try {
        await peer.api.call('POST', '/wake', body: {'mac': widget.mac});
      } on ApiError catch (error) {
        failure = '$error';
        if (const {'offline', 'wake_unavailable', 'wake_rate'}.contains(error.code)) continue;
        _finish(failure);
        return;
      }
      if (!mounted) return;
      setState(() => _status = 'Đã gửi qua ${peer.api.machine.name}. Đang chờ máy…');
      _deadline = Timer(const Duration(minutes: 3), () => _finish('Đã chờ 3 phút mà máy chưa trả lời.'));
      _poll = Timer.periodic(const Duration(seconds: 4), (_) async {
        if (_probing) return;
        _probing = true;
        try {
          await target.refresh();
          if (!mounted || _deadline?.isActive != true || target.problem != null || target.machine == null) return;
          widget.app.rememberWakeRelay(machine, peer.api.machine);
          _finish('Máy đã kết nối.');
        } finally {
          _probing = false;
        }
      });
      return;
    }
    _finish(failure ?? 'Chưa có máy gửi đang kết nối và được cấp quyền bật máy.');
  }

  @override
  Widget build(BuildContext context) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 10, children: [
        const Text('Bật Wake-on-LAN trong BIOS và Windows. Cắm dây mạng và dùng một máy gửi trong cùng mạng nhà.'),
        Act('Hướng dẫn Wake-on-LAN', onTap: () => attempt(context, () => widget.app.device.open(_wakeGuide))),
        if (_status != null) Semantics(liveRegion: true, child: Text(_status!)),
        Act('Gửi tín hiệu bật máy', primary: true, icon: Ico.power,
            onTap: _busy || widget.target.problem == null ? null : _send),
      ]);
}

class RemoteScreenButton extends StatelessWidget {
  const RemoteScreenButton(this.live, {super.key});

  final Live live;

  @override
  Widget build(BuildContext context) {
    if (!Platform.isAndroid || live.problem != null || live.core?.has('remote_screen') != true ||
        !live.api.can('control')) {
      return const SizedBox.shrink();
    }
    return Act('Xem màn hình', icon: Ico.screen, onTap: () => attempt(context, () async {
      final device = Scope.read(context).device;
      final screen = await live.api.get('/machine/screen');
      if (!context.mounted) return;
      if (screen['installed'] != true) {
        say(context, 'Cài RustDesk trên máy Windows rồi mở RustDesk ở đó.');
        return;
      }
      final id = screen['id'];
      if (id is! String || !RegExp(r'^[a-zA-Z0-9_-]{3,64}$').hasMatch(id)) {
        say(context, 'Mở RustDesk trên máy Windows để lấy ID rồi thử lại.');
        return;
      }
      try {
        await device.open('rustdesk://connect/$id');
      } on Exception {
        if (context.mounted) say(context, 'Cài hoặc cập nhật RustDesk trên điện thoại Android rồi thử lại.');
      }
    }));
  }
}

/// With [scan], a phone goes straight to its camera.
Future<void> pairMachine(BuildContext context, {String? link, bool scan = false}) =>
    sheet<void>(context, title: 'Ghép máy mới', builder: (_) => PairForm(link: link, scan: scan));

/// Scans the code that a PC or a server shows.
class ScanItem extends StatelessWidget {
  const ScanItem({super.key});

  @override
  Widget build(BuildContext context) => Item(
      icon: Ico.qr,
      lit: true,
      title: 'Ghép với PC hoặc máy chủ',
      detail: 'Quét mã QR hiện trên máy đó.',
      lines: 2,
      end: const Icn(Ico.next),
      onTap: () => pairMachine(context, scan: true));
}

/// Lists the machines, to make another one current without leaving the page.
Future<void> pickMachine(BuildContext context) => sheet<void>(context, title: 'Chọn máy', builder: (dialog) {
      final state = Scope.of(dialog), nav = NavScope.read(context);
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        for (final machine in state.machines)
          () {
            final live = state.liveOf(machine);
            return Item(
                icon: Ico.server,
                hue: machineHue(state, machine),
                lit: machine == state.selected,
                title: machine.name,
                detail: live.problem != null ? '${live.problem}' : '${live.machine?['os'] ?? 'Đang kết nối…'}',
                end: machine == state.selected ? const Icn(Ico.check) : null,
                onTap: () {
                  Navigator.pop(dialog);
                  enter(context, machine, nav.section.ofApp ? Section.overview : nav.section);
                });
          }(),
        const Padding(padding: EdgeInsets.symmetric(vertical: 8), child: Rule()),
        Row(children: [
          Expanded(
              child: Act('Quản lý máy', icon: Ico.gear, onTap: () {
            Navigator.pop(dialog);
            nav.go(() {
              nav.section = Section.settings;
              nav.settings = 3;
            });
          })),
          const SizedBox(width: 10),
          Expanded(
              child: Act('Ghép máy mới', icon: Ico.plus, onTap: () {
            Navigator.pop(dialog);
            pairMachine(context);
          })),
        ]),
      ]);
    });

Future<void> machineMenu(BuildContext context, Machine machine) async {
  final state = Scope.read(context), nav = NavScope.read(context), api = state.liveOf(machine).api;
  final picked = await choose(context, machine.name, [
    if (api.unlocked.value && state.device.asks) ('lock', 'Khóa lại ngay', Ico.lock),
    ('rename', 'Đổi tên trong app', Ico.edit),
    ('color', 'Đổi màu', Ico.tune),
    ('remove', 'Bỏ máy khỏi app', Ico.trash),
  ]);
  if (picked == null || !context.mounted) return;
  switch (picked) {
    case 'lock':
      await attempt(context, api.lock);
      if (machine == state.selected) nav.forget();
    case 'rename':
      final name = await askText(context, 'Đổi tên', initial: machine.name);
      if (name != null) state.rename(machine, name);
    case 'color':
      await sheet<void>(context, title: 'Màu của ${machine.name}', builder: (context) {
        final state = Scope.of(context);
        return Swatches(machineHue(state, machine), onPick: (hue) => state.recolor(machine, hue.name));
      });
    case 'remove':
      final sure = await confirm(context, 'Bỏ ${machine.name}?',
          'Khóa của máy này trên thiết bị sẽ bị xóa. Muốn dùng lại phải ghép lại.', 'Bỏ máy');
      if (sure) {
        if (machine == state.selected) {
          await nav.go(() {
            nav.forget();
            nav.section = Section.main;
          });
        }
        await state.remove(machine);
      }
  }
}

/// Every colour to pick from.
class Swatches extends StatelessWidget {
  const Swatches(this.chosen, {super.key, required this.onPick});

  final Hue? chosen;
  final ValueChanged<Hue> onPick;

  @override
  Widget build(BuildContext context) => Wrap(spacing: 10, runSpacing: 10, children: [
        for (final hue in Hue.values)
          Tap(
              onTap: () => onPick(hue),
              label: hue.title,
              selected: hue == chosen,
              radius: 24,
              child: Container(
                  width: 48,
                  height: 48,
                  decoration: BoxDecoration(
                      gradient: hue.gradient,
                      shape: BoxShape.circle,
                      border: Border.all(color: hue == chosen ? Colors.white : const Color(0x55ffffff), width: hue == chosen ? 3 : 1)),
                  child: hue == chosen ? Center(child: Icn(Ico.check, color: hue.ink)) : null)),
      ]);
}

/// What a new installation shows.
class WelcomeScreen extends StatelessWidget {
  const WelcomeScreen({super.key});

  @override
  Widget build(BuildContext context) => Center(
      child: SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(20, 24, 20, wide(context) ? 24 : 112),
          child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 440),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                const Center(child: Mark(84)),
                const SizedBox(height: 18),
                const Text('PitoCORE',
                    textAlign: TextAlign.center, style: TextStyle(fontSize: 26, fontWeight: FontWeight.w600)),
                const SizedBox(height: 8),
                const Text('Điều khiển máy chủ của bạn: terminal, AI, file và Docker ở một chỗ.',
                    textAlign: TextAlign.center, style: TextStyle(color: Tint.muted)),
                const SizedBox(height: 20),
                if (phoneItem(context) case final item?) ...[
                  Block(hue: Hue.violet, children: [item]),
                  const SizedBox(height: 14),
                ],
                const Block(title: 'Ghép với máy chủ', children: [PairForm()]),
                const SizedBox(height: 14),
                const Text('Thiết bị này và máy chủ phải cùng đăng nhập một mạng Tailscale.',
                    textAlign: TextAlign.center, style: small),
              ]))));
}

/// Where docs/core-setup.md installs the core. Its commands are not on the path.
const _command = '~/.local/share/pitocore-venv/bin/pitocore pair --allow control,files,terminal,agents,ports';

const _install = 'curl -fsSL $publicSource/latest/download/install.sh | bash';

class PairForm extends StatefulWidget {
  const PairForm({super.key, this.link, this.scan = false});

  final String? link;
  final bool scan;

  @override
  State<PairForm> createState() => _PairFormState();
}

class _PairFormState extends State<PairForm> {
  String? _copied;
  late final _text = TextEditingController(text: widget.link);
  Pairing? _pairing;
  String? _code, _problem;
  var _scanning = false;

  @override
  void initState() {
    super.initState();
    if (widget.scan) WidgetsBinding.instance.addPostFrameCallback((_) => mounted ? _scan() : null);
  }

  @override
  void dispose() {
    _pairing?.close();
    _text.dispose();
    super.dispose();
  }

  Future<void> _scan() async {
    setState(() {
      _scanning = true;
      _problem = null;
    });
    String? link, problem;
    try {
      link = await reach(Scope.read(context).device.scan);
    } on ApiError catch (error) {
      problem = '$error';
    }
    if (!mounted) return;
    // Said here, since a message at the bottom would be behind the sheet that holds this form.
    setState(() {
      _scanning = false;
      _problem = problem;
    });
    if (link == null) return;
    _text.text = link;
    await _pair();
  }

  Future<void> _paste() async {
    final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
    if (text != null) setState(() => _text.text = text.trim());
  }

  Future<void> _pair() async {
    final state = Scope.read(context), route = ModalRoute.of(context);
    Pairing? pairing;
    try {
      pairing = Pairing(PairLink.parse(_text.text), state.device);
      setState(() {
        _pairing = pairing;
        _problem = _code = null;
      });
      final code = await pairing.claim();
      if (!mounted) return;
      setState(() => _code = code);
      final machine = await pairing.approved();
      if (!mounted) return;
      if (machine == null) throw const ApiError('rejected');
      await state.add(machine);
      await pairing.close();
      _pairing = null;
      if (mounted && route is PopupRoute) Navigator.pop(context);
    } on ApiError catch (error) {
      await pairing?.close();
      if (!mounted) return;
      setState(() {
        _pairing = null;
        _code = null;
        _problem = error.code == 'rejected' ? 'Máy chủ đã từ chối ghép.' : '$error';
      });
    }
  }

  void _cancel() {
    _pairing?.close();
    setState(() => _pairing = _code = null);
  }

  Widget _copy(String label, String command) =>
      Act(_copied == command ? 'Đã chép' : label, icon: _copied == command ? Ico.check : Ico.clipboard, onTap: () async {
        await Clipboard.setData(ClipboardData(text: command));
        // Not a message at the bottom: this form can be in a sheet that covers it.
        if (mounted) setState(() => _copied = command);
      });

  @override
  Widget build(BuildContext context) {
    final code = _code;
    if (code != null) {
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        const Text('So sáu số này với số trên máy chủ. Giống nhau thì đồng ý ở máy chủ.'),
        const SizedBox(height: 16),
        Semantics(
            label: 'Mã ${code.split('').join(' ')}',
            excludeSemantics: true,
            child: Text('${code.substring(0, 3)} ${code.substring(3)}',
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 42, fontWeight: FontWeight.w700, letterSpacing: 4, height: 1.2))),
        const SizedBox(height: 12),
        const Text('Đang chờ máy chủ đồng ý…', textAlign: TextAlign.center, style: small),
        const SizedBox(height: 16),
        Act('Hủy', onTap: _cancel),
      ]);
    }
    final busy = _pairing != null;
    final problem = _problem == null
        ? null
        : Semantics(liveRegion: true, child: Text(_problem!, style: const TextStyle(color: Tint.removed)));
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (onPhone) ...[
        Act(_scanning ? 'Đang mở trình quét…' : 'Quét mã', icon: Ico.qr, primary: _text.text.isEmpty,
            onTap: busy || _scanning ? null : _scan),
        const SizedBox(height: 10),
        if (problem != null) ...[problem, const SizedBox(height: 10)],
        const Text('Trên PC Windows: mở PitoCORE, bấm "Cho điện thoại điều khiển PC này" để hiện mã.', style: small),
        const SizedBox(height: 16),
      ],
      _Step(1, onPhone ? 'Với máy chủ Linux, chạy lệnh này để hiện mã' : 'Chạy lệnh này trên máy chủ'),
      const SizedBox(height: 8),
      const Well(_command),
      const SizedBox(height: 8),
      _copy('Chép lệnh', _command),
      const SizedBox(height: 12),
      const Text('Máy chủ Linux chưa có PitoCORE? Lệnh cài sẽ làm mọi thứ rồi hiện mã ghép.', style: small),
      const SizedBox(height: 8),
      _copy('Chép lệnh cài', _install),
      const SizedBox(height: 16),
      _Step(2, onPhone ? 'Quét mã hiện ra, hoặc dán liên kết' : 'Dán liên kết pitocore:// hiện ra'),
      const SizedBox(height: 8),
      Row(children: [
        Expanded(child: Field(_text, hint: 'pitocore://pair?…', onChange: (_) => setState(() {}))),
        const SizedBox(width: 8),
        Round(Ico.clipboard, label: 'Dán', onTap: _paste),
      ]),
      const SizedBox(height: 16),
      const _Step(3, 'So sáu số ở hai bên rồi đồng ý trên máy chủ'),
      const SizedBox(height: 8),
      Act(busy ? 'Đang ghép…' : 'Ghép',
          primary: !onPhone || _text.text.isNotEmpty, onTap: busy || _text.text.trim().isEmpty ? null : _pair),
      if (problem != null && !onPhone) ...[const SizedBox(height: 12), problem],
    ]);
  }
}

class _Step extends StatelessWidget {
  const _Step(this.number, this.text);

  final int number;
  final String text;

  @override
  Widget build(BuildContext context) => Row(children: [
        Pill('$number'),
        const SizedBox(width: 10),
        Expanded(child: Text(text, style: strong)),
      ]);
}

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/i18n.dart';
import '../core/app_state.dart';
import '../core/api.dart';
import '../core/this_pc.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/qr_code.dart';
import 'devices.dart';

export '../ui/qr_code.dart' show QrCode;

/// Tests put their own in place.
ThisPc Function() thisPc = ThisPc.new;

Future<void> pairPhone(BuildContext context) =>
    sheet<void>(context, title: tr('Let a phone control this PC'), builder: (_) => const _PhoneChoice());

class _PhoneChoice extends StatefulWidget {
  const _PhoneChoice();

  @override
  State<_PhoneChoice> createState() => _PhoneChoiceState();
}

class _PhoneChoiceState extends State<_PhoneChoice> {
  late final Future<Machine?> _local = _find(Scope.read(context));

  Future<Machine?> _find(AppState app) async {
    if (app.machines.isEmpty) return null;
    final pc = thisPc();
    try {
      final machine = app.machineOf(await pc.machineId());
      if (!mounted || machine == null || !machine.share || app.group.removed(machine)) return null;
      return await app.group.canOpenMailbox(app.liveOf(machine).api) ? machine : null;
    } on Exception {
      return null;
    } finally {
      pc.close();
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<Machine?>(
    future: _local,
    builder: (context, value) {
      if (value.connectionState != ConnectionState.done) return Text(tr('Checking the core on this PC…'));
      final machine = value.data;
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        machine == null ? const PhoneForm() : InviteDevicePage(machine: machine, single: const PhoneForm()),
        const _Paired(),
        const _Drives(),
      ]);
    },
  );
}

/// What a device may do on this PC.
Widget _switches(Set<String> allowed, void Function(VoidCallback) update) => Column(children: ruled([
      for (final (name, icon, title, detail) in [
        ('control', Ico.tune, tr('Control'), tr('Change core settings, run backups and update.')),
        ('files', Ico.folder, tr('Files'), tr('View, edit, upload and delete your files.')),
        ('terminal', Ico.terminal, tr('Terminal'), tr('Run commands as your Windows user.')),
        ('agents', Ico.spark, tr('AI'), tr('Read and continue Codex conversations and use Claude Remote Control.')),
      ])
        SwitchItem(
            icon: icon,
            title: title,
            detail: detail,
            on: allowed.contains(name),
            onChange: (on) => update(() => on ? allowed.add(name) : allowed.remove(name))),
    ]));

/// The devices already paired with this PC. Only its own Windows user can change what they may do.
class _Paired extends StatefulWidget {
  const _Paired();

  @override
  State<_Paired> createState() => _PairedState();
}

class _PairedState extends State<_Paired> {
  final _pc = thisPc();
  List<Json> _devices = const [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final devices = await _pc.devices();
      if (mounted) setState(() => _devices = devices ?? const []);
    } on Exception {
      // Pairing above says what is wrong with the core.
    }
  }

  Future<void> _change(Json device) async {
    final allowed = {...(device['permissions'] as List).cast<String>()};
    final save = await sheet<bool>(
      context,
      title: device['name'] as String,
      builder: (context) => StatefulBuilder(
        builder: (context, update) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 12, children: [
          _switches(allowed, update),
          Act(tr('Save'), primary: true, onTap: () => Navigator.pop(context, true)),
        ]),
      ),
    );
    if (save != true || !mounted) return;
    await attempt(context, () => _pc.allow(device['id'] as String, allowed));
    await _load();
  }

  @override
  Widget build(BuildContext context) => _devices.isEmpty
      ? const SizedBox.shrink()
      : Padding(
          padding: const EdgeInsets.only(top: 18),
          child: Block(title: tr('Devices paired with this PC'), children: ruled([
            for (final device in _devices)
              Item(
                icon: Ico.screen,
                title: device['name'] as String,
                detail: tr('Change permissions'),
                end: const Icn(Ico.next),
                onTap: () => _change(device),
              ),
          ])),
        );
}

/// Opens the form. Null where the app does not run on a PC.
Widget? phoneItem(BuildContext context) => defaultTargetPlatform != TargetPlatform.windows
    ? null
    : Item(
        icon: Ico.qr,
        title: tr('Let a phone control this PC'),
        detail: tr('Show a QR code to pair in the app.'),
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
  final _allowed = {'control', 'files', 'terminal', 'agents'};
  StreamSubscription<PairStep>? _steps;
  PairStep? _step;

  /// What the app is busy with.
  String Function()? _busy;
  Object? _problem;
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
      _busy = () => tr('Creating code…');
      _step = null;
      _problem = null;
      _copied = false;
    });
    open();
  }

  void _again() {
    _steps?.cancel();
    _pc.close();
    setState(() {
      _step = null;
      _busy = null;
      _problem = null;
    });
  }

  Future<void> _work(String Function() text, Future<void> Function() work) async {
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
        _problem = error;
      });
    }
  }

  Widget _page(List<Widget> children) =>
      Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 12, children: children);

  Widget _choose() => _page([
        Text(tr('The phone and PC must be signed in to the same Tailscale network. Choose what the phone can do:')),
        _switches(_allowed, setState),
        Text(tr('The phone can always see the PC\'s status.'), style: small),
        Act(tr('Show QR code'), icon: Ico.qr, primary: true, onTap: _pair),
      ]);

  Widget _shown(PairShown step) => _page([
        Text(tr('On your phone, open PitoCORE, select "Pair with a PC or server" and scan this code. The code is valid for 5 minutes.')),
        Center(child: QrCode(step.qr)),
        Act(_copied ? tr('Copied') : tr('Copy link'), icon: _copied ? Ico.check : Ico.clipboard, onTap: () async {
          await Clipboard.setData(ClipboardData(text: step.link));
          if (mounted) setState(() => _copied = true);
        }),
        Text(tr('Use the link on another PC. Keep the code and link private.'), style: small),
        Act(tr('Cancel'), onTap: _again),
      ]);

  Widget _claimed(PairClaimed step) => _page([
        Text(tr('{name} wants to pair with this PC. Compare these six digits with the ones on that device:', {'name': step.name})),
        Semantics(
            label: tr('Code {code}', {'code': step.code.split('').join(' ')}),
            excludeSemantics: true,
            child: Text(step.code.length == 6 ? '${step.code.substring(0, 3)} ${step.code.substring(3)}' : step.code,
                textDirection: TextDirection.ltr,
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 42, fontWeight: FontWeight.w700, letterSpacing: 4, height: 1.2))),
        Act(tr('They match, pair'), icon: Ico.check, primary: true, onTap: () {
          setState(() => _busy = () => tr('Pairing…'));
          _pc.answer(true);
        }),
        Act(tr('They differ, deny'), onTap: () {
          _pc.answer(false);
          _again();
        }),
      ]);

  Widget _failed(PairProblem reason) => switch (reason) {
        PairProblem.missing => _page([
            Text(tr('Install the PitoCORE core to let other devices control this PC.')),
            if (_pc.canInstall) ...[
              Text(tr('A window will show what will be installed and ask for confirmation.'), style: small),
              Act(tr('Install core'), icon: Ico.down, primary: true,
                  onTap: () => _work(() => tr('Follow the instructions in the new window. The app will wait here.'), _pc.install)),
            ] else
              Text(tr('Run PitoCORE-Setup.exe again and select "Control this PC".'), style: small),
          ]),
        PairProblem.old => _page([
            Text(tr('The core on this PC needs an update to pair from the app.')),
            if (_pc.canInstall) ...[
              Text(tr('Pairings and settings are kept. The core pauses for about a minute, and terminals opened through it will close.'),
                  style: small),
              Act(tr('Update core'), icon: Ico.down, primary: true, onTap: () => _work(() => tr('Updating core…'), _pc.update)),
            ] else
              Text(tr('Run PitoCORE-Setup.exe again and select "Control this PC".'), style: small),
          ]),
        PairProblem.stopped => _page([
            Text(tr('The PitoCORE core on this PC is off.')),
            Act(tr('Start core'), icon: Ico.power, primary: true, onTap: () => _work(() => tr('Starting core…'), _pc.start)),
          ]),
        PairProblem.noAddress => _page([
            Text(tr('This core needs a Tailscale address before the phone can connect.')),
            Text(tr('See "Control this PC" in the setup guide.'), style: small),
          ]),
        PairProblem.expired => _page([
            Text(tr('The code has expired.')),
            Act(tr('Create a new code'), icon: Ico.restart, primary: true, onTap: _pair),
          ]),
        PairProblem.failed => _page([
            Text(tr('Pairing failed. The core on this PC did not respond as expected.')),
            Act(tr('Try again'), icon: Ico.restart, primary: true, onTap: _pair),
          ]),
      };

  @override
  Widget build(BuildContext context) {
    final step = _step, busy = _busy?.call(), problem = _problem;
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
              Item(icon: Ico.check, lit: true, title: tr('Paired'), detail: tr('This PC now appears in the app on the other device.'), lines: 2),
              Act(tr('Finish'), primary: true, onTap: () => Navigator.pop(context)),
            ]),
        },
      if (problem != null) ...[
        const SizedBox(height: 12),
        Text(problem.toString(), style: const TextStyle(color: Tint.removed)),
      ],
    ]);
  }
}

/// Whether paired devices see the whole PC or only the user's folder. Only its own Windows user can change it.
class _Drives extends StatefulWidget {
  const _Drives();

  @override
  State<_Drives> createState() => _DrivesState();
}

class _DrivesState extends State<_Drives> {
  final _pc = thisPc();
  ({bool all, List<String> places})? _now;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final now = await _pc.drives();
      if (mounted) setState(() => _now = now);
    } on Exception {
      // An older core does not have this choice.
    }
  }

  Future<void> _change(bool on) async {
    setState(() => _busy = true);
    await attempt(context, () => _pc.allDrives(on));
    await _load();
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) => switch (_now) {
        null => const SizedBox.shrink(),
        (:final all, :final places) => Padding(
            padding: const EdgeInsets.only(top: 18),
            child: Block(title: tr('Files on this PC'), children: [
              SwitchItem(
                  icon: Ico.folder,
                  title: tr('All drives'),
                  detail: all
                      ? tr('Devices with the Files permission can open {places}.', {'places': places.join(', ')})
                      : tr('Devices with the Files permission only open your user folder. Turn on to add C:, D: and other built-in drives.'),
                  on: all,
                  onChange: _busy ? null : _change),
            ]),
          ),
      };
}

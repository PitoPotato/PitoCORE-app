import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/i18n.dart';
import '../core/api.dart';
import '../core/app_state.dart';
import '../core/app_updates.dart' show publicSource, repository;
import '../core/group_protocol.dart';
import '../core/live.dart';
import '../core/page_work.dart';
import '../core/pairing.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/nav.dart';
import 'pair_phone.dart';
import 'devices.dart';
import 'notices.dart';
import 'remedies.dart';

const _wakeGuide = '$repository/blob/main/docs/core-windows.md#wake-on-lan';

class WakeButton extends StatelessWidget {
  const WakeButton(this.live, {super.key});

  final Live live;

  @override
  Widget build(BuildContext context) {
    final addresses = live.api.machine.network.where((row) => row['wired'] == true).toList();
    if (live.problem?.code != 'offline' || addresses.isEmpty) return const SizedBox.shrink();
    final state = Scope.read(context);
    final target = (addresses.where((row) => row['up'] == true).firstOrNull ?? addresses.first)['mac'] as String;
    return Act(tr('Wake this machine'), icon: Ico.power, onTap: () => sheet<void>(context,
        title: tr('Wake {machine}', {'machine': live.api.machine.name}),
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
  PageWork? _poll;
  Timer? _deadline;
  var _busy = false, _probing = false;
  String Function()? _status;

  @override
  void dispose() {
    _cancel();
    super.dispose();
  }

  void _cancel() {
    _poll?.dispose();
    _poll = null;
    _deadline?.cancel();
  }

  void _finish(String Function() status) {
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
      _status = () => tr('Sending wake signal…');
    });
    final target = widget.target, machine = target.api.machine;
    final candidates = [
      for (final peer in widget.app.machines)
        if (peer.id != machine.id) widget.app.liveOf(peer),
    ].where((peer) =>
        peer.problem == null && peer.core?.has('wake') == true && peer.api.can('control')).toList();
    final previous = candidates.indexWhere((peer) => peer.api.machine.id == machine.wakeRelay);
    if (previous > 0) candidates.insert(0, candidates.removeAt(previous));
    ApiError? failure;
    for (final peer in candidates) {
      if (!mounted) return;
      try {
        await peer.api.call('POST', '/wake', body: {'mac': widget.mac});
      } on ApiError catch (error) {
        failure = error;
        if (const {'offline', 'wake_unavailable', 'wake_rate'}.contains(error.code)) continue;
        _finish(error.toString);
        return;
      }
      if (!mounted) return;
      setState(() => _status = () => tr('Wake signal sent via {machine}. Waiting for the machine…', {'machine': peer.api.machine.name}));
      _deadline = Timer(const Duration(minutes: 3), () => _finish(() => tr('The machine hasn\'t responded after 3 minutes.')));
      _poll = PageWork(widget.app.pageVisible, every: const Duration(seconds: 4), resume: () async {
        if (_probing) return;
        _probing = true;
        try {
          await target.refresh();
          if (!mounted || _deadline?.isActive != true || target.problem != null || target.machine == null) return;
          widget.app.rememberWakeRelay(machine, peer.api.machine);
          _finish(() => tr('The machine is connected.'));
        } finally {
          _probing = false;
        }
      })..start();
      return;
    }
    _finish(failure == null ? () => tr('No connected machine has permission to send a wake signal.') : failure.toString);
  }

  @override
  Widget build(BuildContext context) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 10, children: [
        Text(tr('Enable Wake-on-LAN in the BIOS and Windows. Connect an Ethernet cable and send the signal from a machine on the same home network.')),
        Act(tr('Wake-on-LAN guide'), onTap: () => attempt(context, () => widget.app.device.open(_wakeGuide))),
        if (_status != null) Semantics(liveRegion: true, child: Text(_status!())),
        Act(tr('Send wake signal'), primary: true, icon: Ico.power,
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
    return Act(tr('View screen'), icon: Ico.screen, onTap: () => attempt(context, () async {
      final device = Scope.read(context).device;
      final screen = await live.api.get('/machine/screen');
      if (!context.mounted) return;
      if (screen['installed'] != true) {
        say(context, tr('Install and open RustDesk on the Windows machine.'));
        return;
      }
      final id = screen['id'];
      if (id is! String || !RegExp(r'^[a-zA-Z0-9_-]{3,64}$').hasMatch(id)) {
        say(context, tr('Open RustDesk on the Windows machine to get its ID, then try again.'));
        return;
      }
      try {
        await device.open('rustdesk://connect/$id');
      } on Exception {
        if (context.mounted) say(context, tr('Install or update RustDesk on your Android phone, then try again.'));
      }
    }));
  }
}

/// A [link] comes from outside the app. With [scan], a phone goes straight to its camera.
/// On Windows the same place also lets a [phone] in.
Future<void> pairMachine(BuildContext context, {String? link, bool scan = false, bool phone = false}) async {
  if (link != null && groupLink(link)) {
    try {
      // Joining trusts the other side's devices, also on machines paired later. A web page must not start that.
      if (Scope.read(context).machines.isNotEmpty) throw const ApiError('join_outside');
      await openGroupLink(context, link);
    } on ApiError catch (error) {
      if (context.mounted) say(context, '$error');
    }
    return;
  }
  final both = defaultTargetPlatform == TargetPlatform.windows && link == null;
  await sheet<void>(context,
      title: tr('Pair a new machine'),
      width: both ? 520 : 460,
      builder: (_) => both ? _PairChoice(phone: phone) : PairForm(link: link, scan: scan));
}

/// Both directions of pairing on a PC. Leaving one ends what it had started.
class _PairChoice extends StatefulWidget {
  const _PairChoice({required this.phone});

  final bool phone;

  @override
  State<_PairChoice> createState() => _PairChoiceState();
}

class _PairChoiceState extends State<_PairChoice> {
  late var _phone = widget.phone;

  @override
  Widget build(BuildContext context) {
    Widget card(bool phone, Ico icon, String title) {
      final on = _phone == phone;
      final face = Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
          child: Column(mainAxisAlignment: MainAxisAlignment.center, spacing: 8, children: [
            Icn(icon, size: 24, color: on ? null : Look.hueOf(context).light),
            Text(title, textAlign: TextAlign.center, maxLines: 3, overflow: TextOverflow.ellipsis, style: strong),
          ]));
      return Expanded(
          child: Tap(
              onTap: () => setState(() => _phone = phone),
              selected: on,
              radius: 22,
              child: on ? Lit(radius: 22, child: face) : Glass(radius: 22, child: face)));
    }

    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      IntrinsicHeight(
          child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 10, children: [
        card(false, Ico.server, tr('Pair with a PC or server')),
        card(true, Ico.qr, tr('Let a phone control this PC')),
      ])),
      const SizedBox(height: 18),
      _phone ? const PhoneChoice() : const PairForm(),
    ]);
  }
}

/// Shows a new PC how to let a phone in. Null where the app does not run on a PC.
Widget? _phoneItem(BuildContext context) => defaultTargetPlatform != TargetPlatform.windows
    ? null
    : Item(
        icon: Ico.qr,
        title: tr('Let a phone control this PC'),
        detail: tr('Show a QR code to pair in the app.'),
        lines: 2,
        end: const Icn(Ico.next),
        onTap: () => pairMachine(context, phone: true));

/// Scans the code that a PC or a server shows.
class ScanItem extends StatelessWidget {
  const ScanItem({super.key});

  @override
  Widget build(BuildContext context) => Item(
      icon: Ico.qr,
      lit: true,
      title: tr('Pair with a PC or server'),
      detail: tr('Scan the QR code on that machine.'),
      lines: 2,
      end: const Icn(Ico.next),
      onTap: () => pairMachine(context, scan: true));
}

/// Lists the machines, to make another one current without leaving the page.
Future<void> pickMachine(BuildContext context) => sheet<void>(context, title: tr('Choose machine'), builder: (dialog) {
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
                detail: live.problem != null ? '${live.problem}' : (live.machine?['os'] as String? ?? tr('Connecting…')),
                end: machine == state.selected ? const Icn(Ico.check) : null,
                onTap: () {
                  Navigator.pop(dialog);
                  enter(context, machine, nav.section.ofApp ? Section.overview : nav.section);
                });
          }(),
        const Padding(padding: EdgeInsets.symmetric(vertical: 8), child: Rule()),
        Row(children: [
          Expanded(
              child: Act(tr('Manage machines'), icon: Ico.gear, onTap: () {
            Navigator.pop(dialog);
            nav.go(() {
              nav.section = Section.settings;
              nav.settings = machinesPart;
            });
          })),
          const SizedBox(width: 10),
          Expanded(
              child: Act(tr('Pair a new machine'), icon: Ico.plus, onTap: () {
            Navigator.pop(dialog);
            pairMachine(context);
          })),
        ]),
      ]);
    });

Future<void> machineMenu(BuildContext context, Machine machine) async {
  final state = Scope.read(context), nav = NavScope.read(context), api = state.liveOf(machine).api;
  final picked = await choose(context, machine.name, [
    ('notifications', tr('Notifications'), Ico.bell),
    if (state.liveOf(machine).core?.has('remedies') == true) ('remedies', tr('Automatic fixes'), Ico.tune),
    if (api.unlocked.value && state.device.asks) ('lock', tr('Lock now'), Ico.lock),
    ('rename', tr('Rename in the app'), Ico.edit),
    ('color', tr('Change color'), Ico.tune),
    ('remove', tr('Remove machine from app'), Ico.trash),
  ]);
  if (picked == null || !context.mounted) return;
  switch (picked) {
    case 'remedies':
      await remedies(context, api);
    case 'notifications':
      await machineNotices(context, machine);
    case 'lock':
      await attempt(context, api.lock);
      if (machine == state.selected) nav.forget();
    case 'rename':
      final name = await askText(context, tr('Rename'), initial: machine.name);
      if (name != null) state.rename(machine, name);
    case 'color':
      await sheet<void>(context, title: tr('Color for {machine}', {'machine': machine.name}), builder: (context) {
        final state = Scope.of(context);
        return Swatches(machineHue(state, machine), onPick: (hue) => state.recolor(machine, hue.name));
      });
    case 'remove':
      final sure = await confirm(context, tr('Remove machine {name}?', {'name': machine.name}),
          tr('The machine will be removed from the list on this device.'), tr('Remove machine'));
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

/// The place of the paired machines in the settings.
const machinesPart = 4;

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
                Text(tr('Welcome to PitoCORE'),
                    textAlign: TextAlign.center, style: TextStyle(fontSize: 26, fontWeight: FontWeight.w600)),
                const SizedBox(height: 8),
                Text(tr('Manage your server\'s terminal, AI, files and Docker in one place.'),
                    textAlign: TextAlign.center, style: TextStyle(color: Tint.muted)),
                const SizedBox(height: 16),
                Act(tr('First steps'), icon: Ico.next, onTap: () => _guide(context)),
                const SizedBox(height: 12),
                if (_phoneItem(context) case final item?) ...[
                  Block(hue: Hue.violet, children: [item]),
                  const SizedBox(height: 14),
                  Act(tr('Use machines already paired'), icon: Ico.qr, onTap: () => showNewDevice(context)),
                  const SizedBox(height: 14),
                ],
                Block(title: tr('Pair with a server'), children: [PairForm()]),
                const SizedBox(height: 14),
                Text(tr('This device and the server must be signed in to the same Tailscale network.'),
                    textAlign: TextAlign.center, style: small),
              ]))));
}

Future<void> _guide(BuildContext page) async {
  var step = 0;
  await sheet<void>(page, title: tr('First steps'), builder: (dialog) => StatefulBuilder(
    builder: (context, update) => Semantics(liveRegion: true, child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 12, children: [
        Text('${step + 1}/3 · ${['Tailscale', tr('Install core'), tr('Pair with a server')][step]}', style: heading),
        if (step == 0)
          Text(tr('This device and the server must be signed in to the same Tailscale network.'))
        else if (step == 1) ...[
          Text(tr('Run the core on the machine you want to manage. On Linux, use this command.')),
          const Well(_install),
          Act(tr('Copy install command'), onTap: () => Clipboard.setData(const ClipboardData(text: _install))),
          Act(tr('Installation guide'), onTap: () => attempt(context, () => Scope.read(context).device.open(
              'https://github.com/PitoPotato/PitoCORE-app/blob/main/docs/install.md'))),
        ] else ...[
          Text(tr('On a Linux server, run this command to show the code')),
          const Well(_command),
          Act(tr('Pair a new machine'), primary: true, onTap: () {
            Navigator.pop(dialog);
            pairMachine(page);
          }),
        ],
        Row(spacing: 8, children: [
          Expanded(child: Act(tr('Skip'), onTap: () => Navigator.pop(dialog))),
          if (step < 2) Expanded(child: Act(tr('Next'), primary: true, onTap: () => update(() => step++))),
        ]),
      ])),
  ));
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
  String? _code;
  ApiError? _problem;
  var _scanning = false, _starting = false, _share = true;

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
    String? link;
    ApiError? problem;
    try {
      link = await reach(Scope.read(context).device.scan);
    } on ApiError catch (error) {
      problem = error;
    }
    if (!mounted) return;
    // Said here, since a message at the bottom would be behind the sheet that holds this form.
    setState(() {
      _scanning = false;
      _problem = problem;
    });
    if (link == null) return;
    _text.text = link;
    await _pair(scanned: true);
  }

  Future<void> _paste() async {
    final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
    if (text != null) setState(() => _text.text = text.trim());
  }

  Future<void> _pair({bool scanned = false}) async {
    final state = Scope.read(context), route = ModalRoute.of(context);
    Pairing? pairing;
    setState(() {
      _starting = true;
      _problem = null;
    });
    try {
      if (groupLink(_text.text)) {
        final done = await openGroupLink(context, _text.text, scanned: scanned);
        if (mounted && done && route is PopupRoute) Navigator.pop(context);
        return;
      }
      final link = PairLink.parse(_text.text);
      final share = _share && groupOrigin(link.url) != null;
      final identity = share ? await state.group.identity(machineId: link.machineId) : null;
      if (!mounted) return;
      pairing = Pairing(link, state.device, share: share, identity: identity == null ? null :
          (alias: identity.alias, publicKey: identity.peer.publicKey, unlockKey: identity.peer.unlockKey));
      setState(() {
        _pairing = pairing;
        _problem = null;
        _code = null;
      });
      final code = await pairing.claim();
      if (!mounted) return;
      setState(() => _code = code);
      final machine = await pairing.approved();
      if (!mounted) return;
      if (machine == null) throw const ApiError('rejected');
      await state.add(machine);
      if (machine.share) state.group.paired(state.liveOf(machine).api);
      await pairing.close();
      _pairing = null;
      if (mounted && route is PopupRoute) Navigator.pop(context);
      state.refreshed();
    } on ApiError catch (error) {
      if (error.code == 'revoked_key' && pairing?.identity != null) state.group.revokedKey();
      await pairing?.close();
      if (!mounted) return;
      setState(() {
        _pairing = null;
        _code = null;
        _problem = error;
      });
    } finally {
      if (mounted) setState(() => _starting = false);
    }
  }

  void _cancel() {
    _pairing?.close();
    setState(() => _pairing = _code = null);
  }

  Widget _copy(String label, String command) =>
      Act(_copied == command ? tr('Copied') : label, icon: _copied == command ? Ico.check : Ico.clipboard, onTap: () async {
        await Clipboard.setData(ClipboardData(text: command));
        // Not a message at the bottom: this form can be in a sheet that covers it.
        if (mounted) setState(() => _copied = command);
      });

  @override
  Widget build(BuildContext context) {
    final code = _code;
    if (code != null) {
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text(tr('Compare these six digits with the server\'s code. If they match, approve on the server.')),
        const SizedBox(height: 16),
        Semantics(
            label: tr('Code {code}', {'code': code.split('').join(' ')}),
            excludeSemantics: true,
            child: Text('${code.substring(0, 3)} ${code.substring(3)}',
                textDirection: TextDirection.ltr,
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 42, fontWeight: FontWeight.w700, letterSpacing: 4, height: 1.2))),
        const SizedBox(height: 12),
        Text(tr('Waiting for server approval…'), textAlign: TextAlign.center, style: small),
        const SizedBox(height: 16),
        Act(tr('Cancel'), onTap: _cancel),
      ]);
    }
    final busy = _starting || _pairing != null;
    final error = _problem;
    final problem = error == null
        ? null
        : Semantics(liveRegion: true, child: Text(error.code == 'rejected' ? tr('The server denied pairing.') : error.toString(), style: const TextStyle(color: Tint.removed)));
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (onPhone) ...[
        Act(_scanning ? tr('Opening scanner…') : tr('Scan code'), icon: Ico.qr, primary: _text.text.isEmpty,
            onTap: busy || _scanning ? null : _scan),
        const SizedBox(height: 10),
        if (problem != null) ...[problem, const SizedBox(height: 10)],
        Text(tr('On the Windows PC, open PitoCORE and select "Pair a new machine" › "Let a phone control this PC" to show the code.'), style: small),
        const SizedBox(height: 16),
      ],
      _Step(1, onPhone ? tr('On a Linux server, run this command to show the code') : tr('Run this command on the server')),
      const SizedBox(height: 8),
      const Well(_command),
      const SizedBox(height: 8),
      _copy(tr('Copy command'), _command),
      const SizedBox(height: 12),
      Text(tr('Need PitoCORE on your Linux server? Run the install command to set it up and show a pairing code.'), style: small),
      const SizedBox(height: 8),
      _copy(tr('Copy install command'), _install),
      const SizedBox(height: 16),
      _Step(2, onPhone ? tr('Scan the code or paste the link') : tr('Paste the displayed pitocore:// link')),
      const SizedBox(height: 8),
      Row(children: [
        Expanded(child: Directionality(
            textDirection: TextDirection.ltr,
            child: Field(_text, hint: 'pitocore://…', onChange: (_) => setState(() {})))),
        const SizedBox(width: 8),
        Round(Ico.clipboard, label: tr('Paste'), onTap: _paste),
      ]),
      const SizedBox(height: 16),
      if (!groupLink(_text.text))
        SwitchItem(icon: Ico.screen, title: tr('Let your other devices use this machine'),
            on: _share, onChange: (value) => setState(() => _share = value)),
      if (!groupLink(_text.text)) _Step(3, tr('Compare the six digits on both devices, then approve on the server')),
      const SizedBox(height: 8),
      Act(busy ? tr('Pairing…') : groupLink(_text.text) ? tr('Continue') : tr('Pair'),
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

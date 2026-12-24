import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/i18n.dart';
import '../core/api.dart';
import '../core/app_state.dart';
import '../core/group.dart';
import '../core/group_protocol.dart';
import '../core/qr.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/qr_code.dart';
import '../ui/words.dart';

String get approvalText => tr('This device will have file and terminal access on all your machines.');
String get joinText =>
    tr('Continue only if the code is on your own device. Devices on that side will also get file and terminal access to machines you pair later.');

Future<void> showDevices(BuildContext context) =>
    sheet<void>(context, title: tr('My devices'), builder: (_) => const DevicesPage());

Future<void> showInvite(BuildContext context, {Machine? machine, Widget? single}) => sheet<void>(
  context,
  title: tr('Add device'),
  builder: (_) => InviteDevicePage(machine: machine, single: single),
);

Future<void> showNewDevice(BuildContext context) =>
    sheet<void>(context, title: tr('Use machines already paired'), builder: (_) => const NewDevicePage());

bool groupLink(String value) {
  final uri = Uri.tryParse(value.trim());
  return uri?.scheme == 'pitocore' && (uri?.host == 'join' || uri?.host == 'new');
}

/// True once the device was added or joined.
Future<bool> openGroupLink(BuildContext context, String value, {bool scanned = false}) async {
  final link = JoinLink.parse(value, scanned: scanned);
  if (link.peer case final peer?) {
    return await sheet<bool>(context, title: tr('Add device'), builder: (_) => ApproveDevice(link, peer)) ?? false;
  }
  return await sheet<bool>(context, title: tr('Use machines already paired'), builder: (_) => JoinDevicePage(link)) ?? false;
}

class DevicesPage extends StatefulWidget {
  const DevicesPage({super.key});

  @override
  State<DevicesPage> createState() => _DevicesPageState();
}

class _DevicesPageState extends State<DevicesPage> {
  Object? _problem;
  var _busy = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final app = Scope.read(context);
      for (final machine in app.machines) {
        app.group.connected(app.liveOf(machine).api, fresh: true);
      }
    });
  }

  Future<void> _work(Future<void> Function() work) async {
    setState(() {
      _busy = true;
      _problem = null;
    });
    try {
      await work();
    } on Exception catch (error) {
      if (mounted) setState(() => _problem = error is ApiError ? error : const _DeviceActionFailed());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _remove(AppState app, GroupPeer peer, {Machine? local, String? id}) async {
    final added = app.group.pins.values.where((p) => app.group.addedBy[p.publicKey] == peer.unlockKey);
    final detail = local == null
        ? tr('This device will lose access to your machines. Offline machines will get the change when they reconnect.')
        : tr('This device will lose access to this machine.');
    final names = added.map((p) => p.name).join(', ');
    final note = names.isEmpty ? detail : tr('{detail}\n\nDevices added: {names}.', {'detail': detail, 'names': names});
    if (local != null) {
      final sure = await confirm(context, tr('Remove {name}?', {'name': peer.name}), note, tr('Remove'));
      if (mounted && sure) await _work(() => app.group.removeLocal(local, id!));
      return;
    }
    await _work(() async {
      final older = await app.group.olderPairings(peer);
      if (!mounted) return;
      final selected = older.toSet();
      final unchecked = app.group.uncheckedDevices.map((m) => m.name).join(', ');
      final sure = await sheet<bool>(
        context,
        title: tr('Remove {name}?', {'name': peer.name}),
        builder: (_) => StatefulBuilder(
          builder: (context, update) => _column([
            Text(note),
            for (final entry in older)
              SwitchItem(
                title: '${entry.peer.name} · ${entry.machine.name}',
                detail: tr('Older pairing with the same name'),
                on: selected.contains(entry),
                onChange: (on) => update(() {
                  if (on) {
                    selected.add(entry);
                  } else {
                    selected.remove(entry);
                  }
                }),
              ),
            if (unchecked.isNotEmpty) Text(tr('This device may still have access to {machines}. Remove it on those machines.', {'machines': unchecked})),
            Act(tr('Remove'), primary: true, onTap: () => Navigator.pop(context, true)),
            Act(tr('Cancel'), onTap: () => Navigator.pop(context, false)),
          ]),
        ),
      );
      if (sure == true) await app.group.removePeer(peer, older: selected.toList());
    });
  }

  @override
  Widget build(BuildContext context) {
    final app = Scope.of(context), group = app.group;
    final peers = [...group.pins.values, ...group.removedPeers];
    return _column([
      Act(tr('Add device'), icon: Ico.plus, primary: true, onTap: _busy ? null : () => showInvite(context)),
      if (group.current case final identity?) Item(icon: Ico.screen, title: identity.peer.name, detail: tr('This device')),
      for (final peer in peers)
        Item(
          icon: Ico.screen,
          title: peer.name,
          lines: 5,
          detail: [
            if (!group.pins.containsKey(peer.publicKey)) tr('Removed'),
            _seen(group.lastSeen[peer.publicKey]),
            if (group.waitingFor(peer.publicKey).toList() case final machines when machines.isNotEmpty)
              tr('Waiting for {machines}', {'machines': machines.map((m) => m.name).join(', ')}),
            if (group.refusedFor(peer.publicKey).toList() case final machines when machines.isNotEmpty)
              tr('Refused by {machines}', {'machines': machines.map((m) => m.name).join(', ')}),
          ].join('\n'),
          end: group.pins.containsKey(peer.publicKey)
              ? Act(tr('Remove'), onTap: _busy ? null : () => _remove(app, peer))
              : null,
        ),
      for (final machine in app.machines)
        if (group.removed(machine) || group.oldCore(machine) || machine.awaiting)
          Item(
            icon: Ico.server,
            title: machine.name,
            detail: group.refused(machine)
                ? tr('The machine has repeatedly refused sign-in.')
                : group.removed(machine)
                ? tr('This device was removed from the machine.')
                : group.oldCore(machine)
                ? tr('Core needs an update')
                : tr('Waiting for access'),
            end: group.refused(machine)
                ? Act(tr('Try again'), onTap: _busy ? null : () => _work(() => group.retry(machine)))
                : null,
          ),
      for (final machine in app.machines)
        for (final row in group.rows[machine.id] ?? const <Json>[])
          if (row['id'] case final String id when id != machine.deviceId)
            if (GroupPeer.read(row) case final peer?
                when !group.ownKeys.contains(peer.publicKey) &&
                    !group.pins.containsKey(peer.publicKey) &&
                    !group.removedPeers.any((p) => p.publicKey == peer.publicKey))
              Item(
                icon: Ico.screen,
                title: peer.name,
                detail: '${machine.name} · ${_seen(group.lastSeen[peer.publicKey])}',
                lines: 2,
                end: Act(
                  tr('Remove'),
                  onTap: _busy ? null : () => _remove(app, peer, local: machine, id: id),
                ),
              ),
      if (_problem case final problem?) _notice(problem),
    ]);
  }
}

String _seen(int? seen) {
  if (seen == null) return tr('Never seen');
  final last = DateTime.fromMillisecondsSinceEpoch(seen * 1000);
  return tr('Last seen {time} on {month}/{day}/{year}', {'time': clock(last), 'day': last.day, 'month': last.month, 'year': last.year});
}

class InviteDevicePage extends StatefulWidget {
  const InviteDevicePage({super.key, this.machine, this.single});

  final Machine? machine;
  final Widget? single;

  @override
  State<InviteDevicePage> createState() => _InviteDevicePageState();
}

class _InviteDevicePageState extends State<InviteDevicePage> {
  final _poll = _JoinPoll();
  JoinLink? _link;
  GroupPeer? _request;
  Object? _problem;
  var _busy = false, _single = false;
  Api? _api;

  @override
  void dispose() {
    _poll.stop();
    super.dispose();
  }

  Future<void> _open(List<Machine> machines) async {
    setState(() {
      _busy = true;
      _problem = null;
    });
    try {
      final app = Scope.read(context);
      final (api, link) = await app.group.openReachableMailbox([
        for (final machine in machines) app.liveOf(machine).api,
      ]);
      if (!mounted) return;
      setState(() {
        _api = api;
        _link = link;
      });
      _poll.start(() async {
        final box = await joinRequest(link.url!, 'GET', link.path);
        if (box?['request'] == null || !mounted) return false;
        final request = link.open('request', box!['request']);
        final peer = GroupPeer.read(request);
        if (peer == null || request['machine_id'] != link.machine || request['url'] != link.url) {
          throw const ApiError('join_changed');
        }
        setState(() => _request = peer);
        return true;
      }, _failed);
    } on ApiError catch (error) {
      _failed(error);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _failed(ApiError error) {
    if (mounted) {
      setState(() {
        _problem = error;
        _link = null;
      });
    }
  }

  Future<void> _scan() async {
    setState(() {
      _busy = true;
      _problem = null;
    });
    try {
      final value = await reach(Scope.read(context).device.scan);
      if (mounted && value != null) await openGroupLink(context, value, scanned: true);
    } on ApiError catch (error) {
      _failed(error);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = Scope.of(context);
    if (_single && widget.single != null) return widget.single!;
    if (_request case final peer?) return ApproveDevice(_link!, peer, mailbox: _api);
    if (_link case final link?) {
      return _column([
        Text(tr('Scan this code on the other device or copy the link. The code is valid for 5 minutes.')),
        _Code(link),
        Text(tr('Waiting for device…'), style: small),
        Act(
          tr('Cancel'),
          onTap: () {
            _poll.stop();
            setState(() => _link = null);
          },
        ),
      ]);
    }
    final machines = [
      for (final machine in (widget.machine == null ? app.machines : [widget.machine!]))
        if (machine.share &&
            !app.group.removed(machine) &&
            !app.group.oldCore(machine) &&
            groupOrigin(machine.url) != null)
          machine,
    ];
    return _column([
      if (onPhone) Act(tr('Scan code on the other device'), icon: Ico.qr, onTap: _busy ? null : _scan),
      if (!onPhone && widget.single == null)
        Act(tr('Use machines already paired'), icon: Ico.qr, onTap: _busy ? null : () => showNewDevice(context)),
      if (machines.isEmpty) Text(tr('You need a paired machine with terminal access and an up-to-date core.'), style: small),
      if (machines.isNotEmpty)
        Act(tr('Show QR code'), icon: Ico.qr, primary: true, onTap: _busy ? null : () => _open(machines)),
      for (final machine in app.machines.where(app.group.oldCore))
        Text(tr('{name} · Core needs an update', {'name': machine.name}), style: small),
      if (_busy) Text(tr('Connecting…'), style: small),
      if (_problem case final problem?) _notice(problem),
      if (widget.single != null) Act(tr('This PC only'), onTap: _busy ? null : () => setState(() => _single = true)),
    ]);
  }
}

class ApproveDevice extends StatefulWidget {
  const ApproveDevice(this.link, this.peer, {super.key, this.mailbox});

  final JoinLink link;
  final GroupPeer peer;
  final Api? mailbox;

  @override
  State<ApproveDevice> createState() => _ApproveDeviceState();
}

class _ApproveDeviceState extends State<ApproveDevice> {
  var _busy = false, _done = false;
  Object? _problem;

  Future<void> _approve() async {
    setState(() {
      _busy = true;
      _problem = null;
    });
    try {
      await Scope.read(context).group.approve(widget.link, widget.peer, mailbox: widget.mailbox);
      if (mounted) setState(() => _done = true);
    } on Exception catch (error) {
      if (mounted) setState(() => _problem = error is ApiError ? error : const _DeviceActionFailed());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => _done
      ? _column([Text(tr('Added {name}.', {'name': widget.peer.name})), Act(tr('Finish'), primary: true, onTap: () => Navigator.pop(context, true))])
      : _column([
          Text(tr('Add {name}?', {'name': widget.peer.name}), style: strong),
          Text(approvalText),
          for (final machine in Scope.of(context).machines.where(Scope.read(context).group.oldCore))
            Text(tr('{name} · Core needs an update', {'name': machine.name}), style: small),
          Act(_busy ? tr('Adding…') : tr('Approve'), primary: true, onTap: _busy ? null : _approve),
          Act(tr('Cancel'), onTap: _busy ? null : () => Navigator.pop(context)),
          if (_problem case final problem?) _notice(problem),
        ]);
}

/// The link, including its destination, is shown before any request is sent.
class JoinDevicePage extends StatefulWidget {
  const JoinDevicePage(this.link, {super.key});

  final JoinLink link;

  @override
  State<JoinDevicePage> createState() => _JoinDevicePageState();
}

class _JoinDevicePageState extends State<JoinDevicePage> {
  final _poll = _JoinPoll();
  GroupIdentity? _identity;
  var _busy = false, _sent = false;
  List<Machine>? _joined;
  Object? _problem;

  @override
  void dispose() {
    _poll.stop();
    super.dispose();
  }

  Future<void> _join() async {
    final link = widget.link, group = Scope.read(context).group;
    setState(() {
      _busy = true;
      _problem = null;
    });
    try {
      final hello = await joinRequest(link.url!, 'GET', '/hello');
      if (hello?['api'] != 1 || hello?['machine_id'] != link.machine) throw const ApiError('wrong_machine');
      if (!mounted) return;
      final identity = _identity ??= await group.identity(machineId: link.machine);
      if (!mounted) return;
      final payload = link.seal('request', {...identity.peer.toJson(), 'url': link.url, 'machine_id': link.machine});
      await joinRequest(link.url!, 'POST', link.path, body: payload);
      if (!mounted) return;
      setState(() => _sent = true);
      _poll.start(() async {
        final box = await joinRequest(link.url!, 'GET', link.path);
        if (!mounted || box?['reply'] == null) return false;
        final machines = await group.acceptReply(link, box!['reply'], identity);
        if (mounted) setState(() => _joined = machines);
        return true;
      }, _failed);
    } on ApiError catch (error) {
      _failed(error.status == 404 ? const ApiError('join_expired') : error);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _failed(ApiError error) {
    if (mounted) setState(() => _problem = error);
  }

  @override
  Widget build(BuildContext context) {
    final app = Scope.of(context), link = widget.link;
    final known = app.machineOf(link.machine), host = Uri.parse(link.url!).authority;
    return _column([
      Item(icon: Ico.server, title: known?.name ?? host, detail: link.url, lines: 2),
      if (_joined case final machines?)
        JoinedMachines(machines)
      else if (_sent)
        Text(tr('Waiting for the other device to approve.'))
      else ...[
        Text(tr('Send a request to this machine to use machines already paired?')),
        Text(joinText),
        Act(_busy ? tr('Sending…') : tr('Send request'), primary: true, onTap: _busy ? null : _join),
      ],
      if (_problem case final problem?) _notice(problem),
    ]);
  }
}

class NewDevicePage extends StatefulWidget {
  const NewDevicePage({super.key, this.discover = discoverJoinOrigins});

  final Future<List<String>> Function() discover;

  @override
  State<NewDevicePage> createState() => _NewDevicePageState();
}

class _NewDevicePageState extends State<NewDevicePage> {
  final _poll = _JoinPoll();
  JoinLink? _link;
  var _busy = false;
  List<Machine>? _joined;
  Object? _problem;

  @override
  void dispose() {
    _poll.stop();
    super.dispose();
  }

  Future<void> _show() async {
    final group = Scope.read(context).group;
    setState(() {
      _busy = true;
      _problem = null;
      _link = null;
    });
    try {
      final origins = (await widget.discover()).toSet().toList();
      if (!mounted) return;
      if (origins.isEmpty) throw const ApiError('join_tailnet');
      final identity = await group.identity(origins: origins), link = JoinLink(joinSecret(), peer: identity.peer);
      if (!mounted) return;
      setState(() => _link = link);
      var next = 0;
      _poll.start(() async {
        // Keep probing all peers without opening an unbounded number of connections.
        final batch = origins.skip(next).take(12).toList();
        next = (next + batch.length) % origins.length;
        final replies = await Future.wait(
          batch.map((origin) async {
            try {
              return (await joinRequest(origin, 'GET', link.path))?['reply'];
            } on ApiError {
              return null;
            }
          }),
        );
        for (final reply in replies.nonNulls) {
          if (!mounted) return false;
          try {
            final machines = await group.acceptReply(link, reply, identity);
            if (mounted) setState(() => _joined = machines);
          } on ApiError catch (error) {
            if (error.code == 'join_changed') continue;
            rethrow;
          }
          return true;
        }
        return false;
      }, _failed);
    } on ApiError catch (error) {
      _failed(error);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _failed(ApiError error) {
    if (mounted) {
      setState(() {
        _problem = error;
        _link = null;
      });
    }
  }

  @override
  Widget build(BuildContext context) => _column([
    if (_joined case final machines?)
      JoinedMachines(machines)
    else if (_link case final link?) ...[
      Text(tr('On your phone, open PitoCORE and go to “Add device” to scan this code.')),
      _Code(link, copy: false),
      Text(tr('Waiting for approval on the phone.'), style: small),
    ] else ...[
      Text(tr('Use a paired phone to scan the code on the PC.')),
      Act(_busy ? tr('Looking for machines…') : tr('Show QR code'), icon: Ico.qr, primary: true, onTap: _busy ? null : _show),
      Text(
        tr('You can also show the code on a paired device, copy the link, and paste it into “Pair a new machine”.'),
        style: small,
      ),
    ],
    if (_problem case final problem?) _notice(problem),
  ]);
}

class JoinedMachines extends StatelessWidget {
  const JoinedMachines(this.machines, {super.key});

  final List<Machine> machines;

  @override
  Widget build(BuildContext context) {
    Scope.of(context);
    final connected = machines.where((m) => !m.awaiting).length;
    return _column([
      Text(trn(connected, 'Connected to {n} machine.', 'Connected to {n} machines.')),
      for (final machine in machines)
        Text(machine.awaiting ? tr('{name} · Waiting for access', {'name': machine.name}) : machine.name),
      Act(tr('Finish'), primary: true, onTap: () => Navigator.pop(context, true)),
    ]);
  }
}

class _Code extends StatelessWidget {
  const _Code(this.link, {this.copy = true});

  final JoinLink link;
  final bool copy;

  @override
  Widget build(BuildContext context) => _column([
    Center(child: QrCode(qrRows(link.text))),
    if (copy)
      Act(
        tr('Copy link'),
        icon: Ico.clipboard,
        onTap: () => Clipboard.setData(ClipboardData(text: link.text)),
      ),
  ]);
}

class _JoinPoll {
  Timer? _timer;
  var _running = false;
  int _generation = 0;

  void start(Future<bool> Function() check, void Function(ApiError) failed) {
    stop();
    final until = DateTime.now().add(const Duration(minutes: 5)), run = _generation;
    _timer = Timer.periodic(const Duration(seconds: 2), (_) async {
      if (_running) return;
      if (DateTime.now().isAfter(until)) {
        stop();
        failed(const ApiError('join_expired'));
        return;
      }
      _running = true;
      try {
        if (await check() && run == _generation) stop();
      } on ApiError catch (error) {
        if (run != _generation || const {'offline', 'busy'}.contains(error.code)) return;
        stop();
        failed(error.status == 404 ? const ApiError('join_expired') : error);
      } finally {
        _running = false;
      }
    });
  }

  void stop() {
    _generation++;
    _timer?.cancel();
  }
}

Widget _column(List<Widget> children) =>
    Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 12, children: children);

class _DeviceActionFailed {
  const _DeviceActionFailed();

  @override
  String toString() => tr('Could not finish. Try again.');
}

Widget _notice(Object problem) => Semantics(
  liveRegion: true,
  child: Text(problem.toString(), style: const TextStyle(color: Tint.removed)),
);

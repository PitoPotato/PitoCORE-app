import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/i18n.dart';
import '../core/app_state.dart';
import '../core/live.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/layouts.dart';
import '../ui/nav.dart';
import '../ui/words.dart';
import 'services.dart';
import 'logs.dart';

class SystemScreen extends StatefulWidget {
  const SystemScreen(this.live, {super.key});

  final Live live;

  @override
  State<SystemScreen> createState() => _SystemScreenState();
}

class _SystemScreenState extends State<SystemScreen> {
  var _tab = 0;
  var _byRam = false;

  @override
  Widget build(BuildContext context) {
    final live = widget.live, nav = NavScope.read(context);
    final sort = SizedBox(
        width: 150,
        child: Segments(const ['CPU', 'RAM'], index: _byRam ? 1 : 0, onChange: (i) => setState(() => _byRam = i == 1)));
    final order = tr('{machine}, sorted by {resource}', {'machine': live.api.machine.name, 'resource': _byRam ? 'RAM' : 'CPU'});
    final units = ServiceGrid(live, live.units, onPick: (s) => showUnit(context, live, s['id'] as String));
    final errors = [for (final e in live.serviceErrors) if ('${e['source']}'.startsWith('systemd')) e];
    if (wide(context) && layoutOf(context, Part.system) == Layout.one) {
      final logs = live.core?.has('logs') == true ? Act(tr('Logs'), icon: Ico.file, height: 44, onTap: () => openLogs(context, live)) : null;
      final parts = [
        (tr('Processes'), Hue.indigo, tr('Sorted by {resource}', {'resource': _byRam ? 'RAM' : 'CPU'}), sort, Processes(live, _byRam)),
        if (!live.windows) ...[
          (tr('System services'), Hue.indigo,
              errors.isEmpty ? tr('Runs directly on the server without Docker') : '${errors.first['message']}', logs, units),
          (tr('Open ports'), Hue.teal, tr('Open a website hosted on the server on this device'), null, Ports(live)),
        ],
        (tr('Audit log'), Hue.slate, tr('Who did what on this machine'), null, Audit(live)),
      ];
      final at = _tab.clamp(0, parts.length - 1);
      final (title, hue, detail, end, child) = parts[at];
      return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Segments([for (final p in parts) p.$1], scroll: true, index: at, onChange: (i) => setState(() => _tab = i)),
        const SizedBox(height: 14),
        Expanded(
            child: Panel(
                key: ValueKey(at),
                hue: hue,
                title: title,
                detail: detail,
                end: end,
                child: SizedBox(width: double.infinity, child: SingleChildScrollView(child: child)))),
      ]);
    }
    if (wide(context)) {
      return Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Expanded(
            child: Panel(
                title: tr('Processes'),
                detail: tr('Sorted by {resource}', {'resource': _byRam ? 'RAM' : 'CPU'}),
                end: sort,
                child: SingleChildScrollView(child: Processes(live, _byRam)))),
        const SizedBox(width: 16),
        Expanded(
            child: Column(children: [
          if (!live.windows) ...[
          Expanded(
              flex: 3,
              child: Panel(
                  title: tr('System services'),
                  end: live.core?.has('logs') == true ? Act(tr('Logs'), onTap: () => openLogs(context, live)) : null,
                  detail: errors.isEmpty ? tr('Runs directly on the server without Docker') : '${errors.first['message']}',
                  child: SingleChildScrollView(child: units))),
          const SizedBox(height: 16),
          Expanded(
              flex: 3,
              child: Panel(
                  hue: Hue.teal,
                  title: tr('Open ports'),
                  detail: tr('Open a website hosted on the server on this device'),
                  child: SingleChildScrollView(child: Ports(live)))),
          const SizedBox(height: 16),
          ],
          Expanded(
              flex: 3,
              child: Panel(
                  hue: Hue.slate,
                  title: tr('Audit log'),
                  detail: tr('Who did what on this machine'),
                  child: SingleChildScrollView(child: Audit(live)))),
        ])),
      ]);
    }
    if (live.windows) {
      final audit = _tab == 1;
      return Screen(title: tr('System'), detail: audit ? live.api.machine.name : order, onBack: nav.back, children: [
        Segments([tr('Processes'), tr('Audit log')], index: audit ? 1 : 0, onChange: (i) => setState(() => _tab = i)),
        if (!audit) Align(alignment: AlignmentDirectional.centerEnd, child: sort),
        Block(children: [audit ? Audit(live) : Processes(live, _byRam)]),
      ]);
    }
    return Screen(title: tr('System'), detail: _tab == 1 ? order : live.api.machine.name, onBack: nav.back, children: [
      if (live.core?.has('logs') == true) Act(tr('Logs'), icon: Ico.file, onTap: () => openLogs(context, live)),
      Segments([tr('Services'), tr('Processes'), tr('Ports'), tr('Audit log')], index: _tab, onChange: (i) => setState(() => _tab = i)),
      if (_tab == 1) Align(alignment: AlignmentDirectional.centerEnd, child: sort),
      Block(children: [
        switch (_tab) { 0 => units, 1 => Processes(live, _byRam), 2 => Ports(live), _ => Audit(live) },
      ]),
    ]);
  }
}

class Processes extends StatelessWidget {
  const Processes(this.live, this.byRam, {super.key});

  final Live live;
  final bool byRam;

  @override
  Widget build(BuildContext context) => Load<Json>(
      key: ValueKey(byRam),
      api: live.api,
      ask: false,
      every: const Duration(seconds: 5),
      from: (ask) => live.api.get('/machine/processes', query: {'by': byRam ? 'ram' : 'cpu'}, ask: ask),
      builder: (context, data, _) => Column(
          children: ruled([
        for (final p in (data['processes'] as List).cast<Json>())
          Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
              child: Row(children: [
                Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('${p['name']}', maxLines: 1, overflow: TextOverflow.ellipsis, style: strong),
                  if (p['pid'] != null) Text(tr('PID {pid} · RAM {ram}%', {'pid': p['pid'], 'ram': p['ram_percent']}), style: small),
                ])),
                SizedBox(
                    width: 56,
                    child: Text(p['cpu'] == null ? '–' : '${(p['cpu'] as num).round()}%', textAlign: TextAlign.end)),
                SizedBox(width: 86, child: Text(size(p['ram'] as num? ?? 0), textAlign: TextAlign.end)),
              ])),
      ])));
}

class Ports extends StatelessWidget {
  const Ports(this.live, {super.key});

  final Live live;

  @override
  Widget build(BuildContext context) {
    final state = Scope.of(context);
    return Gate(
        api: live.api,
        permission: 'ports',
        ask: false,
        builder: (context) => Load<Json>(
            api: live.api,
            every: const Duration(seconds: 10),
            from: (ask) => live.api.get('/ports', ask: ask),
            builder: (context, data, _) {
              final ports = (data['ports'] as List).cast<Json>();
              if (ports.isEmpty) return Note(tr('No ports are open.'));
              return Column(
                  children: ruled([
                for (final p in ports)
                  () {
                    final port = p['port'] as int, key = (live.api.machine.id, port), tunnel = state.tunnels[key];
                    return Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 9),
                        child: Row(children: [
                          SizedBox(width: 62, child: Text('$port', style: strong)),
                          Expanded(
                              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                            Text('${p['program']}', maxLines: 1, overflow: TextOverflow.ellipsis, style: strong),
                            Text(tunnel == null ? tr('Listening') : tr('Open at {url}', {'url': '\u2066${tunnel.url}\u2069'}),
                                maxLines: 1, overflow: TextOverflow.ellipsis, style: small),
                          ])),
                          if (tunnel != null) ...[
                            Round(Ico.close, size: 40, label: tr('Close port {port}', {'port': port}), onTap: () => state.closeTunnel(key)),
                            const SizedBox(width: 8),
                          ],
                          Act(tr('Open in browser'),
                              height: 44,
                              primary: tunnel != null,
                              onTap: () => attempt(context, () async {
                                    final opened = await state.openTunnel(live, port);
                                    await state.device.open(opened.url);
                                  })),
                        ]));
                  }(),
              ]));
            }));
  }
}

String? _actionText(Object? action) => switch (action) {
  'device.pair' => tr('Pair device'),
  'device.revoke' => tr('Remove device'),
  'auth.unlock' => tr('Unlock'),
  'service.start' => tr('Start'),
  'service.stop' => tr('Stop'),
  'service.restart' => tr('Restart'),
  'docker.container.create' => tr('Create container'),
  'docker.container.start' => tr('Start container'),
  'docker.container.stop' => tr('Stop container'),
  'docker.container.restart' => tr('Restart container'),
  'docker.container.pause' => tr('Pause container'),
  'docker.container.unpause' => tr('Resume container'),
  'docker.container.kill' => tr('Force stop container'),
  'docker.container.update' => tr('Edit container'),
  'docker.container.delete' => tr('Delete container'),
  'docker.image.pull' => tr('Pull image'),
  'docker.images.delete' => tr('Delete image'),
  'docker.volumes.delete' => tr('Delete volume'),
  'docker.networks.delete' => tr('Delete network'),
  'docker.prune' => tr('Clean up Docker'),
  'docker.project.create' => tr('Create Compose project'),
  'docker.project.start' => tr('Start project'),
  'docker.project.stop' => tr('Stop project'),
  'docker.project.restart' => tr('Restart project'),
  'docker.project.up' => tr('Apply Compose file'),
  'docker.project.pull' => tr('Pull images for project'),
  'docker.project.down' => tr('Remove project'),
  'files.reveal' => tr('Open sensitive file'),
  'files.upload' => tr('Upload file'),
  'files.paste' => tr('Send file to terminal'),
  'files.save' => tr('Save file'),
  'files.move' => tr('Move file'),
  'files.trash' => tr('Move to trash'),
  'files.folder' => tr('Create a folder'),
  'terminal.create' => tr('Open terminal'),
  'terminal.rename' => tr('Rename terminal'),
  'battery.shutdown.settings' => tr('Change safe shutdown'),
  'battery.shutdown.cancel' => tr('Cancel safe shutdown'),
  'machine.wake' => tr('Send wake signal'),
  'terminal.attach' => tr('Attach to terminal'),
  'terminal.end' => tr('End terminal'),
  'terminal.window.close' => tr('Close window'),
  'terminal.pane.close' => tr('Close pane'),
  'agent.start' => tr('Open AI'),
  _ => null,
};

String? _resultText(Object? result) => switch (result) {
  'ok' => tr('done'),
  'failed' => tr('failed'),
  'claimed' => tr('awaiting approval'),
  'approved' => tr('approved'),
  'rejected' => tr('denied'),
  'bad_signature' => tr('invalid signature'),
  _ => null,
};

class Audit extends StatelessWidget {
  const Audit(this.live, {super.key});

  final Live live;

  @override
  Widget build(BuildContext context) => Load<Json>(
      api: live.api,
      ask: false,
      from: (ask) => live.api.get('/audit', query: {'limit': '100'}, ask: ask),
      builder: (context, data, _) {
        final entries = (data['entries'] as List).cast<Json>();
        if (entries.isEmpty) return Note(tr('No activity has been recorded.'));
        return Column(
            children: ruled([
          for (final e in entries)
            Item(
                title: e['target'] == null
                    ? _actionText(e['action']) ?? e['action'].toString()
                    : tr('{action}: {target}', {'action': _actionText(e['action']) ?? e['action'], 'target': e['target']}),
                detail: tr('{device}, {result}', {'device': e['device'] == 'server' ? tr('Server') : e['device'], 'result': _resultText(e['result']) ?? e['result']}),
                end: Text(when(fromSeconds(e['ts'] as num)), style: small)),
        ]));
      });
}

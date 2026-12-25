import 'dart:math';

import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/app_state.dart';
import '../core/i18n.dart';
import '../core/live.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/words.dart';

/// A mark by what the service most likely is, so that rows are told apart at a glance.
(Ico, Hue) serviceLook(Json service) {
  final name = '${service['name']} ${service['image'] ?? ''}'.toLowerCase();
  for (final (words, icon, hue) in const [
    ('bot', Ico.bot, Hue.violet),
    ('backup|sao-luu|restic|borg', Ico.restart, Hue.slate),
    ('tailscale|syncthing|vpn|wireguard|cloudflared', Ico.share, Hue.indigo),
    ('postgres|mysql|maria|redis|mongo|db', Ico.server, Hue.blue),
    ('photo|image|immich|anh', Ico.image, Hue.fuchsia),
    ('firewall|auth|vault|ssh', Ico.lock, Hue.rose),
    ('nextcloud|file|samba', Ico.folder, Hue.teal),
    ('web|nginx|caddy|traefik|front', Ico.screen, Hue.orange),
    ('api|server|back', Ico.code, Hue.teal),
  ]) {
    if (RegExp(words).hasMatch(name)) return (icon, hue);
  }
  return service['kind'] == 'systemd' ? (Ico.tune, Hue.indigo) : (Ico.layers, Hue.cyan);
}

bool isUp(Json service) => const {'running', 'active', 'restarting', 'activating', 'reloading'}.contains(service['state']);

String serviceState(Json service) {
  if (service['health'] == 'unhealthy') return tr('Unhealthy');
  return switch (service['state']) {
    'running' || 'active' => tr('Running'),
    'restarting' || 'activating' || 'reloading' => tr('Starting'),
    'paused' => tr('Paused'),
    'failed' || 'dead' => tr('Error'),
    _ => service['ok'] == false && service['kind'] == 'systemd' ? tr('Error') : tr('Not running'),
  };
}

class ServiceGrid extends StatelessWidget {
  const ServiceGrid(this.live, this.services, {super.key, this.limit, required this.onPick});

  final Live live;
  final List<Json> services;
  final int? limit;
  final ValueChanged<Json> onPick;

  @override
  Widget build(BuildContext context) {
    // What needs attention comes first, then what runs.
    int rank(Json s) => s['ok'] == false ? 0 : (isUp(s) ? 1 : 2);
    var rows = [...services]
      ..sort((a, b) => rank(a) != rank(b) ? rank(a) - rank(b) : '${a['name']}'.compareTo('${b['name']}'));
    if (limit != null) rows = rows.take(limit!).toList();
    if (rows.isEmpty) {
      return Note(live.machine == null ? live.problem?.toString() ?? tr('Loading…') : tr('Nothing here yet.'));
    }
    return LayoutBuilder(builder: (context, box) {
      final columns = (box.maxWidth / 78).floor().clamp(3, 10);
      final width = box.maxWidth / columns;
      return Wrap(runSpacing: 14, children: [
        for (final s in rows)
          SizedBox(
              width: width,
              child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 3),
                  child: Switcher(serviceLook(s).$1, '${s['name']}'.replaceFirst(RegExp(r'\.service$'), ''),
                      detail: serviceState(s), on: isUp(s), bad: s['ok'] == false, hue: serviceLook(s).$2, onTap: () => onPick(s)))),
      ]);
    });
  }
}

/// How [ServiceRows] marks a row.
enum ServiceLook { marks, bars, dots }

/// Services one below the other, with the memory of each one when it is known.
class ServiceRows extends StatelessWidget {
  const ServiceRows(this.services, {super.key, required this.memory, required this.look, this.limit, this.chosen, required this.onPick});

  final List<Json> services;

  /// Bytes by the id of the service.
  final Map<Object?, num> memory;
  final ServiceLook look;
  final int? limit;
  final String? chosen;
  final ValueChanged<Json> onPick;

  @override
  Widget build(BuildContext context) {
    final bars = look == ServiceLook.bars, most = memory.values.fold<num>(1, max);
    int rank(Json s) => s['ok'] == false ? 0 : (isUp(s) ? 1 : 2);
    var rows = [...services]..sort((a, b) {
        if (rank(a) != rank(b)) return rank(a) - rank(b);
        final use = bars ? (memory[b['id']] ?? 0).compareTo(memory[a['id']] ?? 0) : 0;
        return use != 0 ? use : '${a['name']}'.compareTo('${b['name']}');
      });
    if (limit != null) rows = rows.take(limit!).toList();
    if (rows.isEmpty) return Note(tr('Nothing here yet.'));
    Widget row(Json s, bool narrow) {
      final up = isUp(s), bad = s['ok'] == false, used = memory[s['id']];
      final (icon, hue) = serviceLook(s);
      final light = Dot(bad ? Tint.removed : up ? Tint.added : const Color(0x66ffffff));
      return Tap(
          onTap: () => onPick(s),
          selected: s['id'] == chosen,
          radius: 14,
          child: Container(
              constraints: const BoxConstraints(minHeight: 44),
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
              decoration:
                  BoxDecoration(color: s['id'] == chosen ? const Color(0x29ffffff) : null, borderRadius: BorderRadius.circular(14)),
              child: Row(children: [
                if (look == ServiceLook.marks) ...[
                  up
                      ? Lit(hue: hue, sign: true, radius: 17, child: SizedBox.square(dimension: 34, child: Center(child: Icn(icon, size: 17))))
                      : Container(
                          width: 34,
                          height: 34,
                          alignment: Alignment.center,
                          decoration: const BoxDecoration(color: Color(0x1fffffff), shape: BoxShape.circle),
                          child: Icn(icon, size: 17, color: Tint.muted)),
                  const SizedBox(width: 12),
                ] else ...[light, const SizedBox(width: 11)],
                Expanded(
                    flex: narrow ? 8 : 5,
                    child: Text('${s['name']}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontWeight: FontWeight.w500, color: up || bad ? null : Tint.muted))),
                const SizedBox(width: 10),
                if (bars) ...[
                  Expanded(flex: 4, child: Bar(used == null ? null : 100 * used / most, hue: Hue.cyan, height: 6)),
                  const SizedBox(width: 12),
                ],
                // The same width in every row keeps the bars in line.
                SizedBox(
                    width: bars ? MediaQuery.textScalerOf(context).scale(narrow ? 60 : 84) : null,
                    child: Text(up && !bad && used != null ? size(used) : serviceState(s),
                        maxLines: 1, overflow: TextOverflow.ellipsis, textAlign: TextAlign.end, style: small)),
                if (look == ServiceLook.marks) ...[const SizedBox(width: 10), light],
              ])));
    }

    return LayoutBuilder(builder: (context, box) {
      final columns = look == ServiceLook.marks && box.maxWidth > 520 ? 2 : 1;
      return Wrap(children: [for (final s in rows) SizedBox(width: (box.maxWidth / columns).floorToDouble(), child: row(s, box.maxWidth < 320))]);
    });
  }
}

/// A service of the system itself, over whatever page is open.
Future<void> showUnit(BuildContext context, Live live, String id) =>
    sheet<void>(context, title: tr('System services'), width: 640, builder: (context) {
      // Follows the state while it is open.
      Scope.of(context);
      final unit = live.units.where((s) => s['id'] == id).firstOrNull;
      return unit == null ? Note(tr('This service is no longer available.')) : ServiceDetail(live, unit);
    });

class ServiceDetail extends StatefulWidget {
  const ServiceDetail(this.live, this.service, {super.key, this.tall = false});

  final Live live;
  final Json service;
  final bool tall;

  @override
  State<ServiceDetail> createState() => _ServiceDetailState();
}

class _ServiceDetailState extends State<ServiceDetail> {
  String? _doing;

  Future<void> _act(String action) async {
    final service = widget.service, name = service['name'] as String;
    String? typed;
    if (service['protected'] == true && action != 'start') {
      typed = await askText(context, action == 'stop' ? tr('Stop {name}?', {'name': name}) : tr('Restart {name}?', {'name': name}),
          note: tr('This service is protected. Enter the exact name {name} to continue.', {'name': name}),
          exact: name,
          action: action == 'stop' ? tr('Stop') : tr('Restart'));
      if (typed == null) return;
    } else if (action == 'stop') {
      if (!await confirm(context, tr('Stop {name}?', {'name': name}), tr('The service will stop until you start it again.'), tr('Stop'))) return;
    }
    if (!mounted) return;
    setState(() => _doing = action);
    await attempt(context, () async {
      await widget.live.api.call('POST', '/services/${segment(service['id'] as String)}/$action',
          body: {if (service['kind'] == 'docker') 'instance': service['instance'], 'confirm': ?typed});
      await widget.live.refreshServices();
    });
    if (mounted) setState(() => _doing = null);
  }

  Widget _log(String text, double height) => Well(text.trimRight().isEmpty ? tr('The log is empty.') : text.trimRight(), maxHeight: height, end: true);

  @override
  Widget build(BuildContext context) {
    final service = widget.service, api = widget.live.api, up = isUp(service);
    final allowed = service['can_control'] == true && (api.permissions.value == null || api.can('control'));
    final detail = [
      '${service['detail'] ?? ''}',
      if (service['project'] != null) tr('project {project}', {'project': service['project']}),
      if (service['protected'] == true) tr('protected'),
    ].where((t) => t.isNotEmpty).join(', ');
    final log = Load<Json>(
        api: api,
        ask: false,
        every: const Duration(seconds: 5),
        from: (ask) => api.get('/services/${segment(service['id'] as String)}/logs',
            query: {'lines': widget.tall ? '300' : '40'}, ask: ask),
        builder: (context, data, _) => _log(data['text'] as String, widget.tall ? double.infinity : 132));
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(children: [
        Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('${service['name']}', style: heading),
          Text(detail, maxLines: 2, overflow: TextOverflow.ellipsis, style: small),
        ])),
        const SizedBox(width: 10),
        Text(service['health'] == 'healthy' ? tr('Healthy') : serviceState(service),
            style: strong.copyWith(color: service['ok'] == false ? Tint.removed : isUp(service) ? Tint.added : Tint.muted)),
      ]),
      const SizedBox(height: 12),
      if (widget.tall) Expanded(child: log) else log,
      const SizedBox(height: 12),
      Row(children: [
        if (allowed) ...[
          Expanded(
              child: Act(_doing != null ? tr('Working…') : (up ? tr('Restart') : tr('Start')),
                  icon: up && !widget.tall ? null : (up ? Ico.restart : Ico.power),
                  primary: true,
                  onTap: _doing != null ? null : () => _act(up ? 'restart' : 'start'))),
          if (up) ...[
            const SizedBox(width: 10),
            Expanded(child: Act(tr('Stop'), onTap: _doing != null ? null : () => _act('stop'))),
          ],
        ],
        if (!widget.tall) ...[
          if (allowed) const SizedBox(width: 10),
          Expanded(
              child: Act(tr('View log'),
                  onTap: () => sheet<void>(context,
                      title: tr('Log for {name}', {'name': service['name']}),
                      width: 900,
                      builder: (context) => Load<Json>(
                          api: api,
                          from: (ask) => api.get('/services/${segment(service['id'] as String)}/logs',
                              query: {'lines': '1000'}, ask: ask),
                          builder: (context, data, _) =>
                              _log(data['text'] as String, MediaQuery.sizeOf(context).height * .65))))),
        ],
      ]),
      if (service['can_control'] != true) ...[
        const SizedBox(height: 10),
        Text(tr('Server settings allow read-only access to this service.'), style: small),
      ],
    ]);
  }
}

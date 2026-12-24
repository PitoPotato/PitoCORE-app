import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/app_state.dart';
import '../core/live.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';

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
  if (service['health'] == 'unhealthy') return 'Không khỏe';
  return switch (service['state']) {
    'running' || 'active' => 'Đang chạy',
    'restarting' || 'activating' || 'reloading' => 'Đang mở',
    'paused' => 'Tạm dừng',
    'failed' || 'dead' => 'Bị lỗi',
    _ => service['ok'] == false && service['kind'] == 'systemd' ? 'Bị lỗi' : 'Đang dừng',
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
      return Note(live.machine == null ? '${live.problem ?? 'Đang tải…'}' : 'Chưa có gì ở đây.');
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

/// A service of the system itself, over whatever page is open.
Future<void> showUnit(BuildContext context, Live live, String id) =>
    sheet<void>(context, title: 'Dịch vụ hệ thống', width: 640, builder: (context) {
      // Follows the state while it is open.
      Scope.of(context);
      final unit = live.units.where((s) => s['id'] == id).firstOrNull;
      return unit == null ? const Note('Dịch vụ này không còn.') : ServiceDetail(live, unit);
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
      typed = await askText(context, action == 'stop' ? 'Dừng $name?' : 'Chạy lại $name?',
          note: 'Đây là dịch vụ được bảo vệ. Gõ đúng tên $name để tiếp tục.',
          exact: name,
          action: action == 'stop' ? 'Dừng' : 'Chạy lại');
      if (typed == null) return;
    } else if (action == 'stop') {
      if (!await confirm(context, 'Dừng $name?', 'Dịch vụ sẽ ngừng cho tới khi bạn chạy lại.', 'Dừng')) return;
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

  Widget _log(String text, double height) => Well(text.trimRight().isEmpty ? 'Log trống.' : text.trimRight(), maxHeight: height, end: true);

  @override
  Widget build(BuildContext context) {
    final service = widget.service, api = widget.live.api, up = isUp(service);
    final allowed = service['can_control'] == true && (api.permissions.value == null || api.can('control'));
    final detail = [
      '${service['detail'] ?? ''}',
      if (service['project'] != null) 'dự án ${service['project']}',
      if (service['protected'] == true) 'được bảo vệ',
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
        Text(service['health'] == 'healthy' ? 'Khỏe' : serviceState(service),
            style: strong.copyWith(color: service['ok'] == false ? Tint.removed : isUp(service) ? Tint.added : Tint.muted)),
      ]),
      const SizedBox(height: 12),
      if (widget.tall) Expanded(child: log) else log,
      const SizedBox(height: 12),
      Row(children: [
        if (allowed) ...[
          Expanded(
              child: Act(_doing != null ? 'Đang làm…' : (up ? 'Chạy lại' : 'Chạy'),
                  icon: up && !widget.tall ? null : (up ? Ico.restart : Ico.power),
                  primary: true,
                  onTap: _doing != null ? null : () => _act(up ? 'restart' : 'start'))),
          if (up) ...[
            const SizedBox(width: 10),
            Expanded(child: Act('Dừng', onTap: _doing != null ? null : () => _act('stop'))),
          ],
        ],
        if (!widget.tall) ...[
          if (allowed) const SizedBox(width: 10),
          Expanded(
              child: Act('Xem log',
                  onTap: () => sheet<void>(context,
                      title: 'Log ${service['name']}',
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
        const Text('Dịch vụ này chỉ được xem, theo cài đặt trên máy chủ.', style: small),
      ],
    ]);
  }
}

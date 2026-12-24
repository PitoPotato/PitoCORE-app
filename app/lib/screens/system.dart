import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/app_state.dart';
import '../core/live.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/nav.dart';
import '../ui/words.dart';
import 'services.dart';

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
    final order = '${live.api.machine.name}, xếp theo ${_byRam ? 'RAM' : 'CPU'}';
    final units = ServiceGrid(live, live.units, onPick: (s) => showUnit(context, live, s['id'] as String));
    final errors = [for (final e in live.serviceErrors) if ('${e['source']}'.startsWith('systemd')) e];
    if (wide(context)) {
      return Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Expanded(
            child: Panel(
                title: 'Tiến trình',
                detail: 'Xếp theo ${_byRam ? 'RAM' : 'CPU'}',
                end: sort,
                child: SingleChildScrollView(child: Processes(live, _byRam)))),
        const SizedBox(width: 16),
        Expanded(
            child: Column(children: [
          if (!live.windows) ...[
          Expanded(
              flex: 3,
              child: Panel(
                  title: 'Dịch vụ hệ thống',
                  detail: errors.isEmpty ? 'Chạy thẳng trên máy chủ, không qua Docker' : '${errors.first['message']}',
                  child: SingleChildScrollView(child: units))),
          const SizedBox(height: 16),
          Expanded(
              flex: 3,
              child: Panel(
                  hue: Hue.teal,
                  title: 'Cổng đang mở',
                  detail: 'Mở trang web của máy chủ ngay trên thiết bị này',
                  child: SingleChildScrollView(child: Ports(live)))),
          const SizedBox(height: 16),
          ],
          Expanded(
              flex: 3,
              child: Panel(
                  hue: Hue.slate,
                  title: 'Nhật ký',
                  detail: 'Ai đã làm gì trên máy này',
                  child: SingleChildScrollView(child: Audit(live)))),
        ])),
      ]);
    }
    if (live.windows) {
      final audit = _tab == 1;
      return Screen(title: 'Hệ thống', detail: audit ? live.api.machine.name : order, onBack: nav.back, children: [
        Segments(const ['Tiến trình', 'Nhật ký'], index: audit ? 1 : 0, onChange: (i) => setState(() => _tab = i)),
        if (!audit) Align(alignment: Alignment.centerRight, child: sort),
        Block(children: [audit ? Audit(live) : Processes(live, _byRam)]),
      ]);
    }
    return Screen(title: 'Hệ thống', detail: _tab == 1 ? order : live.api.machine.name, onBack: nav.back, children: [
      Segments(const ['Dịch vụ', 'Tiến trình', 'Cổng', 'Nhật ký'], index: _tab, onChange: (i) => setState(() => _tab = i)),
      if (_tab == 1) Align(alignment: Alignment.centerRight, child: sort),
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
                Expanded(child: Text('${p['name']}', maxLines: 1, overflow: TextOverflow.ellipsis, style: strong)),
                SizedBox(
                    width: 56,
                    child: Text(p['cpu'] == null ? '–' : '${(p['cpu'] as num).round()}%', textAlign: TextAlign.right)),
                SizedBox(width: 86, child: Text(size(p['ram'] as num? ?? 0), textAlign: TextAlign.right)),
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
              if (ports.isEmpty) return const Note('Không có cổng nào đang mở.');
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
                            Text(tunnel == null ? 'Đang nghe' : 'Đang mở tại ${tunnel.url}',
                                maxLines: 1, overflow: TextOverflow.ellipsis, style: small),
                          ])),
                          if (tunnel != null) ...[
                            Round(Ico.close, size: 40, label: 'Đóng cổng $port', onTap: () => state.closeTunnel(key)),
                            const SizedBox(width: 8),
                          ],
                          Act('Mở',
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

const _actions = {
  'device.pair': 'Ghép thiết bị',
  'device.revoke': 'Gỡ thiết bị',
  'auth.unlock': 'Mở khóa',
  'service.start': 'Chạy',
  'service.stop': 'Dừng',
  'service.restart': 'Chạy lại',
  'docker.container.create': 'Tạo container',
  'docker.container.start': 'Chạy container',
  'docker.container.stop': 'Dừng container',
  'docker.container.restart': 'Chạy lại container',
  'docker.container.pause': 'Tạm dừng container',
  'docker.container.unpause': 'Chạy tiếp container',
  'docker.container.kill': 'Buộc dừng container',
  'docker.container.update': 'Sửa container',
  'docker.container.delete': 'Xóa container',
  'docker.image.pull': 'Tải image',
  'docker.images.delete': 'Xóa image',
  'docker.volumes.delete': 'Xóa volume',
  'docker.networks.delete': 'Xóa mạng',
  'docker.prune': 'Dọn Docker',
  'docker.project.create': 'Tạo nhóm container',
  'docker.project.start': 'Chạy nhóm',
  'docker.project.stop': 'Dừng nhóm',
  'docker.project.restart': 'Chạy lại nhóm',
  'docker.project.up': 'Áp dụng file compose',
  'docker.project.pull': 'Tải image cho nhóm',
  'docker.project.down': 'Gỡ nhóm',
  'files.reveal': 'Mở file nhạy cảm',
  'files.upload': 'Tải file lên',
  'files.paste': 'Gửi file vào terminal',
  'files.save': 'Lưu file',
  'files.move': 'Chuyển file',
  'files.trash': 'Bỏ vào thùng rác',
  'files.folder': 'Tạo thư mục',
  'terminal.create': 'Mở terminal',
  'terminal.rename': 'Đổi tên terminal',
  'machine.wake': 'Gửi tín hiệu bật máy',
  'terminal.attach': 'Vào terminal',
  'terminal.end': 'Kết thúc terminal',
  'terminal.window.close': 'Đóng cửa sổ',
  'terminal.pane.close': 'Đóng ô',
  'agent.start': 'Mở AI',
};

const _results = {
  'ok': 'xong',
  'failed': 'không thành công',
  'claimed': 'chờ đồng ý',
  'approved': 'đã đồng ý',
  'rejected': 'bị từ chối',
  'bad_signature': 'sai chữ ký',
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
        if (entries.isEmpty) return const Note('Chưa có việc nào được ghi lại.');
        return Column(
            children: ruled([
          for (final e in entries)
            Item(
                title: '${_actions[e['action']] ?? e['action']}${e['target'] == null ? '' : ': ${e['target']}'}',
                detail: '${e['device'] == 'server' ? 'Máy chủ' : e['device']}, ${_results[e['result']] ?? e['result']}',
                end: Text(when(fromSeconds(e['ts'] as num)), style: small)),
        ]));
      });
}

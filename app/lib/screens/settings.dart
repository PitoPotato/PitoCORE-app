import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/app_state.dart';
import '../core/api.dart';
import '../core/journal.dart';
import '../core/live.dart';
import '../core/updates.dart' show appVersion;
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/nav.dart';
import 'alerts.dart';
import 'machines.dart';
import 'pair_phone.dart';
import 'terminal.dart';
import 'updates.dart';

export '../core/updates.dart' show appVersion;

/// The parts of the settings, in the order of [Nav.settings].
final settingsParts = [
  (Ico.tune, 'Chung'),
  (Ico.screen, 'Hiển thị'),
  (Ico.bell, 'Thông báo'),
  (Ico.server, 'Máy đã ghép'),
  (Ico.file, 'Về app'),
  (Ico.down, 'Cập nhật'),
  if (!Platform.isAndroid) (Ico.keyboard, 'Phím tắt'),
];

/// Settings of the whole app. Nothing here changes a server.
class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final nav = NavScope.of(context), at = nav.settings.clamp(0, settingsParts.length - 1);
    void pick(int i) => nav.go(() => nav.settings = i);
    final part = switch (at) {
      0 => const _General(),
      1 => const _Display(),
      2 => const _Notices(),
      3 => const _Machines(),
      4 => const _About(),
      updatesPart => const UpdatesPane(),
      _ => const _Keys(),
    };
    if (wide(context)) {
      return Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        SizedBox(
            width: 250,
            child: Panel(
                title: 'Cài đặt',
                detail: 'Cho cả app',
                child: ListView(children: [
                  for (final (i, (icon, title)) in settingsParts.indexed)
                    Item(icon: icon, title: title, chosen: i == at, onTap: () => pick(i)),
                ]))),
        const SizedBox(width: 16),
        Expanded(child: Screen(key: ValueKey(at), title: settingsParts[at].$2, narrow: true, children: [part])),
      ]);
    }
    return Screen(title: 'Cài đặt', detail: 'Cho cả app', children: [
      Segments([for (final p in settingsParts) p.$2],
          icons: [for (final p in settingsParts) p.$1], scroll: true, index: at, onChange: pick),
      part,
    ]);
  }
}

class _General extends StatefulWidget {
  const _General();

  @override
  State<_General> createState() => _GeneralState();
}

class _GeneralState extends State<_General> {
  /// Null until Windows answers.
  bool? _startup;

  @override
  void initState() {
    super.initState();
    _read();
  }

  Future<void> _read() async {
    final on = await Scope.read(context).device.startsWithSystem();
    if (mounted) setState(() => _startup = on);
  }

  @override
  Widget build(BuildContext context) {
    final state = Scope.of(context), prefs = state.prefs;
    return _Parts([
      Block(title: 'Khi mở app', children: [
        Segments(const ['Trang chính', 'Máy dùng gần nhất'],
            index: prefs.startAtMachine ? 1 : 0,
            onChange: (i) => state.setPrefs((p) => p.startAtMachine = i == 1)),
      ]),
      if (!Platform.isAndroid)
        Block(
            title: 'Windows',
            children: ruled([
              SwitchItem(
                  icon: Ico.power,
                  title: 'Khởi động cùng Windows',
                  detail: prefs.tray ? 'App mở sẵn ở cạnh đồng hồ.' : 'App mở khi bạn đăng nhập.',
                  on: _startup ?? false,
                  onChange: _startup == null
                      ? null
                      : (on) async {
                          await attempt(context, () => state.device.setStartWithSystem(on));
                          await _read();
                        }),
              SwitchItem(
                  icon: Ico.down,
                  title: 'Đóng cửa sổ thì thu về cạnh đồng hồ',
                  detail: 'App vẫn chạy để báo cho bạn. Bấm chuột phải vào biểu tượng để thoát hẳn.',
                  on: prefs.tray,
                  onChange: (on) async {
                    state.setPrefs((p) => p.tray = on);
                    await attempt(context, () => state.device.setTray(on));
                  }),
            ])),
      Block(children: [
        SwitchItem(
            icon: Ico.spark,
            title: 'Phần bắt đầu nhanh ở Trang chính',
            on: prefs.tips,
            onChange: (on) => state.setPrefs((p) => p.tips = on)),
      ]),
    ]);
  }
}

class _Display extends StatelessWidget {
  const _Display();

  @override
  Widget build(BuildContext context) {
    final state = Scope.of(context), prefs = state.prefs;
    final only = Hue.named(prefs.hue);
    return _Parts([
      Block(title: 'Màu', children: [
        Segments(const ['Mỗi khu vực một màu', 'Một màu'],
            index: only == null ? 0 : 1,
            onChange: (i) => state.setPrefs((p) => p.hue = i == 0 ? null : (p.hue ?? Hue.orange.name))),
        if (only != null) ...[
          const SizedBox(height: 14),
          Swatches(only, onPick: (hue) => state.setPrefs((p) => p.hue = hue.name)),
        ] else
          const Padding(
              padding: EdgeInsets.fromLTRB(10, 10, 10, 2),
              child: Text('Màu của từng máy đổi ở mục Máy đã ghép.', style: small)),
      ]),
      Block(title: 'Hiệu ứng', children: [
        Segments(const ['Tắt', 'Nhẹ', 'Đầy đủ'], index: prefs.motion, onChange: (i) => state.setPrefs((p) => p.motion = i)),
      ]),
      Block(title: 'Chữ trong app', children: [
        _Stepper('Cỡ chữ', '${(prefs.text * 100).round()}%',
            less: prefs.text < .85 ? null : () => state.setPrefs((p) => p.text = ((p.text * 10).round() - 1) / 10),
            more: prefs.text > 1.35 ? null : () => state.setPrefs((p) => p.text = ((p.text * 10).round() + 1) / 10)),
      ]),
      if (!Platform.isAndroid)
        Block(children: [
          SwitchItem(
              icon: Ico.split,
              title: 'Thu gọn thanh bên',
              detail: 'Chỉ hiện biểu tượng. Cửa sổ hẹp thì app tự thu gọn.',
              on: prefs.compact,
              onChange: (on) => state.setPrefs((p) => p.compact = on)),
        ]),
      Block(title: 'Terminal', children: [
        _Stepper('Cỡ chữ terminal', '${prefs.terminal.round()}',
            less: prefs.terminal <= 9 ? null : () => state.setPrefs((p) => p.terminal--),
            more: prefs.terminal >= 24 ? null : () => state.setPrefs((p) => p.terminal++)),
        const SizedBox(height: 10),
        Glass(
            dark: true,
            radius: 18,
            padding: const EdgeInsets.all(14),
            child: SizedBox(
                width: double.infinity,
                child: Text('~/du-an\$ git status\nTiếng Việt có dấu',
                    textScaler: TextScaler.noScaling, style: mono.copyWith(fontSize: prefs.terminal)))),
        const SizedBox(height: 12),
        Act('Lệnh đã lưu (${state.commands.length})', icon: Ico.layers, onTap: () => savedCommands(context, null)),
      ]),
    ]);
  }
}

class _Stepper extends StatelessWidget {
  const _Stepper(this.name, this.value, {required this.less, required this.more});

  final String name, value;
  final VoidCallback? less, more;

  @override
  Widget build(BuildContext context) => Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10),
      child: Row(children: [
        Expanded(child: Text(name, style: strong)),
        Round(Ico.minus, size: 44, label: 'Giảm ${name.toLowerCase()}', onTap: less),
        SizedBox(width: 64, child: Text(value, textAlign: TextAlign.center, style: strong)),
        Round(Ico.plus, size: 44, label: 'Tăng ${name.toLowerCase()}', onTap: more),
      ]));
}

class _Notices extends StatelessWidget {
  const _Notices();

  @override
  Widget build(BuildContext context) {
    final state = Scope.of(context);
    return _Parts([
      if (Platform.isAndroid)
        Block(children: [
          SwitchItem(icon: Ico.bell, title: 'Báo cả khi đóng app',
              detail: 'Android sẽ giữ một thông báo im lặng khi PitoCORE đang kết nối.', on: state.background,
              onChange: (on) => attempt(context, () => reach(() => state.setBackground(on)))),
          if (state.background)
            Act('Cài đặt tối ưu pin', icon: Ico.power, onTap: () => attempt(context, state.device.batterySettings)),
        ]),
      if (!Platform.isAndroid)
        Block(children: [
          SwitchItem(
              icon: Ico.bell,
              title: 'Hiện thông báo của Windows',
              detail: 'Chỉ khi bạn đang ở cửa sổ khác.',
              on: state.prefs.notify,
              onChange: (on) => state.setPrefs((p) => p.notify = on)),
        ]),
      Block(
          title: 'Báo cho mình khi',
          children: ruled([
            for (final kind in AlertKind.values)
              SwitchItem(
                  icon: alertIcon(kind),
                  hue: alertHue(kind),
                  title: alertKindNames[kind]!.$1,
                  detail: alertKindNames[kind]!.$2,
                  on: state.alertKinds.contains(kind),
                  onChange: (_) => state.toggleAlert(kind)),
          ])),
      if (state.machines.isNotEmpty)
        Block(title: 'Ngưỡng cảnh báo trên máy', children: ruled([
          for (final machine in state.machines)
            () {
              final live = state.liveOf(machine);
              final supported = live.core?.has('alert_settings') == true;
              return Item(icon: Ico.server, title: machine.name,
                  detail: supported ? 'Ngưỡng tài nguyên và container bỏ qua' : 'Chưa có cài đặt ngưỡng',
                  onTap: supported ? () => _thresholds(context, live) : null);
            }(),
        ])),
    ]);
  }
}

Future<void> _thresholds(BuildContext context, Live live) async {
  await attempt(context, () async {
    final settings = await live.api.get('/alerts/settings', ask: false);
    final containers = List<Json>.of(live.containers);
    if (!context.mounted) return;
    await sheet<void>(context, title: 'Cảnh báo · ${live.api.machine.name}',
        builder: (_) => _ThresholdFields(live, settings, containers));
  });
}

class _ThresholdFields extends StatefulWidget {
  const _ThresholdFields(this.live, this.settings, this.containers);

  final Live live;
  final Json settings;
  final List<Json> containers;

  @override
  State<_ThresholdFields> createState() => _ThresholdFieldsState();
}

class _ThresholdFieldsState extends State<_ThresholdFields> {
  static const _labels = {'disk': 'Ổ đĩa (%)', 'cpu': 'CPU (%)', 'ram': 'RAM (%)',
    'temperature': 'Nhiệt độ (°C)', 'minutes': 'Thời gian vượt ngưỡng (phút)'};
  late final _fields = {for (final key in _labels.keys) key: TextEditingController(text: '${widget.settings[key] ?? ''}')};
  late final _ignore = (widget.settings['ignore'] as List).cast<String>().toSet();
  bool _busy = false;

  @override
  void dispose() {
    for (final field in _fields.values) {
      field.dispose();
    }
    super.dispose();
  }

  Future<void> _save() async {
    setState(() => _busy = true);
    await attempt(context, () async {
      final values = <String, Object?>{};
      for (final MapEntry(:key, :value) in _fields.entries) {
        final text = value.text.trim().replaceAll(',', '.');
        final number = num.tryParse(text);
        final max = key == 'minutes' ? 1440 : key == 'temperature' ? 200 : 100;
        if (number != null && number.isFinite && number >= 0 && number <= max) {
          values[key] = number;
        } else if (text.isEmpty && key != 'minutes') {
          values[key] = null;
        } else {
          throw ApiError('alert_setting', '${_labels[key]} cần nằm trong khoảng 0 đến $max.');
        }
      }
      values['ignore'] = _ignore.toList();
      await widget.live.api.call('PUT', '/alerts/settings', body: values);
      if (mounted) Navigator.pop(context);
    });
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 10, children: [
    const Text('Để trống một ngưỡng nếu không muốn nhận cảnh báo đó.'),
    for (final MapEntry(:key, :value) in _labels.entries) ...[Text(value), Field(_fields[key]!, hint: value)],
    if (widget.containers.isNotEmpty) const Text('Bỏ qua cảnh báo container'),
    for (final container in widget.containers)
      SwitchItem(
        title: '${container['name']}',
        detail: container['source'] as String?,
        on: _ignore.contains(container['id']) || _ignore.contains(container['instance']),
        onChange: _busy ? null : (on) => setState(() {
          final id = container['id'] as String;
          if (on) {
            _ignore.add(id);
          } else {
            _ignore.remove(id);
            _ignore.remove(container['instance']);
          }
        }),
      ),
    Act('Lưu', primary: true, onTap: _busy ? null : _save),
  ]);
}

class _Machines extends StatelessWidget {
  const _Machines();

  @override
  Widget build(BuildContext context) {
    final state = Scope.of(context);
    return _Parts([
      Block(children: [
        if (state.machines.isEmpty) const Note('Chưa ghép máy nào.', icon: Ico.server),
        ...ruled([
          for (final machine in state.machines)
            Item(
                icon: Ico.server,
                hue: machineHue(state, machine),
                lit: machine == state.selected,
                title: machine.name,
                detail: Uri.parse(machine.url).host,
                end: const Icn(Ico.more),
                onTap: () => machineMenu(context, machine)),
        ]),
        const SizedBox(height: 10),
        Act('Ghép máy mới', icon: Ico.plus, primary: true, onTap: () => pairMachine(context)),
      ]),
      if (phoneItem(context) case final item?) Block(children: [item]),
      const Padding(
          padding: EdgeInsets.symmetric(horizontal: 10),
          child: Text('Bấm vào một máy để đổi tên, đổi màu hoặc gỡ khỏi app.', style: small)),
    ]);
  }
}

class _About extends StatefulWidget {
  const _About();

  @override
  State<_About> createState() => _AboutState();
}

class _AboutState extends State<_About> {
  var _copied = false;

  @override
  Widget build(BuildContext context) {
    final lines = Journal.lines;
    return _Parts([
      Block(children: [
        const Item(picture: Mark(44), title: 'PitoCORE', detail: 'Phiên bản $appVersion'),
        const Item(icon: Ico.bot, title: 'PitoPotato', detail: 'Tác giả · github.com/PitoPotato'),
        const Item(
            icon: Ico.file,
            title: 'PolyForm Noncommercial 1.0.0',
            detail: 'Mã nguồn mở để xem, phi thương mại. Bản làm tiếp phải ghi công PitoPotato.',
            lines: 2),
        const SizedBox(height: 8),
        Act('Xem các giấy phép',
            icon: Ico.file,
            onTap: () => showLicensePage(context: context, applicationName: 'PitoCORE', applicationVersion: appVersion)),
      ]),
      Block(title: 'Nhật ký lỗi của app', children: [
        if (lines.isEmpty)
          const Padding(padding: EdgeInsets.fromLTRB(10, 0, 10, 8), child: Text('Chưa có lỗi nào.', style: small))
        else ...[
          Glass(
              dark: true,
              radius: 18,
              padding: const EdgeInsets.all(12),
              child: SizedBox(
                  height: 220,
                  width: double.infinity,
                  child: SingleChildScrollView(
                      reverse: true,
                      child: SelectableText(lines.join('\n'), style: mono.copyWith(fontSize: 12))))),
          const SizedBox(height: 12),
          Row(children: [
            Expanded(
                child: Act(_copied ? 'Đã chép' : 'Chép nhật ký', icon: _copied ? Ico.check : Ico.clipboard, onTap: () async {
              await Clipboard.setData(ClipboardData(text: lines.join('\n')));
              if (mounted) setState(() => _copied = true);
            })),
            const SizedBox(width: 10),
            Expanded(child: Act('Xóa', icon: Ico.trash, onTap: () => setState(Journal.clear))),
          ]),
        ],
      ]),
    ]);
  }
}

class _Keys extends StatelessWidget {
  const _Keys();

  @override
  Widget build(BuildContext context) => _Parts([
        for (final (title, keys) in [
          (
            'Đi lại',
            [
              ('Ctrl K', 'Tìm nhanh'),
              ('Ctrl Shift P', 'Tìm nhanh, cả khi đang gõ trong terminal'),
              ('Ctrl 0', 'Trang chính'),
              for (final (i, s) in sectionsOf(Scope.of(context).live).indexed)
                ('Ctrl ${i + 1}', '${s.title} của máy đang chọn'),
              ('Ctrl ,', 'Cài đặt'),
            ]
          ),
          (
            'Trong terminal',
            [
              ('Ctrl Shift C', 'Chép chữ đang chọn'),
              ('Ctrl Shift V', 'Dán'),
              ('Ctrl + / Ctrl -', 'Phóng to, thu nhỏ chữ'),
            ]
          ),
        ])
          Block(
              title: title,
              children: ruled([
                for (final (key, what) in keys)
                  Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
                      child: Row(children: [
                        SizedBox(width: 150, child: Align(alignment: Alignment.centerLeft, child: Pill(key))),
                        Expanded(child: Text(what)),
                      ])),
              ])),
      ]);
}

class _Parts extends StatelessWidget {
  const _Parts(this.children);

  final List<Widget> children;

  @override
  Widget build(BuildContext context) =>
      Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 14, children: children);
}

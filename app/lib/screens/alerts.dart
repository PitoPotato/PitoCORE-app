import 'package:material_ui/material_ui.dart';

import '../core/app_state.dart';
import '../core/live.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/nav.dart';
import '../ui/words.dart';

const alertKindNames = {
  AlertKind.agent: ('AI', 'Claude Code hoặc Codex cần bạn duyệt, hoặc đã xong'),
  AlertKind.error: ('Dịch vụ lỗi', 'Một dịch vụ đang chạy bị dừng hoặc báo lỗi'),
  AlertKind.limit: ('Giới hạn và cập nhật', 'Tài nguyên vượt ngưỡng hoặc có bản cập nhật lõi'),
  AlertKind.offline: ('Mất kết nối', 'Một máy đang mở bỗng không trả lời'),
};

Ico alertIcon(AlertKind kind) => switch (kind) {
      AlertKind.agent => Ico.spark,
      AlertKind.error => Ico.warning,
      AlertKind.limit => Ico.chart,
      AlertKind.offline => Ico.share,
    };

Hue alertHue(AlertKind kind) => switch (kind) {
      AlertKind.agent => Hue.fuchsia,
      AlertKind.error => Hue.cyan,
      AlertKind.limit => Hue.blue,
      AlertKind.offline => Hue.slate,
    };

/// Alerts of every machine.
class AlertsScreen extends StatefulWidget {
  const AlertsScreen({super.key});

  @override
  State<AlertsScreen> createState() => _AlertsScreenState();
}

class _AlertsScreenState extends State<AlertsScreen> {
  var _tab = 0;

  Section _place(Alert alert) => switch (alert.kind) {
        AlertKind.agent => Section.ai,
        AlertKind.error => Section.docker,
        _ => Section.overview,
      };

  @override
  Widget build(BuildContext context) {
    final state = Scope.of(context), nav = NavScope.read(context);
    final shown = [for (final a in state.alerts) if (_tab == 1 || !a.seen) a];
    return Screen(
        title: 'Cảnh báo',
        detail: state.unseen == 0 ? 'Không có gì mới' : '${state.unseen} việc chưa xem',
        narrow: true,
        actions: [
          Round(Ico.gear,
              label: 'Chọn việc cần báo',
              onTap: () => nav.go(() {
                    nav.section = Section.settings;
                    nav.settings = 2;
                  })),
        ],
        children: [
          Segments(const ['Chưa xem', 'Tất cả'], index: _tab, onChange: (i) => setState(() => _tab = i)),
          Block(children: [
            if (shown.isEmpty)
              Note(_tab == 0 ? 'Bạn đã xem hết cảnh báo.' : 'Chưa có cảnh báo nào.',
                  icon: Ico.check),
            ...ruled([
              for (final a in shown)
                () {
                  final machine = state.machineOf(a.machine);
                  return Item(
                      icon: alertIcon(a.kind),
                      hue: alertHue(a.kind),
                      lit: !a.seen,
                      title: a.title,
                      detail: [
                        if (machine != null && a.detail != machine.name) machine.name,
                        if (a.detail.isNotEmpty) a.detail,
                      ].join(': '),
                      end: Text(when(a.at), style: small),
                      onTap: () {
                        state.markSeen(a);
                        if (machine != null) enter(context, machine, _place(a));
                      });
                }(),
            ]),
          ]),
          if (state.alerts.isNotEmpty)
            Row(children: [
              Expanded(
                  child: Act('Đánh dấu đã xem hết', icon: Ico.check, onTap: state.unseen == 0 ? null : state.markSeen)),
              const SizedBox(width: 10),
              Expanded(
                  child: Act('Xóa hết', icon: Ico.trash, onTap: () async {
                if (await confirm(context, 'Xóa hết cảnh báo?', 'Chỉ xóa danh sách trong app này.', 'Xóa')) {
                  state.clearAlerts();
                }
              })),
            ]),
        ]);
  }
}

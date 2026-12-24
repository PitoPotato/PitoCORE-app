import 'package:material_ui/material_ui.dart';

import '../core/i18n.dart';
import '../core/app_state.dart';
import '../core/live.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/nav.dart';
import '../ui/words.dart';
import 'notices.dart';

Map<AlertKind, (String, String)> get alertKindNames => {
  AlertKind.agent: (tr('AI'), tr('Claude Code or Codex needs approval or has finished')),
  AlertKind.error: (tr('Service failure'), tr('A running service stopped or reported an error')),
  AlertKind.limit: (tr('Limits and updates'), tr('A resource limit was exceeded or a core update is available')),
  AlertKind.offline: (tr('Disconnected'), tr('A machine stopped responding')),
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
        title: tr('Alerts'),
        detail: state.unseen == 0 ? tr('No new alerts') : trn(state.unseen, '{n} unread alert', '{n} unread alerts'),
        narrow: true,
        actions: [
          Round(Ico.gear,
              label: tr('Choose which alerts to show'),
              onTap: () => openNotices(nav)),
        ],
        children: [
          Segments([tr('Unread'), tr('All')], index: _tab, onChange: (i) => setState(() => _tab = i)),
          Block(children: [
            if (shown.isEmpty)
              Note(_tab == 0 ? tr('You\'re all caught up.') : tr('No alerts yet.'),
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
                        if (machine != null && !a.detail.startsWith(machine.name)) machine.name,
                        if (a.detail.isNotEmpty) a.detail,
                      ].join(': '),
                      end: Text(when(a.at), style: small),
                      lines: a.place == 'report' ? 6 : 2,
                      onTap: () {
                        state.markSeen(a);
                        if (machine == null) return;
                        if (a.place != null) {
                          openNotification(context, machine, a.place!);
                        } else {
                          enter(context, machine, _place(a));
                        }
                      });
                }(),
            ]),
          ]),
          if (state.alerts.isNotEmpty)
            Row(children: [
              Expanded(
                  child: Act(tr('Mark all as read'), icon: Ico.check, onTap: state.unseen == 0 ? null : state.markSeen)),
              const SizedBox(width: 10),
              Expanded(
                  child: Act(tr('Clear all'), icon: Ico.trash, onTap: () async {
                if (await confirm(context, tr('Clear all alerts?'), tr('This clears the list on this app only.'), tr('Delete'))) {
                  state.clearAlerts();
                }
              })),
            ]),
        ]);
  }
}

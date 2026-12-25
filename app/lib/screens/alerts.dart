import 'package:material_ui/material_ui.dart';

import '../core/i18n.dart';
import '../core/app_state.dart';
import '../core/live.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/layouts.dart';
import '../ui/nav.dart';
import '../ui/words.dart';
import 'notices.dart';
import 'remedies.dart';
import 'logs.dart';
import 'ask_codex.dart';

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

/// Goes to what the alert is about.
void openAlert(BuildContext context, Alert alert) {
  final state = Scope.read(context), machine = state.machineOf(alert.machine);
  state.markSeen(alert);
  if (machine == null) return;
  if (alert.place != null) {
    openNotification(context, machine, alert.place!);
  } else {
    enter(
        context,
        machine,
        switch (alert.kind) {
          AlertKind.agent => Section.ai,
          AlertKind.error => Section.docker,
          _ => Section.overview,
        });
  }
}

/// Alerts of every machine.
class AlertsScreen extends StatefulWidget {
  const AlertsScreen({super.key});

  @override
  State<AlertsScreen> createState() => _AlertsScreenState();
}

class _AlertsScreenState extends State<AlertsScreen> {
  final _ready = <Live, Future<bool>>{};
  var _tab = 0;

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
          if (state.alerts.isNotEmpty)
            Row(children: [
              Expanded(
                  flex: 4,
                  child: Act(tr('Mark all as read'), icon: Ico.check, onTap: state.unseen == 0 ? null : state.markSeen)),
              const SizedBox(width: 10),
              Expanded(
                  flex: 3,
                  child: Act(tr('Clear all'), icon: Ico.trash, onTap: () async {
                if (await confirm(context, tr('Clear all alerts?'), tr('This clears the list on this app only.'), tr('Delete'))) {
                  state.clearAlerts();
                }
              })),
            ]),
          if (shown.isEmpty)
            Block(children: [Note(_tab == 0 ? tr('You\'re all caught up.') : tr('No alerts yet.'), icon: Ico.check)])
          else
            ...switch (layoutOf(context, Part.alerts)) {
              Layout.timeline => _timeline(context, shown),
              Layout.compact => [
                  Block(children: ruled([for (final a in shown) _Line(a, below: a.seen ? null : _actions(context, a))])),
                ],
              _ => [
                  Block(
                      children: ruled([
                    for (final a in shown)
                      Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                        Item(
                            icon: alertIcon(a.kind),
                            hue: alertHue(a.kind),
                            lit: !a.seen,
                            title: a.title,
                            detail: _detail(state, a),
                            end: Text(when(a.at), style: small),
                            lines: a.place == 'report' ? 6 : 2,
                            onTap: () => openAlert(context, a)),
                        if (_actions(context, a) case final actions?)
                          Padding(padding: const EdgeInsetsDirectional.only(start: 60, bottom: 8), child: actions),
                      ]),
                  ])),
                ],
            },
        ]);
  }

  /// One pane for each day, along a line of time.
  List<Widget> _timeline(BuildContext context, List<Alert> shown) {
    final days = <String, List<Alert>>{};
    for (final a in shown) {
      days.putIfAbsent(when(a.at, daily: true), () => []).add(a);
    }
    return [
      for (final MapEntry(key: day, value: alerts) in days.entries)
        Block(title: day, children: [
          for (final (i, a) in alerts.indexed)
            Tap(
                onTap: () => openAlert(context, a),
                radius: 16,
                child: IntrinsicHeight(
                    child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  SizedBox(
                      width: 54,
                      child: Padding(padding: const EdgeInsets.only(top: 14), child: Text(clock(a.at), textAlign: TextAlign.center, style: small))),
                  SizedBox(
                      width: 40,
                      child: Column(children: [
                        ColoredBox(color: i == 0 ? Colors.transparent : const Color(0x33ffffff), child: const SizedBox(width: 2, height: 8)),
                        if (a.seen)
                          Container(
                              width: 32,
                              height: 32,
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                  color: Look.signOf(context, alertHue(a.kind)).deep.withValues(alpha: .28), shape: BoxShape.circle),
                              child: Icn(alertIcon(a.kind), size: 16, color: Look.signOf(context, alertHue(a.kind)).light))
                        else
                          Lit(
                              hue: alertHue(a.kind),
                              sign: true,
                              radius: 16,
                              child: SizedBox.square(dimension: 32, child: Center(child: Icn(alertIcon(a.kind), size: 16)))),
                        if (i + 1 < alerts.length)
                          const Expanded(child: ColoredBox(color: Color(0x33ffffff), child: SizedBox(width: 2))),
                      ])),
                  const SizedBox(width: 10),
                  Expanded(
                      child: Padding(
                          padding: const EdgeInsets.only(top: 12, bottom: 14),
                          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                            Text(a.title, style: strong),
                            Text(_detail(Scope.of(context), a), style: small),
                            if (_actions(context, a) case final actions?) Padding(padding: const EdgeInsets.only(top: 8), child: actions),
                          ]))),
                ]))),
        ]),
    ];
  }

  String _detail(AppState state, Alert a) {
    final machine = state.machineOf(a.machine);
    return [
      if (machine != null && !a.detail.startsWith(machine.name)) machine.name,
      if (a.detail.isNotEmpty) a.detail,
    ].join(': ');
  }

  /// What can be done about an alert right here, or null when there is nothing.
  Widget? _actions(BuildContext context, Alert a) {
    final state = Scope.of(context), machine = state.machineOf(a.machine);
    if (machine == null) return null;
    final live = state.liveOf(machine);
    final actions = [
      if (live.core?.has('logs') == true && (a.place?.startsWith('docker:') == true || a.place?.startsWith('systemd:') == true))
        Act(tr('Logs'), icon: Ico.file, height: 40, onTap: () => openLogs(context, live, service: a.place, at: a.at)),
      if (canAsk(live) && a.place != 'report' && a.id?.startsWith('alert:') == true)
        FutureBuilder<bool>(
          future: _ready.putIfAbsent(live, () => codexReady(live)),
          builder: (_, ready) => ready.data == true && canAsk(live)
              ? Act(tr('Ask Codex'), icon: Ico.spark, height: 40, onTap: () => askCodex(context, live, a.id!.substring(6)))
              : const SizedBox.shrink(),
        ),
      if (a.fix != null && live.core?.has('remedies') == true && live.api.can('control'))
        Act(tr('Automatic fixes'), icon: Ico.tune, height: 40, onTap: () => remedies(context, live.api, focus: a.fix)),
    ];
    return actions.isEmpty ? null : Wrap(spacing: 8, runSpacing: 8, children: actions);
  }
}

/// An alert on a single line.
class _Line extends StatelessWidget {
  const _Line(this.alert, {this.below});

  final Alert alert;
  final Widget? below;

  @override
  Widget build(BuildContext context) {
    final a = alert, machine = Scope.of(context).machineOf(a.machine);
    return Tap(
        onTap: () => openAlert(context, a),
        radius: 12,
        child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 11),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, spacing: 8, children: [
              Row(children: [
                Icn(alertIcon(a.kind), size: 18, color: a.seen ? Tint.muted : Look.hueOf(context, alertHue(a.kind)).light),
                const SizedBox(width: 12),
                Expanded(
                    child: Text(a.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 15, height: 1.3, fontWeight: a.seen ? FontWeight.w400 : FontWeight.w600))),
                if (machine != null) ...[
                  const SizedBox(width: 10),
                  ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: wide(context) ? 200 : 90),
                      child: Text(machine.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: small)),
                ],
                const SizedBox(width: 12),
                Text(when(a.at), style: small),
              ]),
              ?below,
            ])));
  }
}

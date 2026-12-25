import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/app_state.dart';
import '../core/i18n.dart';
import '../core/live.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/nav.dart';
import 'devices.dart';
import 'notices.dart';

/// Every mark accompanies the real page. No synthetic metrics or demo sessions.
List<Section> tourPages(Live live) => [
  Section.main,
  Section.overview,
  if (sectionsOf(live).contains(Section.docker)) Section.docker,
  if (live.api.can('terminal')) Section.terminal,
  if (live.api.can('agents') &&
      (live.core == null ||
          live.core!.has('agents') ||
          live.core!.has('codex_chat') ||
          live.core!.has('claude_remote')))
    Section.ai,
  Section.alerts,
];

Future<void> startTour(Nav nav, Live live) => nav.go(() {
  nav.forget();
  nav.section = Section.main;
  nav.tour = tourPages(live);
});

class TourMark extends StatelessWidget {
  const TourMark(this.nav, {super.key});
  final Nav nav;
  @override
  Widget build(BuildContext context) {
    final steps = nav.tour, at = steps.indexOf(nav.section);
    if (at < 0) return const SizedBox.shrink();
    final detail = switch (nav.section) {
      Section.main => tr('Choose a machine to see its current status.'),
      Section.overview => tr('Check resource use and recent activity here.'),
      Section.docker => tr('View containers and their logs.'),
      Section.terminal => tr('The session keeps running on the server when you close the app.'),
      Section.ai => tr('The app alerts you when AI needs approval or has finished.'),
      _ => tr('Review alerts from all your machines.'),
    };
    void end() => nav.go(() => nav.tour = const []);
    return Semantics(
      container: true,
      liveRegion: true,
      child: Block(
        hue: nav.section.hue,
        children: [
          Text('${at + 1}/${steps.length} · ${nav.section.title}', style: strong),
          Text(detail, style: small),
          const SizedBox(height: 10),
          Row(
            spacing: 8,
            children: [
              Expanded(child: Act(tr('Skip'), onTap: end)),
              Expanded(
                child: Act(
                  at == steps.length - 1 ? tr('Finish') : tr('Next'),
                  primary: true,
                  onTap: at == steps.length - 1 ? end : () => nav.go(() => nav.section = steps[at + 1]),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class SetupList extends StatefulWidget {
  const SetupList(this.live, {super.key});
  final Live live;
  @override
  State<SetupList> createState() => _SetupListState();
}

class _SetupListState extends State<SetupList> {
  Live get live => widget.live;
  bool backups = false, limits = false, codex = false;
  @override
  void initState() {
    super.initState();
    _check();
  }

  Future<void> _check() async {
    final api = live.api, core = live.core;
    Future<Json?> read(String path) async {
      try {
        return await api.get(path, ask: false);
      } on ApiError {
        return null;
      }
    }

    if (core?.has('alert_settings') == true && api.can('control')) {
      final settings = await read('/alerts/settings');
      if (!mounted) return;
      if (settings != null) {
        setState(
          () => limits =
              settings['cpu'] == 90 &&
              settings['ram'] == 90 &&
              settings['disk'] == 90 &&
              settings['temperature'] == 85 &&
              settings['minutes'] == 5 &&
              (settings['clear'] as Json? ?? {}).values.every((v) => v == null),
        );
      }
    }
    if (core?.has('backups') == true && api.can('files') && api.unlocked.value) {
      final status = await read('/backups');
      if (!mounted) return;
      setState(() => backups = status?['available'] == false || (status?['plans'] as List?)?.isEmpty == true);
    }
    if (core?.has('codex_chat') == true && api.can('agents') && api.unlocked.value) {
      final info = await read('/codex');
      if (mounted) setState(() => codex = info?['installed'] == false || info?['signed_in'] == false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = Scope.of(context), nav = NavScope.read(context), machine = live.api.machine;
    final tasks = [
      if (Platform.isAndroid ? !state.background || !state.canNotify : !state.prefs.notify)
        Item(icon: Ico.bell, title: tr('Notifications'), onTap: () => openNotices(nav)),
      if (state.machines.length == 1 && (state.group.rows[machine.id]?.length ?? 1) < 2)
        Item(icon: Ico.screen, title: tr('Add a second device or machine'), onTap: () => showDevices(context)),
      if (backups) Item(icon: Ico.backup, title: tr('Backups'), onTap: () => enter(context, machine, Section.backups)),
      if (limits) Item(icon: Ico.tune, title: tr('Review default thresholds'), onTap: () => openNotices(nav)),
      if (codex)
        Item(icon: Ico.spark, title: 'Codex', onTap: () => enter(context, machine, Section.ai, (n) => n..thread = null..agent = 'codex')),
    ];
    if (tasks.isEmpty) return const SizedBox.shrink();
    return Block(
      title: tr('Quick start'),
      end: Round(
        Ico.close,
        size: 40,
        label: tr('Hide this section'),
        onTap: () => state.setPrefs((p) => p.tips = false),
      ),
      children: ruled(tasks),
    );
  }
}

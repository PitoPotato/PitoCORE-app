import 'package:material_ui/material_ui.dart';

import '../core/i18n.dart';
import '../core/app_state.dart';
import '../core/live.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/nav.dart';
import '../ui/words.dart';
import 'ai.dart';
import 'devices.dart';
import 'machines.dart';
import 'pair_phone.dart';
import 'search.dart';
import 'services.dart';
import 'updates.dart';

/// Every machine at once: what needs the person, how each machine is doing, and which agents are running.
class MainPage extends StatelessWidget {
  const MainPage({super.key});

  /// What a person should look at, on any machine.
  static List<Widget> _needs(BuildContext context, List<Live> all) => [
        for (final live in all) ...[
          if (live.problem != null)
            Item(
                icon: Ico.warning,
                hue: Hue.rose,
                title: tr('Could not connect to {machine}', {'machine': live.api.machine.name}),
                detail: '${live.problem}',
                end: const Icn(Ico.next),
                onTap: () => enter(context, live.api.machine, Section.overview)),
          if (sectionsOf(live).contains(Section.ai) && live.waitingCount > 0)
            () {
              final first = live.notices.firstOrNull ?? live.waitingAgents.first, more = live.waitingCount - 1;
              final question = first['kind'] == 'question' || first['state'] == 'waiting_answer';
              return Item(
                  icon: Ico.spark,
                  hue: Hue.fuchsia,
                  lit: true,
                  beat: true,
                  title: tr('{agent} is waiting for you', {'agent': agentName(first['agent'])}),
                  detail: more == 0
                      ? tr('{machine}: {request}', {'machine': live.api.machine.name, 'request': question ? tr('has a question for you') : tr('requests permission to run something')})
                      : tr('{machine}: {request}, {more}', {'machine': live.api.machine.name, 'request': question ? tr('has a question for you') : tr('requests permission to run something'), 'more': trn(more, 'and {n} more item', 'and {n} more items')}),
                  end: const Icn(Ico.next),
                  onTap: () => enter(context, live.api.machine, Section.ai));
            }(),
          for (final s in live.services.where((s) =>
              (!live.hasCoreAlerts || s['kind'] != 'docker') &&
              s['ok'] == false && (s['kind'] != 'docker' || sectionsOf(live).contains(Section.docker))).take(3))
            Item(
                icon: serviceLook(s).$1,
                hue: serviceLook(s).$2,
                title: tr('{name} has an error', {'name': s['name']}),
                detail: '${live.api.machine.name}: ${s['detail']}',
                end: const Icn(Ico.next),
                onTap: () => s['kind'] == 'docker'
                    ? enter(context, live.api.machine, Section.docker, (n) => n.service = s['id'] as String)
                    : showUnit(context, live, s['id'] as String)),
        ]
      ];

  @override
  Widget build(BuildContext context) {
    final state = Scope.of(context);
    final all = [for (final m in state.machines) state.liveOf(m)];
    final lost = all.where((l) => l.problem != null).length;
    final needs = _needs(context, all);
    final withAgents = all.where((live) => sectionsOf(live).contains(Section.ai));
    final agents = [for (final live in withAgents) for (final a in live.agents) (live, a)];

    final phone = switch (phoneItem(context)) { final item? => Block(hue: Hue.violet, children: [item]), null => null };
    final cards = [
      ?updateCard(context, all),
      // Above the machines, to be seen without scrolling however many there are.
      if (onPhone) const Block(hue: Hue.violet, children: [ScanItem()]),
      for (final live in all) MachineCard(live),
      Block(children: [
        Item(icon: Ico.screen, title: tr('My devices'), end: const Icn(Ico.next), onTap: () => showDevices(context)),
      ]),
      ?phone,
    ];
    final attention = Block(hue: needs.isEmpty ? Hue.teal : Hue.rose, title: tr('Needs your attention'), edge: needs.isEmpty ? null : Tint.edge, children: [
      if (needs.isEmpty)
        Item(icon: Ico.check, title: tr('Everything looks good'), detail: tr('Nothing is waiting for you.'))
      else
        ...ruled(needs),
    ]);
    final running = withAgents.isEmpty ? null : Block(hue: Hue.fuchsia, title: tr('Open AI sessions'), children: [
      if (agents.isEmpty)
        Padding(
            padding: EdgeInsets.fromLTRB(10, 4, 10, 10),
            child: Text(tr('No Claude Code or Codex sessions are running on your machines.'), style: small)),
      ...ruled([
        for (final (live, a) in agents)
          Item(
              icon: agentIcon(a['agent']),
              lit: agentState(a['state']).$2,
              beat: a['state'] == 'working' || agentState(a['state']).$2,
              title: agentName(a['agent']),
              detail: '${live.api.machine.name}: ${shortPath(a['folder'] as String?)}',
              end: Pill(agentState(a['state']).$1, on: agentState(a['state']).$2),
              onTap: () =>
                  enter(context, live.api.machine, Section.ai, (n) => n.agentPane = a['pane'] as String)),
      ]),
    ]);
    final tips = state.prefs.tips ? const _Tips() : null;

    return Screen(
        title: tr('Home'),
        detail: lost == 0
            ? trn(all.length, '{n} machine', '{n} machines')
            : tr('{machines}, {offline}', {'machines': trn(all.length, '{n} machine', '{n} machines'), 'offline': trn(lost, '{n} unreachable machine', '{n} unreachable machines')}),
        actions: [
          if (!wide(context)) Round(Ico.search, label: tr('Quick search'), onTap: () => showSearchBox(context)),
          if (wide(context))
            Act(tr('Pair a new machine'), icon: Ico.plus, height: 44, onTap: () => pairMachine(context))
          else
            Round(Ico.plus, label: tr('Pair a new machine'), onTap: () => pairMachine(context)),
        ],
        onRefresh: () => Future.wait([for (final live in all) live.refresh()]),
        children: [
          if (wide(context))
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Expanded(child: Column(spacing: 14, children: [...cards, ?tips])),
              const SizedBox(width: 16),
              Expanded(child: Column(spacing: 14, children: [attention, ?running])),
            ])
          else ...[
            // Nothing to do is not worth the top of a small screen.
            if (needs.isNotEmpty) attention,
            ...cards,
            if (needs.isEmpty) attention,
            ?running,
            ?tips,
          ],
        ]);
  }
}

class MachineCard extends StatelessWidget {
  const MachineCard(this.live, {super.key});

  final Live live;

  @override
  Widget build(BuildContext context) {
    final machine = live.api.machine, now = live.readings, open = live.problem == null && live.machine != null;
    final sections = sectionsOf(live);
    final up = live.containers.where(isUp).length;
    final seconds = live.machine?['uptime_seconds'] as num?;
    return Block(hue: machineHue(Scope.of(context), machine), children: [
      Item(
          icon: Ico.server,
          lit: open,
          title: machine.name,
          detail: live.problem != null
              ? '${live.problem}'
              : live.machine == null
                  ? tr('Connecting…')
                  : [
                      if (sections.contains(Section.docker))
                        trn(up, 'Up for {duration}, {n} container running', 'Up for {duration}, {n} containers running', {'duration': span(seconds ?? 0)})
                      else
                        tr('Running for {duration}', {'duration': span(seconds ?? 0)}),
                      if (live.core == null)
                        tr('{os}, older PitoCORE', {'os': live.machine?['os'] ?? ''})
                      else
                        live.machine?['os'] ?? '',
                    ].join('\n'),
          end: Row(children: [
            Pill(open ? tr('Connected') : live.problem?.code == 'device_removed' ? tr('Pairing removed')
                : live.problem != null ? tr('Disconnected') : tr('Connecting to machine'),
                color: open ? Tint.added : live.problem != null ? Tint.removed : null),
            Tap(
                onTap: () => machineMenu(context, machine),
                label: tr('Options for {name}', {'name': machine.name}),
                child: const SizedBox(width: 40, height: 44, child: Center(child: Icn(Ico.more)))),
          ]),
          onTap: () => enter(context, machine, Section.overview)),
      const SizedBox(height: 6),
      Opacity(
          opacity: open ? 1 : .5,
          child: Row(children: [
            Expanded(child: Meter(tr('CPU'), now?.cpu, hue: Hue.orange)),
            const SizedBox(width: 14),
            Expanded(child: Meter(tr('RAM'), now?.ram, hue: Hue.blue)),
            const SizedBox(width: 14),
            Expanded(child: Meter(tr('Disk'), now?.diskPercent, hue: Hue.teal)),
          ])),
      const SizedBox(height: 14),
      Act(tr('Open this machine'), primary: true, onTap: () => enter(context, machine, Section.overview)),
      if (live.problem?.code == 'offline' && machine.network.any((row) => row['wired'] == true)) ...[
        const SizedBox(height: 10),
        WakeButton(live),
      ],
      const SizedBox(height: 10),
      Row(children: [
        for (final (i, s) in const [Section.docker, Section.terminal, Section.files, Section.ai]
            .where(sections.contains).indexed) ...[
          if (i > 0) const SizedBox(width: 8),
          Expanded(child: _Door(s, () => enter(context, machine, s))),
        ],
      ]),
    ]);
  }
}

class _Door extends StatelessWidget {
  const _Door(this.section, this.onTap);

  final Section section;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final hue = Look.hueOf(context, section.hue);
    return Tap(
        onTap: onTap,
        radius: 18,
        child: DecoratedBox(
            decoration: BoxDecoration(color: hue.deep.withValues(alpha: .22), borderRadius: BorderRadius.circular(18)),
            child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 4),
                child: Column(spacing: 5, children: [
                  Icn(section.icon, color: hue.light),
                  Text(section.title,
                      maxLines: 1, overflow: TextOverflow.ellipsis, style: small.copyWith(color: Colors.white)),
                ]))));
  }
}

class _Tips extends StatelessWidget {
  const _Tips();

  @override
  Widget build(BuildContext context) {
    final state = Scope.read(context), machine = state.selected!;
    return Block(
        title: tr('Quick start'),
        end: Round(Ico.close,
            size: 40, label: tr('Hide this section'), onTap: () => state.setPrefs((p) => p.tips = false)),
        children: ruled([
          Item(
              icon: Ico.terminal,
              hue: Hue.violet,
              title: tr('Open your first terminal'),
              detail: tr('The session keeps running on the server when you close the app.'),
              onTap: () => enter(context, machine, Section.terminal)),
          if (sectionsOf(state.live).contains(Section.ai))
            Item(
                icon: Ico.spark,
                hue: Hue.fuchsia,
                title: tr('Run Claude Code or Codex'),
                detail: tr('The app alerts you when AI needs approval or has finished.'),
                onTap: () => enter(context, machine, Section.ai)),
          Item(
              icon: Ico.search,
              hue: Hue.orange,
              title: tr('Quick search'),
              detail: wide(context)
                  ? tr('Press Ctrl+K to jump to any machine, container or session.')
                  : tr('Jump to any machine, container or session.'),
              onTap: () => showSearchBox(context)),
          Item(
              icon: Ico.gear,
              hue: Hue.slate,
              title: tr('Customize the app'),
              detail: tr('Font size, terminal, notifications and startup.'),
              onTap: () => NavScope.read(context).open(Section.settings)),
        ]));
  }
}

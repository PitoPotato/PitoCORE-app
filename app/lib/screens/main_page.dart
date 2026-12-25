import 'dart:math';

import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/i18n.dart';
import '../core/app_state.dart';
import '../core/live.dart';
import '../ui/agent.dart';
import '../ui/common.dart';
import '../ui/details.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/layouts.dart';
import '../ui/nav.dart';
import '../ui/readings.dart';
import '../ui/words.dart';
import 'ai.dart';
import 'alerts.dart';
import 'devices.dart';
import 'first_steps.dart';
import 'machines.dart';
import 'search.dart';
import 'services.dart';
import 'updates.dart';
import 'problem.dart';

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
              final first = live.firstWaiting, more = live.waitingCount - 1;
              final question = first['kind'] == 'question' || first['state'] == 'waiting_answer';
              return Item(
                  icon: Ico.spark,
                  hue: Hue.fuchsia,
                  lit: true,
                  beat: true,
                  title: tr('{agent} is waiting for you', {'agent': agentName(first['agent'])}),
                  detail: first['state'] == 'waiting' ? live.api.machine.name : more == 0
                      ? tr('{machine}: {request}', {'machine': live.api.machine.name, 'request': question ? tr('has a question for you') : tr('requests permission to run something')})
                      : tr('{machine}: {request}, {more}', {'machine': live.api.machine.name, 'request': question ? tr('has a question for you') : tr('requests permission to run something'), 'more': trn(more, 'and {n} more item', 'and {n} more items')}),
                  end: const Icn(Ico.next),
                  onTap: () => enter(context, live.api.machine, Section.ai,
                      (n) => n.thread = first['state'] == 'waiting' ? first['id'] as String : null));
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
    final state = Scope.of(context), live = state.live!;
    final all = [for (final m in state.machines) state.liveOf(m)];
    // The plans belong to the person, so one machine that can read them is enough.
    bool reads(Live l) => l.problem == null && (l.core?.has('ai_usage') == true || l.core?.has('agents') == true);
    final reader = reads(live) ? live : all.where(reads).firstOrNull;
    return Quietly((reader ?? live).api, [if (reader != null) '/agents/usage'],
        key: ValueKey(reader?.api.machine.id),
        builder: (context, answers) => _page(context, state, all, answers.firstOrNull));
  }

  Widget _page(BuildContext context, AppState state, List<Live> all, Json? usage) {
    final big = wide(context), layout = layoutOf(context, Part.main), live = state.live!;
    final lost = all.where((l) => l.problem != null).length;
    final needs = _needs(context, all);
    final attention = Block(
        hue: needs.isEmpty ? Hue.teal : Hue.rose,
        title: tr('Needs your attention'),
        edge: needs.isEmpty ? null : Tint.edge,
        children: [
          if (needs.isEmpty)
            Item(icon: Ico.check, title: tr('Everything looks good'), detail: tr('Nothing is waiting for you.'))
          else
            ...ruled(needs),
        ]);
    final working = agentItems(context, all);
    final prefs = state.prefs, form = Detail.homeUsage.of(prefs);
    final running = !Detail.homeSessions.shown(prefs) || !all.any((l) => sectionsOf(l).contains(Section.ai))
        ? null
        : Block(hue: Hue.fuchsia, title: tr('Open AI sessions'), children: [
            if (working.isEmpty)
              Padding(
                  padding: const EdgeInsets.fromLTRB(10, 4, 10, 10),
                  child: Text(tr('No Claude or Codex sessions are running on your machines.'), style: small)),
            ...ruled(working),
          ]);
    final plans = [
      for (final agent in Agent.values)
        if (usage?[agent.name] case final Json left when (left['windows'] as Json?)?.isNotEmpty == true) (agent, left),
    ];
    final left = plans.isEmpty || form == Kind.off
        ? null
        : form == Kind.rings
        ? _Rings(plans)
        : Block(hue: Hue.orange, title: tr('AI usage left'), children: [
            for (final (i, (agent, plan)) in plans.indexed)
              Padding(
                  padding: EdgeInsets.fromLTRB(3, i == 0 ? 0 : 14, 3, 4),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 8, children: [
                    Text(agent.title, style: strong),
                    Quota(plan, hue: agent == Agent.claude ? Hue.orange : Hue.indigo, cells: form == Kind.segments),
                  ])),
          ]);
    final recent = [
      if (Detail.homeRecent.shown(prefs))
        for (final a in state.alerts.take(layout == Layout.table ? 6 : 4))
          if (DateTime.now().difference(a.at).inHours < 24) a,
    ];
    final together = Detail.homeChart.shown(prefs) ? _Together(all) : null;
    final docker = Detail.homeDocker.shown(prefs) && all.any((l) => sectionsOf(l).contains(Section.docker)) ? _Containers(all) : null;
    final tips = prefs.tips && live.machine != null
        ? SetupList(live, key: ValueKey((live.api.machine.id, live.api.unlocked.value)))
        : null;
    final devices = big
        ? null
        : Block(children: [
            Item(icon: Ico.screen, title: tr('My devices'), end: const Icn(Ico.next), onTap: () => showDevices(context)),
          ]);
    final rows = Block(hue: Hue.blue, children: [
      if (big) _Heads(bars: layout == Layout.table),
      ...ruled([for (final l in all) _MachineRow(l, bars: layout == Layout.table)]),
    ]);

    final parts = switch (layout) {
      Layout.table when MediaQuery.sizeOf(context).width >= 1150 => [
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 14, children: [
              rows,
              ?together,
              ?docker,
              ?left,
              ?tips,
            ])),
            const SizedBox(width: 16),
            SizedBox(
                width: 340,
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 14, children: [
                  attention,
                  ?running,
                  if (recent.isNotEmpty) _Recent(recent, across: false),
                ])),
          ]),
        ],
      Layout.table || Layout.list => [
          if (needs.isNotEmpty) attention,
          rows,
          ?together,
          ..._pairs(big, [?running, ?left, ?docker]),
          if (recent.isNotEmpty) _Recent(recent, across: big),
          ?devices,
          ?tips,
        ],
      Layout.tiles => [
          if (needs.isNotEmpty) attention,
          ..._pairs(big, [for (final l in all) _TileCard(l)]),
          ?together,
          ..._pairs(big, [?docker, ?left]),
          ?running,
          if (recent.isNotEmpty) _Recent(recent, across: big),
          ?devices,
          ?tips,
        ],
      _ => [
          if (needs.isNotEmpty) attention,
          ..._pairs(big, [for (final l in all) _OrbCard(l), ?running, ?left, ?docker]),
          ?together,
          if (recent.isNotEmpty) _Recent(recent, across: big),
          ?devices,
          ?tips,
        ],
    };

    return Screen(
        title: tr('Home'),
        detail: [
          trn(all.length, '{n} machine', '{n} machines'),
          if (lost > 0)
            trn(lost, '{n} unreachable machine', '{n} unreachable machines')
          else if (needs.isEmpty)
            tr('Everything looks good'),
        ].join(' · '),
        actions: [
          if (big) ...[
            Act(tr('My devices'), icon: Ico.screen, height: 44, onTap: () => showDevices(context)),
            Act(tr('Pair a new machine'), icon: Ico.plus, height: 44, onTap: () => pairMachine(context)),
          ] else ...[
            Round(Ico.search, label: tr('Quick search'), onTap: () => showSearchBox(context)),
            Round(Ico.plus, label: tr('Pair a new machine'), onTap: () => pairMachine(context)),
          ],
        ],
        onRefresh: () => Future.wait([for (final live in all) live.refresh()]),
        children: [
          const ExitNotice(),
          ?updateCard(context, all),
          // Above the machines, to be seen without scrolling however many there are.
          if (onPhone) const Block(hue: Hue.violet, children: [ScanItem()]),
          ...parts,
        ]);
  }
}

/// Two next to each other on a wide window. The last one of an odd number takes the whole width.
List<Widget> _pairs(bool wide, List<Widget> cards) => !wide
    ? cards
    : [
        for (var i = 0; i < cards.length; i += 2)
          if (i + 1 == cards.length)
            cards[i]
          else
            IntrinsicHeight(
                child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Expanded(child: cards[i]),
              const SizedBox(width: 14),
              Expanded(child: cards[i + 1]),
            ])),
      ];

String _about(Live live) {
  if (live.problem != null) return '${live.problem}';
  if (live.machine == null) return tr('Connecting…');
  final os = '${live.machine!['os'] ?? ''}';
  return [
    if (os.isNotEmpty) live.core == null ? tr('{os}, older PitoCORE', {'os': os}) : os,
    tr('Up for {duration}', {'duration': span(live.machine!['uptime_seconds'] as num? ?? 0)}),
  ].join(' · ');
}

bool _open(Live live) => live.problem == null && live.machine != null;

/// The places of a machine that its card opens at once.
List<Section> _doors(Live live) =>
    const [Section.docker, Section.terminal, Section.files, Section.ai].where(sectionsOf(live).contains).toList();

/// What is behind a door, to be shown as a number on it.
int _behind(Live live, Section section) => switch (section) {
      Section.docker => live.containers.where(isUp).length,
      Section.ai => live.waitingCount,
      _ => 0,
    };

class _State extends StatelessWidget {
  const _State(this.live, {this.word = true});

  final Live live;
  final bool word;

  @override
  Widget build(BuildContext context) {
    final machine = live.api.machine, open = _open(live);
    return Row(mainAxisSize: MainAxisSize.min, children: [
      if (word)
        Pill(
            open
                ? tr('Connected')
                : live.problem?.code == 'device_removed'
                    ? tr('Pairing removed')
                    : live.problem != null
                        ? tr('Disconnected')
                        : tr('Connecting to machine'),
            color: open ? Tint.added : live.problem != null ? Tint.removed : null),
      Tap(
          onTap: () => machineMenu(context, machine),
          label: tr('Options for {name}', {'name': machine.name}),
          child: const SizedBox(width: 40, height: 44, child: Center(child: Icn(Ico.more)))),
    ]);
  }
}

bool _canWake(Live live) =>
    live.problem?.code == 'offline' && live.api.machine.network.any((row) => row['wired'] == true);

/// The head, the readings and the doors of one machine.
class _MachineCard extends StatelessWidget {
  const _MachineCard(this.live, {required this.readings, required this.doors});

  final Live live;
  final Widget readings, doors;

  @override
  Widget build(BuildContext context) {
    final machine = live.api.machine;
    return Block(hue: machineHue(Scope.of(context), machine), children: [
      Item(
          icon: Ico.server,
          lit: _open(live),
          title: machine.name,
          detail: _about(live),
          end: _State(live),
          onTap: () => enter(context, machine, Section.overview)),
      const SizedBox(height: 10),
      Tap(
          onTap: () => enter(context, machine, Section.overview),
          radius: 20,
          child: Opacity(opacity: _open(live) ? 1 : .5, child: readings)),
      const SizedBox(height: 14),
      if (_canWake(live)) ...[WakeButton(live), const SizedBox(height: 10)],
      doors,
    ]);
  }
}

/// The readings of a machine on its card, in the form chosen for Home.
Widget _readings(BuildContext context, Live live, {required double figure}) {
  final form = detailOf(context, Detail.homeReadings), big = wide(context);
  return Gauges(live, form,
      heat: false, one: (r, points) => Gauge(r, form, size: big ? 104 : 88, figure: big ? figure : min(figure, 34), points: points));
}

class _OrbCard extends StatelessWidget {
  const _OrbCard(this.live);

  final Live live;

  @override
  Widget build(BuildContext context) => _MachineCard(live,
      readings: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 6),
          child: _readings(context, live, figure: 34)),
      doors: Column(children: [
        const Rule(),
        const SizedBox(height: 10),
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          for (final s in _doors(live)) Expanded(child: _Door(live, s, named: true)),
        ]),
      ]));
}

class _TileCard extends StatelessWidget {
  const _TileCard(this.live);

  final Live live;

  @override
  Widget build(BuildContext context) => _MachineCard(live,
      readings: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Padding(padding: const EdgeInsets.symmetric(horizontal: 10), child: _readings(context, live, figure: 42)),
        const SizedBox(height: 6),
        SizedBox(
            height: 74,
            child: Past(live, days: 1, builder: (context, past) => past == null || past.empty
                ? const SizedBox.expand()
                : Semantics(
                    label: tr('CPU over the past 24 hours'),
                    child: Trace(past.series.first.points, hue: machineHue(Scope.of(context), live.api.machine))))),
      ]),
      doors: Wrap(spacing: 8, runSpacing: 8, children: [
        for (final s in _doors(live))
          Tap(
              onTap: () => enter(context, live.api.machine, s),
              radius: 20,
              child: Container(
                  height: 40,
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  decoration: BoxDecoration(color: const Color(0x4d000000), borderRadius: BorderRadius.circular(20)),
                  child: Row(mainAxisSize: MainAxisSize.min, spacing: 8, children: [
                    Icn(s.icon, size: 18, color: Look.signOf(context, s.hue).light),
                    Text(s == Section.docker && _open(live) ? trn(_behind(live, s), '{n} running', '{n} running') : s.title,
                        style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500)),
                  ]))),
      ]));
}

/// The names above the columns of [_MachineRow].
class _Heads extends StatelessWidget {
  const _Heads({required this.bars});

  final bool bars;

  @override
  Widget build(BuildContext context) => !bars
      ? const SizedBox.shrink()
      : Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(0, 2, 0, 8),
          child: Row(children: [
            Expanded(flex: 5, child: Padding(padding: const EdgeInsetsDirectional.only(start: 10), child: Text(tr('Machine'), style: small))),
            Expanded(
                flex: 6,
                child: Padding(
                    padding: const EdgeInsetsDirectional.only(end: 16),
                    child: Row(spacing: 16, children: [
                      for (final name in [tr('CPU'), tr('RAM'), tr('Disk')])
                        Expanded(child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis, style: small)),
                    ]))),
            const SizedBox(width: _doorsWidth),
          ]));
}

const _doorsWidth = 4 * 44.0 + 48;

/// One machine on one line. A phone puts the numbers below the name.
class _MachineRow extends StatelessWidget {
  const _MachineRow(this.live, {required this.bars});

  final Live live;
  final bool bars;

  @override
  Widget build(BuildContext context) {
    final big = wide(context), machine = live.api.machine, open = _open(live);
    final form = detailOf(context, Detail.homeReadings);
    final readings = Padding(
        padding: const EdgeInsetsDirectional.only(end: 16),
        child: Opacity(
            opacity: open ? 1 : .5,
            child: Gauges(live, form,
                heat: false,
                gap: 16,
                // The names of a table stand above its columns.
                one: (r, points) {
                  final gauge = Gauge(r, form,
                      size: !big ? 76 : bars ? 58 : 82, figure: !big ? 24 : bars ? 21 : 30, named: !(bars && big), points: points);
                  return bars && big ? Align(alignment: AlignmentDirectional.centerStart, child: gauge) : gauge;
                })));
    final name = bars
        ? Item(
            icon: Ico.server,
            hue: machineHue(Scope.of(context), machine),
            lit: open,
            title: machine.name,
            detail: _about(live),
            onTap: () => enter(context, machine, Section.overview))
        : Tap(
            onTap: () => enter(context, machine, Section.overview),
            radius: 14,
            child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 14),
                child: Row(children: [
                  Dot(open ? Tint.added : live.problem != null ? Tint.removed : Tint.muted),
                  const SizedBox(width: 14),
                  Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(machine.name,
                        maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 21, fontWeight: FontWeight.w600, height: 1.3)),
                    Text(_about(live), maxLines: 2, overflow: TextOverflow.ellipsis, style: small),
                  ])),
                ])));
    final doors = [
      for (final s in _doors(live)) SizedBox(width: 44, child: _Door(live, s)),
    ];
    if (big) {
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          Expanded(flex: 5, child: name),
          Expanded(flex: 6, child: Padding(padding: EdgeInsets.symmetric(vertical: bars ? 4 : 12), child: readings)),
          SizedBox(width: _doorsWidth, child: Row(mainAxisAlignment: MainAxisAlignment.end, children: [...doors, _State(live, word: false)])),
        ]),
        if (_canWake(live)) Padding(padding: const EdgeInsets.fromLTRB(10, 0, 10, 12), child: WakeButton(live)),
      ]);
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(children: [Expanded(child: name), _State(live, word: false)]),
      Padding(padding: const EdgeInsetsDirectional.only(start: 10), child: readings),
      const SizedBox(height: 10),
      Row(mainAxisAlignment: MainAxisAlignment.spaceAround, children: doors),
      if (_canWake(live)) Padding(padding: const EdgeInsets.fromLTRB(10, 0, 10, 12), child: WakeButton(live)),
      const SizedBox(height: 6),
    ]);
  }
}

/// The round way into one section, with its name below when there is room.
class _Door extends StatelessWidget {
  const _Door(this.live, this.section, {this.named = false});

  final Live live;
  final Section section;
  final bool named;

  @override
  Widget build(BuildContext context) {
    final hue = Look.signOf(context, section.hue), count = _open(live) ? _behind(live, section) : 0;
    final icons = Look.finishOf(context).icons;
    final size = named ? 48.0 : 38.0;
    final mark = Stack(clipBehavior: Clip.none, children: [
      Container(
          width: size,
          height: size,
          alignment: Alignment.center,
          decoration: switch (icons) {
            Kind.disc => BoxDecoration(color: hue.deep.withValues(alpha: .26), shape: BoxShape.circle),
            Kind.tint => BoxDecoration(color: const Color(0x14ffffff), borderRadius: BorderRadius.circular(12)),
            _ => null,
          },
          child: Icn(section.icon, size: named ? 21 : 18, color: hue.light)),
      if (named && count > 0)
        PositionedDirectional(
            end: -5,
            top: -4,
            child: Container(
                constraints: const BoxConstraints(minWidth: 21),
                height: 21,
                alignment: Alignment.center,
                padding: const EdgeInsets.symmetric(horizontal: 5),
                decoration: BoxDecoration(
                    color: Tint.raised, borderRadius: BorderRadius.circular(11), border: Border.all(color: hue.light.withValues(alpha: .7))),
                child: Text('$count', style: const TextStyle(fontSize: 11.5, height: 1.2, fontWeight: FontWeight.w600)))),
    ]);
    return Tap(
        onTap: () => enter(context, live.api.machine, section),
        label: section.title,
        tip: !named,
        radius: 20,
        child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 44),
            child: Column(mainAxisAlignment: MainAxisAlignment.center, mainAxisSize: MainAxisSize.min, spacing: 6, children: [
              mark,
              if (named) Text(section.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: small.copyWith(color: Colors.white)),
            ])));
  }
}

/// Every container of every machine as a small light.
class _Containers extends StatelessWidget {
  const _Containers(this.all);

  final List<Live> all;

  @override
  Widget build(BuildContext context) {
    final rows = [
      for (final live in all)
        if (sectionsOf(live).contains(Section.docker))
          for (final c in live.containers) (live, c),
    ];
    final up = rows.where((r) => isUp(r.$2)).length, hue = Look.signOf(context, Hue.cyan);
    return Block(hue: Hue.cyan, title: tr('Docker'), children: [
      Padding(
          padding: const EdgeInsets.symmetric(horizontal: 3),
          child: Row(crossAxisAlignment: CrossAxisAlignment.baseline, textBaseline: TextBaseline.alphabetic, children: [
            Count(up.toDouble(), style: const TextStyle(fontSize: 40, fontWeight: FontWeight.w700, height: 1.2)),
            const SizedBox(width: 10),
            Flexible(child: Text(tr('of {total} running', {'total': rows.length}), style: small)),
          ])),
      const SizedBox(height: 10),
      Padding(
          padding: const EdgeInsets.symmetric(horizontal: 3),
          child: Wrap(spacing: 8, runSpacing: 8, children: [
            for (final (live, c) in rows.take(40))
              Tap(
                  onTap: () => enter(context, live.api.machine, Section.docker, (n) => n.service = c['id'] as String),
                  label: '${c['name']}, ${live.api.machine.name}, ${serviceState(c)}',
                  radius: 8,
                  child: Container(
                      width: 26,
                      height: 26,
                      decoration: BoxDecoration(
                          gradient: isUp(c) && c['ok'] != false ? hue.gradient : null,
                          color: c['ok'] == false ? Tint.removed : const Color(0x24ffffff),
                          borderRadius: BorderRadius.circular(8)))),
          ])),
    ]);
  }
}

class _Rings extends StatelessWidget {
  const _Rings(this.plans);

  final List<(Agent, Json)> plans;

  @override
  Widget build(BuildContext context) => Block(hue: Hue.orange, title: tr('AI usage left'), children: [
        Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, crossAxisAlignment: CrossAxisAlignment.start, children: [
          for (final (agent, plan) in plans)
            for (final MapEntry(:key, :value) in (plan['windows'] as Json).entries.take(2))
              if (value case {'used_percent': final num used})
                Expanded(
                    child: Ring((100 - used).clamp(0, 100).toDouble(),
                        name: '${agent.title} · ${quotaWindow(key)}',
                        detail: value['resets_at'] == null ? null : Quota.reset(value['resets_at'] as num),
                        hue: agent == Agent.claude ? Hue.orange : Hue.indigo)),
        ]),
        const SizedBox(height: 4),
      ]);
}

/// The CPU of every machine in one picture, on one scale.
class _Together extends StatelessWidget {
  const _Together(this.all);

  final List<Live> all;

  @override
  Widget build(BuildContext context) {
    final state = Scope.of(context);
    return Block(
        hue: Hue.blue,
        title: tr('CPU over the past 24 hours'),
        end: Flexible(
            child: Wrap(alignment: WrapAlignment.end, spacing: 14, runSpacing: 4, children: [
          for (final live in all)
            Row(mainAxisSize: MainAxisSize.min, spacing: 6, children: [
              Dot(Look.signOf(context, machineHue(state, live.api.machine)).light),
              Flexible(child: Text(live.api.machine.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: small)),
            ]),
        ])),
        children: [
          SizedBox(
              height: 170,
              child: Stack(fit: StackFit.expand, children: [
                for (final live in all)
                  Past(live, days: 1, builder: (context, past) => past == null
                      ? const SizedBox.expand()
                      : Trace(past.series.first.points, hue: machineHue(state, live.api.machine), top: 100,
                          // Columns of several machines would cover each other.
                          form: all.length > 1 && detailOf(context, Detail.past) == Kind.steps ? Kind.line : null)),
              ])),
        ]);
  }
}

/// What the machines reported lately, in a row on a wide window.
class _Recent extends StatelessWidget {
  const _Recent(this.alerts, {required this.across});

  final List<Alert> alerts;
  final bool across;

  @override
  Widget build(BuildContext context) {
    final nav = NavScope.read(context);
    return Block(
        hue: Hue.slate,
        title: tr('Past 24 hours'),
        end: Tap(
            onTap: () => nav.open(Section.alerts),
            child: Padding(
                padding: const EdgeInsets.all(6),
                child: Text(tr('All alerts'), style: strong.copyWith(fontSize: 14, color: Look.hueOf(context).light)))),
        children: [
          if (across)
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              for (final a in alerts.reversed)
                Expanded(
                    child: Tap(
                        onTap: () => openAlert(context, a),
                        radius: 16,
                        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          Row(children: [
                            Lit(hue: alertHue(a.kind), sign: true, child: SizedBox.square(dimension: 34, child: Center(child: Icn(alertIcon(a.kind), size: 17)))),
                            const Expanded(child: ColoredBox(color: Color(0x33ffffff), child: SizedBox(height: 2))),
                          ]),
                          const SizedBox(height: 8),
                          Padding(
                              padding: const EdgeInsetsDirectional.only(end: 12),
                              child: Text(a.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: strong.copyWith(fontSize: 14))),
                          Text(when(a.at), style: small),
                        ]))),
            ])
          else
            ...ruled([
              for (final a in alerts)
                Item(
                    icon: alertIcon(a.kind),
                    hue: alertHue(a.kind),
                    lit: !a.seen,
                    title: a.title,
                    detail: Scope.of(context).machineOf(a.machine)?.name,
                    end: Text(when(a.at), style: small),
                    onTap: () => openAlert(context, a)),
            ]),
        ]);
  }
}

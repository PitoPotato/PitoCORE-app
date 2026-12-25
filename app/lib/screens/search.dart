import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/app_state.dart';
import '../core/i18n.dart';
import '../core/live.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/nav.dart';
import '../ui/words.dart';
import 'machines.dart';
import 'services.dart';
import 'settings.dart';
import 'terminal.dart';

typedef _Hit = (Ico icon, String title, String place, void Function() open, Hue hue);

/// Jumps to any page, machine, service, session or agent by name.
Future<void> showSearchBox(BuildContext context) =>
    sheet<void>(context, title: tr('Quick search'), width: 560, builder: (_) => _SearchBox(context));

class _SearchBox extends StatefulWidget {
  const _SearchBox(this.page);

  /// Outlives the box, so that what it opens has somewhere to go.
  final BuildContext page;

  @override
  State<_SearchBox> createState() => _SearchBoxState();
}

class _SearchBoxState extends State<_SearchBox> {
  final _text = TextEditingController();
  var _at = 0;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  List<_Hit> _all(AppState state) {
    final page = widget.page, nav = NavScope.read(page);
    final current = state.live;
    return [
      if (current != null)
        for (final s in sectionsOf(current))
          (s.icon, s.title, current.api.machine.name, () => enter(page, current.api.machine, s), s.hue),
      for (final s in Section.app) (s.icon, s.title, tr('App-wide'), () => nav.open(s), s.hue),
      for (final (i, part) in settingsParts.indexed)
        (part.$1, part.$2, tr('Settings'), () => nav.go(() {
              nav.section = Section.settings;
              nav.settings = i;
            }), Hue.slate),
      if (current != null)
        (Ico.plus, tr('New terminal'), current.api.machine.name, () => newSession(page, current), Hue.violet),
      (Ico.plus, tr('Pair a new machine'), tr('App-wide'), () => pairMachine(page), Hue.orange),
      for (final machine in state.machines) ...[
        if (machine != state.selected)
          (Ico.server, machine.name, tr('Machine'), () => enter(page, machine, Section.overview), machineHue(state, machine)),
        ..._of(state.liveOf(machine)),
      ],
    ];
  }

  List<_Hit> _of(Live live) {
    final page = widget.page, machine = live.api.machine;
    final sections = sectionsOf(live);
    return [
      if (sections.contains(Section.ai))
        for (final Json a in live.agents)
          (
            Ico.spark,
            '${agentName(a['agent'])}, ${shortPath(a['folder'] as String?)}',
            tr('AI on {machine}', {'machine': machine.name}),
            () => enter(page, machine, Section.terminal, (n) => n.session = a['session'] as String),
            Hue.fuchsia
          ),
      for (final Json s in live.sessions)
        (
          Ico.terminal,
          '${s['name']}',
          tr('Terminal on {machine}', {'machine': machine.name}),
          () => enter(page, machine, Section.terminal, (n) => n.session = s['id'] as String),
          Hue.violet
        ),
      for (final Json s in live.services)
        if (s['kind'] != 'docker' || sections.contains(Section.docker))
          (
            serviceLook(s).$1,
            '${s['name']}',
            s['kind'] == 'docker'
                ? tr('Docker on {machine}', {'machine': machine.name})
                : tr('System services on {machine}', {'machine': machine.name}),
            () => s['kind'] == 'docker'
                ? enter(page, machine, Section.docker, (n) => n.service = s['id'] as String)
                : showUnit(page, live, s['id'] as String),
            serviceLook(s).$2
          ),
    ];
  }

  void _open(_Hit hit) {
    Navigator.pop(context);
    hit.$4();
  }

  @override
  Widget build(BuildContext context) {
    final words = plain(_text.text).split(' ').where((w) => w.isNotEmpty);
    final hits = [
      for (final hit in _all(Scope.of(context)))
        if (words.every(plain('${hit.$2} ${hit.$3}').contains)) hit
    ].take(words.isEmpty ? 9 : 12).toList();
    final at = hits.isEmpty ? 0 : _at.clamp(0, hits.length - 1);
    void move(int step) => setState(() => _at = hits.isEmpty ? 0 : (at + step) % hits.length);
    return CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.arrowDown): () => move(1),
          const SingleActivator(LogicalKeyboardKey.arrowUp): () => move(-1),
        },
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Field(_text,
              hint: tr('Machine, container, session, page…'),
              icon: Ico.search,
              autofocus: true,
              onChange: (_) => setState(() => _at = 0),
              onSubmit: (_) {
                if (hits.isNotEmpty) _open(hits[at]);
              }),
          const SizedBox(height: 10),
          if (hits.isEmpty) Note(tr('No results.\nTo find files, open Files on the machine.')),
          for (final (i, hit) in hits.indexed)
            Item(
                icon: hit.$1,
                hue: hit.$5,
                title: hit.$2,
                detail: hit.$3,
                chosen: i == at,
                onTap: () => _open(hit)),
        ]));
  }
}

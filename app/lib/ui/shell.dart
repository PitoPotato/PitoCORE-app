import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/app_state.dart';
import '../core/i18n.dart';
import '../core/live.dart';
import '../screens/ai.dart';
import '../screens/alerts.dart';
import '../screens/backups.dart';
import '../screens/battery.dart';
import '../screens/docker.dart';
import '../screens/files.dart';
import '../screens/first_steps.dart';
import '../screens/home.dart';
import '../screens/looks.dart';
import '../screens/machines.dart';
import '../screens/main_page.dart';
import '../screens/search.dart';
import '../screens/settings.dart';
import '../screens/system.dart';
import '../screens/terminal.dart';
import 'agent.dart';
import 'common.dart';
import 'details.dart';
import 'glass.dart';
import 'icons.dart';
import 'layouts.dart';
import 'nav.dart';
import 'term_view.dart';
import 'words.dart';

/// The frame around every page. What belongs to the whole app and what belongs to one machine are kept apart.
class Shell extends StatefulWidget {
  const Shell({super.key});

  @override
  State<Shell> createState() => _ShellState();
}

class _ShellState extends State<Shell> {
  @override
  void initState() {
    super.initState();
    FocusManager.instance.addEarlyKeyEventHandler(_key);
  }

  @override
  void dispose() {
    FocusManager.instance.removeEarlyKeyEventHandler(_key);
    super.dispose();
  }

  /// Shortcuts come before the focused widget. A terminal keeps the keys that shells use.
  KeyEventResult _key(KeyEvent event) {
    final keys = HardwareKeyboard.instance;
    if (event is! KeyDownEvent || !keys.isControlPressed || keys.isAltPressed) return KeyEventResult.ignored;
    // A dialog on top has its own business.
    if (!mounted || ModalRoute.of(context)?.isCurrent == false) return KeyEventResult.ignored;
    final state = Scope.read(context), nav = NavScope.read(context);
    if (!state.prefs.looked) return KeyEventResult.ignored;
    final inTerminal = FocusManager.instance.primaryFocus?.context?.findAncestorWidgetOfExactType<TermView>() != null;
    final key = event.logicalKey;
    void size(double step) => state.setPrefs((p) => p.terminal = (p.terminal + step).clamp(9, 24));

    if (key == LogicalKeyboardKey.keyP && keys.isShiftPressed || key == LogicalKeyboardKey.keyK && !inTerminal) {
      showSearchBox(context);
    } else if (inTerminal && (key == LogicalKeyboardKey.equal || key == LogicalKeyboardKey.add)) {
      size(1);
    } else if (inTerminal && key == LogicalKeyboardKey.minus && !keys.isShiftPressed) {
      size(-1);
    } else if (key == LogicalKeyboardKey.comma) {
      nav.open(Section.settings);
    } else if (key == LogicalKeyboardKey.digit0) {
      nav.open(Section.main);
    } else {
      final place = [
        LogicalKeyboardKey.digit1,
        LogicalKeyboardKey.digit2,
        LogicalKeyboardKey.digit3,
        LogicalKeyboardKey.digit4,
        LogicalKeyboardKey.digit5,
        LogicalKeyboardKey.digit6,
        LogicalKeyboardKey.digit7,
        LogicalKeyboardKey.digit8,
      ].indexOf(key);
      final sections = sectionsOf(state.live);
      if (place < 0 || place >= sections.length || state.selected == null) return KeyEventResult.ignored;
      nav.open(sections[place]);
    }
    return KeyEventResult.handled;
  }

  Widget _page(Live? live, Section section) {
    if (section == Section.settings) return const SettingsScreen();
    if (live == null) return const WelcomeScreen();
    if (section == Section.main) return const MainPage();
    if (section == Section.alerts) return const AlertsScreen();
    if (live.machine == null) return Unreached(live);
    return switch (section) {
      Section.docker => DockerScreen(live),
      Section.backups => BackupsScreen(live, initialContainer: NavScope.read(context).backupContainer),
      Section.battery => BatteryScreen(live),
      Section.files => FilesScreen(live),
      Section.terminal => TerminalScreen(live),
      Section.ai => AiScreen(live),
      Section.system => SystemScreen(live),
      _ => HomeScreen(live),
    };
  }

  @override
  Widget build(BuildContext context) {
    final state = Scope.of(context), nav = NavScope.of(context), live = state.live;
    if (!state.prefs.looked) return const LookChooser();
    if (state.tourPending && live != null && live.machine != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !state.tourPending || live != state.live) return;
        state.tourPending = false;
        startTour(nav, live);
      });
    }
    final typing = MediaQuery.viewInsetsOf(context).bottom > 0;
    final ofMachine = live != null && !nav.section.ofApp;
    final unavailable = ofMachine && !canOpen(live, nav.section);
    final section = unavailable ? Section.overview : nav.section;
    if (unavailable) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !canOpen(state.live, nav.section)) {
          nav.open(Section.overview);
        }
      });
    }
    Widget page = KeyedSubtree(
        key: ValueKey((section, ofMachine ? live.api.machine.id : null)),
        child: Tinted(section.hue, child: Enter(child: _page(live, section))));
    if (live != null && nav.tour.contains(section) && !typing) {
      page = wide(context)
          ? Stack(fit: StackFit.expand, children: [
              page,
              PositionedDirectional(bottom: 8, end: 8, width: 380, child: Glass(dark: true, child: TourMark(nav))),
            ])
          : Column(children: [
              Padding(padding: const EdgeInsets.fromLTRB(20, 8, 20, 12), child: TourMark(nav)),
              Expanded(child: page),
            ]);
    }
    // The numbers stay on screen when the connection drops, so say that they are old.
    if (ofMachine && live.machine != null && live.problem != null) {
      page = Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [_Lost(live), Expanded(child: page)]);
    }
    final Widget content;
    if (wide(context)) {
      final layout = layoutOf(context, Part.side), room = MediaQuery.sizeOf(context).width >= 1180;
      if (Look.styleOf(context) == Style.sheet) {
        page = Glass(pane: true, edge: const Color(0x2effffff), padding: const EdgeInsets.fromLTRB(22, 20, 22, 14), child: page);
      }
      content = Padding(
          padding: const EdgeInsets.all(20),
          child: layout == Layout.dock
              ? Column(children: [Expanded(child: page), const SizedBox(height: 14), _Side(state, nav, layout: layout)])
              : Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  _Side(state, nav, layout: room ? layout : Layout.icons),
                  const SizedBox(width: 16),
                  Expanded(child: page),
                ]));
    } else {
      content = Stack(fit: StackFit.expand, children: [
        ofMachine && !nav.deep ? Column(children: [_Strip(live), Expanded(child: page)]) : page,
        if (!typing && nav.room == null) Positioned(left: 20, right: 20, bottom: 16, child: _Bar(state, nav)),
      ]);
    }
    return PopScope(
        canPop: false,
        onPopInvokedWithResult: (popped, _) {
          if (popped) return;
          nav.canBack ? nav.back() : SystemNavigator.pop();
        },
        // The body makes room for the keyboard itself, so that pages can still see that it is open.
        child: Scaffold(
            resizeToAvoidBottomInset: false,
            body: Backdrop(
                child: ColoredBox(
                    // The page of an agent fills a phone up to its edges.
                    color: wide(context) || nav.room == null ? Colors.transparent : Agent.of(nav.room).room,
                    child: Padding(
                        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
                        child: SafeArea(child: content))))));
  }
}

bool _marked(AppState state, Section section) => switch (section) {
      Section.alerts => state.unseen > 0,
      Section.ai => (state.live?.waitingCount ?? 0) > 0,
      _ => false,
    };

/// Three panes on a wide window: the app, which machine is current, and the sections of that machine.
/// They stand at the side, or next to each other below the page.
class _Side extends StatelessWidget {
  const _Side(this.state, this.nav, {required this.layout});

  final AppState state;
  final Nav nav;
  final Layout layout;

  bool get _named => layout == Layout.names;

  /// [first] sits before the sections. The lit part slides to the open one.
  Widget _group(BuildContext context, Widget? first, List<Section> sections, Widget Function(Section) spot) {
    final across = layout == Layout.dock ? Axis.horizontal : Axis.vertical, style = Look.styleOf(context);
    final at = sections.indexOf(nav.section), length = _named ? 44.0 : 52.0, start = (at < 0 ? 0 : at) * (length + 4);
    final spots = Flex(direction: across, mainAxisSize: MainAxisSize.min, spacing: 4, children: [for (final s in sections) spot(s)]);
    return Tinted(Hue.slate, child: Glass(
        pane: true,
        edge: style == Style.sheet ? const Color(0x2effffff) : null,
        radius: _named ? 28 : 33,
        padding: const EdgeInsets.all(7),
        child: Flex(direction: across, mainAxisSize: MainAxisSize.min, spacing: 4, children: [
          ?first,
          Stack(children: [
            AnimatedPositionedDirectional(
                duration: Look.time(context, 280),
                curve: Curves.easeOutCubic,
                start: across == Axis.vertical ? 0 : start,
                end: across == Axis.vertical ? 0 : null,
                top: across == Axis.vertical ? start : 0,
                width: across == Axis.vertical ? null : length,
                height: length,
                child: AnimatedOpacity(
                    duration: Look.time(context, 160),
                    opacity: at < 0 ? 0 : 1,
                    child: Lit(radius: length / 2, rim: !_named, hue: nav.section.hue, child: const SizedBox.expand()))),
            spots,
          ]),
        ])));
  }

  @override
  Widget build(BuildContext context) {
    final live = state.live;
    Widget spot(Section s) => _named
        ? _Line(s.icon, s.title,
            hue: s.hue,
            on: nav.section == s,
            badge: s == Section.alerts ? state.unseen : (s == Section.ai ? live?.waitingCount ?? 0 : 0),
            onTap: () => nav.open(s))
        : _Spot(s.icon, s.title, hue: s.hue, flat: true, on: nav.section == s, mark: _marked(state, s), onTap: () => nav.open(s));
    final app = _group(
        context,
        _named
            ? _Line(Ico.search, tr('Quick search'), on: false, hint: 'Ctrl K', onTap: () => showSearchBox(context))
            : _Spot(Ico.search, tr('Quick search (Ctrl K)'), on: false, onTap: () => showSearchBox(context)),
        Section.app,
        spot);
    if (layout == Layout.dock) {
      return FittedBox(
          fit: BoxFit.scaleDown,
          child: Row(mainAxisSize: MainAxisSize.min, spacing: 10, children: [
            app,
            if (live != null) ...[
              SizedBox(width: 190, child: _MachineButton(live, compact: false)),
              _group(context, null, sectionsOf(live), spot),
            ],
          ]));
    }
    return SizedBox(
        width: _named ? 224 : 66,
        child: SingleChildScrollView(
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          app,
          if (live != null) ...[
            const SizedBox(height: 14),
            _MachineButton(live, compact: !_named),
            const SizedBox(height: 10),
            _group(context, null, sectionsOf(live), spot),
          ],
        ])));
  }
}

Color _light(Live live) => live.problem != null
    ? Tint.removed
    : live.machine == null
        ? Tint.muted
        : Tint.added;

String _status(Live live) => live.problem != null
    ? tr('Disconnected')
    : live.machine == null
        ? tr('Connecting…')
        : tr('Connected');

/// Names the current machine and switches to another. It rules over the sections below it, so it stands on its own.
class _MachineButton extends StatelessWidget {
  const _MachineButton(this.live, {required this.compact});

  final Live live;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final machine = live.api.machine, hue = Look.hueOf(context, machineHue(Scope.of(context), machine));
    final mark = SizedBox.square(
        dimension: compact ? 52 : 44,
        child: Stack(fit: StackFit.expand, children: [
          Lit(hue: hue, child: Center(child: Icn(Ico.server, size: compact ? 24 : 21))),
          PositionedDirectional(
              end: 0,
              bottom: 0,
              child: Container(
                  width: 15,
                  height: 15,
                  decoration: BoxDecoration(
                      color: _light(live), shape: BoxShape.circle, border: Border.all(color: Tint.ground, width: 2.5)))),
        ]));
    return Tap(
        onTap: () => pickMachine(context),
        label: tr('Current machine: {name}, {status}. Switch machine', {'name': machine.name, 'status': _status(live)}),
        radius: compact ? 33 : 28,
        child: Tinted(hue, child: Glass(
            radius: compact ? 33 : 28,
            edge: hue.light.withValues(alpha: .7),
            padding: compact ? const EdgeInsets.fromLTRB(4, 7, 4, 9) : const EdgeInsets.all(10),
            child: compact
                ? Column(children: [
                    mark,
                    const SizedBox(height: 6),
                    Text(machine.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600, height: 1.3)),
                    const Icn(Ico.swap, size: 16),
                  ])
                : Row(children: [
                    mark,
                    const SizedBox(width: 10),
                    Expanded(
                        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(machine.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: strong),
                      Text(_status(live), maxLines: 1, overflow: TextOverflow.ellipsis, style: small),
                    ])),
                    const SizedBox(width: 4),
                    const Icn(Ico.swap, size: 18),
                  ]))));
  }
}

class _Line extends StatelessWidget {
  const _Line(this.icon, this.name, {required this.on, required this.onTap, this.badge = 0, this.hint, this.hue});

  final Ico icon;
  final Hue? hue;
  final String name;
  final bool on;
  final int badge;
  final String? hint;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final face = SizedBox(
        height: 44,
        child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            child: Row(children: [
              Icn(icon, size: 19, color: on || hue == null ? null : Look.hueOf(context, hue).light),
              const SizedBox(width: 12),
              Expanded(
                  child: Text(name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontWeight: on ? FontWeight.w600 : FontWeight.w500))),
              if (hint != null) Padding(padding: const EdgeInsetsDirectional.only(start: 8), child: Text(hint!, style: small)),
              if (badge > 0 && !on) Pill('$badge', color: Tint.edge),
            ])));
    return Tap(
        onTap: onTap,
        label: badge > 0 ? trn(badge, '{name}, {n} item needs attention', '{name}, {n} items need attention', {'name': name}) : name,
        tip: false,
        selected: on,
        radius: 22,
        child: on ? DefaultTextStyle.merge(style: TextStyle(color: Look.hueOf(context, hue).ink), child: face) : face);
  }
}

/// The top of a machine's pages on a phone: the way back to the app, and which machine this is.
class _Strip extends StatelessWidget {
  const _Strip(this.live);

  final Live live;

  @override
  Widget build(BuildContext context) => Padding(
      padding: const EdgeInsets.fromLTRB(20, 10, 20, 0),
      child: Row(children: [
        Round(Ico.home, size: 44, label: tr('Home'), onTap: () => NavScope.read(context).open(Section.main)),
        const SizedBox(width: 10),
        Expanded(
            child: Tap(
                onTap: () => pickMachine(context),
                label: tr('Current machine: {name}, {status}. Switch machine', {'name': live.api.machine.name, 'status': _status(live)}),
                radius: 22,
                child: Tinted(machineHue(Scope.of(context), live.api.machine), child: Glass(
                    radius: 22,
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    child: SizedBox(
                        height: 44,
                        child: Row(children: [
                          Dot(_light(live)),
                          const SizedBox(width: 9),
                          Expanded(
                              child: Text(live.api.machine.name,
                                  maxLines: 1, overflow: TextOverflow.ellipsis, style: strong)),
                          const Icn(Ico.swap, size: 18),
                        ])))))),
        if (sectionsOf(live).contains(Section.backups)) ...[
          const SizedBox(width: 8),
          Round(Ico.backup, label: tr('Backups'), on: NavScope.of(context).section == Section.backups,
              onTap: () => NavScope.read(context).open(Section.backups)),
        ],
      ]));
}

class _Bar extends StatelessWidget {
  const _Bar(this.state, this.nav);

  final AppState state;
  final Nav nav;

  @override
  Widget build(BuildContext context) => Stack(clipBehavior: Clip.none, alignment: Alignment.center, children: [
        const Glass(blur: true, radius: 31, child: SizedBox(height: 62, width: double.infinity)),
        SizedBox(
            height: 76,
            child: Row(children: [
              // The machine header opens backups. The overview opens system details and the battery.
              for (final s in nav.section.ofApp ? Section.app : sectionsOf(state.live)
                  .where((s) => !const [Section.system, Section.backups, Section.battery].contains(s)))
                Expanded(
                    child: Center(
                        child: _Spot(s.icon, s.title,
                            on: nav.section == s || s == Section.overview && const [Section.system, Section.battery].contains(nav.section),
                            big: true,
                            hue: s.hue,
                            mark: _marked(state, s),
                            onTap: () => nav.open(s)))),
            ])),
      ]);
}

class _Spot extends StatelessWidget {
  const _Spot(this.icon, this.name, {required this.on, required this.onTap, this.big = false, this.mark = false, this.hue, this.flat = false});

  final Ico icon;
  final Hue? hue;

  /// The lit part is drawn behind it by the group.
  final bool flat;
  final String name;
  final bool on, big, mark;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final face = SizedBox.square(
        dimension: big && on && Look.finishOf(context).corners == Kind.round ? 72 : 52,
        child: Stack(alignment: Alignment.center, children: [
          Icn(icon, size: big && on ? 24 : 21, color: on || hue == null ? null : Look.hueOf(context, hue).light),
          if (mark && !on) const PositionedDirectional(end: 11, top: 11, child: Beat(color: Tint.edge, child: Dot(Tint.edge))),
        ]));
    return Tap(
        onTap: onTap,
        label: mark ? tr('{name}, needs attention', {'name': name}) : name,
        selected: on,
        radius: 38,
        child: on
            ? flat
                ? DefaultTextStyle.merge(style: TextStyle(color: Look.hueOf(context, hue).ink), child: face)
                : Lit(rim: true, hue: hue, child: face)
            : face);
  }
}

class _Lost extends StatelessWidget {
  const _Lost(this.live);

  final Live live;

  @override
  Widget build(BuildContext context) => Padding(
      padding: EdgeInsets.fromLTRB(wide(context) ? 0 : 20, wide(context) ? 0 : 10, wide(context) ? 0 : 20, 12),
      child: Glass(
          radius: 22,
          edge: Tint.removed,
          padding: const EdgeInsetsDirectional.fromSTEB(16, 8, 8, 8).resolve(Directionality.of(context)),
          child: Row(children: [
            const Icn(Ico.warning, size: 19),
            const SizedBox(width: 10),
            Expanded(
                child: Text(
                    live.seen == null ? '${live.problem}' :
                        tr('{problem} Showing data from {time} while the app reconnects.', {'problem': live.problem, 'time': clock(live.seen!)}),
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: small.copyWith(color: Colors.white))),
            const SizedBox(width: 10),
            Act(tr('Try again'), height: 40, onTap: live.refresh),
          ])));
}

/// A machine that has not answered since the app started.
class Unreached extends StatelessWidget {
  const Unreached(this.live, {super.key});

  final Live live;

  @override
  Widget build(BuildContext context) {
    final name = live.api.machine.name, problem = live.problem;
    if (problem == null) {
      return Center(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
        const Busy(),
        Text(tr('Connecting to {name}…', {'name': name}), style: const TextStyle(color: Tint.muted)),
      ]));
    }
    final group = Scope.read(context).group, machine = live.api.machine;
    final refused = group.refused(machine);
    final gone = problem.code == 'device_removed' && !refused || problem.code.startsWith('key_');
    return Center(
        child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 20, 20, 112),
            child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 460),
                child: Block(children: [
                  Note(tr('Couldn\'t connect to {name}.\n{problem}', {'name': name, 'problem': problem}), icon: Ico.warning),
                  if (!gone)
                    Padding(
                        padding: const EdgeInsetsDirectional.fromSTEB(10, 0, 10, 14),
                        child: Text(
                            tr('1. Tailscale is running on this device and you\'re signed in.\n2. The server is running and online.\n3. The PitoCORE core is running on the server.'),
                            style: const TextStyle(color: Tint.muted, height: 1.6))),
                  if (problem.code == 'offline' && live.api.machine.network.any((row) => row['wired'] == true))
                    Padding(padding: const EdgeInsets.only(bottom: 10), child: WakeButton(live)),
                  Row(children: [
                    Expanded(child: Act(tr('Switch machine'), onTap: () => pickMachine(context))),
                    const SizedBox(width: 10),
                    Expanded(
                        child: gone
                            ? Act(tr('Pair again'), primary: true, onTap: () => pairMachine(context))
                            : Act(tr('Try again'), primary: true, onTap: refused
                                ? () => attempt(context, () => group.retry(machine)) : live.refresh)),
                  ]),
                ]))));
  }
}

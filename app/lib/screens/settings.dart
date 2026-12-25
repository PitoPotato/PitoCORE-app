import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/app_state.dart';
import '../core/journal.dart';
import '../core/widget_feed.dart';
import '../core/i18n.dart';
import '../core/updates.dart' show appVersion;
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/nav.dart';
import 'notices.dart';
import 'devices.dart';
import 'first_steps.dart';
import 'machines.dart';
import 'pair_phone.dart';
import 'terminal.dart';
import 'updates.dart';
import 'problem.dart';

export '../core/updates.dart' show appVersion;

/// The parts of the settings, in the order of [Nav.settings].
List<(Ico, String)> get settingsParts => [
  (Ico.tune, tr('General')),
  (Ico.screen, tr('Display')),
  (Ico.bell, tr('Notifications')),
  (Ico.server, tr('Paired machines')),
  (Ico.file, tr('About')),
  (Ico.down, tr('Update')),
  if (!Platform.isAndroid) (Ico.keyboard, tr('Keyboard shortcuts')),
];

/// Settings of the whole app. Nothing here changes a server.
class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    Scope.of(context);
    final parts = settingsParts;
    final nav = NavScope.of(context), at = nav.settings.clamp(0, parts.length - 1);
    void pick(int i) => nav.go(() => nav.settings = i);
    final part = switch (at) {
      0 => const _General(),
      1 => const _Display(),
      noticesPart => const Notices(),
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
                title: tr('Settings'),
                detail: tr('For the whole app'),
                child: ListView(children: [
                  for (final (i, (icon, title)) in parts.indexed)
                    Item(icon: icon, title: title, chosen: i == at, onTap: () => pick(i)),
                ]))),
        const SizedBox(width: 16),
        Expanded(child: Screen(key: ValueKey(at), title: parts[at].$2, narrow: true, children: [part])),
      ]);
    }
    return Screen(title: tr('Settings'), detail: tr('For the whole app'), children: [
      Segments([for (final p in parts) p.$2],
          icons: [for (final p in parts) p.$1], scroll: true, index: at, onChange: pick),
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
      if (Platform.isAndroid)
        Block(children: [
          Item(icon: Ico.chart, title: tr('Add a home screen widget'),
              detail: tr('Background notifications keep the widget fresh while the screen is on. Resize it to see more machines.'),
              lines: 4, onTap: () async {
                final offered = await pinWidget();
                if (!offered && context.mounted) say(context, tr('Choose PitoCORE in the home screen widget picker.'));
              }),
        ]),
      Block(title: tr('On startup'), children: [
        if (state.live?.machine != null)
          Item(icon: Ico.next, title: tr('Take the tour'), onTap: () => startTour(NavScope.read(context), state.live!)),
        Segments([tr('Home'), tr('Last used machine')],
            index: prefs.startAtMachine ? 1 : 0,
            onChange: (i) => state.setPrefs((p) => p.startAtMachine = i == 1)),
      ]),
      if (!Platform.isAndroid)
        Block(
            title: 'Windows',
            children: ruled([
              SwitchItem(
                  icon: Ico.power,
                  title: tr('Start with Windows'),
                  detail: prefs.tray ? tr('The app starts in the system tray.') : tr('The app opens when you sign in.'),
                  on: _startup ?? false,
                  onChange: _startup == null
                      ? null
                      : (on) async {
                          await attempt(context, () => state.device.setStartWithSystem(on));
                          await _read();
                        }),
              SwitchItem(
                  icon: Ico.down,
                  title: tr('Minimize to the system tray on close'),
                  detail: tr('The app keeps running so it can notify you. Right-click the icon to quit.'),
                  on: prefs.tray,
                  onChange: (on) async {
                    state.setPrefs((p) => p.tray = on);
                    await attempt(context, () => state.device.setTray(on));
                  }),
            ])),
      Block(children: [
        SwitchItem(
            icon: Ico.spark,
            title: tr('Quick start on Home'),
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
    final preview = tr('The quick brown fox');
    return _Parts([
      Block(children: [
        Item(
          icon: Ico.screen,
          title: tr('Language'),
          detail: languages[prefs.language],
          end: const Icn(Ico.next),
          onTap: () async {
            final code = await choose(context, tr('Language'), [
              for (final entry in languages.entries)
                (entry.key, entry.value, entry.key == prefs.language ? Ico.check : Ico.screen),
            ]);
            if (code != null && context.mounted && code != prefs.language) {
              await attempt(context, () => state.setLanguage(code));
            }
          },
        ),
      ]),
      Block(title: tr('Color'), children: [
        Segments([tr('A color for each section'), tr('One color')],
            index: only == null ? 0 : 1,
            onChange: (i) => state.setPrefs((p) => p.hue = i == 0 ? null : (p.hue ?? Hue.orange.name))),
        if (only != null) ...[
          const SizedBox(height: 14),
          Swatches(only, onPick: (hue) => state.setPrefs((p) => p.hue = hue.name)),
        ] else
          Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(10, 10, 10, 2),
              child: Text(tr('Change each machine’s color under Paired machines.'), style: small)),
      ]),
      Block(title: tr('Motion'), children: [
        Segments([tr('Off'), tr('Reduced'), tr('Full')], index: prefs.motion, onChange: (i) => state.setPrefs((p) => p.motion = i)),
      ]),
      Block(title: tr('App text'), children: [
        _Stepper(tr('Text size'), '${(prefs.text * 100).round()}%',
            decreaseLabel: tr('Decrease text size'), increaseLabel: tr('Increase text size'),
            less: prefs.text < .85 ? null : () => state.setPrefs((p) => p.text = ((p.text * 10).round() - 1) / 10),
            more: prefs.text > 1.35 ? null : () => state.setPrefs((p) => p.text = ((p.text * 10).round() + 1) / 10)),
      ]),
      if (!Platform.isAndroid)
        Block(children: [
          SwitchItem(
              icon: Ico.split,
              title: tr('Collapse the sidebar'),
              detail: tr('Show icons only. The sidebar collapses automatically in narrow windows.'),
              on: prefs.compact,
              onChange: (on) => state.setPrefs((p) => p.compact = on)),
        ]),
      Block(title: 'Terminal', children: [
        _Stepper(tr('Terminal text size'), '${prefs.terminal.round()}',
            decreaseLabel: tr('Decrease terminal text size'), increaseLabel: tr('Increase terminal text size'),
            less: prefs.terminal <= 9 ? null : () => state.setPrefs((p) => p.terminal--),
            more: prefs.terminal >= 24 ? null : () => state.setPrefs((p) => p.terminal++)),
        const SizedBox(height: 10),
        Glass(
            dark: true,
            radius: 18,
            padding: const EdgeInsets.all(14),
            child: SizedBox(
                width: double.infinity,
                child: Text('~/du-an\$ git status\n$preview',
                    textDirection: TextDirection.ltr, textScaler: TextScaler.noScaling, style: mono.copyWith(fontSize: prefs.terminal)))),
        const SizedBox(height: 12),
        Act(trn(state.commands.length, 'Saved command ({n})', 'Saved commands ({n})'), icon: Ico.layers, onTap: () => savedCommands(context, null)),
      ]),
    ]);
  }
}

class _Stepper extends StatelessWidget {
  const _Stepper(this.name, this.value, {required this.decreaseLabel, required this.increaseLabel, required this.less, required this.more});

  final String name, value, decreaseLabel, increaseLabel;
  final VoidCallback? less, more;

  @override
  Widget build(BuildContext context) => Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10),
      child: Row(children: [
        Expanded(child: Text(name, style: strong)),
        Round(Ico.minus, size: 44, label: decreaseLabel, onTap: less),
        SizedBox(width: 64, child: Text(value, textAlign: TextAlign.center, style: strong)),
        Round(Ico.plus, size: 44, label: increaseLabel, onTap: more),
      ]));
}

class _Machines extends StatelessWidget {
  const _Machines();

  @override
  Widget build(BuildContext context) {
    final state = Scope.of(context);
    return _Parts([
      Block(children: [
        if (state.machines.isEmpty) Note(tr('No machines paired yet.'), icon: Ico.server),
        ...ruled([
          for (final machine in state.machines)
            Item(
                icon: Ico.server,
                hue: machineHue(state, machine),
                lit: machine == state.selected,
                title: machine.name,
                detail: '\u2066${Uri.parse(machine.url).host}\u2069',
                end: const Icn(Ico.more),
                onTap: () => machineMenu(context, machine)),
        ]),
        const SizedBox(height: 10),
        Act(tr('Pair a new machine'), icon: Ico.plus, primary: true, onTap: () => pairMachine(context)),
      ]),
      Block(children: [
        Item(icon: Ico.screen, title: tr('My devices'), end: const Icn(Ico.next), onTap: () => showDevices(context)),
      ]),
      if (phoneItem(context) case final item?) Block(children: [item]),
      Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10),
          child: Text(tr('Select a machine to rename it, change its color, or remove it from the app.'), style: small)),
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
        Item(picture: const Mark(44), title: 'PitoCORE', detail: tr('Version {version}', {'version': appVersion})),
        Item(icon: Ico.bot, title: 'PitoPotato', detail: tr('Author · github.com/PitoPotato')),
        Item(
            icon: Ico.file,
            title: 'PolyForm Noncommercial 1.0.0',
            detail: tr('Source available for noncommercial use. Derivative works must credit PitoPotato.'),
            lines: 2),
        const SizedBox(height: 8),
        Act(tr('View licenses'),
            icon: Ico.file,
            onTap: () => showLicensePage(context: context, applicationName: 'PitoCORE', applicationVersion: appVersion)),
        Item(icon: Ico.file, title: tr('Report a problem'), onTap: () => reportProblem(context)),
      ]),
      Block(title: tr('App error log'), children: [
        if (lines.isEmpty)
          Padding(padding: const EdgeInsets.fromLTRB(10, 0, 10, 8), child: Text(tr('No errors yet.'), style: small))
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
                child: Act(_copied ? tr('Copied') : tr('Copy log'), icon: _copied ? Ico.check : Ico.clipboard, onTap: () async {
              await Clipboard.setData(ClipboardData(text: lines.join('\n')));
              if (mounted) setState(() => _copied = true);
            })),
            const SizedBox(width: 10),
            Expanded(child: Act(tr('Delete'), icon: Ico.trash, onTap: () => setState(Journal.clear))),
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
            tr('Navigation'),
            [
              ('Ctrl K', tr('Quick search')),
              ('Ctrl Shift P', tr('Quick search, even while typing in the terminal')),
              ('Ctrl 0', tr('Home')),
              for (final (i, s) in sectionsOf(Scope.of(context).live).indexed)
                ('Ctrl ${i + 1}', tr('{page} on the selected machine', {'page': s.title})),
              ('Ctrl ,', tr('Settings')),
            ]
          ),
          (
            tr('In the terminal'),
            [
              ('Ctrl Shift C', tr('Copy selected text')),
              ('Ctrl Shift V', tr('Paste')),
              ('Ctrl + / Ctrl -', tr('Increase or decrease text size')),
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
                        SizedBox(width: 150, child: Align(alignment: AlignmentDirectional.centerStart, child: Directionality(textDirection: TextDirection.ltr, child: Pill(key)))),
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

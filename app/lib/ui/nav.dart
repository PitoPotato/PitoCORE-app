import 'package:flutter/widgets.dart';

import '../core/api.dart';
import '../core/app_state.dart';
import '../core/i18n.dart';
import '../core/live.dart';
import 'icons.dart';
import 'look.dart';

/// The first three belong to the whole app. The others show one machine.
enum Section {
  main(Ico.home, Hue.orange),
  alerts(Ico.bell, Hue.rose),
  settings(Ico.gear, Hue.slate),
  overview(Ico.chart, Hue.blue),
  docker(Ico.layers, Hue.cyan),
  files(Ico.folder, Hue.teal),
  terminal(Ico.terminal, Hue.violet),
  ai(Ico.spark, Hue.fuchsia),
  system(Ico.chip, Hue.indigo),
  backups(Ico.backup, Hue.teal);

  const Section(this.icon, this.hue);

  String get title => name;

  String get name => switch (this) {
      main => tr('Home'),
      alerts => tr('Alerts'),
      settings => tr('Settings'),
      overview => tr('Overview'),
      docker => tr('Docker'),
      files => tr('Files'),
      terminal => tr('Terminal'),
      ai => tr('AI'),
      system => tr('System'),
      backups => tr('Backups'),
    };
  final Ico icon;
  final Hue hue;

  bool get ofApp => index <= settings.index;

  static final app = [for (final s in values) if (s.ofApp) s];
  static final machine = [for (final s in values) if (!s.ofApp && s != backups) s];
}

List<Section> sectionsOf(Live? live) {
  final core = live?.core;
  if (core == null) return Section.machine;
  return [
    for (final section in Section.machine)
      if (section != Section.ai || core.has('agents'))
        if (section != Section.docker || core.has('docker')) section,
    if (core.has('backups') || core.has('backup_store')) Section.backups,
  ];
}

/// Where the person is. Pages read it instead of being pushed on a stack, so phone and wide layouts share it.
class Nav extends ChangeNotifier {
  Section section = Section.main;

  /// The long-term chart, which has a page of its own on a phone.
  bool history = false;

  /// The open part of the settings.
  int settings = 0;
  String? service;
  String? folder;
  Json? file;
  String? session;
  String? agentPane;
  String? backupContainer;

  /// Set by a page with unsaved work. It answers whether leaving is fine.
  Future<bool> Function()? leaving;

  Future<bool> go(void Function() change) async {
    if (leaving != null && !await leaving!()) return false;
    leaving = null;
    change();
    notifyListeners();
    return true;
  }

  Future<void> open(Section next) => go(() {
        // Pressing the current section again returns to its first page.
        if (next == section) {
          file = service = session = agentPane = null;
        }
        history = false;
        backupContainer = null;
        section = next;
      });

  /// A new machine shares nothing with the one before it.
  void forget() {
    service = folder = session = agentPane = file = null;
    backupContainer = null;
    history = false;
    leaving = null;
  }

  /// Whether a phone shows something inside a section, which then needs the whole height.
  bool get deep =>
      file != null && section == Section.files ||
      session != null && section == Section.terminal ||
      agentPane != null && section == Section.ai ||
      history && section == Section.overview ||
      service != null && section == Section.docker ||
      section == Section.system;

  bool get canBack => section != Section.main;

  Future<void> back() => go(() {
        if (section == Section.files && file != null) {
          file = null;
        } else if (section == Section.docker && service != null) {
          service = null;
        } else if (section == Section.terminal && session != null) {
          session = null;
        } else if (section == Section.ai && agentPane != null) {
          agentPane = null;
        } else if (section == Section.overview && history) {
          history = false;
        } else {
          section = section.ofApp || section == Section.overview ? Section.main : Section.overview;
        }
      });
}

/// The colour a machine is known by. Without a choice each one gets its own.
Hue machineHue(AppState state, Machine machine) =>
    Hue.named(machine.color) ?? Hue.values[(5 + 3 * state.machines.indexOf(machine)) % Hue.values.length];

/// Opens a section of one machine, and makes that machine the current one.
Future<void> enter(BuildContext context, Machine machine, Section section, [void Function(Nav nav)? more]) {
  final state = Scope.read(context), nav = NavScope.read(context);
  return nav.go(() {
    if (state.selected != machine) nav.forget();
    state.select(machine);
    nav.history = false;
    if (section.ofApp || sectionsOf(state.live).contains(section)) {
      nav.section = section;
      more?.call(nav);
    } else {
      nav.section = Section.overview;
    }
  });
}

class NavScope extends InheritedNotifier<Nav> {
  const NavScope({super.key, required Nav nav, required super.child}) : super(notifier: nav);

  static Nav of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<NavScope>()!.notifier!;
  static Nav read(BuildContext context) => context.getInheritedWidgetOfExactType<NavScope>()!.notifier!;
}

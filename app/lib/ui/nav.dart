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
  backups(Ico.backup, Hue.teal),
  battery(Ico.battery, Hue.cyan);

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
      battery => tr('Battery'),
    };
  final Ico icon;
  final Hue hue;

  bool get ofApp => index <= settings.index;

  static final app = [for (final s in values) if (s.ofApp) s];
  static final machine = [for (final s in values) if (!s.ofApp && s != backups && s != battery) s];
}

List<Section> sectionsOf(Live? live) {
  final core = live?.core;
  if (core == null) return Section.machine;
  return [
    for (final section in Section.machine)
      if (section != Section.docker || core.has('docker')) section,
    if (core.has('backups') || core.has('backup_store')) Section.backups,
    // Only a machine that has one.
    if (core.has('battery') && live!.machine?['battery'] != null) Section.battery,
  ];
}

/// Whether a section can open. A notification may open one before the machine has answered.
bool canOpen(Live? live, Section section) =>
    section.ofApp || live?.machine == null && const [Section.backups, Section.battery].contains(section) || sectionsOf(live).contains(section);

/// Where the person is. Pages read it instead of being pushed on a stack, so phone and wide layouts share it.
class Nav extends ChangeNotifier {
  Section section = Section.main;
  List<Section> tour = const [];

  /// The long-term chart, which has a page of its own on a phone.
  bool history = false;

  /// The open part of the settings.
  int settings = 0;
  String? service;
  String? folder;
  Json? file;
  String? session;

  /// The opened half of the AI section, `claude` or `codex`.
  String? agent;

  /// The open Codex conversation, or a new one that [drafting] prepares in the folder [project].
  String? thread;
  bool drafting = false;
  String? project;
  String? backupContainer;

  /// Which agent fills the page. Codex has pages below its list.
  String? get room => section != Section.ai ? null : (thread != null || drafting ? 'codex' : agent);

  void _leaveRoom() {
    agent = thread = project = null;
    drafting = false;
  }

  Future<void> openRoom(String agent) => go(() {
        section = Section.ai;
        _leaveRoom();
        this.agent = agent;
      });

  Future<void> closeRoom() => go(_leaveRoom);

  Future<void> openThread(String id) => go(() {
        section = Section.ai;
        agent = 'codex';
        thread = id;
        drafting = false;
      });

  Future<void> draft([String? folder]) => go(() {
        agent = 'codex';
        thread = null;
        drafting = true;
        project = folder ?? project;
      });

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
          file = service = session = null;
          _leaveRoom();
        }
        history = false;
        backupContainer = null;
        section = next;
      });

  /// A new machine shares nothing with the one before it.
  void forget() {
    tour = const [];
    service = folder = session = file = null;
    _leaveRoom();
    backupContainer = null;
    history = false;
    leaving = null;
  }

  /// Whether a phone shows something inside a section, which then needs the whole height.
  bool get deep =>
      file != null && section == Section.files ||
      session != null && section == Section.terminal ||
      room != null ||
      history && section == Section.overview ||
      service != null && section == Section.docker ||
      section == Section.system ||
      section == Section.battery;

  bool get canBack => section != Section.main;

  Future<void> back() => go(() {
        if (section == Section.files && file != null) {
          file = null;
        } else if (section == Section.docker && service != null) {
          service = null;
        } else if (section == Section.terminal && session != null) {
          session = null;
        } else if (section == Section.ai && (thread != null || drafting)) {
          agent = 'codex';
          thread = null;
          drafting = false;
        } else if (room != null) {
          _leaveRoom();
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
    if (canOpen(state.live, section)) {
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

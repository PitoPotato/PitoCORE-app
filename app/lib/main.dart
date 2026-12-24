import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'core/app_state.dart';
import 'core/device.dart';
import 'core/journal.dart';
import 'core/updates.dart';
import 'screens/ai.dart';
import 'screens/machines.dart';
import 'screens/updates.dart';
import 'ui/common.dart';
import 'ui/glass.dart';
import 'ui/nav.dart';
import 'ui/shell.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final show = FlutterError.onError;
  FlutterError.onError = (details) {
    Journal.add(details.exception, details.stack);
    show?.call(details);
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    Journal.add(error, stack);
    return true;
  };
  LicenseRegistry.addLicense(() async* {
    final own = [for (final file in const ['NOTICE', 'LICENSE']) await rootBundle.loadString('assets/legal/$file.txt')];
    yield LicenseEntryWithLineBreaks(const ['PitoCORE'], own.join('\n'));
    for (final (name, file) in const [
      ('Be Vietnam Pro', 'BeVietnamPro-OFL'),
      ('JetBrains Mono', 'JetBrainsMono-OFL'),
      ('Noto Sans Symbols 2', 'NotoSansSymbols2-OFL'),
    ]) {
      yield LicenseEntryWithLineBreaks([name], await rootBundle.loadString('assets/fonts/$file.txt'));
    }
  });
  final state = await AppState.load(NativeDevice());
  await Journal.open(state.folder);
  await state.device.setTray(state.prefs.tray);
  await state.initRuntime(active: !Platform.isAndroid || WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed);
  runApp(PitoApp(state));
  await state.device.notificationReady();
}

class PitoApp extends StatefulWidget {
  const PitoApp(this.state, {super.key, this.nav});

  final AppState state;
  final Nav? nav;

  @override
  State<PitoApp> createState() => _PitoAppState();
}

class _PitoAppState extends State<PitoApp> {
  final _navigator = GlobalKey<NavigatorState>();
  late final _nav = widget.nav ??
      (Nav()..section = widget.state.prefs.startAtMachine && widget.state.selected != null ? Section.overview : Section.main);
  late final AppLifecycleListener _life;

  @override
  void initState() {
    super.initState();
    _life = AppLifecycleListener(onExitRequested: () async => await _mayLeave() ? AppExitResponse.exit : AppExitResponse.cancel, onStateChange: (state) {
      if (!Platform.isAndroid) return;
      if (state == AppLifecycleState.paused || state == AppLifecycleState.detached) widget.state.setActive(false);
      if (state == AppLifecycleState.resumed) widget.state.setActive(true);
    });
    widget.state.mayInstall = _mayLeave;
    widget.state.reviewRequest = (machine, request) => unawaited(_review(machine, request));
    widget.state.openAlerts = () => _nav.open(Section.alerts);
    widget.state.updates
      ..onOffer = _offer
      ..start();
    widget.state.device
      ..onLink = _pair
      ..onAlerts = (() => _nav.open(Section.alerts))
      ..onQuit = _quit;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      unawaited(confirmWindowsReleaseStarted().catchError((_) {}));
      if (widget.state.pendingAlerts) {
        widget.state.pendingAlerts = false;
        unawaited(_nav.open(Section.alerts));
      }
      if (widget.state.pendingReview case (final machine, final request)) {
        widget.state.pendingReview = null;
        unawaited(_review(machine, request));
      }
      final link = await widget.state.device.firstLink();
      if (link != null) _pair(link);
    });
  }

  Future<void> _review(String machineId, String requestId) async {
    final context = _navigator.currentContext, machine = widget.state.machineOf(machineId);
    if (context == null) {
      widget.state.pendingReview = (machineId, requestId);
      return;
    }
    if (machine == null) return;
    final live = widget.state.liveOf(machine);
    await attempt(context, () async {
      await live.api.unlock();
      await live.loadRequests(ask: false);
      if (!context.mounted) return;
      final request = live.requests.where((item) => item['id'] == requestId).firstOrNull;
      await sheet<void>(context, title: 'Duyệt yêu cầu · ${machine.name}', builder: (_) =>
          request == null ? const Note('Yêu cầu này không còn chờ bạn.') : RequestCard(live, request));
    });
  }

  /// Waits for a moment without another sheet. The main page keeps the offer in any case.
  void _offer(AppRelease release) => WidgetsBinding.instance.addPostFrameCallback((_) {
    final context = _navigator.currentContext;
    if (context != null && _navigator.currentState?.canPop() == false) unawaited(offerUpdate(context, release));
  });

  /// A link only fills the form in. The person still has to press the button.
  void _pair(String link) {
    final context = _navigator.currentContext;
    if (context != null) pairMachine(context, link: link);
  }

  /// Closing the window must not lose an edited file.
  Future<bool> _mayLeave() async {
    final leaving = _nav.leaving;
    if (leaving != null) {
      await widget.state.device.show();
      if (!await leaving()) return false;
    }
    await widget.state.saved;
    return true;
  }

  Future<void> _quit() async {
    if (await _mayLeave()) await widget.state.device.quit();
  }

  @override
  void dispose() {
    widget.state.mayInstall = null;
    widget.state.reviewRequest = null;
    widget.state.openAlerts = null;
    widget.state.updates
      ..onOffer = null
      ..stop();
    _life.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scope(
      state: widget.state,
      child: NavScope(
          nav: _nav,
          child: Builder(builder: (context) => MaterialApp(
              title: 'PitoCORE',
              navigatorKey: _navigator,
              debugShowCheckedModeBanner: false,
              theme: theme(Hue.named(Scope.of(context).prefs.hue) ?? Hue.orange),
              builder: (context, child) {
                final media = MediaQuery.of(context), prefs = Scope.of(context).prefs;
                return MediaQuery(
                    data: media.copyWith(textScaler: TextScaler.linear(media.textScaler.scale(14) / 14 * prefs.text)),
                    child: Look(hue: Hue.orange, only: Hue.named(prefs.hue), motion: prefs.motion, child: child!));
              },
              home: const AnnotatedRegion(value: SystemUiOverlayStyle.light, child: Shell())))));
}

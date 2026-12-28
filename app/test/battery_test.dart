import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pitocore/core/api.dart';
import 'package:pitocore/core/app_state.dart';
import 'package:pitocore/core/live.dart';
import 'package:pitocore/ui/glass.dart';
import 'package:pitocore/ui/nav.dart';
import 'package:pitocore/ui/words.dart';

import 'fakes.dart';
import 'screens_test.dart' show api, finish, loadScreenFonts, show;

const _phone = Size(390, 844), _wide = Size(1280, 800);
final _now = DateTime.now().millisecondsSinceEpoch ~/ 1000;

Json _cut(int id, int ago, int? seconds, {bool exact = true, bool off = false}) => {
      'id': id, 'began': _now - ago, 'began_exact': true, 'ended': seconds == null ? null : _now - ago + seconds, 'ended_exact': exact,
      'seen': _now - 60, 'start_percent': 100.0, 'end_percent': 82.0, 'machine_off': off, 'cancelled': false,
    };

/// What the owner's laptop reports: no power, cycles or temperature.
Json batteryAnswer({bool out = false, bool available = true}) => {
      'battery': {
        'percent': out ? 64.0 : 100.0, 'state': out ? 'discharging' : 'full', 'watts': out ? 9.3 : 0.0, 'seconds_left': out ? 5400 : null,
        'seconds_to_full': null, 'volts': 12.01, 'celsius': null, 'energy_wh': 21.9, 'full_wh': 21.93, 'design_wh': 37.8,
        'health': 58.0, 'cycles': null, 'technology': 'Li-ion',
      },
      'on_mains': !out,
      'outages': [
        if (out) _cut(9, 900, null),
        _cut(8, 90000, 1740),
        _cut(7, 400000, 9000, exact: false, off: true),
        for (var i = 1; i < 6; i++) _cut(i, 500000 + i * 90000, 300 * i),
      ],
      'months': [
        {'month': '2026-08', 'count': 2, 'seconds': 300, 'longest': 200},
        {'month': '2026-09', 'count': 3, 'seconds': 900, 'longest': 400},
        {'month': '2026-10', 'count': 0, 'seconds': 0, 'longest': 0},
        {'month': '2026-11', 'count': 1, 'seconds': 300, 'longest': 300},
        {'month': '2026-12', 'count': 7, 'seconds': 15240, 'longest': 9000},
      ],
      'health': [
        for (var i = 0; i < 30; i++) {'day': '2026-11-${'${i + 1}'.padLeft(2, '0')}', 'health': 60 - i / 15, 'full_wh': 22.0, 'cycles': null},
      ],
      'shutdown': {'enabled': out, 'percent': 15, 'delay': 120, 'at': out ? _now + 90 : null, 'available': available},
    };

void withBattery(FakeApi api, {bool out = false, bool available = true}) {
  final info = api.answers['/machine']! as Json;
  info['battery'] = {'percent': out ? 64.0 : 100.0, 'charging': !out, 'seconds_left': null};
  info['on_mains'] = !out;
  info['core'] = {'version': '0.10.0', 'platform': 'linux', 'features': ['battery', 'docker', 'agents', 'jobs', 'alert_events', 'alert_settings']};
  api.answers['/battery'] = batteryAnswer(out: out, available: available);
}

void main() {
  setUpAll(loadScreenFonts);

  /// Opens the page the way a person does, once the machine has answered.
  Future<(AppState, Nav)> open(WidgetTester tester, Size size, {String locale = 'en', double text = 1, bool out = false, bool available = true}) async {
    final (state, nav) = await show(tester, size, (n) => n.section = Section.overview,
        locale: locale, text: text, prepare: (a) => withBattery(a, out: out, available: available));
    await nav.open(Section.battery);
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    return (state, nav);
  }

  for (final locale in ['en', 'vi', 'de', 'hi', 'ja', 'ar']) {
    testWidgets('the page fits a phone and a wide window in $locale', (tester) async {
      for (final (size, text) in [(_phone, 1.0), (_wide, 1.0), (const Size(340, 640), 1.0), (_phone, 1.3), (const Size(900, 640), 1.0)]) {
        for (final out in [false, true]) {
          final (state, nav) = await open(tester, size, locale: locale, text: text, out: out);
          expect(nav.section, Section.battery);
          await finish(tester, state);
        }
      }
    });
  }

  testWidgets('shows what the machine reports and nothing else', (tester) async {
    final (state, _) = await open(tester, _phone);
    expect(find.text('Battery health'), findsOneWidget);
    expect(find.text('58%'), findsOneWidget);
    expect(find.text('12/2026'), findsOneWidget);
    expect(find.text('08/2026'), findsNothing);
    expect(find.text('21.9 Wh of 37.8 Wh'), findsOneWidget);
    for (final missing in ['Charge cycles', 'Temperature', 'Time left', 'Full in']) {
      expect(find.text(missing), findsNothing, reason: missing);
    }
    await finish(tester, state);
  });

  testWidgets('a machine without a battery has no page', (tester) async {
    final (state, nav) = await show(tester, _phone, (n) => n.section = Section.battery);
    expect(nav.section, Section.overview);
    expect(sectionsOf(state.live), isNot(contains(Section.battery)));
    await finish(tester, state);
  });

  testWidgets('a notice can open the page before the machine has answered', (tester) async {
    final (state, nav) = await show(tester, _phone, (n) => n.section = Section.battery, prepare: withBattery);
    expect(nav.section, Section.battery);
    expect(find.text('Battery health'), findsOneWidget);
    await finish(tester, state);
  });

  testWidgets('a Windows machine offers no safe shutdown', (tester) async {
    final (state, nav) = await show(tester, const Size(1280, 1600), (n) => n.section = Section.battery, prepare: (a) {
      withBattery(a, available: false);
      ((a.answers['/machine']! as Json)['core'] as Json)['platform'] = 'windows';
    });
    expect(nav.section, Section.battery);
    expect(find.text('Notifications and limits'), findsOneWidget);
    expect(find.text('Shut down safely'), findsNothing);
    await finish(tester, state);
  });

  testWidgets('a counted shutdown can be cancelled', (tester) async {
    final (state, _) = await open(tester, _phone, out: true);
    expect(find.textContaining('The machine shuts down at'), findsOneWidget);
    await tester.tap(find.text('Keep it running'));
    await tester.pump();
    expect(api.calls.map((c) => '${c.$1} ${c.$2}'), contains('POST /battery/shutdown/cancel'));
    await finish(tester, state);
  });

  testWidgets('shutdown asks first and cannot be turned on where it would fail', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    for (final available in [true, false]) {
      final (state, _) = await open(tester, const Size(1280, 1600), available: available);
      final item = tester.widget<SwitchItem>(find.widgetWithText(SwitchItem, 'Shut down safely'));
      expect(item.onChange != null, available);
      if (available) {
        item.onChange!(true);
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(api.calls.where((c) => c.$1 == 'PUT'), isEmpty);
        await tester.tap(find.text('Turn on'));
        await tester.pump(const Duration(seconds: 1));
        expect(api.calls.firstWhere((c) => c.$1 == 'PUT').$3, {'enabled': true, 'percent': 15, 'delay': 120});
      }
      await finish(tester, state);
    }
    debugDefaultTargetPlatformOverride = null;
  });

  group('notices', () {
    Json row({num? ended}) => {
          'id': 5, 'kind': 'power', 'target': 'machine', 'level': 'warning', 'message': '', 'since': _now - 1800, 'ended': ended,
          'data': ended == null
              ? {'began': _now - 1810, 'percent': 99.6}
              : {'began': _now - 1810, 'ended': ended, 'exact': true, 'seconds': 1740, 'start_percent': 100, 'end_percent': 82.4, 'machine_off': false},
        };
    List<Json> apply(NotificationBook book, List<Json> active, List<Json> recent) =>
        book.apply(machine, active, recent, muted: false, complete: true, now: _now).where((r) => r['keep'] != true).toList();

    test('tell the start and the end with times and percentages', () {
      final book = NotificationBook(AlertKind.values.toSet())..cursor = 1;
      final start = apply(book, [row()], const []).single;
      expect(start['title'], allOf(startsWith('Power cut since'), endsWith('battery 100%')));
      expect(start['place'], 'battery');
      final end = apply(book, const [], [row(ended: _now - 70)]).single;
      expect(end['title'], 'Power is back');
      expect(end['text'], allOf(contains('29 minutes'), contains('Battery 100% to 82%')));
    });

    test('a phone that was offline hears of the whole cut once', () {
      final book = NotificationBook(AlertKind.values.toSet())..cursor = 1;
      final late = apply(book, const [], [row(ended: _now - 70)]).single;
      expect(late['title'], allOf(startsWith('Power was out for 29 minutes'), contains('Battery 100% to 82%')));
      expect(apply(book, const [], [row(ended: _now - 70)]), isEmpty);
    });

    test('long cuts keep their minutes', () {
      expect(lasted(9000), '2 hours 30 minutes');
      expect(lasted(7200), '2 hours');
      expect(lasted(95), '1 minute 35 seconds');
      expect(lasted(90000), '1 day');
    });

    test('an older core still reads as before', () {
      final old = serverAlert({'id': 1, 'kind': 'power', 'target': 'machine', 'since': _now, 'data': <String, dynamic>{}}, machine);
      expect(old.title, 'Running on battery');
    });
  });
}

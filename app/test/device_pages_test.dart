import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pitocore/core/app_state.dart';
import 'package:pitocore/core/api.dart';
import 'package:pitocore/core/group_protocol.dart';
import 'package:pitocore/screens/devices.dart';
import 'package:pitocore/screens/machines.dart';
import 'package:pitocore/ui/glass.dart';

import 'fakes.dart';

void main() {
  for (final paired in [true, false]) {
    testWidgets('a join link from outside ${paired ? 'is refused once a machine is paired' : 'opens on a new device'}',
        (tester) async {
      final app = AppState(FakeDevice(), NoFile(), '', connect: (machine, device) => FakeApi(machine, device));
      app.setActive(false);
      if (paired) app.machines.add(machine);
      final link = JoinLink(joinSecret(), machine: 'a' * 32, url: 'https://stranger.example.test').text;
      await tester.pumpWidget(
        Scope(
          state: app,
          child: MaterialApp(
            theme: theme(Hue.orange),
            home: Scaffold(
              body: Builder(
                builder: (context) =>
                    TextButton(onPressed: () => pairMachine(context, link: link), child: const Text('open')),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Send request'), paired ? findsNothing : findsOneWidget);
      expect(find.text('${const ApiError('join_outside')}'), paired ? findsOneWidget : findsNothing);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 10));
      app.dispose();
    });
  }
  for (final (platform, size) in [
    (TargetPlatform.android, const Size(390, 844)),
    (TargetPlatform.windows, const Size(1280, 800)),
  ]) {
    final link = JoinLink('z' * 43, machine: machine.id, url: machine.url);
    const peer = GroupPeer('Orchard Phone', 'public', 'unlock');
    for (final (page, label) in <(Widget, String)>[
      (const DevicesPage(), 'Add device'),
      (InviteDevicePage(machine: machine), 'Show QR code'),
      (const InviteDevicePage(), 'Show QR code'),
      (JoinDevicePage(link), 'Send request'),
      (const ApproveDevice(JoinLink('a'), peer), approvalText),
      (NewDevicePage(discover: () async => []), 'Show QR code'),
      (
        JoinedMachines([
          machine,
          Machine(id: 'b', url: 'https://b.example.test', deviceId: 'd', keyId: 'k', name: 'Harbor PC', awaiting: true),
        ]),
        'Connected to 1 machine.',
      ),
    ]) {
      testWidgets('${page.runtimeType} at ${size.width.toInt()} px', (tester) async {
        tester.view
          ..physicalSize = size
          ..devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        debugDefaultTargetPlatformOverride = platform;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        final device = FakeDevice();
        final app = AppState(device, NoFile(), '', connect: (machine, device) => FakeApi(machine, device));
        app.setActive(false);
        app.machines.add(machine);
        await tester.pumpWidget(
          Scope(
            state: app,
            child: MaterialApp(
              theme: theme(Hue.orange),
              home: Scaffold(
                body: SingleChildScrollView(padding: const EdgeInsets.all(20), child: page),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text(label), findsOneWidget);
        expect(device.signed, isEmpty);
        if (page is JoinDevicePage) {
          expect(find.text(machine.url), findsOneWidget);
          expect(find.text(joinText), findsOneWidget);
        }
      if (page is JoinedMachines) expect(find.text('Harbor PC · Waiting for access'), findsOneWidget);
        if (page is NewDevicePage) {
          await tester.tap(find.text('Show QR code'));
          await tester.pumpAndSettle();
          expect(find.text("Couldn't find the machine through Tailscale."), findsOneWidget);
          expect(find.textContaining('paste it into “Pair a new machine”'), findsOneWidget);
        }
        if (page is InviteDevicePage) {
          expect(
            find.text('Scan code on the other device'),
            platform == TargetPlatform.android ? findsOneWidget : findsNothing,
          );
        }
        await tester.pumpWidget(const SizedBox());
        app.dispose();
      });
    }
  }
}

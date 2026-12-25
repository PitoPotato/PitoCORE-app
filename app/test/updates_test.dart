import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pitocore/core/api.dart';
import 'package:pitocore/core/app_state.dart';
import 'package:pitocore/core/app_updates.dart';
import 'package:pitocore/core/updates.dart';

import 'fakes.dart';

final key = base64.encode(List.filled(64, 0));
final bytes = utf8.encode('signed release contents');

Json update(String version, {String? hash, String platform = 'android'}) {
  final digest = hash ?? sha256.convert(bytes).toString();
  final manifest = {
    'version': version,
    'notes': 'New release',
    'files': {
      platform: {
        'name': platform == 'android' ? 'PitoCORE.apk' : 'PitoCORE-windows.zip',
        'size': bytes.length,
        'sha256': digest,
      },
    },
  };
  return {
    'app': {
      platform: {
        'version': version,
        'size': bytes.length,
        'sha256': digest,
        'notes': 'New release',
      },
    },
    'release': base64.encode(utf8.encode(jsonEncode(manifest))),
    'signature': key,
  };
}

class ReleaseApi extends FakeApi {
  ReleaseApi(super.machine, super.device);

  @override
  Future<void> downloadUpdate(
    String platform,
    String version,
    File target,
    int size, {
    void Function(double)? progress,
  }) async {
    await target.writeAsBytes(bytes);
    progress?.call(1);
  }
}

class LocalDevice extends FakeDevice {
  LocalDevice(this.directory);
  final Directory directory;

  @override
  Future<({String cache, String dir, String name})> info() async =>
      (cache: directory.path, dir: directory.path, name: 'Test');
}

void main() {
  test('Versions compare by number', () {
    expect(newer('0.10.0', '0.9.0'), isTrue);
    expect(newer('0.10.0', '0.10.0'), isFalse);
    expect(newer('0.01.0', '0.0.0'), isFalse);
    expect(newer(null, '0.0.0'), isFalse);
  });

  test('Only a plain HTTPS address is a source', () {
    expect('${sourceUri(' https://example.org/a/releases/ ')}', 'https://example.org/a/releases');
    for (final bad in ['', 'http://example.org', 'https://u:p@example.org', 'https://example.org/?a=1', 'https://example.org/#a', 'example.org']) {
      expect(sourceUri(bad), isNull, reason: bad);
    }
  });

  test('A public source is checked before use, follows redirects and refuses to leave it unsafely', () async {
    final signed = base64.decode(update('9.0.0')['release'] as String);
    final server = await HttpServer.bind('127.0.0.1', 0), origin = 'http://127.0.0.1:${server.port}';
    addTearDown(() => server.close(force: true));
    var published = true, away = false, long = false;
    final asked = <String>[];
    server.listen((request) async {
      asked.add(request.uri.path);
      final reply = request.response;
      if (!published) {
        reply.statusCode = 404;
      } else if (request.uri.path == '/r/latest/download/release.json') {
        reply
          ..statusCode = 302
          ..headers.set('location', away ? 'http://localhost:${server.port}/r/x/release.json' : '/r/x/release.json');
      } else if (request.uri.path == '/r/x/release.json') {
        reply.add(long ? List.filled(17 * 1024, 32) : signed);
      } else if (request.uri.path == '/r/latest/download/release.sig') {
        reply.add(List.filled(64, 1));
      } else if (request.uri.path == '/r/download/v9.0.0/PitoCORE.apk') {
        reply
          ..contentLength = bytes.length
          ..add(bytes);
      } else {
        reply.statusCode = 404;
      }
      await reply.close();
    });
    final device = FakeDevice();
    final source = PublicSource(Uri.parse('$origin/r'), device, key: key);
    final found = (await source.latest(platform: 'android'))!;
    expect((found.version, found.notes, found.size), ('9.0.0', 'New release', bytes.length));
    final folder = await Directory.systemTemp.createTemp('pito-source-test-');
    addTearDown(() => folder.delete(recursive: true));
    List<int>? installed;
    await found.download(source.download, device, folder.path, (file) async => installed = await file.readAsBytes(),
        key: key, installed: '1.0.0');
    expect(installed, bytes);
    expect(await source.latest(platform: 'windows'), isNull);

    device.releaseVerified = false;
    await expectLater(source.latest(platform: 'android'), throwsA(isA<ApiError>().having((e) => e.code, 'code', 'update_signature')));
    device.releaseVerified = true;
    long = true;
    await expectLater(source.latest(platform: 'android'), throwsA(isA<ApiError>().having((e) => e.code, 'code', 'update_size')));
    long = false;
    away = true;
    asked.clear();
    await expectLater(source.latest(platform: 'android'), throwsA(isA<ApiError>().having((e) => e.code, 'code', 'update_source')));
    expect(asked, ['/r/latest/download/release.json']);
    published = false;
    expect(await source.latest(platform: 'android'), isNull);
  });

  test('A newer app on a paired machine is offered once, also after a restart', () async {
    final directory = await Directory.systemTemp.createTemp('pito-offer-test-');
    addTearDown(() => directory.delete(recursive: true));
    final device = LocalDevice(directory);
    Future<List<String>> run(String version) async {
      final state = await AppState.load(device), offers = <String>[];
      state.setActive(false);
      if (state.machines.isEmpty) await state.add(machine);
      state.updates.onOffer = (release) => offers.add(release.version);
      final live = state.liveOf(state.machines.single);
      for (var i = 0; i < 2; i++) {
        live.updates = update(version, platform: appPlatform);
        state.refreshed();
      }
      await state.saved;
      state.dispose();
      return offers;
    }

    expect(await run(appVersion), isEmpty);
    expect(await run('9.0.0'), ['9.0.0']);
    expect(await run('9.0.0'), isEmpty);
    expect(await run('9.0.1'), ['9.0.1']);
    expect(device.notified.where((title) => title.startsWith('PitoCORE')), hasLength(2));
  });

  test('App updater rejects bad signatures, changed content and downgrades and removes the download', () async {
    final directory = await Directory.systemTemp.createTemp(
      'pito-update-test-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final device = FakeDevice();
    final api = ReleaseApi(machine, device);
    addTearDown(api.close);
    for (final (code, valid, release) in [
      ('update_signature', false, update('1.2.0')),
      ('update_hash', true, update('1.2.0', hash: '0' * 64)),
      ('update_version', true, update('0.1.0')),
    ]) {
      device.releaseVerified = valid;
      await expectLater(
        AppRelease.from(release, platform: 'android')!.download(
          api.downloadUpdate,
          device,
          directory.path,
          (_) async => fail('An invalid release was passed to the installer'),
          key: key,
          installed: '1.0.0',
        ),
        throwsA(isA<ApiError>().having((error) => error.code, 'code', code)),
      );
      expect(await directory.list().toList(), isEmpty);
    }
    var installed = false;
    await AppRelease.from(update('1.2.0'), platform: 'android')!.download(
      api.downloadUpdate,
      device,
      directory.path,
      (file) async {
        expect(await file.readAsBytes(), bytes);
        installed = true;
      },
      key: key,
      installed: '1.0.0',
    );
    expect(installed, isTrue);
    expect(await directory.list().toList(), isEmpty);
  });

  test('Alert reconnect and app restart deduplicate alerts and notifications follow the snapshot', () async {
    final directory = await Directory.systemTemp.createTemp('pito-alert-test-');
    addTearDown(() => directory.delete(recursive: true));
    final device = LocalDevice(directory);
    final state = await AppState.load(device);
    state.setActive(false);
    await state.add(machine);
    final live = state.liveOf(machine);
    final row = {'id': 42, 'kind': 'cpu', 'target': 'machine', 'since': 1};
    final notice = {
      'id': 'r1',
      'agent': 'claude',
      'kind': 'permission',
      'input': 'private command',
    };
    final frame = {
      'type': 'reset',
      'stream': 'stream',
      'counter': 1,
      'data': {
        'alerts': {
          'active': [row],
        },
        'requests': [notice],
      },
    };
    live.receive(frame);
    live.receive(frame);
    await state.saved;
    await Future<void>.delayed(Duration.zero);
    expect(state.alerts.map((a) => a.id).toSet(), {'alert:42', 'request:r1'});
    expect(state.alerts.length, 2);
    final messages = device.notifications.last.$2;
    expect(messages[0]['id'], 'alert:42');
    expect(messages[1], {
      'id': 'request:r1',
      'request': 'r1',
      'deny': true,
      'title': 'Claude is waiting for you',
      'text': 'Permission requested',
      'public': '${machine.name} · Claude',
    });
    expect(messages.toString(), isNot(contains('private command')));
    state.dispose();

    final restored = await AppState.load(device);
    restored.setActive(false);
    final restoredLive = restored.liveOf(restored.machines.single);
    restoredLive.receive(frame);
    restoredLive.receive({
      'type': 'reset',
      'stream': 'stream',
      'counter': 2,
      'data': {
        'alerts': {'active': []},
        'requests': [],
      },
    });
    await restored.saved;
    // The notice leaves only after the choices are on disk, which may take a moment on a busy machine.
    for (var i = 0; i < 100 && !'${device.notifications.last.$2}'.contains('back to normal'); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(restored.alerts.length, 2);
    final recovery = device.notifications.last.$2.single;
    expect(recovery['id'], 'alert:42');
    expect(recovery['title'], contains('back to normal'));
    expect(recovery['once'], isTrue);
    restored.dispose();
  });
}

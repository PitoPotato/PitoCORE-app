import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pitocore/core/api.dart';
import 'package:pitocore/core/app_state.dart';
import 'package:pitocore/core/device.dart';
import 'package:pitocore/core/journal.dart';
import 'package:pitocore/core/live.dart';
import 'package:pitocore/core/pairing.dart';
import 'package:pitocore/core/terminal_link.dart';
import 'package:pitocore/ui/code.dart';
import 'package:pitocore/ui/words.dart';
import 'package:pitocore/screens/docker.dart';
import 'package:pitocore/screens/settings.dart';

import 'fakes.dart';

void main() {
  group('keys', () {
    test('a signature becomes the shortest DER integers', () {
      final raw = [...List.filled(31, 0), 1, 0x80, ...List.filled(31, 2)];
      final der = signatureDer(raw);
      expect(der.sublist(0, 5), [0x30, 38, 0x02, 1, 1]);
      expect(der.sublist(5, 9), [0x02, 33, 0, 0x80]);
      expect(() => signatureDer([1]), throwsArgumentError);
    });
    test('a public key carries the P-256 header', () {
      final der = publicKeyDer(List.filled(64, 7));
      expect(der.length, 91);
      expect(der[26], 4);
    });
    // The same input with the server's formula gives this answer.
    test('the check code matches the server', () => expect(checkCode('secret', 'public', 'unlock'), _serverCode));
  });

  group('pairing links', () {
    String link({String url = 'https://home.example.ts.net', String? secret}) =>
        Uri(scheme: 'pitocore', host: 'pair', queryParameters: {
          'url': url,
          'machine_id': 'a' * 32,
          'secret': secret ?? 'B' * 43,
        }).toString();
    test('a good one is read', () => expect(PairLink.parse(' ${link()} ').url, 'https://home.example.ts.net'));
    test('others are refused', () {
      for (final bad in [
        '',
        'https://example.com',
        link(url: 'http://192.0.2.1'),
        link(url: 'https://user@home.example.ts.net'),
        link(secret: 'short'),
      ]) {
        expect(() => PairLink.parse(bad), throwsA(isA<ApiError>()), reason: bad);
      }
    });
  });

  group('requests', () {
    late HttpServer server;
    late FakeDevice device;
    late Api api;
    var tokens = 0;
    final seen = <String>[];
    var handler = (HttpRequest r) => (200, <String, Object?>{} as Object);

    setUp(() async {
      tokens = 0;
      seen.clear();
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((r) async {
        final path = r.uri.path.replaceFirst('/api/v1', '');
        seen.add('${r.method} $path');
        final (int status, Object body) = switch (path) {
          '/auth/challenge' => (200, {'nonce': 'n'}),
          '/auth/session' => (200, {'token': 't${++tokens}', 'permissions': ['view', 'files']}),
          '/auth/unlock' => (200, {'unlock_idle_seconds': 600}),
          _ => handler(r),
        };
        await r.drain<void>();
        r.response
          ..statusCode = status
          ..write(body is String ? body : jsonEncode(body));
        await r.response.close();
      });
      device = FakeDevice();
      api = Api(
          Machine(id: 'm', url: 'http://127.0.0.1:${server.port}', deviceId: 'd', keyId: 'k', name: 'x'), device);
    });
    tearDown(() async {
      api.close();
      await server.close(force: true);
    });

    Map<String, Object?> error(String code) => {
          'error': {'code': code, 'message': ''}
        };

    test('alert previews preserve plain text and still decode JSON errors', () async {
      handler = (_) => (200, 'CPU 95%\n> quoted line');
      expect(await api.call('GET', '/alerts/42/context'), 'CPU 95%\n> quoted line');
      handler = (_) => (404, error('not_found'));
      await expectLater(api.call('GET', '/alerts/42/context'),
          throwsA(isA<ApiError>().having((e) => e.code, 'code', 'not_found')));
    });

    test('an expired session signs in again once', () async {
      handler = (r) => r.headers.value('authorization') == 'Bearer t2' ? (200, {'ok': true}) : (401, error('signed_out'));
      expect(await api.get('/machine'), {'ok': true});
      expect(tokens, 2);
      handler = (_) => (401, error('signed_out'));
      await expectLater(api.get('/machine'), throwsA(isA<ApiError>()));
      expect(tokens, 3);
    });

    test('a locked session asks once and repeats the request', () async {
      var locked = true;
      handler = (_) {
        if (!locked) return (200, {'ok': true});
        locked = false;
        return (403, error('locked'));
      };
      expect(await api.get('/files/places'), {'ok': true});
      expect(device.signed.where((s) => s.$3 != null).single.$2, 'pitocore/v1/unlock/m/n');
      expect(api.unlocked.value, true);
    });

    test('background work never asks to unlock', () async {
      handler = (_) => (403, error('locked'));
      await expectLater(api.get('/files/places', ask: false), throwsA(isA<ApiError>()));
      expect(device.signed.where((s) => s.$3 != null), isEmpty);
    });

    test('a PC unlocks by itself, also in the background', () async {
      device.asks = false;
      var locked = true;
      handler = (_) {
        if (!locked) return (200, {'ok': true});
        locked = false;
        return (403, error('locked'));
      };
      expect(await api.get('/files/places', ask: false), {'ok': true});
      expect(device.signed.where((s) => s.$2.contains('/unlock/')).length, 2);
      expect(device.signed.where((s) => s.$3 != null), isEmpty);
      expect(api.unlocked.value, true);
    });

    test('a refused fingerprint stops the request', () async {
      device.refuse = true;
      handler = (_) => (403, error('locked'));
      await expectLater(api.get('/files/places'),
          throwsA(isA<ApiError>().having((e) => e.code, 'code', 'cancelled')));
      expect(seen.where((s) => s == 'GET /files/places').length, 1);
    });

    test('a stopped server is offline, not a crash', () async {
      handler = (_) => (502, 'bad gateway');
      await expectLater(api.get('/machine'), throwsA(isA<ApiError>().having((e) => e.code, 'code', 'offline')));
      await server.close(force: true);
      await expectLater(api.get('/machine'), throwsA(isA<ApiError>().having((e) => e.code, 'code', 'offline')));
    });
  });

  group('alerts', () {
    late List<Alert> alerts;
    late Live live;
    late FakeApi api;
    setUp(() {
      alerts = [];
      api = FakeApi(machine, FakeDevice());
      live = Live(api, onAlert: alerts.add);
    });
    tearDown(() => live.dispose());

    Json agent(String state) => {
          'agent': 'codex', 'id': 'c', 'folder': '/x', 'state': state, 'session': r'$1', 'window': '@1', 'pane': '%1' //
        };

    test('an agent that finishes is reported once', () {
      for (final state in ['working', 'working', 'idle', 'idle']) {
        live.receive({
          'type': 'agents', 'counter': 1, 'data': {'sessions': [agent(state)]} //
        });
      }
      expect(alerts.map((a) => a.title), ['Codex finished']);
    });

    test('a request is reported once and leaves with its notice', () async {
      Json notice(List<String> ids) => {
            'type': 'requests', 'counter': 1, 'data': [for (final id in ids) {'id': id, 'agent': 'claude', 'kind': 'permission'}] //
          };
      live.receive(notice(['r1']));
      live.receive(notice(['r1']));
      expect(alerts.length, 1);
      await Future<void>.delayed(Duration.zero);
      live.receive(notice([]));
      expect(live.requests, isEmpty);
    });

    test('a reset removes what this device may no longer see', () {
      live.receive({'type': 'agents', 'counter': 1, 'data': {'sessions': [agent('working')]}});
      live.receive({'type': 'reset', 'stream': 's', 'counter': 2, 'data': <String, dynamic>{}});
      expect(live.agents, isEmpty);
      expect(alerts, isEmpty);
    });

    test('a limit warns again only after coming well down', () async {
      for (final cpu in [95.0, 88.0, 95.0, 80.0, 95.0]) {
        (api.answers['/machine']! as Map)['cpu'] = cpu;
        await live.refresh();
      }
      expect(alerts.length, 2);
    });

    test('a service that stops is reported', () async {
      await live.refresh();
      ((api.answers['/services']! as Map)['services'] as List)[0]['ok'] = false;
      await live.refresh();
      expect(alerts.single.kind, AlertKind.error);
    });
  });

  test('settings survive a restart and hold no secret', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final dir = Directory.systemTemp.createTempSync('pitocore-test');
    final file = File('${dir.path}/app.json');
    Future<AppState> load() => AppState.load(_DiskDevice(dir.path));
    final first = await load();
    await first.add(machine);
    first.addCommand('git status');
    first.toggleAlert(AlertKind.offline);
    first.recolor(machine, 'teal');
    first.setPrefs((p) => p..text = 1.2..motion = 1);
    await first.saved;
    expect(await file.readAsString(), isNot(contains('token')));
    final second = await load();
    expect(second.machines.single.url, machine.url);
    expect(second.commands, ['git status']);
    expect(second.alertKinds, isNot(contains(AlertKind.offline)));
    expect(second.machines.single.color, 'teal');
    expect((second.prefs.text, second.prefs.motion, second.prefs.tray), (1.2, 1, false));
    // A file from before there were settings.
    await file.writeAsString(jsonEncode((jsonDecode(await file.readAsString()) as Json)..remove('prefs')));
    expect((await load()).machines, hasLength(1));
    await file.writeAsString('{broken');
    expect((await load()).machines, isEmpty);
    expect(File('${file.path}.damaged').existsSync(), true);
    dir.deleteSync(recursive: true);
  });

  test('a terminal reconnects after a drop and stops when the session ends', () async {
    final api = _SocketApi(machine, FakeDevice());
    final link = TerminalLink(api, r'$1');
    final text = StringBuffer();
    link.onText = text.write;
    link.resize(100, 30);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(link.state.value, LinkState.open);
    // One letter split across two frames.
    final letter = utf8.encode('ế');
    api.sockets.last
      ..push(letter.sublist(0, 1))
      ..push(letter.sublist(1));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect('$text', 'ế');
    link.resize(90, 20);
    expect(api.sockets.last.sent.last, '{"cols":90,"rows":20}');
    unawaited(api.sockets.last.end(1001));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(link.state.value, LinkState.lost);
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    expect(link.state.value, LinkState.open);
    api.sockets.last.push('{"locked":true}');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(link.state.value, LinkState.locked);
    link.send('x');
    expect(api.sockets.last.sent, isEmpty);
    unawaited(api.sockets.last.end(4004));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(link.state.value, LinkState.ended);
    link.close();
  });

  test('differences show only what changed and its surroundings', () {
    expect(differences('a\nb\nc', 'a\nb\nc'), isEmpty);
    expect(differences('1\n2\n3\n4\n5\n6', '1\n2\n3\n4\nx\n6'),
        [(' ', '2'), (' ', '3'), (' ', '4'), ('-', '5'), ('+', 'x'), (' ', '6')]);
  });

  test('sizes and paths read naturally', () {
    expect(size(840 * 1024), '840 KB');
    expect(size(1.2 * 1048576), '1.2 MB');
    expect(shortPath('/home/demo/x'), '~/x');
    expect(shortPath('/srv/x'), '/srv/x');
    expect(span(90), '1 minute');
  });

  test('the version on screen is the one of the package', () {
    expect(File('pubspec.yaml').readAsStringSync(), contains('version: $appVersion+'));
  });

  test('the error log keeps no address or secret', () {
    Journal.add('GET https://box.tail1.ts.net/x failed, 100.64.0.9, pitocore://pair?secret=abc-1\nBearer tok_en');
    expect(Journal.lines.last, endsWith('GET https://<host-1>/x failed, <host-2>, pitocore://pair?<secret-2> <secret-1>'));
    Journal.clear();
  });

  test('the form for a new container becomes a request', () {
    expect(
        createBody(
            image: ' nginx ', name: 'web', ports: '8080:80\n53:53/udp', volumes: 'data:/data:ro', env: 'A=b=c', command: 'sh -c "a b"'),
        {
          'image': 'nginx',
          'name': 'web',
          'restart': 'unless-stopped',
          'ports': [
            {'host': 8080, 'container': 80, 'protocol': 'tcp', 'public': false},
            {'host': 53, 'container': 53, 'protocol': 'udp', 'public': false},
          ],
          'volumes': [
            {'source': 'data', 'target': '/data', 'read_only': true}
          ],
          'env': {'A': 'b=c'},
          'command': ['sh', '-c', 'a b'],
        });
    for (final (ports, env) in [('80', ''), ('99999:80', ''), ('', 'KHONG')]) {
      expect(() => createBody(image: 'a', name: 'b', ports: ports, env: env), throwsFormatException);
    }
  });
}

const _serverCode = '054801';

class _DiskDevice extends FakeDevice {
  _DiskDevice(this.path);
  final String path;
  @override
  Future<({String cache, String dir, String name})> info() async => (dir: path, cache: path, name: 'Test');
}

class _SocketApi extends FakeApi {
  _SocketApi(super.machine, super.device);
  final sockets = <FakeSocket>[];
  @override
  Future<WebSocket> socket(String path, {Map<String, String>? query, bool ask = true}) async {
    sockets.add(FakeSocket(const <int>[]));
    return sockets.last;
  }
}

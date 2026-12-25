import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pitocore/core/api.dart';
import 'package:pitocore/core/device.dart';

/// Screens under test save nothing.
class NoFile extends Fake implements File {
  @override
  Directory get parent => throw const FileSystemException('No disk in this test');
}

class FakeDevice implements Device {
  final signed = <(String, String, String?)>[];
  final deleted = <String>[];
  bool refuse = false;
  @override
  bool asks = true;

  @override
  Future<({String cache, String dir, String name})> info() async =>
      (dir: Directory.systemTemp.path, cache: Directory.systemTemp.path, name: 'Test');
  @override
  Future<String> createKey(String name, {required bool guarded}) async => 'key-$name';
  @override
  Future<String?> publicKey(String name) async => null;
  @override
  Future<String> sign(String name, String message, {String? reason}) async {
    if (refuse && reason != null) throw const ApiError('cancelled');
    signed.add((name, message, reason));
    return 'signature';
  }

  @override
  Future<void> deleteKey(String name) async => deleted.add(name);
  @override
  Future<List<String>> pickFiles() async => const [];
  @override
  Future<void> publish(String path, String name) async {}
  @override
  Future<void> open(String url) async {}
  final notified = <String>[];
  bool startup = false, tray = false;
  @override
  Future<bool> startsWithSystem() async => startup;
  @override
  Future<void> setStartWithSystem(bool on) async => startup = on;
  @override
  Future<void> setTray(bool on) async => tray = on;
  @override
  Future<void> notify(String title, String text, {String? machine, String? place}) async => notified.add(title);
  @override
  Future<void> show() async {}
  @override
  Future<void> quit() async {}
  @override
  Future<void> cancelQuit() async {}
  @override
  Future<String?> scan() async {
    scans++;
    if (scanProblem case final code?) throw PlatformException(code: code);
    return null;
  }

  var scans = 0;
  String? scanProblem;
  @override
  Future<String?> firstLink() async => null;
  @override
  set onLink(void Function(String link) handler) {}
  @override
  set onAlerts(void Function() handler) {}
  @override
  set onQuit(void Function() handler) {}
  bool releaseVerified = true;
  bool background = false;
  final notifications = <(String, List<Map<String, Object?>>)>[];
  @override
  Future<bool> verifyRelease(Uint8List point, Uint8List data, Uint8List signature) async => releaseVerified;
  @override
  Future<void> installAndroid(String path) async {}
  @override
  Future<bool> backgroundEnabled() async => background;
  @override
  Future<void> setBackground(bool on) async => background = on;
  @override
  Future<void> batterySettings() async {}
  @override
  Future<Map<String, dynamic>> notificationStatus() async => {'permission': true};
  @override
  Future<void> notificationSettings(String setting) async {}
  @override
  Future<void> syncNotifications(String machine, List<Map<String, Object?>> items) async =>
      notifications.add((machine, items));
  @override
  Future<void> notificationReady() async {}
  @override
  set onRuntime(FutureOr<void> Function(Map<Object?, Object?> event) handler) {}
}

final machine = Machine(
    id: 'a' * 32, url: 'https://homeserver.example.ts.net', deviceId: 'd', keyId: 'k', name: 'homeserver');

int _ago(int seconds) => DateTime.now().millisecondsSinceEpoch ~/ 1000 - seconds;

/// Answers like a server with a few services, files, sessions and agents.
class FakeApi extends Api {
  FakeApi(super.machine, super.device, {this.open = true, this.docker = true}) {
    permissions.value = {'view', 'control', 'files', 'terminal', 'agents', 'ports'};
    unlocked.value = open;
  }

  final bool open;

  /// Whether the core can manage Docker.
  final bool docker;
  final calls = <(String, String, Object?)>[];

  @override
  Future<void> signedIn() async {}
  @override
  Future<void> unlock() async {
    if (!open) throw const ApiError('cancelled');
  }

  /// The last terminal that was opened.
  FakeSocket? lastTerminal;

  @override
  Future<WebSocket> socket(String path, {Map<String, String>? query, bool ask = true}) async {
    if (path == '/events') return FakeSocket(jsonEncode({'type': 'reset', 'stream': 's', 'counter': 1, 'data': events}));
    if (!open) throw const ApiError('locked');
    return lastTerminal = FakeSocket(utf8.encode('\x1b[33m~/Webshop\$\x1b[0m docker compose ps\r\n'
        'NAME             STATUS\r\nwebshop-web    Up 12 days\r\nwebshop-api    Up 12 days\r\n'
        '\x1b[33m~/Webshop\$\x1b[0m echo "Hello from Webshop"\r\nHello from Webshop\r\n\x1b[33m~/Webshop\$\x1b[0m '));
  }

  Json get events => {
        'services': {'services': [], 'errors': []},
        if (open) ...{
          'terminal': answers['/terminal/sessions'],
          'agents': answers['/agents/sessions'],
          'requests': [
            {'id': 'r1', 'agent': 'claude', 'kind': 'permission'},
            {'id': 'r2', 'agent': 'codex', 'kind': 'question'},
          ],
        },
      };

  @override
  Future<dynamic> call(String method, String path, {Map<String, String>? query, Object? body, bool ask = true}) async {
    calls.add((method, path, body));
    if (method != 'GET') {
      if (path == '/logs/redact') return {'text': 'filtered excerpt'};
      if (path == '/codex/threads') return {'id': 't1'};
      if (path == '/docker/containers/docker%3Arootless%3Awebshop-web/update') return {'id': 'job1'};
      if (path.startsWith('/docker/rootless/')) return {'id': 'job1'};
      return null;
    }
    if (!open && !['/machine', '/services', '/docker'].any(path.startsWith)) throw const ApiError('locked');
    if (path == '/machine/history') return jsonDecode(jsonEncode(history(query!)));
    if (path.startsWith('/services/') && path.endsWith('/logs')) {
      return {'text': '17:20 GET /trips 200\n17:21 GET /health 200\n17:24 POST /trips 201\n'};
    }
    if (path.endsWith('/windows')) {
      return {
        'windows': [
          for (final (i, name) in ['main', 'test', 'log'].indexed)
            {'id': '@$i', 'index': i, 'title': name, 'active': i == 0, 'zoomed': false, 'folder': '/home/demo/Webshop', 'program': 'bash'},
        ],
        'more': false,
      };
    }
    if (!docker && path.startsWith('/docker')) throw ApiError('not_found', path, 404);
    final answer = answers[path];
    if (answer == null) throw ApiError('not_found', path, 404);
    // Real answers are decoded anew each time.
    return jsonDecode(jsonEncode(answer));
  }

  static Json history(Map<String, String> query) {
    final from = int.parse(query['from']!), to = int.parse(query['to']!), points = int.parse(query['points']!);
    final step = (to - from) / points;
    Json metric(double v, [double peak = 4]) => {'avg': v, 'max': v + peak};
    return {
      'from': from,
      'to': to,
      'oldest': from,
      'resolution_seconds': step,
      'samples': [
        for (var i = 0; i < points; i++)
          () {
            final p = i / points, gap = p > .72 && p < .77, spike = 48 * exp(-pow((p - .59) * 40, 2));
            return {
              'ts': from + (i * step).round(),
              'cpu': gap ? null : metric(22 + 9 * sin(p * 40) + 4 * sin(p * 97) + spike),
              'ram': gap ? null : metric(40 + 4 * sin(p * 14) + spike / 4),
              'battery': null,
              'on_mains': null,
              'disks': gap ? {} : {'/dev/sda2': metric(55 + 7 * p, 0)},
              'temperature': gap ? {} : {'coretemp/Package': metric(47 + 3 * sin(p * 22) + spike / 3)},
            };
          }(),
      ],
      'gaps': [],
    };
  }

  static Json _file(String name, {bool folder = false, int size = 0, String? type, bool sensitive = false, int age = 90000}) => {
        'name': name,
        'path': '/home/demo/$name',
        'folder': folder,
        'kind': folder ? 'folder' : 'file',
        'link': false,
        'size': folder ? null : size,
        'modified': _ago(age),
        'type': type,
        'sensitive': sensitive,
        'blocked': null,
      };

  static const compose = 'services:\n  web:\n    image: web:1.5\n    ports:\n      - "3000:3000"\n    restart: always\n'
      '  api:\n    image: api:1.5 # pinned\n    env_file: .env\n';

  static Json _service(String name, String state, {String kind = 'docker', bool ok = true, bool protected = false}) => {
        'id': '$kind:x:$name',
        'kind': kind,
        'source': 'local',
        'name': name,
        'instance': 'i',
        'project': null,
        'state': state,
        'detail': state == 'running' ? 'Up 12 days' : state,
        'health': name == 'webshop' ? 'healthy' : null,
        'ok': ok,
        'can_control': true,
        'protected': protected,
      };

  static Json _container(String name, String state, String? project, String image, {int? port}) => {
        ..._service(name, state),
        'id': 'docker:rootless:$name',
        'source': 'rootless',
        'project': project,
        'image': image,
        'created': _ago(900000),
        'ports': [
          if (port != null) {'host_ip': '127.0.0.1', 'host': port, 'container': 80, 'protocol': 'tcp'},
        ],
        'restart': 'unless-stopped',
        'service': name,
        'networks': ['default'],
      };

  static Json _full(String name) => {
        'command': ['npm', 'start'],
        'image': 'webshop/web:1.5',
        'networks': ['webshop_default'],
        'env_names': ['DATABASE_URL', 'NODE_ENV'],
        'mounts': [
          {'type': 'volume', 'name': 'worker-data', 'target': '/data', 'read_only': false},
          {'type': 'bind', 'source': '/srv/data/web', 'target': '/srv', 'read_only': true},
        ],
        'exit_code': 0,
      };

  final answers = <String, Object>{
    '/docker': {
      'sources': [
        {'name': 'rootless', 'ok': true, 'message': null, 'version': '29.10', 'manage': true, 'containers': 6, 'running': 4},
        {'name': 'system', 'ok': false, 'message': 'Cannot connect to the Docker daemon', 'manage': false},
      ],
      'projects': [
        {'source': 'rootless', 'name': 'webshop', 'containers': 3, 'running': 3, 'folder': '/home/demo/Webshop', 'files': [], 'can_up': false, 'up_problem': 'files_differ', 'protected': true},
      ],
    },
    '/docker/containers': {
      'containers': [
        _container('webshop-web', 'running', 'webshop', 'webshop/web:1.5', port: 3000),
        _container('webshop-api', 'running', 'webshop', 'webshop/api:1.5', port: 8080),
        _container('webshop-postgres', 'running', 'webshop', 'postgres:17'),
        _container('immich-server', 'restarting', 'immich', 'immich/server:2', port: 2283),
        _container('nextcloud-with-a-very-long-container-name', 'running', null, 'nextcloud:31'),
        _container('sandbox-worker', 'exited', null, 'busybox'),
      ],
      'errors': [{'source': 'system', 'message': 'Docker "system" cannot be read'}],
    },
    '/docker/stats': {
      'stats': [
        {'id': 'docker:rootless:webshop-web', 'cpu': 3.2, 'memory': 212 << 20, 'memory_limit': 16 << 30, 'net_in': 9 << 20, 'net_out': 31 << 20, 'disk_read': 4 << 20, 'disk_write': 1 << 20, 'pids': 22},
        {'id': 'docker:rootless:webshop-api', 'cpu': 11.0, 'memory': 340 << 20, 'memory_limit': 16 << 30, 'net_in': 0, 'net_out': 0, 'disk_read': 0, 'disk_write': 0, 'pids': 9},
      ],
    },
    for (final name in ['webshop-web', 'sandbox-worker']) '/docker/containers/docker%3Arootless%3A$name': _full(name),
    '/docker/rootless/images': {
      'images': [
        {'id': 'sha256:1', 'tags': ['postgres:17'], 'size': 420 << 20, 'created': _ago(900000), 'used_by': ['webshop-postgres']},
        {'id': 'sha256:2', 'tags': ['busybox:latest'], 'size': 4 << 20, 'created': _ago(900000), 'used_by': []},
        {'id': 'sha256:0123456789abcdef', 'tags': [], 'size': null, 'created': null, 'used_by': []},
      ],
    },
    '/docker/rootless/volumes': <String, dynamic>{
      'volumes': <Json>[
        {'id': 'worker-data', 'name': 'worker-data', 'driver': 'local', 'size': 40 << 20, 'created': _ago(900000), 'used_by': []},
      ],
    },
    '/docker/rootless/networks': {
      'networks': [
        {'id': 'n1', 'name': 'bridge', 'created': _ago(900000), 'used_by': []},
      ],
    },
    '/docker/rootless/usage': {
      for (final key in ['images', 'containers', 'volumes', 'build_cache']) key: {'size': 3 << 30, 'reclaimable': 1 << 30},
    },
    '/docker/jobs/job1': {
      'id': 'job1', 'source': 'rootless', 'kind': 'create', 'target': 'web', 'state': 'done', 'output': 'Pulling from library/nginx\nDigest: ok', //
      'started': _ago(5), 'finished': _ago(1),
    },
    '/machine': {
      'ts': _ago(0),
      'name': 'homeserver',
      'os': 'Ubuntu 24.04',
      'uptime_seconds': 12 * 86400 + 500,
      'cpu': 23.2,
      'ram': {'total': 16 << 30, 'used': 7 << 30, 'percent': 41.0},
      'disks': [
        {'device': '/dev/sda2', 'mount': '/', 'filesystem': 'ext4', 'total': 480 << 30, 'used': 298 << 30, 'percent': 62.0}
      ],
      'temperature': [
        {'sensor': 'coretemp', 'label': 'Package', 'celsius': 48.0}
      ],
      'battery': null,
      'on_mains': true,
    },
    '/services': {
      'services': [
        _service('webshop', 'running'),
        _service('pitocore-bot.service', 'active', kind: 'systemd', protected: true),
        _service('tailscaled', 'active', kind: 'systemd'),
        _service('backup', 'failed', kind: 'systemd', ok: false),
        _service('postgres', 'running'),
        _service('immich', 'exited'),
        _service('syncthing', 'exited'),
        _service('a-very-long-service-name-here', 'running'),
        _service('caddy', 'running'),
      ],
      'errors': [],
      'more': false,
    },
    '/machine/processes': {
      'processes': [
        for (final (name, cpu, ram) in [('node', 8.0, 412), ('python3', 5.0, 168), ('codex', 4.0, 236), ('postgres', 2.0, 320)])
          {'name': name, 'cpu': cpu, 'ram': ram << 20, 'ram_percent': 3.0},
      ],
      'more': true,
    },
    '/ports': {
      'ports': [
        {'port': 3000, 'program': 'node'},
        {'port': 8080, 'program': 'python3'},
      ]
    },
    '/audit': {
      'entries': [
        {'ts': _ago(60), 'device_id': 'd', 'device': 'Orchard Phone', 'action': 'service.restart', 'target': 'webshop', 'result': 'ok'},
      ],
      'more': false,
    },
    '/files/places': {
      'places': ['/home/demo', '/srv/data']
    },
    '/files/list': {
      'path': '/home/demo',
      'parent': null,
      'entries': [
        _file('docker-compose.yml', size: 2048, type: 'application/yaml'),
        _file('Webshop', folder: true, age: 100),
        _file('sao-luu', folder: true),
        _file('.env', size: 200, sensitive: true),
        _file('README.md', size: 6100, type: 'text/markdown'),
        _file('so-do-mang.png', size: 860000, type: 'image/png'),
        _file('mot-ten-file-rat-dai-de-xem-co-bi-tran-khong.pdf', size: 1250000, type: 'application/pdf'),
      ],
      'more': false,
    },
    '/files/text': {..._file('docker-compose.yml'), 'text': compose, 'cut': false, 'version': 'v1'},
    '/terminal/sessions': {
      'sessions': [
        for (final (i, name) in ['claude', 'codex', 'Webshop', 'log-bot'].indexed)
          {
            'id': '\$${i + 1}',
            'name': name,
            'windows': i == 2 ? 3 : 1,
            'attached': i == 2 ? 1 : 0,
            'created': _ago(90000),
            'activity': _ago(i == 2 ? 5 : 4000),
            'attention': i == 3 ? {'kind': 'finished', 'since': _ago(100)} : null,
          },
      ],
      'more': false,
    },
    '/agents/sessions': {
      'sessions': [
        {'agent': 'claude', 'id': 'c1', 'folder': '/home/demo/Webshop', 'state': 'waiting_permission', 'since': _ago(20), 'session': r'$1', 'window': '@8', 'pane': '%8'},
        {'agent': 'codex', 'id': 'c2', 'folder': '/home/demo/PitoCORE', 'state': 'working', 'since': _ago(500), 'session': r'$2', 'window': '@9', 'pane': '%9'},
      ]
    },
    '/agents/installed': {
      'claude': {'installed': true, 'version': '2'},
      'codex': {'installed': true, 'version': '1'},
    },
    '/agents/recent': {
      'sessions': [
        {'agent': 'claude', 'id': 'c3', 'folder': '/home/demo/bot', 'state': 'finished', 'since': _ago(9000), 'updated': _ago(9000)},
      ],
      'more': false,
    },
    '/agents/requests': {
      'requests': [
        {
          'id': 'r1', 'agent': 'claude', 'session': 'c1', 'folder': '/home/demo/Webshop', 'pane': '%8', 'tool': 'Bash',
          'kind': 'permission', 'truncated': false, 'complete': true,
          'input': '{"command":"docker compose up -d --pull always","description":"Restart Webshop"}',
        },
        {
          'id': 'r2', 'agent': 'codex', 'session': 'c2', 'folder': '/home/demo/PitoCORE', 'pane': '%9', 'tool': 'AskUserQuestion',
          'kind': 'question', 'truncated': false, 'complete': true,
          'input': jsonEncode({
            'questions': [
              {
                'question': 'Which checks?',
                'multiSelect': true,
                'options': [
                  {'label': 'Unit', 'description': 'Fast'},
                  {'label': 'Integration', 'description': 'Slow'},
                ]
              }
            ]
          }),
        },
      ]
    },
    '/agents/usage': {
      for (final (name, five, week) in [('claude', 36, 29), ('codex', 62, 18)])
        name: {
          'state': 'known',
          'read_at': _ago(30),
          'windows': {
            'five_hour': {'used_percent': five, 'resets_at': _ago(-7000)},
            'seven_day': {'used_percent': week, 'resets_at': _ago(-300000)},
          }
        }
    },
  };
}

class FakeSocket extends Stream<dynamic> implements WebSocket {
  FakeSocket(this.greeting);

  final Object greeting;
  final sent = <Object?>[];
  final _data = StreamController<dynamic>();

  @override
  int? closeCode;
  @override
  Duration? pingInterval;

  @override
  void add(dynamic data) => sent.add(data);

  void push(Object data) => _data.add(data);

  Future<void> end(int code) {
    closeCode = code;
    return _data.close();
  }

  @override
  Future<void> close([int? code, String? reason]) async {
    unawaited(_data.close());
  }

  @override
  StreamSubscription<dynamic> listen(void Function(dynamic)? onData,
      {Function? onError, void Function()? onDone, bool? cancelOnError}) {
    _data.add(greeting);
    return _data.stream.listen(onData, onError: onError, onDone: onDone, cancelOnError: cancelOnError);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

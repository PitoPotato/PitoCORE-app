import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show SizedBox;
import 'package:flutter_test/flutter_test.dart';
import 'package:pitocore/core/api.dart';
import 'package:pitocore/core/app_state.dart';
import 'package:pitocore/core/i18n.dart';
import 'package:pitocore/core/live.dart';
import 'package:pitocore/main.dart';
import 'package:pitocore/ui/nav.dart';

import 'battery_test.dart' show batteryAnswer;
import 'fakes.dart';

/// Draws the pictures of the README with invented machines. `SHOWCASE` names the folder for them.
final _folder = Platform.environment['SHOWCASE'];

final _pc = Machine(id: 'b' * 32, url: 'https://studio.example.ts.net', deviceId: 'd', keyId: 'k2', name: 'studio-pc');

const _now = 1798135600;
const _items = [
  {'id': '1', 'kind': 'user', 'text': 'The shop is slow since this morning. Can you find out why?'},
  {'id': '2', 'kind': 'assistant', 'text': 'I will look at the log of the **web** container first.'},
  {'id': '3', 'kind': 'command', 'command': 'docker compose logs --since 6h web', 'output': 'GET /products 200 2140ms', 'exit': 0, 'status': 'completed'},
  {'id': '5', 'kind': 'files', 'status': 'completed', 'changes': [
    {'path': '/home/demo/webshop/db/index.sql', 'kind': 'add', 'diff': 'CREATE INDEX products_category\n  ON products (category_id);', 'move': '', 'added': 6, 'removed': 0},
    {'path': '/home/demo/webshop/app/products.py', 'kind': 'update', 'diff': '-old\n+new', 'move': '', 'added': 12, 'removed': 4},
  ]},
  {'id': '4', 'kind': 'assistant', 'final': true, 'text': '## Cause\n`/products` takes about **2 seconds** because the query has no index on `category_id`. I added it.'},
];
const _chat = <String, Object>{
  '/codex': {
    'installed': true, 'signed_in': true, 'version': '0.180.0',
    'models': [{'id': 'm', 'name': 'GPT-6.3-Astra', 'default': true, 'efforts': ['low', 'high'], 'default_effort': 'high'}],
  },
  '/codex/threads': {
    'threads': [
      {'id': 't1', 'title': 'Find out why the shop is slow', 'state': 'waiting', 'updated': _now, 'folder': '/home/demo/webshop', 'branch': 'main'},
      {'id': 't2', 'title': 'Move the photos to the new disk', 'state': 'working', 'updated': _now - 900, 'folder': '/home/demo/photos'},
      {'id': 't3', 'title': 'Write tests for the order form', 'state': 'idle', 'updated': _now - 90000, 'folder': '/home/demo/webshop'},
    ],
  },
  '/projects': {
    'projects': [
      {'folder': '/home/demo/webshop', 'name': null, 'saved': true, 'updated': _now, 'branch': 'main'},
      {'folder': '/home/demo/photos', 'name': 'Family photos', 'saved': true, 'updated': _now - 900, 'branch': null},
      {'folder': '/home/demo/bot', 'name': null, 'saved': true, 'updated': null, 'branch': null},
    ],
  },
  '/codex/threads/t1': {'turns': [{'id': 'turn', 'items': _items, 'status': 'completed', 'seconds': 123}]},
  '/claude/remote': {
    'installed': true, 'signed_in': true,
    'folders': [
      {'folder': '/home/demo/webshop', 'wanted': true, 'state': 'on', 'url': 'https://claude.ai/code'},
      {'folder': '/home/demo/photos', 'wanted': false, 'state': 'off'},
    ],
  },
};

class _ShowApi extends FakeApi {
  _ShowApi(super.machine, super.device) {
    final pc = this.machine.id == _pc.id;
    final info = answers['/machine']! as Json;
    info['core'] = {'version': '1.0.0', 'platform': pc ? 'windows' : 'linux', 'features': ['docker', 'agents', 'jobs', 'group', 'alert_events', 'codex_chat', 'claude_remote', 'ai_usage', 'projects', 'codex_access', if (!pc) 'battery']};
    if (!pc) {
      info['battery'] = {'percent': 100.0, 'charging': false, 'seconds_left': null};
      info['on_mains'] = true;
      final battery = answers['/battery'] = batteryAnswer();
      (battery['battery'] as Json).addAll({'health': 86.0, 'full_wh': 43.2, 'design_wh': 50.2, 'volts': 15.4, 'cycles': 214, 'celsius': 31});
      battery['health'] = [for (var i = 1; i < 31; i++) {'day': '2026-11-${'$i'.padLeft(2, '0')}', 'health': 88 - i / 15}];
    }
    answers.addAll(_chat);
    if (pc) {
      info
        ..['name'] = 'studio-pc'
        ..['os'] = 'Windows 11'
        ..['uptime_seconds'] = 2 * 86400 + 500
        ..['cpu'] = 9.0
        ..['ram'] = {'total': 32 << 30, 'used': 11 << 30, 'percent': 34.0};
    }
    final docker = answers['/docker']! as Json;
    docker['sources'] = [
      {'name': 'docker', 'ok': true, 'message': null, 'version': '29.10', 'manage': true, 'containers': pc ? 2 : 8, 'running': pc ? 2 : 7},
    ];
    final rows = ((answers['/docker/containers']! as Json)['containers'] as List).cast<Json>();
    Json row(String name, String? project, String image, int? port, {String state = 'running'}) => {
          ...rows.first,
          'id': 'docker:docker:$name',
          'source': 'docker',
          'name': name,
          'service': name,
          'project': project,
          'image': image,
          'state': state,
          'detail': state == 'running' ? 'Up 12 days' : state,
          'ports': [
            if (port != null) {'host_ip': '127.0.0.1', 'host': port, 'container': 80, 'protocol': 'tcp'},
          ],
        };
    final all = [
      row('immich-server', 'photos', 'immich/server:2', 2283),
      row('immich-postgres', 'photos', 'postgres:17', null),
      row('webshop-web', 'webshop', 'webshop/web:1.5', 3000),
      row('webshop-api', 'webshop', 'webshop/api:1.5', 8080),
      row('jellyfin', null, 'jellyfin/jellyfin:10', 8096),
      row('nextcloud', null, 'nextcloud:31', 8081),
      row('vaultwarden', null, 'vaultwarden/server:1', 8082),
      row('sandbox', null, 'busybox', null, state: 'exited'),
    ];
    answers['/docker/containers'] = {'containers': all, 'errors': []};
    docker['projects'] = [
      for (final name in ['photos', 'webshop'])
        {'source': 'docker', 'name': name, 'containers': 2, 'running': 2, 'folder': '/home/demo/$name', 'files': [], 'can_up': true, 'up_problem': null, 'protected': false},
    ];
    answers['/docker/stats'] = {
      'stats': [
        for (final (i, item) in all.take(7).indexed)
          {'id': item['id'], 'cpu': 1.2 + i * 1.3, 'memory': (140 + i * 61) << 20, 'memory_limit': 16 << 30, 'net_in': 9 << 20, 'net_out': 31 << 20, 'disk_read': 4 << 20, 'disk_write': 1 << 20, 'pids': 22},
      ],
    };
    final web = answers['/docker/containers/docker%3Arootless%3Awebshop-web']!;
    answers['/docker/containers/docker%3Adocker%3Awebshop-web'] = web;
    final services = ((answers['/services']! as Json)['services'] as List).cast<Json>();
    (answers['/services']! as Json)['services'] = [
      for (final item in all) {...services.first, ...item, 'ok': true},
    ];
    final files = answers['/files/list']! as Json, entries = (files['entries'] as List).cast<Json>();
    Json file(String name, String like, {int? size}) => {
          ...entries.firstWhere((e) => e['name'] == like), 'name': name, 'path': '/home/demo/$name', 'size': ?size,
        };
    files['entries'] = [
      file('backups', 'sao-luu'),
      file('photos', 'sao-luu'),
      file('webshop', 'Webshop'),
      file('.env', '.env'),
      file('docker-compose.yml', 'docker-compose.yml'),
      file('garden.png', 'so-do-mang.png'),
      file('invoice-2026.pdf', 'so-do-mang.png', size: 310000)..['type'] = 'application/pdf',
      file('README.md', 'README.md'),
    ];
    final agents = ((answers['/agents/sessions']! as Json)['sessions'] as List).cast<Json>();
    if (pc) {
      answers['/agents/sessions'] = {'sessions': []};
      answers['/agents/requests'] = {'requests': []};
    } else {
      agents.last['folder'] = '/home/demo/photos';
      final request = ((answers['/agents/requests']! as Json)['requests'] as List).cast<Json>().first;
      answers['/agents/requests'] = {'requests': [request]};
    }
  }

  /// A server that is plugged in and had one power cut.
  @override
  Future<Json> get(String path, {Map<String, String>? query, bool ask = true}) async {
    final data = await super.get(path, query: query, ask: ask);
    if (path == '/machine/history' && this.machine.id != _pc.id) {
      final samples = (data['samples'] as List).cast<Json>();
      for (final (i, s) in samples.indexed) {
        final p = i / samples.length;
        s['battery'] = {'min': p < .55 ? 100 : p < .65 ? 100 - (p - .55) * 380 : p < .75 ? 62 + (p - .65) * 380 : 100};
      }
    }
    return data;
  }

  @override
  Json get events => {
        ...super.events,
        'requests': [
          if (this.machine.id != _pc.id) {'id': 'r1', 'agent': 'claude', 'kind': 'permission'},
        ],
      };

  @override
  Future<WebSocket> socket(String path, {Map<String, String>? query, bool ask = true}) async {
    if (path == '/codex/threads/t1/events') {
      return FakeSocket(jsonEncode({
        'type': 'snapshot', 'turn': 'next', 'state': 'waiting', 'items': [{'id': '6', 'kind': 'user', 'text': 'Great, put it in the database.'}],
        'requests': [
          {'id': 'r', 'kind': 'command', 'complete': true, 'session': true, 'detail': jsonEncode({'command': 'docker compose exec db psql -f index.sql', 'reason': 'Add the missing index?'})},
        ],
      }));
    }
    if (path == '/events') return super.socket(path, query: query, ask: ask);
    const prompt = '\x1b[32mdemo@homeserver\x1b[0m:\x1b[34m~/webshop\x1b[0m\$ ';
    return FakeSocket(Uint8List.fromList('${prompt}docker compose ps\r\n'
            'NAME          STATUS\r\nwebshop-web   \x1b[32mUp 12 days\x1b[0m\r\nwebshop-api   \x1b[32mUp 12 days\x1b[0m\r\n'
            '${prompt}git pull\r\nAlready up to date.\r\n'
            '${prompt}df -h /\r\nSize  Used Avail Use%\r\n480G  298G  182G  62%\r\n$prompt'
        .codeUnits));
  }
}

void main() {
  setUpAll(() async {
    for (final (family, files) in const [
      ('BeVietnamPro', ['BeVietnamPro-Regular', 'BeVietnamPro-Medium', 'BeVietnamPro-SemiBold', 'BeVietnamPro-Bold']),
      ('JetBrainsMono', ['JetBrainsMonoNL-Regular', 'JetBrainsMonoNL-Bold', 'JetBrainsMonoNL-Italic']),
      ('Symbols', ['NotoSansSymbols2-Regular']),
    ]) {
      final loader = FontLoader(family);
      for (final file in files) {
        loader.addFont(Future.value(ByteData.sublistView(File('assets/fonts/$file.ttf').readAsBytesSync())));
      }
      await loader.load();
    }
  });

  const phone = Size(390, 844), wide = Size(1280, 800);
  for (final (name, size, place) in <(String, Size, void Function(Nav))>[
    ('phone-home', phone, (_) {}),
    ('phone-terminal', phone, (n) => n..section = Section.terminal..session = r'$3'),
    ('phone-docker', phone, (n) => n.section = Section.docker),
    ('phone-ai', phone, (n) => n.section = Section.ai),
    ('phone-chat', phone, (n) => n..section = Section.ai..thread = 't1'),
    ('phone-codex', phone, (n) => n..section = Section.ai..agent = 'codex'),
    ('phone-draft', phone, (n) => n..section = Section.ai..drafting = true),
    ('phone-claude', phone, (n) => n..section = Section.ai..agent = 'claude'),
    ('wide-claude', wide, (n) => n..section = Section.ai..agent = 'claude'),
    ('wide-draft', wide, (n) => n..section = Section.ai..agent = 'codex'),
    ('wide-chat', wide, (n) => n..section = Section.ai..thread = 't1'),
    ('wide-ai', wide, (n) => n.section = Section.ai),
    ('phone-overview', phone, (n) => n.section = Section.overview),
    ('phone-battery', phone, (n) => n.section = Section.battery),
    ('wide-battery', wide, (n) => n.section = Section.battery),
    ('phone-alerts', phone, (n) => n.section = Section.alerts),
    ('wide-home', wide, (_) {}),
    for (final style in ['water', 'tiles', 'sheet', 'plain']) ('style-$style', wide, (_) {}),
    ('wide-looks', wide, (n) => n..section = Section.settings..settings = 1),
    ('wide-overview', wide, (n) => n.section = Section.overview),
    ('wide-docker', wide, (n) => n..section = Section.docker..service = 'docker:docker:webshop-web'),
    ('wide-files', wide, (n) => n..section = Section.files..file = ((_ShowApi(machine, FakeDevice()).answers['/files/list']! as Json)['entries'] as List).cast<Json>().firstWhere((e) => e['name'] == 'docker-compose.yml')),
  ]) {
    testWidgets(name, (tester) async {
      await loadLanguage('en');
      debugDisableShadows = false;
      tester.view
        ..physicalSize = size * 2
        ..devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      final state = AppState(FakeDevice(), NoFile(), '', connect: _ShowApi.new);
      state.prefs.tips = false;
      if (name.startsWith('style-')) state.prefs.style = name.substring(6);
      state.machines.addAll([machine, _pc]);
      if (name != 'phone-alerts') state.alerts.add(Alert(AlertKind.agent, 'Claude Code is waiting for you', 'homeserver', DateTime.now()));
      if (name == 'phone-alerts') {
        final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        state.alerts.addAll([
          for (final (minutes, target, row) in <(int, Machine, Json)>[
            (9, machine, {'kind': 'temperature', 'data': {'value': 84, 'limit': 80}}),
            (26, machine, {'kind': 'container_restarted', 'target': 'docker:nextcloud', 'data': <String, Object?>{}}),
            (48, _pc, {'kind': 'battery_low', 'data': {'value': 19, 'limit': 20}}),
            (95, machine, {
              'kind': 'report',
              'data': {
                'cpu': {'avg': 14, 'max': 71},
                'ram': {'avg': 42, 'max': 58},
                'disk': {'avg': 62, 'max': 62},
                'temperature': {'avg': 51, 'max': 84},
                'alerts': 1, 'running': 7, 'total': 8,
              },
            }),
          ])
            serverAlert({'id': '$minutes', 'since': now - minutes * 60, 'target': '', ...row}, target),
        ]);
      }
      final nav = Nav();
      place(nav);
      await tester.pumpWidget(PitoApp(state, nav: nav));
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      final boundary = tester.binding.renderViews.first.debugLayer! as OffsetLayer;
      await tester.runAsync(() async {
        final image = await boundary.toImage(Offset.zero & tester.view.physicalSize);
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        File('$_folder/$name.png').writeAsBytesSync(bytes!.buffer.asUint8List());
      });
      await tester.pumpWidget(const SizedBox());
      for (final live in state.known) {
        live.stop();
      }
      debugDisableShadows = true;
      await tester.pump(const Duration(seconds: 30));
      state.dispose();
    }, skip: _folder == null);
  }
}

// Runs against a real core. Skipped unless PITOCORE_LINK_FILE names a file holding a fresh pairing link,
// and something on the other side approves the pairing. It needs openssl on the path.
// ignore_for_file: avoid_print
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pitocore/core/api.dart';
import 'package:pitocore/core/live.dart';
import 'package:pitocore/core/pairing.dart';
import 'package:pitocore/core/terminal_link.dart';
import 'package:pitocore/core/tunnel.dart';

import 'fakes.dart';

/// Keys in a temporary folder, in place of the ones the system guards.
class OpensslDevice extends FakeDevice {
  final dir = Directory.systemTemp.createTempSync('pitocore-live');

  Future<List<int>> _run(List<String> arguments) async {
    final result = await Process.run('openssl', arguments, stdoutEncoding: null);
    if (result.exitCode != 0) throw StateError('${result.stderr}');
    return result.stdout as List<int>;
  }

  @override
  Future<String> createKey(String name, {required bool guarded}) async {
    await _run(['ecparam', '-name', 'prime256v1', '-genkey', '-noout', '-out', '${dir.path}/$name']);
    return base64.encode(await _run(['ec', '-in', '${dir.path}/$name', '-pubout', '-outform', 'DER']));
  }

  @override
  Future<String> sign(String name, String message, {String? reason}) async {
    final file = File('${dir.path}/message');
    await file.writeAsString(message);
    return base64.encode(await _run(['dgst', '-sha256', '-sign', '${dir.path}/$name', file.path]));
  }
}

Future<void> until(bool Function() ready, {int seconds = 10}) async {
  final end = DateTime.now().add(Duration(seconds: seconds));
  while (!ready()) {
    if (DateTime.now().isAfter(end)) throw TimeoutException('Nothing happened');
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}

void main() {
  final source = Platform.environment['PITOCORE_LINK_FILE'];
  test('the app and a real core agree', () async {
    final device = OpensslDevice();
    final pairing = Pairing(PairLink.parse(File(source!).readAsStringSync()), device);
    final code = await pairing.claim();
    expect(code, hasLength(6));
    final machine = (await pairing.approved())!;
    await pairing.close();
    final api = Api(machine, device);
    final alerts = <Alert>[];
    final live = Live(api, onAlert: alerts.add)..start();
    await until(() => live.machine != null || live.problem != null);
    expect(live.problem, isNull);
    expect(live.readings!.ram, greaterThan(0));
    print('machine ${live.machine!['os']}, services ${[for (final s in live.services) '${s['name']} ${s['state']}']}');

    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final history = await api.get('/machine/history', query: {'from': '${now - 86400}', 'to': '$now', 'points': '200'});
    expect(history['samples'], isNotEmpty);
    expect((await api.get('/machine/processes', query: {'by': 'ram'}))['processes'], isNotEmpty);
    expect((await api.get('/audit', query: {'limit': '50'}))['entries'], isNotEmpty);

    // Files: list, save, conflict, hidden, upload, download, move, trash.
    final home = ((await api.get('/files/places'))['places'] as List).first as String;
    expect(api.unlocked.value, true);
    final folder = '$home/ui-${DateTime.now().millisecondsSinceEpoch}';
    await api.call('POST', '/files/folder', body: {'path': home, 'name': folder.split('/').last});
    final local = File('${device.dir.path}/ghi chú.txt')..writeAsStringSync('một\nhai\n');
    var progress = 0.0;
    final sent = await api.upload(local, 'ghi chú.txt', {'path': folder}, progress: (p) => progress = p);
    expect(progress, 1);
    final path = sent['path'] as String;
    final opened = await api.get('/files/text', query: {'path': path});
    final saved = await api.call('PUT', '/files/text',
        query: {'path': path, 'version': opened['version'] as String}, body: 'một\nba\n') as Json;
    expect(saved['text'], 'một\nba\n');
    await expectLater(
        api.call('PUT', '/files/text', query: {'path': path, 'version': opened['version'] as String}, body: 'x'),
        throwsA(isA<ApiError>().having((e) => e.code, 'code', 'version_changed')));
    await expectLater(api.get('/files/text', query: {'path': '$home/.env'}),
        throwsA(isA<ApiError>().having((e) => e.code, 'code', 'sensitive')));
    await api.call('PATCH', '/files/item', body: {'path': path, 'name': 'b.txt', 'reveal': false});
    final back = File('${device.dir.path}/back');
    await api.download('$folder/b.txt', back);
    expect(back.readAsStringSync(), 'một\nba\n');
    expect((await api.get('/files/search', query: {'path': folder, 'q': 'b.t'}))['entries'], hasLength(1));
    await api.call('DELETE', '/files/item', query: {'path': folder});

    // Terminal: create, type Vietnamese, split, rename, scrollback, end.
    final session = await api.call('POST', '/terminal/sessions', body: {'name': 'ui-test', 'path': home}) as Json;
    final id = session['id'] as String;
    final link = TerminalLink(api, id);
    final screen = StringBuffer();
    link
      ..onText = screen.write
      ..resize(90, 25);
    await until(() => link.state.value == LinkState.open);
    await Future<void>.delayed(const Duration(seconds: 1));
    link.send('echo "Tiếng Việt $home" | tr a-z A-Z; echo done\r');
    await until(() => '$screen'.contains('TIếNG') || '$screen'.contains('TI\u1ebeNG'));
    await until(() => live.sessions.any((s) => s['id'] == id));
    final windows = '/terminal/sessions/${segment(id)}/windows';
    final window = ((await api.get(windows))['windows'] as List).first as Json;
    final panes = '$windows/${segment(window['id'] as String)}/panes';
    final pane = ((await api.get(panes))['panes'] as List).first as Json;
    await api.call('POST', '$panes/${segment(pane['id'] as String)}/split', body: {'path': home, 'direction': 'vertical'});
    expect((await api.get(panes))['panes'], hasLength(2));
    await api.call('POST', '$panes/${segment(pane['id'] as String)}/zoom');
    expect((await api.get('$panes/${segment(pane['id'] as String)}/scrollback'))['text'], contains('done'));
    final added = await api.call('POST', windows, body: {'name': 'log', 'path': home}) as Json;
    await api.call('POST', '$windows/${segment(added['id'] as String)}/select');
    final pasted = await api.upload(local, 'dán.txt', {'pane': pane['id'] as String});
    expect(pasted['pasted'], true);
    await api.lock();
    await until(() => link.state.value == LinkState.locked);
    await link.unlock();
    await until(() => link.state.value == LinkState.open);
    try {
      await api.call('DELETE', '/terminal/sessions/${segment(id)}');
    } on ApiError catch (error) {
      expect(error.code, 'confirm_name');
      await api.call('DELETE', '/terminal/sessions/${segment(id)}', body: {'confirm': 'ui-test'});
    }
    await until(() => link.state.value == LinkState.ended);
    link.close();

    expect((await api.get('/agents/installed')).keys, containsAll(['claude', 'codex']));
    await api.get('/agents/usage');
    await api.get('/agents/recent');

    final ports = ((await api.get('/ports'))['ports'] as List).cast<Json>();
    print('ports $ports');
    if (ports.any((p) => p['port'] == 8977)) {
      final tunnel = await Tunnel.open(api, 8977);
      final client = HttpClient();
      final reply = await (await client.getUrl(Uri.parse('${tunnel.url}README.md'))).close();
      expect(await utf8.decodeStream(reply), contains('Webshop'));
      client.close(force: true);
      await tunnel.close();
    }
    for (final s in live.services.where((s) => s['name'] == 'pito-uitest.service')) {
      await api.call('POST', '/services/${segment(s['id'] as String)}/restart', body: const {});
      expect((await api.get('/services/${segment(s['id'] as String)}/logs', query: {'lines': '20'}))['text'], isNotEmpty);
    }
    live.dispose();
    device.dir.deleteSync(recursive: true);
  }, skip: source == null ? 'PITOCORE_LINK_FILE is not set' : false, timeout: const Timeout(Duration(seconds: 90)));
}

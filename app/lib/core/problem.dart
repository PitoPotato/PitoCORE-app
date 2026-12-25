import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import 'api.dart';
import 'app_state.dart';
import 'app_updates.dart' show repository;
import 'i18n.dart';
import 'journal.dart';
import 'redact.dart';
import 'updates.dart' show appVersion;

const _channel = MethodChannel('pitocore/device');

class RunHistory {
  static bool unexpected = false;
  static String model = 'unknown', os = Platform.operatingSystemVersion;

  static String marker(String text) {
    final closed = text.contains('\nend=') && text.contains(' reason=');
    if (!closed) unexpected = true;
    return closed ? text.trim() : '${text.trim()} ended without a reason';
  }

  static Future<void> load(AppState app) async {
    try {
      if (Platform.isAndroid) {
        final data = await _channel.invokeMapMethod<String, dynamic>('exits');
        if (data == null) return;
        model = data['model'];
        os = data['os'];
        for (final row in data['entries']) {
          if (row['unexpected'] == true) unexpected = true;
          final at = DateTime.fromMillisecondsSinceEpoch(
            row['time'],
            isUtc: true,
          );
          Journal.add(
            'Android exit $at reason=${row['reason']} status=${row['status']} '
            'importance=${row['importance']} ${row['description'] ?? ''} ${row['trace'] ?? ''}',
          );
        }
      } else if (Platform.isWindows) {
        model = await _channel.invokeMethod<String>('model') ?? model;
        final runs = Directory('${app.folder}\\runs');
        if (!await runs.exists()) return;
        await for (final file in runs.list(followLinks: false)) {
          if (file is! File ||
              !RegExp(r'^run-\d+-\d+\.pito$')
                  .hasMatch(file.uri.pathSegments.last)) {
            continue;
          }
          try {
            if (await file.length() > 2048) continue;
            final text = await file.readAsString(encoding: latin1);
            if (!text.startsWith('PitoRun ')) continue;
            Journal.add(marker(text));
            await file.delete();
          } on FileSystemException {
            // A running instance holds its own marker exclusively.
          }
        }
      }
    } on Exception catch (error) {
      Journal.add('Exit history unavailable ${error.runtimeType}');
    }
  }
}

Iterable<String> identities(AppState state) sync* {
  for (final machine in state.machines) {
    yield machine.name;
    yield machine.id;
    yield machine.deviceId;
    yield machine.keyId;
    final host = Uri.tryParse(machine.url)?.host;
    if (host != null) {
      yield host;
      yield host.split('.').first;
    }
  }
}

String cleanReport(String text, AppState state) =>
    redact(text, identities: identities(state));

String environment(AppState app) =>
    'PitoCORE $appVersion · ${Platform.operatingSystem} ${RunHistory.os} · ${RunHistory.model}\n'
    'Language $language · motion ${app.prefs.motion} · tray ${app.prefs.tray} · background ${app.background}';

Future<String> machineReport(AppState state, Machine machine) async {
  final live = state.liveOf(machine);
  final core = live.core;
  final output = <String, dynamic>{
    'version': core?.version,
    'platform': core?.platform,
    'features': core?.features.join(', '),
    'connected': live.problem == null && live.seen != null,
  };
  if (core?.has('alert_events') == true) {
    try {
      final data = await live.api.get('/monitor', ask: false);
      output['monitor'] = {
        for (final key in ['started', 'last_sample', 'interval', 'problem'])
          key: data[key],
        'sources': [
          for (final source in data['sources'] ?? []) source['ok'] == true,
        ],
      };
    } on ApiError catch (error) {
      output['monitor'] = error.code;
    }
  }
  if (core?.has('diagnostics') == true && live.api.can('control')) {
    try {
      final data = await live.api.get('/diagnostics');
      for (final key in [
        'version',
        'python',
        'platform',
        'os',
        'uptime',
        'doctor',
        'warnings',
      ]) {
        output[key] = data[key];
      }
    } on ApiError catch (error) {
      output['diagnostics'] = error.code;
    }
  }
  return const JsonEncoder.withIndent('  ').convert(output);
}

String issueUrl(String words) {
  String url(String body) => Uri.parse('$repository/issues/new')
      .replace(
        queryParameters: {
          'title': 'PitoCORE $appVersion · ${Platform.operatingSystem}',
          'body':
              '$body\n\nPitoCORE $appVersion · ${Platform.operatingSystem}\nPaste the reviewed report here.',
        },
      )
      .toString();
  final runes = words.runes.take(5000).toList();
  var n = runes.length;
  while (true) {
    final link = url(String.fromCharCodes(runes.take(n)));
    if (link.length < 6000) return link;
    n = n * 3 ~/ 4;
  }
}

Future<bool> saveReport(String text) async =>
    await _channel.invokeMethod<bool>('saveReport', {'text': text}) ?? false;

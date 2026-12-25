import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'i18n.dart';
import 'widget_feed.dart';

/// What the app needs from Android or Windows. Tests replace it.
abstract class Device {
  /// Whether a person confirms each unlock. A phone asks. A PC relies on being signed in to Windows.
  bool get asks;

  Future<({String dir, String cache, String name})> info();

  /// Creates a P-256 key that never leaves the device and returns its public half, DER in base64.
  Future<String> createKey(String name, {required bool guarded});
  Future<String?> publicKey(String name);

  /// ECDSA-SHA256, DER in base64. With a [reason], a person must confirm with fingerprint or PIN. Android only.
  Future<String> sign(String name, String message, {String? reason});
  Future<void> deleteKey(String name);

  Future<List<String>> pickFiles();

  /// Moves a finished download from the cache to where the person looks for it.
  Future<void> publish(String path, String name);
  Future<void> open(String url);

  /// Whether Windows starts the app when the person signs in.
  Future<bool> startsWithSystem();
  Future<void> setStartWithSystem(bool on);

  /// With [on], closing the window leaves the app next to the clock.
  Future<void> setTray(bool on);

  /// Shows a notification unless the app is in front. Windows only.
  Future<void> notify(String title, String text, {String? machine, String? place});

  /// Brings the window back from next to the clock, and ends the app. Windows only.
  Future<void> show();
  Future<void> quit();
  Future<void> cancelQuit();

  /// Null when the person closes the scanner.
  Future<String?> scan();

  /// The pairing link that opened the app, and those that arrive later.
  Future<String?> firstLink();
  set onLink(void Function(String link) handler);

  /// A notification was pressed.
  set onAlerts(void Function() handler);

  /// The person chose to end the app from its icon next to the clock.
  set onQuit(void Function() handler);

  Future<bool> verifyRelease(Uint8List point, Uint8List data, Uint8List signature);
  Future<void> installAndroid(String path);
  Future<bool> backgroundEnabled();
  Future<void> setBackground(bool on);
  Future<void> batterySettings();
  Future<Map<String, dynamic>> notificationStatus();
  Future<void> notificationSettings(String setting);
  Future<void> syncNotifications(String machine, List<Map<String, Object?>> items);
  Future<void> notificationReady();
  set onRuntime(FutureOr<void> Function(Map<Object?, Object?> event) handler);
}

class NativeDevice implements Device {
  static const _channel = MethodChannel('pitocore/device');
  static final _android = Platform.isAndroid;

  @override
  bool get asks => _android;

  @override
  Future<({String dir, String cache, String name})> info() async {
    if (_android) {
      final info = (await _channel.invokeMapMethod<String, String>('info'))!;
      return (dir: info['dir']!, cache: info['cache']!, name: info['name']!);
    }
    return (
      dir: '${Platform.environment['APPDATA']}\\PitoCORE',
      cache: '${Directory.systemTemp.path}\\PitoCORE',
      name: Platform.localHostname,
    );
  }

  @override
  Future<String> createKey(String name, {required bool guarded}) async {
    final bytes = (await _channel.invokeMethod<Uint8List>('createKey', {'name': name, 'guarded': guarded}))!;
    return base64.encode(_android ? bytes : publicKeyDer(bytes));
  }

  @override
  Future<String?> publicKey(String name) async {
    final bytes = await _channel.invokeMethod<Uint8List>('publicKey', {'name': name});
    return bytes == null ? null : base64.encode(_android ? bytes : publicKeyDer(bytes));
  }

  @override
  Future<String> sign(String name, String message, {String? reason}) async {
    final bytes = (await _channel.invokeMethod<Uint8List>(
        'sign', {'name': name, 'data': utf8.encode(message), 'reason': ?reason}))!;
    return base64.encode(_android ? bytes : signatureDer(bytes));
  }

  @override
  Future<void> deleteKey(String name) => _channel.invokeMethod('deleteKey', {'name': name});

  @override
  Future<List<String>> pickFiles() async => await _channel.invokeListMethod<String>('pick') ?? const [];

  @override
  Future<void> publish(String path, String name) async {
    if (_android) return _channel.invokeMethod('publish', {'path': path, 'name': name});
    final folder = '${Platform.environment['USERPROFILE']}\\Downloads';
    final dot = name.lastIndexOf('.');
    final (stem, suffix) = dot > 0 ? (name.substring(0, dot), name.substring(dot)) : (name, '');
    var target = File('$folder\\$name');
    for (var number = 2; target.existsSync(); number++) {
      target = File('$folder\\$stem ($number)$suffix');
    }
    await File(path).copy(target.path);
    await File(path).delete();
  }

  @override
  Future<void> open(String url) async {
    if (_android) return _channel.invokeMethod('open', {'url': url});
    await Process.run('rundll32', ['url.dll,FileProtocolHandler', url]);
  }

  @override
  Future<bool> startsWithSystem() async => !_android && await _channel.invokeMethod<bool>('startup') == true;

  @override
  Future<void> setStartWithSystem(bool on) => _channel.invokeMethod('setStartup', {'on': on});

  @override
  Future<void> setTray(bool on) async {
    if (!_android) await _channel.invokeMethod('tray', {'on': on});
  }

  @override
  Future<void> notify(String title, String text, {String? machine, String? place}) async {
    _last = machine == null ? null : {'type': 'alerts', 'machine': machine, 'place': place};
    await _channel.invokeMethod('notify', {'title': title, 'text': text, 'machine': machine, 'place': place});
  }

  @override
  Future<void> show() => _channel.invokeMethod('show');

  @override
  Future<void> quit() => _channel.invokeMethod('quit');

  @override
  Future<void> cancelQuit() => _channel.invokeMethod('cancelQuit');

  Future<void> quitForUpdate() => _channel.invokeMethod('quit', {'update': true});

  @override
  Future<String?> scan() => _channel.invokeMethod<String>('scan');

  @override
  Future<String?> firstLink() async => _android ? _channel.invokeMethod<String>('link') : null;

  Future<void> setLanguage() => _channel.invokeMethod('setLanguage', <String, String>{
        if (_android) ...widgetWords(),
        'Approval requests': tr('Approval requests'),
        'Warnings and errors': tr('Warnings and errors'),
        'Events and reports': tr('Events and reports'),
        'Background connection': tr('Background connection'),
        'PitoCORE is connecting': tr('PitoCORE is connecting'),
        'Turn off': tr('Turn off'),
        'Deny': tr('Deny'),
        'Allow': tr('Allow'),
        'Confirm PitoCORE installation': tr('Confirm PitoCORE installation'),
        'Play Protect blocked the installation. Try updating again and allow it when prompted.': tr('Play Protect blocked the installation. Try updating again and allow it when prompted.'),
        'Android couldn\'t install the PitoCORE update.': tr('Android couldn\'t install the PitoCORE update.'),
        'Open PitoCORE': tr('Open PitoCORE'),
        'Exit': tr('Exit'),
      });

  final _handlers = <String, FutureOr<void> Function(Object? argument)>{};

  void _on(String method, FutureOr<void> Function(Object? argument) handler) {
    _handlers[method] = handler;
    _channel.setMethodCallHandler((call) async {
      await _handlers[call.method]?.call(call.arguments);
      return null;
    });
  }

  @override
  set onLink(void Function(String link) handler) => _on('link', (link) => handler(link! as String));

  @override
  set onAlerts(void Function() handler) => _on('alerts', (_) async {
    final last = _last;
    if (last == null) {
      handler();
    } else {
      await _handlers['runtime']?.call(last);
    }
  });

  @override
  set onQuit(void Function() handler) => _on('quit', (_) => handler());

  @override
  Future<bool> verifyRelease(Uint8List point, Uint8List data, Uint8List signature) async =>
      await _channel.invokeMethod<bool>('verifyRelease', {
        'key': _android ? publicKeyDer(point) : point,
        'data': data,
        'signature': _android ? signatureDer(signature) : signature,
      }) == true;

  @override
  Future<void> installAndroid(String path) => _channel.invokeMethod('installAndroid', {'path': path});

  @override
  Future<bool> backgroundEnabled() async => _android && await _channel.invokeMethod<bool>('backgroundEnabled') == true;

  @override
  Future<void> setBackground(bool on) => _channel.invokeMethod('setBackground', {'on': on});

  @override
  Future<void> batterySettings() => _channel.invokeMethod('batterySettings');

  @override
  Future<Map<String, dynamic>> notificationStatus() async =>
      await _channel.invokeMapMethod<String, dynamic>('notificationStatus') ?? {};

  @override
  Future<void> notificationSettings(String setting) => _channel.invokeMethod('notificationSettings', setting);

  final _requests = <String, Set<String>>{};
  Map<String, Object?>? _last;

  @override
  Future<void> syncNotifications(String machine, List<Map<String, Object?>> items) async {
    if (_android) return _channel.invokeMethod('syncNotifications', {'machine': machine, 'items': items});
    final previous = _requests[machine] ?? {};
    _requests[machine] = {for (final item in items) if (item['request'] case final String id) id};
    if (_last?['machine'] == machine && _last?['id'] != null && !items.any((item) => item['id'] == _last?['id'])) {
      _last = null;
      await _channel.invokeMethod('cancelNotification');
    }
    for (final item in items) {
      if (item['keep'] == true || previous.contains(item['request'])) continue;
      await notify(item['title'] as String, item['text'] as String,
          machine: machine, place: item['place'] as String? ?? 'ai');
      if (item['once'] != true) _last?['id'] = item['id'];
    }
  }

  @override
  Future<void> notificationReady() async {
    if (_android) await _channel.invokeMethod('notificationReady');
  }

  @override
  set onRuntime(FutureOr<void> Function(Map<Object?, Object?> event) handler) =>
      _on('runtime', (event) => handler(event as Map<Object?, Object?>));

  Future<bool> windowVisible() async => await _channel.invokeMethod<bool>('windowVisible') ?? true;
}

/// Windows gives the bare point (x, y). The core expects a SubjectPublicKeyInfo.
Uint8List publicKeyDer(List<int> point) {
  if (point.length != 64) throw ArgumentError('Expected a P-256 point');
  return Uint8List.fromList([
    0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01, //
    0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00, 0x04,
    ...point,
  ]);
}

/// Windows gives r and s side by side. The core expects a DER sequence of two integers.
Uint8List signatureDer(List<int> raw) {
  if (raw.length != 64) throw ArgumentError('Expected a P-256 signature');
  List<int> integer(List<int> bytes) {
    var start = 0;
    while (start < bytes.length - 1 && bytes[start] == 0) {
      start++;
    }
    final body = [if (bytes[start] >= 0x80) 0, ...bytes.sublist(start)];
    return [0x02, body.length, ...body];
  }

  final body = [...integer(raw.sublist(0, 32)), ...integer(raw.sublist(32))];
  return Uint8List.fromList([0x30, body.length, ...body]);
}

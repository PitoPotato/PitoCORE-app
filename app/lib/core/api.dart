import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;

import 'device.dart';
import 'i18n.dart';

typedef Json = Map<String, dynamic>;

class ApiError implements Exception {
  const ApiError(this.code, [this.message = '', this.status = 0]);

  final String code;
  final String message;
  final int status;

  @override
  String toString() => switch (code) {
      'offline' => tr('Couldn\'t connect. Check Tailscale and the server.'),
      'signed_out' => tr('Your session expired. Try again.'),
      'sign_in_failed' => tr('The server rejected the sign-in. Try again.'),
      'device_removed' => tr('This device was removed from the machine.'),
      'group_waiting' => tr('Waiting for the machine to grant this device access.'),
      'join_changed' => tr('Couldn\'t verify the pairing data.'),
      'group_unavailable' => tr('No machine is ready. Check the connection, terminal permissions and core version.'),
      'group_size' => tr('The list of devices or machines is too long.'),
      'mailbox_full' => tr('Too many codes are open. Try again later.'),
      'mailbox_claimed' => tr('Someone already used this code. Create a new one.'),
      'join_expired' => tr('The code expired. Create a new one.'),
      'join_tailnet' => tr('Couldn\'t find the machine through Tailscale.'),
      'not_permitted' => tr('This device wasn\'t granted that permission during pairing.'),
      'locked' => tr('Unlock with your fingerprint or PIN.'),
      'cancelled' => tr('Unlock canceled.'),
      'no_lock' => tr('Turn on screen lock and try again.'),
      'key_missing' => tr('This device\'s key is gone. Pair again.'),
      'key_failed' => tr('This device couldn\'t use the app\'s key.'),
      'identity_required' => tr('This Tailscale account isn\'t allowed.'),
      'pairing_closed' => tr('The pairing code expired or was used. Create a new one on the server.'),
      'wrong_machine' => tr('This address doesn\'t match the machine in the pairing code.'),
      'bad_link' => tr('This isn\'t a PitoCORE pairing code.'),
      'join_outside' => tr('This app already has paired machines. If this is your code, open Pair a new machine and scan or paste it.'),
      'read_only' => tr('The server settings make this service read-only.'),
      'confirm_name' => tr('Type the exact name to confirm.'),
      'busy' => tr('The server is busy. Try again in a moment.'),
      'changed' => tr('This item just changed. Reload it.'),
      'version_changed' => tr('The file was edited elsewhere. Reopen it before saving.'),
      'exists' => tr('This name is already in use.'),
      'running' => tr('Stop the container first.'),
      'compose_member' => tr('This container belongs to a Compose project.'),
      'not_compose' => tr('Update the container the way it was deployed or check the Compose files.'),
      'replicas' => tr('Update this service\'s replicas through Compose.'),
      'backup_recommended' => tr('The database hasn\'t been backed up in 24 hours. Back it up first.'),
      'update_pending' => tr('The server is checking an interrupted update.'),
      'restic_unavailable' => tr('The server needs restic 0.17 or later.'),
      'restic_failed' => tr('restic didn\'t complete the operation.'),
      'backup_timeout' => tr('The backup timed out.'),
      'partial_backup' => tr('Only some of the data was backed up.'),
      'backup_waiting' => tr('Waiting for the PC to turn on.'),
      'backup_store_identity' => tr('Couldn\'t verify the identity of the backup storage PC.'),
      'backup_store_access' => tr('The backup storage PC refused the connection.'),
      'backup_store_full' => tr('The backup storage PC is out of space.'),
      'backup_store_path' => tr('Couldn\'t open the backup storage folder.'),
      'backup_store_cleanup' => tr('Couldn\'t create the repository. Open Backup storage on the PC to revoke the access just granted.'),
      'repository_overlap' => tr('Choose a repository outside all folders being backed up.'),
      'repository_not_empty' => tr('Choose an empty folder for the new repository.'),
      'repository_unconfirmed' => tr('Confirm the repository password first.'),
      'repository_unavailable' => tr('Couldn\'t open the repository. Check the address, connection and password.'),
      'password_unavailable' => tr('Couldn\'t read the repository password on the server.'),
      'confirm_password' => tr('Type the last four characters of the password.'),
      'no_space' => tr('There isn\'t enough space to restore.'),
      'not_running' => tr('This schedule has no running job.'),
      'in_use' => tr('A container is still using this item.'),
      'not_found' => tr('This item can no longer be found.'),
      'method_not_allowed' => tr('The server\'s core doesn\'t have this feature yet.'),
      'outside' => tr('This item is outside the folders the app can access.'),
      'denied' => tr('The server won\'t let you open this item.'),
      'sensitive' => tr('This item may contain a password or key.'),
      'not_text' => tr('This isn\'t a text file.'),
      'too_large' => tr('The file exceeds the size limit.'),
      'docker_failed' => tr('Couldn\'t read from Docker.'),
      'systemd_failed' => tr('Couldn\'t read systemd services.'),
      'logs_failed' => tr('Couldn\'t read the logs.'),
      'action_failed' => tr('The action failed. Check the service logs.'),
      'tmux_failed' => tr('tmux reported an error on the server.'),
      'last_window' => tr('This is the last window. End the whole session.'),
      'unavailable' => tr('The server doesn\'t have the program needed for this action.'),
      'unsupported' => tr('This machine doesn\'t support the action.'),
      'terminal_limit' => tr('This machine already has 16 open terminal sessions.'),
      'wake_rate' => tr('Wait 10 seconds before trying to wake the machine again.'),
      'wake_unavailable' => tr('The sending machine has no suitable local network.'),
      'request_closed' => tr('This request is no longer waiting for a response.'),
      'truncated' => tr('The request is too long. Open it and respond in the terminal.'),
      'unknown_input' => tr('The request is missing information. Respond in the terminal.'),
      'listener_required' => tr('Reconnecting to the server. Try again in a moment.'),
      'already_running' => tr('This conversation is already running.'),
      'port_unavailable' => tr('This port is no longer open.'),
      'scan_failed' => tr('Couldn\'t open the scanner. Paste the pairing link or scan it with your phone\'s camera app.'),
      'scan_download' => tr('Your phone couldn\'t download Google\'s scanner. Paste the pairing link or scan it with your camera app.'),
      'release_changed' => tr('The release just changed. Reload it.'),
      'update_running' => tr('The machine is updating PitoCORE.'),
      'jobs_running' => tr('Wait for the machine\'s running jobs to finish, then try the update again.'),
      'update_recovery_needed' => tr('Fix the previous update error on the machine, then try again.'),
      'update_unsupported' => tr('This machine needs a manual update.'),
      'updater_unavailable' => tr('Couldn\'t start the updater on the machine.'),
      'update_stage_failed' => tr('The machine couldn\'t prepare the update file.'),
      'update_timeout' => tr('The machine is taking too long. Check it again later.'),
      'app_unsaved' => tr('PitoCORE on that PC didn\'t close. It may have unsaved work.'),
      'app_download' => tr('The machine couldn\'t download the app update.'),
      'app_signature' => tr('Couldn\'t verify the update signature.'),
      'app_archive' => tr('Couldn\'t open the Windows update package.'),
      'app_files' => tr('The machine couldn\'t replace the app files. The previous version was kept.'),
      'app_start' => tr('The new app didn\'t start. The previous version was restored.'),
      'app_busy' => tr('The app on that PC is already updating or didn\'t finish an earlier update.'),
      'app_denied' => tr('This device needs control and terminal permissions.'),
      'core_failed' => tr('The core update failed, so the app was not updated.'),
      'interrupted' => tr('The updater was interrupted.'),
      'install_permission' => tr('Allow PitoCORE to install apps, then try again.'),
      'notification_permission' => tr('Allow PitoCORE to send notifications.'),
      'install_failed' => tr('Android couldn\'t install the update.'),
      _ => switch (message) {
        'The file size doesn\'t match.' => tr('The file size doesn\'t match.'),
        'The update source redirected to an insecure address.' => tr('The update source redirected to an insecure address.'),
        'The update information is too large.' => tr('The update information is too large.'),
        'Couldn\'t verify the update signature.' => tr('Couldn\'t verify the update signature.'),
        'The update information is invalid.' => tr('The update information is invalid.'),
        'Couldn\'t change the permissions of this device.' => tr('Couldn\'t change the permissions of this device.'),
        'Couldn\'t read the core installation details on this PC.' => tr('Couldn\'t read the core installation details on this PC.'),
        'The core on this PC has no startup task. Reinstall the core.' => tr('The core on this PC has no startup task. Reinstall the core.'),
        'Windows couldn\'t start the core.' => tr('Windows couldn\'t start the core.'),
        'Couldn\'t install the core. Any running version was kept.' => tr('Couldn\'t install the core. Any running version was kept.'),
        'The file size is invalid.' => tr('The file size is invalid.'),
        'The downloaded version must be newer than the installed one.' => tr('The downloaded version must be newer than the installed one.'),
        'The file size or name doesn\'t match.' => tr('The file size or name doesn\'t match.'),
        'The download doesn\'t match the signed release.' => tr('The download doesn\'t match the signed release.'),
        'The signed update information is missing.' => tr('The signed update information is missing.'),
        'Check the previous version\'s folder before updating again.' => tr('Check the previous version\'s folder before updating again.'),
        'Couldn\'t open the Windows update package.' => tr('Couldn\'t open the Windows update package.'),
        'Save your work before updating.' => tr('Save your work before updating.'),
        'Couldn\'t start the Windows updater.' => tr('Couldn\'t start the Windows updater.'),
        'Couldn\'t write to the PitoCORE installation folder.' => tr('Couldn\'t write to the PitoCORE installation folder.'),
        '' => tr('An error occurred ({code}).', {'code': code}),
        _ => tr('Error: {message}', {'message': message}),
      },
    };
}

/// A paired server. The two private keys stay in the device under names built from [keyId].
class Machine {
  Machine({required this.id, required this.url, required this.deviceId, required this.keyId, required this.name,
    this.color, this.share = true, this.awaiting = false});

  factory Machine.fromJson(Json json) => Machine(
      id: json['id'] as String,
      url: json['url'] as String,
      deviceId: json['device_id'] as String,
      keyId: json['key_id'] as String,
      name: json['name'] as String,
      color: json['color'] as String?,
      share: json['share'] != false,
      awaiting: json['awaiting'] == true)
    ..rememberNetwork(json['network'])
    ..wakeRelay = json['wake_relay'] as String?;

  final String id;
  final String url;
  final String deviceId;
  String keyId;
  String name;
  final bool share;
  bool awaiting;

  /// The colour the person gave it.
  String? color;
  String? wakeRelay;
  List<Json> network = const [];

  bool rememberNetwork(Object? value) {
    if (value is! List) return false;
    final pattern = RegExp(r'^[0-9a-f]{2}(?::[0-9a-f]{2}){5}$', caseSensitive: false);
    final adapters = [
      for (final row in value.take(128))
        if (row case {'name': final String name, 'mac': final String mac, 'wired': final bool wired, 'up': final bool up})
          if (pattern.hasMatch(mac)) <String, dynamic>{'name': name, 'mac': mac.toLowerCase(), 'wired': wired, 'up': up},
    ];
    if (jsonEncode(network) == jsonEncode(adapters)) return false;
    network = adapters;
    return true;
  }

  String get sessionKey => '$keyId.session';
  String get unlockKey => '$keyId.unlock';

  Json toJson() => {
        'id': id, 'url': url, 'device_id': deviceId, 'key_id': keyId, 'name': name, 'color': ?color,
        if (network.isNotEmpty) 'network': network, 'wake_relay': ?wakeRelay,
        if (!share) 'share': false, if (awaiting) 'awaiting': true,
      };
}

/// HTTPS, or plain HTTP to this very device, which is only useful for development.
bool safeOrigin(Uri uri) =>
    uri.host.isNotEmpty &&
    uri.userInfo.isEmpty &&
    (uri.scheme == 'https' || uri.scheme == 'http' && (uri.host == '127.0.0.1' || uri.host == 'localhost'));

String segment(Object value) => Uri.encodeComponent('$value');

HttpClient newClient() => HttpClient()
  ..connectionTimeout = const Duration(seconds: 8)
  ..autoUncompress = false;

/// Writes a reply of exactly [size] bytes to [target].
Future<void> saveBody(HttpClientResponse response, File target, int size, {void Function(double)? progress}) async {
  if (response.contentLength != size) {
    unawaited(response.listen(null).cancel());
    throw const ApiError('update_size', 'The file size doesn\'t match.');
  }
  final output = target.openWrite();
  var got = 0;
  try {
    await output.addStream(response.timeout(const Duration(seconds: 30)).map((chunk) {
      got += chunk.length;
      if (got > size) throw const ApiError('update_size', 'The file size doesn\'t match.');
      progress?.call(got / size);
      return chunk;
    }));
  } finally {
    await output.close();
  }
  if (got != size) throw const ApiError('update_size', 'The file size doesn\'t match.');
}

/// Turns transport failures into one [ApiError], whatever the platform calls them.
Future<T> reach<T>(Future<T> Function() work) async {
  try {
    return await work();
  } on SocketException {
    throw const ApiError('offline');
  } on HandshakeException {
    throw const ApiError('offline');
  } on HttpException {
    throw const ApiError('offline');
  } on TimeoutException {
    throw const ApiError('offline');
  } on PlatformException catch (error) {
    throw ApiError(error.code, error.message ?? '');
  }
}

Future<dynamic> sendJson(HttpClient client, String method, Uri uri,
    {Object? body, Map<String, String> headers = const {}, Duration timeout = const Duration(seconds: 75)}) async {
  final request = await client.openUrl(method, uri);
  request.followRedirects = false;
  headers.forEach(request.headers.set);
  if (body != null) {
    final bytes = body is String ? utf8.encode(body) : utf8.encode(jsonEncode(body));
    request.headers.contentType = body is String ? ContentType('text', 'plain', charset: 'utf-8') : ContentType.json;
    request.contentLength = bytes.length;
    request.add(bytes);
  } else {
    // Without this an empty POST goes out in chunks, which the core takes for a body.
    request.contentLength = 0;
  }
  final response = await request.close().timeout(timeout);
  if (response.statusCode == 200 && RegExp(r'/alerts/[0-9]+/context$').hasMatch(uri.path)) {
    return utf8.decodeStream(response).timeout(const Duration(seconds: 60));
  }
  return readJson(response);
}

Future<dynamic> readJson(HttpClientResponse response) async {
  final text = await utf8.decodeStream(response).timeout(const Duration(seconds: 60));
  Object? data;
  try {
    data = text.isEmpty ? null : jsonDecode(text);
  } on FormatException {
    data = null;
  }
  if (response.statusCode >= 200 && response.statusCode < 300) return data;
  if (data case {'error': {'code': final String code, 'message': final String message}}) {
    throw ApiError(code, message, response.statusCode);
  }
  // Tailscale Serve answers 502 while the core is stopped.
  throw ApiError(response.statusCode >= 502 ? 'offline' : 'http_${response.statusCode}', '', response.statusCode);
}

/// One signed-in connection to a server. Signs in by itself and asks the person to unlock when the server wants it.
class Api {
  Api(this.machine, this.device, {HttpClient? client}) : _client = client ?? newClient();

  final Machine machine;
  final Device device;
  final HttpClient _client;

  /// Null until the first sign-in.
  final permissions = ValueNotifier<Set<String>?>(null);
  final unlocked = ValueNotifier(false);

  String? _token;
  Future<void>? _signingIn, _unlocking;
  bool _removed = false;

  bool can(String permission) => permissions.value?.contains(permission) ?? false;

  Uri uri(String path, [Map<String, String>? query]) =>
      Uri.parse('${machine.url}/api/v1$path').replace(queryParameters: query);

  Map<String, String> get _auth => {'Authorization': 'Bearer $_token'};

  Future<String> _nonce() async =>
      (await sendJson(_client, 'POST', uri('/auth/challenge')) as Json)['nonce'] as String;

  Future<void> signedIn() async {
    if (_removed) throw const ApiError('device_removed');
    if (_token == null) await signIn();
  }

  Future<void> signIn() => _signingIn ??= _signIn().whenComplete(() => _signingIn = null);

  Future<void> _signIn() => reach(() async {
        if (_removed) throw const ApiError('device_removed');
        _token = null;
        unlocked.value = false;
        final nonce = await _nonce();
        final signature =
            await device.sign(machine.sessionKey, 'pitocore/v1/session/${machine.id}/$nonce');
        final data = await sendJson(_client, 'POST', uri('/auth/session'),
            body: {'device_id': machine.deviceId, 'nonce': nonce, 'signature': signature}) as Json;
        if (_removed) throw const ApiError('device_removed');
        _token = data['token'] as String;
        unlocked.value = false;
        permissions.value = {...(data['permissions'] as List).cast<String>()};
        if (!device.asks) await _prove();
      });

  Future<void> _prove({bool ask = true}) async {
    final nonce = await _nonce();
    final signature = await device.sign(machine.unlockKey, 'pitocore/v1/unlock/${machine.id}/$nonce',
        reason: ask && device.asks ? tr('Unlock {name}', {'name': machine.name}) : null);
    await sendJson(_client, 'POST', uri('/auth/unlock'), body: {'nonce': nonce, 'signature': signature}, headers: _auth);
    unlocked.value = true;
  }

  /// Asks for the fingerprint or PIN once, however many callers are waiting for it.
  Future<void> unlock() => _unlocking ??= _unlock().whenComplete(() => _unlocking = null);

  /// Reuse the brief Keystore authorization from an explicit group approval.
  Future<void> reuseUnlock() async {
    await signedIn();
    await reach(() => _prove(ask: false));
  }

  Future<void> useKeys(String alias) async {
    try {
      await _signingIn;
    } on ApiError {
      // An in-flight sign-in may already have tried the old keys.
    }
    _token = null;
    unlocked.value = false;
    machine.keyId = alias;
  }

  void removed() {
    _removed = true;
    _token = null;
    permissions.value = const {};
    unlocked.value = false;
  }

  void allowSignIn() => _removed = false;

  Future<void> _unlock() async {
    for (var attempt = 0;; attempt++) {
      if (_token == null) await signIn();
      try {
        await reach(_prove);
        return;
      } on ApiError catch (error) {
        if (error.code != 'signed_out' || attempt > 0) rethrow;
        _token = null;
      }
    }
  }

  Future<void> lock() async {
    if (_token == null) return;
    try {
      await reach(() => sendJson(_client, 'POST', uri('/auth/lock'), headers: _auth));
    } finally {
      unlocked.value = false;
    }
  }

  /// Runs [work] signed in. A locked session is unlocked and tried once more, but a person is only asked with [ask].
  Future<T> guarded<T>(Future<T> Function(Map<String, String> headers) work, {bool ask = true}) async {
    var signed = false, opened = false;
    while (true) {
      await signedIn();
      final used = _token;
      try {
        return await reach(() => work(_auth));
      } on ApiError catch (error) {
        if (error.code == 'signed_out' && !signed) {
          signed = true;
          if (_token == used) _token = null;
        } else if (error.code == 'locked') {
          unlocked.value = false;
          if (!ask && device.asks || opened) rethrow;
          opened = true;
          await unlock();
        } else {
          rethrow;
        }
      }
    }
  }

  Future<dynamic> call(String method, String path, {Map<String, String>? query, Object? body, bool ask = true}) {
    final group = path == '/group' || path.startsWith('/join/') || path.startsWith('/devices/');
    return guarded((headers) => sendJson(_client, method, uri(path, query), body: body, headers: headers,
        timeout: Duration(seconds: group ? 10 : 75)), ask: ask);
  }

  Future<Json> get(String path, {Map<String, String>? query, bool ask = true}) async =>
      await call('GET', path, query: query, ask: ask) as Json;

  Future<WebSocket> socket(String path, {Map<String, String>? query, bool ask = true}) => guarded((headers) async {
        final http = uri(path, query);
        final target = http.replace(scheme: http.scheme == 'https' ? 'wss' : 'ws');
        try {
          return await WebSocket.connect('$target',
                  headers: headers, compression: CompressionOptions.compressionOff, customClient: _client)
              .timeout(const Duration(seconds: 15));
        } on WebSocketException catch (error) {
          throw switch (error.httpStatusCode) {
            401 => const ApiError('signed_out', '', 401),
            403 => const ApiError('locked', '', 403),
            404 => const ApiError('not_found', '', 404),
            _ => const ApiError('offline'),
          };
        }
      }, ask: ask);

  /// Sends a file from disk without holding it in memory.
  Future<Json> upload(File file, String name, Map<String, String> place, {void Function(double)? progress}) =>
      guarded((headers) async {
        final size = await file.length();
        final request = await _client.openUrl('PUT', uri('/files/content', {...place, 'name': name}));
        headers.forEach(request.headers.set);
        request.contentLength = size;
        var sent = 0;
        await request.addStream(file.openRead().map((chunk) {
          sent += chunk.length;
          progress?.call(size == 0 ? 1 : sent / size);
          return chunk;
        }));
        return await readJson(await request.close()) as Json;
      });

  Future<void> download(String path, File target, {bool reveal = false, void Function(double)? progress}) =>
      guarded((headers) async {
        final request =
            await _client.openUrl('GET', uri('/files/content', {'path': path, if (reveal) 'reveal': 'true'}));
        headers.forEach(request.headers.set);
        final response = await request.close();
        if (response.statusCode != 200) {
          await readJson(response);
          throw const ApiError('offline');
        }
        await target.parent.create(recursive: true);
        final output = target.openWrite();
        var got = 0;
        try {
          await output.addStream(response.map((chunk) {
            got += chunk.length;
            if (response.contentLength > 0) progress?.call(got / response.contentLength);
            return chunk;
          }));
        } finally {
          await output.close();
        }
        if (got != response.contentLength) {
          await target.delete();
          throw const ApiError('offline');
        }
      });

  Future<void> downloadUpdate(String platform, String version, File target, int size,
          {void Function(double)? progress}) =>
      guarded((headers) async {
        final request = await _client.openUrl('GET', uri('/updates/app/$platform', {'version': version}));
        request.followRedirects = false;
        headers.forEach(request.headers.set);
        final response = await request.close().timeout(const Duration(seconds: 30));
        if (response.statusCode != 200) {
          await readJson(response);
          throw const ApiError('offline');
        }
        await saveBody(response, target, size, progress: progress);
      }, ask: false);

  void close() {
    _client.close(force: true);
    permissions.dispose();
    unlocked.dispose();
  }
}

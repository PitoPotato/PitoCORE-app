import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'api.dart';
import 'app_state.dart';
import 'device.dart';
import 'updates.dart';
import 'i18n.dart';

const repository = 'https://github.com/PitoPotato/PitoCORE-app';
const publicSource = String.fromEnvironment(
  'PITOCORE_UPDATE_SOURCE',
  defaultValue: '$repository/releases',
);

/// The address of a source, or null when it is not one. Only a build for a test takes plain HTTP, from this device.
Uri? sourceUri(String text) {
  final uri = Uri.tryParse(text.trim());
  if (uri == null || uri.host.isEmpty || uri.userInfo.isNotEmpty || uri.hasQuery || uri.hasFragment) return null;
  final local = const bool.hasEnvironment('PITOCORE_UPDATE_SOURCE') && uri.host == '127.0.0.1';
  if (uri.scheme != 'https' && !(local && uri.scheme == 'http')) return null;
  return uri.replace(path: uri.path.replaceFirst(RegExp(r'/+$'), ''));
}

/// Releases at a public address, laid out as GitHub Releases does. Nothing about this device is sent.
class PublicSource {
  PublicSource(this.base, this.device, {this.key = releaseKey, this.allowed = _secure});

  final Uri base;
  final Device device;
  final String key;

  /// Which addresses may be opened. Tests allow a local server.
  final bool Function(Uri uri, Uri base) allowed;

  static bool _secure(Uri uri, Uri base) => uri.scheme == 'https' || uri.origin == base.origin;

  Future<T> _open<T>(String path, Future<T> Function(HttpClientResponse reply) read) => reach(() async {
        final client = HttpClient()
          ..connectionTimeout = const Duration(seconds: 15)
          ..userAgent = 'PitoCORE';
        try {
          var uri = base.replace(path: '${base.path}/$path');
          for (var hop = 0; hop < 6; hop++) {
            if (!allowed(uri, base)) break;
            final request = await client.getUrl(uri)
              ..followRedirects = false;
            final reply = await request.close().timeout(const Duration(seconds: 30));
            final next = reply.headers.value(HttpHeaders.locationHeader);
            if (reply.statusCode < 300 || reply.statusCode >= 400 || next == null) return await read(reply);
            uri = uri.resolve(next);
          }
          throw const ApiError('update_source', 'The update source redirected to an insecure address.');
        } finally {
          client.close(force: true);
        }
      });

  Future<Uint8List?> _small(String name, int limit) => _open('latest/download/$name', (reply) async {
        if (reply.statusCode == 404) return null;
        if (reply.statusCode != 200) throw const ApiError('offline');
        final bytes = BytesBuilder(copy: false);
        await for (final chunk in reply.timeout(const Duration(seconds: 30))) {
          bytes.add(chunk);
          if (bytes.length > limit) throw const ApiError('update_size', 'The update information is too large.');
        }
        return bytes.takeBytes();
      });

  /// The newest release this device can install, or null when none is published.
  Future<AppRelease?> latest({String? platform}) async {
    final manifest = await _small('release.json', 16 * 1024);
    final signature = manifest == null ? null : await _small('release.sig', 64);
    if (manifest == null || signature == null) return null;
    final point = base64.decode(key);
    if (point.length != 64 || signature.length != 64 || !await device.verifyRelease(point, manifest, signature)) {
      throw const ApiError('update_signature', 'Couldn\'t verify the update signature.');
    }
    final kind = platform ?? appPlatform;
    if (jsonDecode(utf8.decode(manifest))
        case {'version': final String version, 'notes': final String notes, 'files': final Json files}) {
      if (files[kind] case {'size': final int size, 'sha256': final String digest}) {
        return AppRelease(kind, {'version': version, 'notes': notes, 'size': size, 'sha256': digest},
            base64.encode(manifest), base64.encode(signature));
      }
    }
    return null;
  }

  Future<void> download(String platform, String version, File target, int size, {void Function(double)? progress}) =>
      _open('download/v$version/${releaseFiles[platform]}',
          (reply) => reply.statusCode == 200 ? saveBody(reply, target, size, progress: progress) : throw const ApiError('offline'));
}

/// Finds a newer app at the public source or on a paired machine, says so once, and installs it.
class AppUpdates {
  AppUpdates(this._state);

  static const _every = Duration(hours: 6);

  final AppState _state;
  AppRelease? _public;
  Timer? _first, _timer;
  bool checking = false;
  DateTime? checked;
  ApiError? problem;

  /// From 0 to 1 while a release is on its way.
  double? progress;

  /// Shows the offer on top of the current page.
  void Function(AppRelease release)? onOffer;

  PublicSource? get _source {
    final base = sourceUri(_state.prefs.updateSource);
    return base == null || releaseKey.isEmpty ? null : PublicSource(base, _state.device);
  }

  /// The newest release that is newer than this app, with the way to fetch it. A paired machine wins a tie.
  (AppRelease, Fetch)? get _best {
    (AppRelease, Fetch)? best;
    for (final live in _state.known) {
      final release = AppRelease.from(live.updates ?? const {});
      if (release != null && newer(release.version, best?.$1.version ?? appVersion)) best = (release, live.api.downloadUpdate);
    }
    final public = _public, source = _source;
    if (public != null && source != null && newer(public.version, best?.$1.version ?? appVersion)) best = (public, source.download);
    return best;
  }

  AppRelease? get available => _best?.$1;

  void start() {
    _timer ??= Timer.periodic(const Duration(minutes: 15), (_) => _due());
    _first ??= Timer(const Duration(seconds: 5), _due);
  }

  void stop() {
    _first?.cancel();
    _timer?.cancel();
    _first = _timer = null;
  }

  void _due() {
    if (_timer == null) return;
    final last = checked;
    if (last == null || DateTime.now().difference(last) >= _every) unawaited(check());
  }

  Future<void> check() async {
    final source = _source;
    if (checking || source == null) return;
    checking = true;
    _state.refreshed();
    try {
      final found = await source.latest();
      // The person may have changed the source meanwhile.
      if (_source?.base == source.base) _public = found;
      problem = null;
    } on ApiError catch (error) {
      problem = error;
    } on Exception {
      problem = const ApiError('update_signature', 'The update information is invalid.');
    } finally {
      checking = false;
      checked = DateTime.now();
      _state.refreshed();
    }
  }

  /// Forgets what another source said.
  void sourceChanged() {
    _public = null;
    problem = null;
    checked = null;
  }

  /// Called after every change of the state. Each version is announced once.
  void announce() {
    final release = available, offer = onOffer;
    if (release == null || offer == null || progress != null || _state.prefs.offered == release.version) return;
    _state.setPrefs((prefs) => prefs.offered = release.version);
    offer(release);
    if (!_state.prefs.notify) return;
    unawaited(_state.device.notify(tr('PitoCORE {version} is available', {'version': release.version}), tr('Open the app and select Update now.')).catchError((_) {}));
  }

  Future<void> install() async {
    final found = _best;
    if (found == null || progress != null) return;
    _progress(0);
    try {
      await found.$1.download(found.$2, _state.device, _state.cache, (file) async {
        if (Platform.isAndroid) {
          await reach(() => _state.device.installAndroid(file.path));
        } else {
          await installWindows(file, _state.mayInstall ?? () async => false);
        }
      }, progress: _progress);
      if (Platform.isWindows) {
        final device = _state.device;
        await (device is NativeDevice ? device.quitForUpdate() : device.quit());
      }
    } finally {
      _progress(null);
    }
  }

  void _progress(double? value) {
    final before = progress;
    progress = value;
    if (before == null || value == null || (before * 100).round() != (value * 100).round()) _state.refreshed();
  }
}

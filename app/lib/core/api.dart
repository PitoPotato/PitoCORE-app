import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;

import 'device.dart';

typedef Json = Map<String, dynamic>;

class ApiError implements Exception {
  const ApiError(this.code, [this.message = '', this.status = 0]);

  final String code;
  final String message;
  final int status;

  static const _text = {
    'offline': 'Không kết nối được. Kiểm tra Tailscale và máy chủ.',
    'signed_out': 'Phiên đăng nhập đã hết. Hãy thử lại.',
    'sign_in_failed': 'Máy chủ không nhận thiết bị này nữa. Hãy ghép lại.',
    'not_permitted': 'Thiết bị này chưa được cấp quyền đó khi ghép.',
    'locked': 'Cần mở khóa bằng vân tay hoặc mã PIN.',
    'cancelled': 'Chưa mở khóa.',
    'no_lock': 'Hãy bật khóa màn hình rồi thử lại.',
    'key_missing': 'Khóa của thiết bị không còn. Hãy ghép lại.',
    'key_failed': 'Thiết bị không dùng được khóa của app.',
    'identity_required': 'Tài khoản Tailscale này không được phép.',
    'pairing_closed': 'Mã ghép đã hết hạn hoặc đã dùng. Tạo mã mới trên máy chủ.',
    'wrong_machine': 'Địa chỉ này không phải máy trong mã ghép.',
    'bad_link': 'Đây không phải mã ghép của PitoCORE.',
    'read_only': 'Dịch vụ này chỉ được xem, theo cài đặt trên máy chủ.',
    'confirm_name': 'Hãy gõ đúng tên để xác nhận.',
    'busy': 'Máy chủ đang bận. Thử lại sau giây lát.',
    'changed': 'Mục này vừa thay đổi. Hãy tải lại.',
    'version_changed': 'File đã bị sửa ở nơi khác. Mở lại file trước khi lưu.',
    'exists': 'Tên này đã có.',
    'running': 'Hãy dừng container trước.',
    'compose_member': 'Container này thuộc một nhóm compose.',
    'not_compose': 'Hãy cập nhật bằng cách đã triển khai container hoặc kiểm tra các file Compose.',
    'replicas': 'Hãy cập nhật các bản chạy của dịch vụ này qua Compose.',
    'backup_recommended': 'Cơ sở dữ liệu chưa có bản sao trong 24 giờ qua. Hãy sao lưu trước.',
    'update_pending': 'Máy chủ đang kiểm tra lần cập nhật bị gián đoạn.',
    'restic_unavailable': 'Máy chủ cần restic 0.17 trở lên.',
    'restic_failed': 'Restic không hoàn tất thao tác.',
    'backup_timeout': 'Thao tác sao lưu đã quá giờ.',
    'partial_backup': 'Chỉ sao lưu được một phần dữ liệu.',
    'backup_waiting': 'Đang chờ PC bật.',
    'backup_store_identity': 'Không xác minh được đúng PC nhận sao lưu.',
    'backup_store_access': 'PC nhận sao lưu từ chối kết nối.',
    'backup_store_full': 'PC nhận sao lưu không còn đủ chỗ trống.',
    'backup_store_path': 'Không mở được thư mục kho nhận sao lưu.',
    'backup_store_cleanup': 'Không tạo được kho. Hãy mở kho nhận sao lưu trên PC để thu hồi quyền vừa cấp.',
    'repository_overlap': 'Chọn kho nằm ngoài tất cả thư mục được sao lưu.',
    'repository_not_empty': 'Hãy chọn thư mục trống cho kho mới.',
    'repository_unconfirmed': 'Hãy xác nhận mật khẩu kho trước.',
    'repository_unavailable': 'Không mở được kho. Kiểm tra địa chỉ, kết nối và mật khẩu.',
    'password_unavailable': 'Không đọc được mật khẩu kho trên máy chủ.',
    'confirm_password': 'Gõ đúng 4 ký tự cuối của mật khẩu.',
    'no_space': 'Không đủ chỗ trống để khôi phục.',
    'not_running': 'Lịch này không có việc đang chạy.',
    'in_use': 'Còn container đang dùng mục này.',
    'not_found': 'Không còn tìm thấy mục này.',
    'method_not_allowed': 'Lõi trên máy chủ chưa có chức năng này.',
    'outside': 'Mục này nằm ngoài các thư mục app được dùng.',
    'denied': 'Máy chủ không cho mở mục này.',
    'sensitive': 'Mục này có thể chứa mật khẩu hoặc khóa.',
    'not_text': 'Đây không phải file chữ.',
    'too_large': 'File lớn hơn giới hạn.',
    'docker_failed': 'Không đọc được Docker.',
    'systemd_failed': 'Không đọc được dịch vụ systemd.',
    'logs_failed': 'Không đọc được log.',
    'action_failed': 'Thao tác không thành công. Xem log của dịch vụ.',
    'tmux_failed': 'tmux trên máy chủ báo lỗi.',
    'last_window': 'Đây là cửa sổ cuối. Hãy kết thúc cả phiên.',
    'unavailable': 'Máy chủ chưa có chương trình cần cho việc này.',
    'unsupported': 'Máy này không hỗ trợ thao tác đó.',
    'terminal_limit': 'Máy này đã mở đủ 16 phiên terminal.',
    'wake_rate': 'Đợi 10 giây rồi thử bật máy lại.',
    'wake_unavailable': 'Máy gửi không có mạng nội bộ phù hợp.',
    'request_closed': 'Yêu cầu này không còn chờ trả lời.',
    'truncated': 'Yêu cầu quá dài. Hãy xem và trả lời trong terminal.',
    'unknown_input': 'Yêu cầu không đủ thông tin. Hãy trả lời trong terminal.',
    'listener_required': 'Đang nối lại với máy chủ. Thử lại sau giây lát.',
    'already_running': 'Cuộc trò chuyện này đang chạy rồi.',
    'port_unavailable': 'Cổng này không còn mở.',
    'scan_failed': 'Không mở được trình quét mã. Hãy dán liên kết ghép, hoặc quét bằng app Máy ảnh của điện thoại.',
    'scan_download': 'Điện thoại chưa tải được trình quét của Google. Hãy dán liên kết ghép, hoặc quét bằng app Máy ảnh.',
    'release_changed': 'Bản phát hành vừa thay đổi. Hãy tải lại.',
    'update_running': 'Máy đang cập nhật PitoCORE.',
    'jobs_running': 'Hãy chờ các tác vụ đang chạy trên máy hoàn tất rồi cập nhật lại.',
    'update_recovery_needed': 'Hãy xử lý lỗi của lần cập nhật trước trên máy rồi thử lại.',
    'update_unsupported': 'Máy này cần được cập nhật thủ công.',
    'updater_unavailable': 'Không khởi động được trình cập nhật trên máy.',
    'update_stage_failed': 'Máy không chuẩn bị được file cập nhật.',
    'install_permission': 'Hãy cho PitoCORE quyền cài ứng dụng, rồi thử lại.',
    'notification_permission': 'Hãy cho PitoCORE quyền gửi thông báo.',
    'install_failed': 'Android không cài được bản cập nhật.',
  };

  @override
  String toString() => _text[code] ?? (message.isEmpty ? 'Có lỗi ($code).' : 'Có lỗi: $message');
}

/// A paired server. The two private keys stay in the device under names built from [keyId].
class Machine {
  Machine({required this.id, required this.url, required this.deviceId, required this.keyId, required this.name, this.color});

  factory Machine.fromJson(Json json) => Machine(
      id: json['id'] as String,
      url: json['url'] as String,
      deviceId: json['device_id'] as String,
      keyId: json['key_id'] as String,
      name: json['name'] as String,
      color: json['color'] as String?)
    ..rememberNetwork(json['network'])
    ..wakeRelay = json['wake_relay'] as String?;

  final String id;
  final String url;
  final String deviceId;
  final String keyId;
  String name;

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
    throw const ApiError('update_size', 'Kích thước file không khớp.');
  }
  final output = target.openWrite();
  var got = 0;
  try {
    await output.addStream(response.timeout(const Duration(seconds: 30)).map((chunk) {
      got += chunk.length;
      if (got > size) throw const ApiError('update_size', 'Kích thước file không khớp.');
      progress?.call(got / size);
      return chunk;
    }));
  } finally {
    await output.close();
  }
  if (got != size) throw const ApiError('update_size', 'Kích thước file không khớp.');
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

  bool can(String permission) => permissions.value?.contains(permission) ?? false;

  Uri uri(String path, [Map<String, String>? query]) =>
      Uri.parse('${machine.url}/api/v1$path').replace(queryParameters: query);

  Map<String, String> get _auth => {'Authorization': 'Bearer $_token'};

  Future<String> _nonce() async =>
      (await sendJson(_client, 'POST', uri('/auth/challenge')) as Json)['nonce'] as String;

  Future<void> signedIn() async {
    if (_token == null) await signIn();
  }

  Future<void> signIn() => _signingIn ??= _signIn().whenComplete(() => _signingIn = null);

  Future<void> _signIn() => reach(() async {
        final nonce = await _nonce();
        final signature =
            await device.sign(machine.sessionKey, 'pitocore/v1/session/${machine.id}/$nonce');
        final data = await sendJson(_client, 'POST', uri('/auth/session'),
            body: {'device_id': machine.deviceId, 'nonce': nonce, 'signature': signature}) as Json;
        _token = data['token'] as String;
        unlocked.value = false;
        permissions.value = {...(data['permissions'] as List).cast<String>()};
        if (!device.asks) await _prove();
      });

  Future<void> _prove() async {
    final nonce = await _nonce();
    final signature = await device.sign(machine.unlockKey, 'pitocore/v1/unlock/${machine.id}/$nonce',
        reason: device.asks ? 'Mở khóa ${machine.name}' : null);
    await sendJson(_client, 'POST', uri('/auth/unlock'), body: {'nonce': nonce, 'signature': signature}, headers: _auth);
    unlocked.value = true;
  }

  /// Asks for the fingerprint or PIN once, however many callers are waiting for it.
  Future<void> unlock() => _unlocking ??= _unlock().whenComplete(() => _unlocking = null);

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
      if (_token == null) await signIn();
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

  Future<dynamic> call(String method, String path, {Map<String, String>? query, Object? body, bool ask = true}) =>
      guarded((headers) => sendJson(_client, method, uri(path, query), body: body, headers: headers), ask: ask);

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

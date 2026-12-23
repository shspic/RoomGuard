import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

typedef Json = Map<String, dynamic>;

// 历史回听的权限独立续期。断网、服务无响应或异步旧请求都不能延长授权。
class PlaybackLease {
  Timer? _renew, _deadline, _expiry;
  int _round = 0;
  String? clip;

  void cancel() {
    _round++;
    clip = null;
    _renew?.cancel();
    _deadline?.cancel();
    _expiry?.cancel();
  }

  void start(
    String id,
    Duration remaining,
    Future<void> Function() check,
    void Function() stop,
  ) {
    cancel();
    final generation = _round;
    clip = id;
    void end() {
      if (_round != generation) return;
      cancel();
      stop();
    }

    const max = Duration(seconds: 3);
    _deadline = Timer(max, end);
    _expiry = Timer(remaining, end);
    bool pending = false;
    _renew = Timer.periodic(const Duration(seconds: 1), (_) async {
      if (pending) return;
      pending = true;
      final elapsed = Stopwatch()..start();
      try {
        await check();
        if (_round != generation) return;
        if (elapsed.elapsed >= max) {
          end();
          return;
        }
        _deadline?.cancel();
        _deadline = Timer(max - elapsed.elapsed, end);
      } catch (_) {
        end();
      } finally {
        pending = false;
      }
    });
  }
}

// 握手只向登录时选定的 HTTPS 来源提交身份，拒绝跟随跳转。
class _UpgradeClient implements HttpClient {
  _UpgradeClient(this.http, this.origin);
  final HttpClient http;
  final String origin;
  @override
  Future<HttpClientRequest> openUrl(String method, Uri uri) async {
    if (uri.origin != origin) throw ApiError('origin', '不能跨服务传输。');
    final request = await http.openUrl(method, uri);
    request.followRedirects = false;
    return request;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class ApiError implements Exception {
  ApiError(this.code, this.message);
  final String code;
  final String message;
  bool get expired => const {
    'session_expired',
    'login_required',
    'account_changed',
    'ambiguous_session',
  }.contains(code);
  @override
  String toString() => message;
}

String serverOrigin(String input) {
  final uri = Uri.tryParse(input.trim());
  if (uri == null ||
      uri.scheme != 'https' ||
      !uri.hasAuthority ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      (uri.path.isNotEmpty && uri.path != '/') ||
      uri.port == 0 ||
      uri.port > 65535) {
    throw ApiError('server', '请输入受信任的 HTTPS 服务地址，不带路径或账号信息。');
  }
  return uri.origin;
}

/// 一个实例仅属于一个固定服务源，身份变化立即丢弃原凭据和待用挑战。
class RoomClient {
  RoomClient(String address, this.installation, {SecurityContext? trust})
    : origin = serverOrigin(address),
      _http = HttpClient(context: trust) {
    _http.connectionTimeout = const Duration(seconds: 8);
    _http.findProxy = (_) => 'DIRECT';
  }
  final String origin;
  final String installation;
  final HttpClient _http;
  String? _token;
  String? account;
  bool publicEntry = false;
  Future<(WebSocket, String)> Function(RoomClient, Json, bool)? rtc;
  String get platform => Platform.isIOS ? 'ios' : 'android';
  String? _challenge;
  (String, String, String)? _target;
  String? get challenge => _challenge;

  void clearChallenge() {
    _target = null;
    _challenge = null;
  }

  void close() {
    clearChallenge();
    _token = null;
    account = null;
    _http.close(force: true);
  }

  Future<dynamic> _request(
    String path, [
    Json? body,
    Uint8List? payload,
    String? deviceKey,
    bool wave = false,
    bool cancel = false,
  ]) async {
    Future<dynamic> call() async {
      final uri = Uri.parse('$origin/api/v1/$path');
      if (uri.origin != origin || !uri.path.startsWith('/api/v1/')) {
        throw ApiError('origin', '服务地址已变化，请重新登录。');
      }
      final req = await _http.openUrl(
        cancel
            ? 'DELETE'
            : body == null && payload == null
            ? 'GET'
            : 'POST',
        uri,
      );
      req.followRedirects = false;
      if (_token != null) {
        req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
      }
      if (payload != null) {
        req.headers.set('X-RoomGuard-Device-Key', deviceKey!);
        req.headers.contentType = ContentType.binary;
        req.contentLength = payload.length;
        req.add(payload);
      } else if (body != null) {
        req.headers.contentType = ContentType.json;
        req.add(utf8.encode(jsonEncode(body)));
      }
      final response = await req.close();
      if (wave && response.statusCode == 200) {
        final length = response.contentLength;
        if (response.headers.contentType?.mimeType != 'audio/wav' ||
            length < 46 ||
            length > 9600044 ||
            length.isOdd) {
          throw ApiError('bad_audio', '返回的录音格式或长度不正确。');
        }
        final bytes = BytesBuilder(copy: false);
        await for (final chunk in response) {
          if (bytes.length + chunk.length > length) {
            throw ApiError('bad_audio', '录音长度不符。');
          }
          bytes.add(chunk);
        }
        if (bytes.length != length) throw ApiError('bad_audio', '录音不完整，未保存。');
        return bytes.takeBytes();
      }
      final data = await utf8.decoder.bind(response).join();
      if (response.statusCode == 204) return null;
      final decoded = jsonDecode(data);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw ApiError(decoded['code'] as String, decoded['message'] as String);
      }
      return decoded;
    }

    try {
      return await call().timeout(Duration(seconds: payload == null ? 15 : 60));
    } on ApiError {
      rethrow;
    } on HandshakeException {
      throw ApiError('tls', '无法验证服务证书。请核对私网地址与证书。');
    } catch (_) {
      throw ApiError(
        'network',
        body == null && payload == null
            ? '状态未知，请检查网络并刷新。'
            : '结果待核对，请先刷新或重新登录，勿重复提交。',
      );
    }
  }

  Future<void> send(String channel, String address, String purpose) async {
    if (_target != (channel, address, purpose)) clearChallenge();
    final data = await _request('auth/challenges', {
      'channel': channel,
      'address': address,
      'purpose': purpose,
    });
    _target = (channel, address, purpose);
    _challenge = data['challenge_id'] as String;
  }

  Future<void> authenticate(
    String channel,
    String address,
    String mode, {
    String password = '',
    String code = '',
    String invite = '',
  }) async {
    final body = <String, dynamic>{'channel': channel, 'address': address};
    if (mode != 'password') {
      if (_target != (channel, address, mode) ||
          !RegExp(r'^[0-9]{6}$').hasMatch(code)) {
        throw ApiError('code', '请先获取并填写本次操作的验证码。');
      }
      body.addAll({'challenge_id': _challenge, 'code': code});
    }
    if (mode == 'register') {
      await _request('auth/register', {
        ...body,
        'password': password,
        'invitation': invite.trim().isEmpty ? null : invite.trim(),
      });
    } else if (mode == 'reset') {
      await _request('auth/password/reset', {
        ...body,
        'new_password': password,
      });
    } else {
      final data = await _request('auth/login', {
        ...body,
        if (mode == 'password') 'password': password,
        'device_id': installation,
        'client': 'mobile',
      });
      _token = data['access_token'] as String;
      account = data['account_id'] as String;
    }
    clearChallenge();
  }

  Future<Json> me() async => await _request('auth/me') as Json;
  Future<List> events() async => await _request('auth/security-events') as List;
  Future<void> change(String current, String next) async {
    final data = await _request('auth/password/change', {
      'current_password': current,
      'new_password': next,
    });
    _token = data['access_token'] as String;
  }

  Future<void> logout() async {
    await _request('auth/logout-all', {'confirm': true});
    close();
  }

  Future<List<Json>> devices() async {
    final rows = <Json>[];
    String? after;
    do {
      final page = await _request(
        after == null ? 'devices' : 'devices?after=$after',
      );
      rows.addAll((page['items'] as List).cast<Json>());
      after = page['next'] as String?;
    } while (after != null);
    return rows;
  }

  Future<Json> offer(String name, String role) async => await _request(
    'devices/pairings',
    {'name': name, 'role': role, 'platform': platform},
  ) as Json;
  Future<Json> confirm(Json offer) async => await _request(
    'devices/pairings/${offer["pairing_id"]}/confirm',
    {'proof': offer['proof'], 'confirm': true},
  ) as Json;
  Future<Json> verify(Json device) async => await _request(
    'devices/${device["device_id"]}/verify',
    {'device_key': device['device_key']},
  ) as Json;
  Future<Json> switchRole(Json device, String role) async =>
      await _request('devices/${device["device_id"]}/role', {
        'device_key': device['device_key'],
        'role_version': device['role_version'],
        'confirm': true,
        'role': role,
      }) as Json;
  Future<void> unbind(Json device) async {
    await _request('devices/${device["device_id"]}/unbind', {
      'confirm': true,
      'device_key': device['device_key'],
    });
  }

  Future<Json> upload(String path, String deviceKey, Uint8List bytes) async =>
      await _request(path, null, bytes, deviceKey) as Json;
  Future<Json> mediaRequest(String path, [Json? body]) async =>
      await _request(path, body) as Json;
  Future<Uint8List> readApproved(
    String source,
    String exchange,
    String clip,
  ) async => await _request(
    'devices/$source/reviews/$exchange/parts/$clip',
    null,
    null,
    null,
    true,
  ) as Uint8List;
  Future<void> cancelReview(String source, String exchange) async {
    await _request(
      'devices/$source/reviews/$exchange',
      null,
      null,
      null,
      false,
      true,
    );
  }

  Future<Json> mediaGrant(Json device, bool publish) async {
    final grant = await mediaRequest(
      'devices/${device["device_id"]}/${publish ? 'publishers' : 'listeners'}',
      publish
          ? {
              'device_key': device['device_key'],
              'role_version': device['role_version'],
              if (device['publication'] != null)
                'publication': device['publication'],
            }
          : {},
    );
    if (!publish &&
        device['expected_stream'] != null &&
        device['expected_stream'] != grant['stream']) {
      throw ApiError('changed', '原传输授权已结束，请重新选择。');
    }
    return grant;
  }

  Future<(WebSocket, String)> publish(Json device) async =>
      rtc?.call(this, device, true) ??
      mediaOpen(await mediaGrant(device, true));
  Future<(WebSocket, String)> listen(Json device) async {
    if (rtc != null) return rtc!(this, device, false);
    final grant = await mediaGrant(device, false);
    if (grant['transport'] == 'rtc') {
      throw ApiError('transport', '该音源使用 WebRTC，请选择相同传输方式。');
    }
    return mediaOpen(grant);
  }

  Future<(WebSocket, String)> mediaOpen(
    Json grant, {
    String path = '/ws/v1/media',
  }) async {
    if (_token == null) throw ApiError('session_expired', '请重新登录。');
    final uri = Uri.parse(origin).replace(scheme: 'wss', path: path);
    final open = WebSocket.connect(
      uri.toString(),
      customClient: _UpgradeClient(_http, origin),
      headers: {HttpHeaders.authorizationHeader: 'Bearer $_token'},
      compression: CompressionOptions.compressionOff,
    );
    final socket = await open.timeout(
      const Duration(seconds: 8),
      onTimeout: () {
        unawaited(
          open.then<void>((s) async {
            await s.close();
          }, onError: (_) {}),
        );
        throw TimeoutException('传输连接超时');
      },
    );
    socket.pingInterval = const Duration(seconds: 8);
    socket.add(grant['ticket']);
    return (socket, grant['stream'] as String);
  }

  Future<Json> report(Json device, int sequence, Json snapshot) async {
    return mediaRequest('devices/${device["device_id"]}/reports', {
      'device_key': device['device_key'],
      'role_version': device['role_version'],
      'sequence': sequence,
      'observed_at': DateTime.now().toUtc().toIso8601String(),
      'snapshot': snapshot,
    });
  }

  Future<void> update(String path, Json body) async {
    await _request(path, body);
  }
}

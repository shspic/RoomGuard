import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

class ApiFailure implements Exception {
  const ApiFailure(this.message, [this.status]);
  final String message;
  final int? status;
  @override
  String toString() => message;
}

class GuardApi {
  GuardApi(String address, {bool allowLocalHttp = false}) {
    final uri = Uri.tryParse(address.trim());
    if (uri == null || !uri.hasAuthority || uri.host.isEmpty ||
        uri.userInfo.isNotEmpty || uri.hasQuery || uri.hasFragment ||
        (uri.path.isNotEmpty && uri.path != '/') ||
        (uri.scheme != 'https' && !(allowLocalHttp && uri.scheme == 'http'))) {
      throw const ApiFailure('请填写完整 HTTPS 服务地址，不含账号、查询或子路径');
    }
    base = uri;
  }

  late final Uri base;
  final HttpClient _http = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  String? _token;

  bool get authenticated => _token != null;
  String? get accessToken => _token;

  Future<Map<String, dynamic>> request(String method, String path,
      [Map<String, dynamic>? body]) async {
    try {
      final request = await _http.openUrl(method, base.resolve(path)).timeout(const Duration(seconds: 10));
      request.followRedirects = false;
      request.headers.contentType = ContentType.json;
      if (_token != null) request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
      if (body != null) request.write(jsonEncode(body));
      final response = await request.close().timeout(const Duration(seconds: 10));
      if (response.statusCode == 401) _token = null;
      if (response.statusCode >= 300 && response.statusCode < 400) {
        throw ApiFailure('服务重定向已拒绝，请使用最终 HTTPS 地址', response.statusCode);
      }
      final bytes = <int>[];
      await for (final chunk in response.timeout(const Duration(seconds: 10))) {
        bytes.addAll(chunk);
        if (bytes.length > 262144) throw const ApiFailure('服务响应超过允许大小');
      }
      if (response.statusCode == 204) return {};
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is! Map<String, dynamic>) throw const ApiFailure('服务响应格式无效');
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw ApiFailure(decoded['detail'] is String ? decoded['detail'] as String : '请求信息无效', response.statusCode);
      }
      return decoded;
    } on ApiFailure {
      rethrow;
    } on TimeoutException {
      throw const ApiFailure('连接超时，设备当前状态未确认');
    } on SocketException {
      throw const ApiFailure('无法连接服务，请检查网络与服务地址');
    } on HandshakeException {
      throw const ApiFailure('安全连接未通过证书验证');
    } on FormatException {
      throw const ApiFailure('服务响应格式无效');
    }
  }

  Future<void> login(String username, String password) async {
    final result = await request('POST', '/v1/auth/login', {
      'username': username, 'password': password, 'client': 'mobile',
    });
    final token = result['access_token'];
    if (token is! String || token.isEmpty) throw const ApiFailure('登录响应缺少有效会话');
    _token = token;
  }

  Future<void> logout() async {
    try {
      if (_token != null) await request('POST', '/v1/auth/logout');
    } finally {
      _token = null;
      _http.close(force: true);
    }
  }

  void close() {
    _token = null;
    _http.close(force: true);
  }
}

String newId() {
  final random = Random.secure();
  final bytes = List<int>.generate(16, (_) => random.nextInt(256));
  bytes[6] = (bytes[6] & 15) | 64;
  bytes[8] = (bytes[8] & 63) | 128;
  final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
}

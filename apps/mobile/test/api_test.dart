import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:roomguard/api.dart';

void main() {
  test('移动会话遇到失效授权后清除本地登录状态', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final subscription = server.listen((request) async {
      await request.drain<void>();
      request.response.headers.contentType = ContentType.json;
      if (request.uri.path == '/v1/auth/login') {
        request.response.write(jsonEncode({'access_token': 'synthetic-token'}));
      } else {
        expect(request.headers.value('Authorization'), 'Bearer synthetic-token');
        request.response.statusCode = 401;
        request.response.write(jsonEncode({'detail': '会话失效'}));
      }
      await request.response.close();
    });
    final api = GuardApi('http://127.0.0.1:${server.port}', allowLocalHttp: true);
    try {
      await api.login('synthetic', 'synthetic-password');
      expect(api.authenticated, isTrue);
      await expectLater(api.request('GET', '/v1/devices'), throwsA(isA<ApiFailure>()));
      expect(api.authenticated, isFalse);
    } finally {
      api.close(); await subscription.cancel(); await server.close(force: true);
    }
  });

  test('服务重定向不把用户令牌送到其他地址', () async {
    final target = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var externalRequests = 0;
    final targetSubscription = target.listen((request) async {
      externalRequests++;
      request.response.write('{}'); await request.response.close();
    });
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final sourceSubscription = server.listen((request) async {
      await request.drain<void>();
      if (request.uri.path == '/v1/auth/login') {
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode({'access_token': 'synthetic-token'}));
      } else {
        request.response.statusCode = 302;
        request.response.headers.set('Location', 'http://127.0.0.1:${target.port}/receiver');
      }
      await request.response.close();
    });
    final api = GuardApi('http://127.0.0.1:${server.port}', allowLocalHttp: true);
    try {
      await api.login('synthetic', 'synthetic-password');
      await expectLater(api.request('GET', '/v1/devices'), throwsA(isA<ApiFailure>()));
      expect(externalRequests, 0);
    } finally {
      api.close(); await sourceSubscription.cancel(); await targetSubscription.cancel();
      await server.close(force: true); await target.close(force: true);
    }
  });
}

import 'dart:io';
import 'package:flutter/services.dart';

class DeviceDiagnostics {
  static const _channel = MethodChannel('roomguard/system');
  static Future<Map<String, dynamic>> read() async {
    try {
      return Map<String, dynamic>.from(await _channel.invokeMapMethod<String, dynamic>('diagnostics') ?? {});
    } on MissingPluginException {
      return {'platform': Platform.operatingSystem, 'os_version': Platform.operatingSystemVersion,
        'microphone': '未接入原生诊断'};
    } on PlatformException {
      return {'platform': Platform.operatingSystem, 'os_version': Platform.operatingSystemVersion,
        'microphone': '无法确认权限，请在系统设置中查看'};
    }
  }
}

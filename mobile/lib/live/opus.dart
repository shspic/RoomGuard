import 'dart:typed_data';

import 'package:opus_dart/opus_dart.dart';
import 'package:opus_flutter/opus_flutter.dart' as opus_native;

/// 复用采集服务已交付给在线队列的帧。每帧保留原时钟和实录样本数。
class OpusLane {
  static Future<void>? _loaded;
  static Future<void> _init() async {
    initOpus(await opus_native.load());
  }

  static Future<OpusLane> open(bool publish) async {
    await (_loaded ??= _init());
    return OpusLane._(publish);
  }

  OpusLane._(bool publish) {
    if (publish) {
      encoder = SimpleOpusEncoder(
        sampleRate: 16000,
        channels: 1,
        application: Application.voip,
      );
    } else {
      decoder = SimpleOpusDecoder(sampleRate: 16000, channels: 1);
    }
  }
  SimpleOpusEncoder? encoder;
  SimpleOpusDecoder? decoder;

  Uint8List pack(Uint8List data) {
    final pcm = Int16List.sublistView(data, 24);
    final result = BytesBuilder();
    final header = Uint8List(26)..setRange(0, 24, data);
    ByteData.sublistView(header)
      ..setUint32(0, 0x52474f31)
      ..setUint16(24, pcm.length);
    result.add(header);
    for (var i = 0; i < pcm.length; i += 320) {
      final frame = Int16List(320)
        ..setRange(0, (pcm.length - i).clamp(0, 320), pcm, i);
      final packet = encoder!.encode(input: frame);
      result.add([packet.length >> 8, packet.length & 255]);
      result.add(packet);
    }
    return result.takeBytes();
  }

  Uint8List unpack(Uint8List data) {
    final v = ByteData.sublistView(data);
    final n = v.getUint16(24);
    if (v.getUint32(0) != 0x52474f31 || n < 1 || n > 1600) {
      throw const FormatException();
    }
    final result = Uint8List(24 + 2 * n)..setRange(0, 24, data);
    ByteData.sublistView(result).setUint32(0, 0x52473031);
    final out = Int16List.sublistView(result, 24);
    int at = 26;
    for (int i = 0; i < n; i += 320) {
      final size = v.getUint16(at);
      at += 2;
      if (size < 1 || size > 1275 || at + size > data.length) {
        throw const FormatException();
      }
      final frame = decoder!.decode(
        input: Uint8List.sublistView(data, at, at + size),
      );
      if (frame.length != 320) throw const FormatException();
      out.setRange(i, (i + 320).clamp(0, n), frame);
      at += size;
    }
    if (at != data.length) throw const FormatException();
    return result;
  }

  void close() {
    encoder?.destroy();
    decoder?.destroy();
  }
}

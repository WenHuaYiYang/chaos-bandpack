import 'dart:typed_data';

import 'package:pointycastle/export.dart';

/// 小米穿戴 V2 帧与加密通道的纯函数部分（净室）。
///
/// 帧布局（小端）：
///   `a5 a5 | type(u8) | seq(u8) | payload_len(u16) | crc16(u16) | payload`
/// type：0 NACK、1 ACK、2 SessionConfig、3 Data。
/// CRC 只覆盖 payload，算法 CRC-16/ARC。
///
/// 加密通道：AES-128-CTR，IV 取密钥本身（协议现状），每个消息单独重置。
/// 规格见 docs/CONNECT-TRANSPORTS.md；这里不解释业务消息。
class XiaomiV2Frame {
  XiaomiV2Frame({
    required this.type,
    required this.seq,
    required this.payload,
  });

  static const int typeNack = 0;
  static const int typeAck = 1;
  static const int typeSessionConfig = 2;
  static const int typeData = 3;

  static const List<int> magic = [0xa5, 0xa5];

  final int type;
  final int seq;
  final Uint8List payload;

  Uint8List encode() {
    if (type < 0 || type > 0x0f) throw ArgumentError('type 越界');
    if (payload.length > 0xffff) throw ArgumentError('payload 过长');
    final crc = crc16Arc(payload);
    final out = BytesBuilder(copy: false)
      ..add(magic)
      ..addByte(type & 0x0f)
      ..addByte(seq & 0xff)
      ..addByte(payload.length & 0xff)
      ..addByte((payload.length >> 8) & 0xff)
      ..addByte(crc & 0xff)
      ..addByte((crc >> 8) & 0xff)
      ..add(payload);
    return out.toBytes();
  }

  /// 解析一帧。数据不足或不合法时返回 null。
  static XiaomiV2Frame? tryParse(Uint8List data) {
    if (data.length < 8) return null;
    if (data[0] != magic[0] || data[1] != magic[1]) return null;
    final type = data[2] & 0x0f;
    final seq = data[3];
    final length = data[4] | (data[5] << 8);
    final crc = data[6] | (data[7] << 8);
    if (data.length < 8 + length) return null;
    final payload = Uint8List.sublistView(data, 8, 8 + length);
    if (crc16Arc(payload) != crc) return null;
    return XiaomiV2Frame(type: type, seq: seq, payload: payload);
  }
}

/// CRC-16/ARC（多项式 0x8005 反射，初值 0x0000，结果不异或）。
int crc16Arc(List<int> data) {
  var crc = 0x0000;
  for (final byte in data) {
    crc ^= byte & 0xff;
    for (var i = 0; i < 8; i++) {
      crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xa001 : crc >> 1;
    }
  }
  return crc & 0xffff;
}

/// AES-128-CTR，IV = 密钥本身；每次调用都从同一计数器起点开始。
Uint8List aesCtrTransform({required Uint8List key, required Uint8List data}) {
  final cipher = CTRStreamCipher(AESEngine())
    ..init(true, ParametersWithIV(KeyParameter(key), key));
  final out = Uint8List(data.length);
  cipher.processBytes(data, 0, data.length, out, 0);
  return out;
}

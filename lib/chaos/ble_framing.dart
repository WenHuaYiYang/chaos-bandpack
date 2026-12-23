import 'dart:typed_data';

import 'ble_frame.dart';

/// BLE 通知流的帧重组器（净室）。
///
/// 手环一次通知可能包含半帧、整帧或多帧；这里只按 `a5a5` 魔数和长度字段
/// 切帧，CRC 校验交给 [XiaomiV2Frame.tryParse]。坏帧会跳过并重新同步。
class XiaomiFrameAssembler {
  final BytesBuilder _buffer = BytesBuilder(copy: false);
  int _dropped = 0;

  /// 已丢弃的坏帧数量（诊断用）。
  int get dropped => _dropped;

  /// 喂入一段字节，返回本次能完整解析的帧。
  List<XiaomiV2Frame> feed(Uint8List chunk) {
    _buffer.add(chunk);
    final bytes = _buffer.toBytes();
    final frames = <XiaomiV2Frame>[];
    var offset = 0;

    while (true) {
      // 找下一个魔数。
      var start = -1;
      for (var i = offset; i + 1 < bytes.length; i++) {
        if (bytes[i] == 0xa5 && bytes[i + 1] == 0xa5) {
          start = i;
          break;
        }
      }
      if (start < 0) {
        // 没找到：保留最后一个字节（可能是魔数前半），其余丢弃。
        offset = bytes.isNotEmpty ? bytes.length - 1 : 0;
        break;
      }
      if (start > offset) _dropped++; // 魔数前的垃圾字节
      if (bytes.length - start < 8) {
        offset = start; // 头不完整，等下一块
        break;
      }
      final length = bytes[start + 4] | (bytes[start + 5] << 8);
      final total = 8 + length;
      if (bytes.length - start < total) {
        offset = start; // 载荷不完整，等下一块
        break;
      }
      final candidate = Uint8List.sublistView(bytes, start, start + total);
      final frame = XiaomiV2Frame.tryParse(candidate);
      if (frame == null) {
        _dropped++;
        offset = start + 2; // 重新同步
        continue;
      }
      frames.add(frame);
      offset = start + total;
    }

    _buffer.clear();
    if (offset < bytes.length) {
      _buffer.add(Uint8List.sublistView(bytes, offset));
    }
    return frames;
  }

  void reset() {
    _buffer.clear();
    _dropped = 0;
  }
}

/// 认证后的加密通道：DATA 帧的载荷用对应方向密钥做 AES-CTR。
///
/// 协议现状是“每条消息都从同一密钥/计数器起点重新开始”，所以每次调用都
/// 独立变换，不复用流状态。
class XiaomiCryptoChannel {
  XiaomiCryptoChannel({required this.encryptionKey, required this.decryptionKey});

  final Uint8List encryptionKey; // 手机 → 手环
  final Uint8List decryptionKey; // 手环 → 手机

  Uint8List encrypt(Uint8List plain) => aesCtrTransform(key: encryptionKey, data: plain);
  Uint8List decrypt(Uint8List cipher) => aesCtrTransform(key: decryptionKey, data: cipher);

  /// 构造一条加密 DATA 帧。
  Uint8List dataFrame({required int seq, required Uint8List payload}) =>
      XiaomiV2Frame(type: XiaomiV2Frame.typeData, seq: seq, payload: encrypt(payload)).encode();

  /// 构造 ACK 帧（ACK 的载荷是空的，不加密）。
  Uint8List ackFrame({required int seq}) =>
      XiaomiV2Frame(type: XiaomiV2Frame.typeAck, seq: seq, payload: Uint8List(0)).encode();
}

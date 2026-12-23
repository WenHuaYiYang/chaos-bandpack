import 'dart:typed_data';

import 'package:chaos_connect/chaos/ble_frame.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('CRC-16/ARC', () {
    test('已知标准向量 123456789 -> 0xBB3D', () {
      expect(crc16Arc('123456789'.codeUnits), 0xbb3d);
    });

    test('空数据为 0', () {
      expect(crc16Arc(const []), 0);
    });
  });

  group('XiaomiV2Frame', () {
    test('编码头部布局与长度', () {
      final payload = Uint8List.fromList([0x01, 0x02, 0x03]);
      final bytes = XiaomiV2Frame(type: XiaomiV2Frame.typeData, seq: 7, payload: payload).encode();
      expect(bytes.sublist(0, 2), [0xa5, 0xa5]);
      expect(bytes[2], XiaomiV2Frame.typeData);
      expect(bytes[3], 7);
      expect(bytes[4] | (bytes[5] << 8), payload.length);
      expect(bytes.sublist(8), payload);
      final crc = bytes[6] | (bytes[7] << 8);
      expect(crc, crc16Arc(payload));
    });

    test('解析回来与原始字段一致', () {
      final frame = XiaomiV2Frame(
        type: XiaomiV2Frame.typeSessionConfig,
        seq: 42,
        payload: Uint8List.fromList(List<int>.generate(16, (i) => i)),
      );
      final parsed = XiaomiV2Frame.tryParse(frame.encode());
      expect(parsed, isNotNull);
      expect(parsed!.type, frame.type);
      expect(parsed.seq, frame.seq);
      expect(parsed.payload, frame.payload);
    });

    test('坏 magic / 坏 CRC / 截断都返回 null', () {
      final good = XiaomiV2Frame(
        type: XiaomiV2Frame.typeData,
        seq: 1,
        payload: Uint8List.fromList([9, 9, 9]),
      ).encode();
      final badMagic = Uint8List.fromList(good)..[0] = 0;
      final badCrc = Uint8List.fromList(good)..[6] ^= 0xff;
      expect(XiaomiV2Frame.tryParse(badMagic), isNull);
      expect(XiaomiV2Frame.tryParse(badCrc), isNull);
      expect(XiaomiV2Frame.tryParse(Uint8List.sublistView(good, 0, 6)), isNull);
    });
  });

  group('AES-CTR', () {
    final key = Uint8List.fromList(List<int>.generate(16, (i) => i));
    final plain = Uint8List.fromList('chaos-ble-test'.codeUnits);

    test('同密钥同数据结果稳定，且与明文不同', () {
      final a = aesCtrTransform(key: key, data: plain);
      final b = aesCtrTransform(key: key, data: plain);
      expect(a, b);
      expect(a, isNot(plain));
      expect(a.length, plain.length);
    });

    test('同一流对称，异或回来得到明文', () {
      final cipher = aesCtrTransform(key: key, data: plain);
      final back = aesCtrTransform(key: key, data: cipher);
      expect(back, plain);
    });
  });
}

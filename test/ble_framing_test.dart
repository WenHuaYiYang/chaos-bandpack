import 'dart:typed_data';

import 'package:chaos_connect/chaos/ble_frame.dart';
import 'package:chaos_connect/chaos/ble_framing.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _frame(int seq, List<int> payload, {int type = XiaomiV2Frame.typeData}) =>
    XiaomiV2Frame(type: type, seq: seq, payload: Uint8List.fromList(payload)).encode();

void main() {
  group('帧重组', () {
    test('一次喂入多帧全部解析', () {
      final data = Uint8List.fromList([
        ..._frame(1, [1, 2, 3]),
        ..._frame(2, [4, 5, 6, 7]),
      ]);
      final frames = XiaomiFrameAssembler().feed(data);
      expect(frames, hasLength(2));
      expect(frames[0].seq, 1);
      expect(frames[1].payload, [4, 5, 6, 7]);
    });

    test('半帧跨多次通知也能拼起来', () {
      final whole = _frame(9, List<int>.generate(20, (i) => i));
      final assembler = XiaomiFrameAssembler();
      expect(assembler.feed(Uint8List.sublistView(whole, 0, 5)), isEmpty);
      expect(assembler.feed(Uint8List.sublistView(whole, 5, 12)), isEmpty);
      final frames = assembler.feed(Uint8List.sublistView(whole, 12));
      expect(frames, hasLength(1));
      expect(frames.single.seq, 9);
      expect(frames.single.payload, List<int>.generate(20, (i) => i));
    });

    test('前面有垃圾字节仍能重新同步', () {
      final data = Uint8List.fromList([0x00, 0x11, ..._frame(3, [8, 9])]);
      final frames = XiaomiFrameAssembler().feed(data);
      expect(frames, hasLength(1));
      expect(frames.single.seq, 3);
    });

    test('坏 CRC 帧被丢弃，后续好帧仍解析', () {
      final bad = _frame(4, [1, 2, 3]);
      bad[6] ^= 0xff; // 破坏 CRC
      final data = Uint8List.fromList([...bad, ..._frame(5, [6])]);
      final assembler = XiaomiFrameAssembler();
      final frames = assembler.feed(data);
      expect(frames, hasLength(1));
      expect(frames.single.seq, 5);
      expect(assembler.dropped, greaterThan(0));
    });
  });

  group('加密通道', () {
    final encKey = Uint8List.fromList(List<int>.generate(16, (i) => i));
    final decKey = Uint8List.fromList(List<int>.generate(16, (i) => 15 - i));

    test('DATA 帧载荷加密，可被对应方向解回', () {
      final channel = XiaomiCryptoChannel(encryptionKey: encKey, decryptionKey: decKey);
      final payload = Uint8List.fromList([1, 2, 3, 4, 5]);
      final frameBytes = channel.dataFrame(seq: 1, payload: payload);
      final parsed = XiaomiV2Frame.tryParse(frameBytes)!;
      expect(parsed.payload, isNot(payload));
      expect(aesCtrTransform(key: encKey, data: parsed.payload), payload);
    });

    test('ACK 帧 type 正确且载荷为空', () {
      final channel = XiaomiCryptoChannel(encryptionKey: encKey, decryptionKey: decKey);
      final parsed = XiaomiV2Frame.tryParse(channel.ackFrame(seq: 7))!;
      expect(parsed.type, XiaomiV2Frame.typeAck);
      expect(parsed.seq, 7);
      expect(parsed.payload, isEmpty);
    });
  });
}

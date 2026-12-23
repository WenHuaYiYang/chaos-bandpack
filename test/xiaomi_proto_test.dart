import 'dart:typed_data';

import 'package:chaos_connect/chaos/xiaomi_proto.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('protobuf 最小编码', () {
    test('auth_app_verify: Account 字段 30，AppVerify nonce 字段 1', () {
      final nonce = Uint8List.fromList(List<int>.filled(16, 0x11));
      final account = XiaomiProto.accountAppVerify(nonce);
      // field 30, wire 2 -> tag = (30<<3)|2 = 242 -> varint f2 01
      expect(account.sublist(0, 2), [0xf2, 0x01]);
      expect(account[2], 0x12); // 子消息长度 18
      expect(account[3], 0x0a); // 子消息内 field 1, wire 2
      expect(account[4], 0x10); // nonce 长度 16
      expect(account.sublist(5), nonce);
    });

    test('wearPacket: type=1 id=7 account=字段3', () {
      final account = Uint8List.fromList([0x01, 0x02]);
      final packet = XiaomiProto.wearPacket(id: 7, account: account);
      expect(packet.sublist(0, 2), [0x08, 0x01]); // type=ACCOUNT
      expect(packet.sublist(2, 4), [0x10, 0x07]); // id=7
      expect(packet.sublist(4, 6), [0x1a, 0x02]); // account, len 2
      expect(packet.sublist(6), account);
    });

    test('auth_app_confirm 两个 bytes 字段顺序稳定', () {
      final a = Uint8List.fromList([1, 2, 3]);
      final b = Uint8List.fromList([4, 5]);
      final account = XiaomiProto.accountAppConfirm(
        encryptedNonces: a,
        encryptedDeviceInfo: b,
      );
      expect(account.sublist(0, 2), [0x82, 0x02]); // field 32 -> 0x102 -> 82 02
      final body = account.sublist(2);
      expect(body[0], 0x09); // 子消息长度 19
      expect(body.sublist(1, 3), [0x0a, 0x03]); // field 1, len 3
      expect(body.sublist(3, 6), a);
      expect(body.sublist(6, 8), [0x12, 0x02]); // field 2, len 2
      expect(body.sublist(8), b);
    });

    test('varint 边界（127/128）', () {
      final short = XiaomiProto.accountAppVerify(Uint8List.fromList(List<int>.filled(1, 0)));
      expect(short.contains(0x80), isFalse);
      final long = Uint8List.fromList(List<int>.filled(200, 0));
      final account = XiaomiProto.accountAppVerify(long);
      // 长度 200 需要两字节 varint：c8 01
      expect(account.sublist(2, 4), [0xcb, 0x01]);
    });
  });
}

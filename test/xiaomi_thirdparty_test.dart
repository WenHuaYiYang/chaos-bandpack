import 'dart:typed_data';
import 'package:chaos_connect/chaos/xiaomi_thirdparty.dart';
import 'package:chaos_connect/chaos/xiaomi_thirdparty_unwrap.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('CCN1 封装进 WearPacket(thirdparty_app)', () {
    final ccn1 = Uint8List.fromList([0x43, 0x43, 0x4e, 0x31, 1, 2, 3]);
    final packet = ChaosBleEnvelope.wrap(ccn1: ccn1, packetId: 7);
    // 设备侧 cc_pb_unwrap 只认 WearPacket.Type.OTHER = 0。
    expect(packet.sublist(0, 2), [0x08, 0]);
    expect(packet.sublist(2, 4), [0x10, 7]);
    expect(packet[4], 0xb2); // field 22, wire 2 -> tag b2 01
    final text = String.fromCharCodes(packet.where((b) => b >= 32 && b < 127));
    expect(text.contains('ChaosConnect'), isTrue);
    expect(packet.sublist(packet.length - ccn1.length), ccn1);
  });

  test('从 WearPacket 取回 CCN1 和 packet id', () {
    final ccn1 = Uint8List.fromList([0x43, 0x43, 0x4e, 0x31, 9, 8, 7]);
    final packet = ChaosBleEnvelope.wrap(ccn1: ccn1, packetId: 0x12340056);
    final extracted = extractCcn1Packet(packet);
    expect(extracted, isNotNull);
    expect(extracted!.id, 0x12340056);
    expect(extracted.ccn1, ccn1);
    expect(extractCcn1(packet), ccn1);
  });

  test('别的命名空间或坏包返回 null', () {
    expect(extractCcn1(Uint8List.fromList([0x08, 0x07])), isNull);
    expect(extractCcn1(Uint8List(0)), isNull);
  });
}


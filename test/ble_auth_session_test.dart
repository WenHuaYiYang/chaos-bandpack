import 'dart:math';
import 'dart:typed_data';

import 'package:chaos_connect/chaos/ble_auth.dart';
import 'package:chaos_connect/chaos/ble_auth_session.dart';
import 'package:chaos_connect/chaos/xiaomi_proto.dart';
import 'package:flutter_test/flutter_test.dart';

List<int> _hex(String s) => [
      for (var i = 0; i < s.length; i += 2) int.parse(s.substring(i, i + 2), radix: 16),
    ];

/// 扮演手环：用同一把 AuthKey 计算 HMAC。
Future<Uint8List> _peerReply(Uint8List packet, Uint8List authKey, List<int> watchNonce) async {
  final account = XiaomiProto.packetAccountBytes(packet)!;
  final phoneNonce = XiaomiProto.parseAppVerifyNonce(account)!;
  final keys = deriveSessionKeys(
    authKey: authKey,
    phoneNonce: phoneNonce,
    watchNonce: watchNonce,
  );
  final hmac = expectedDeviceHmac(
    keys: keys,
    phoneNonce: phoneNonce,
    watchNonce: watchNonce,
  );
  final verify = XiaomiProto.accountDeviceVerify(
    nonce: Uint8List.fromList(watchNonce),
    hmac: hmac,
  );
  return XiaomiProto.wearPacket(id: 99, account: verify);
}

void main() {
  final authKey = Uint8List.fromList(_hex('00112233445566778899aabbccddeeff'));
  final watchNonce = _hex('a0a1a2a3a4a5a6a7a8a9aaabacadaeaf');

  test('正确 AuthKey：完成三步并得到会话密钥', () async {
    final sent = <Uint8List>[];
    final session = BleAuthSession(
      send: (bytes) async => sent.add(bytes),
      random: Random(1),
    );
    await session.start(authKey);
    expect(sent, hasLength(1));
    expect(session.stage, BleAuthStage.appVerifySent);

    final reply = await _peerReply(sent.first, authKey, watchNonce);
    final ok = await session.handlePacket(reply);
    expect(ok, isTrue);
    expect(session.stage, BleAuthStage.confirmed);
    expect(session.keys, isNotNull);
    expect(sent, hasLength(2));

    // 第二个包应是 app_confirm：proof 与 deviceInfo 字段都在。
    final account = XiaomiProto.packetAccountBytes(sent.last)!;
    final confirm = XiaomiProto.parseAppConfirm(account);
    expect(confirm, isNotNull);
    expect(confirm!.encryptedNonces, hasLength(32));
    expect(confirm.encryptedDeviceInfo.length, greaterThan(4));
  });

  test('错误 AuthKey：抛认证失败且不发 app_confirm', () async {
    final sent = <Uint8List>[];
    final session = BleAuthSession(
      send: (bytes) async => sent.add(bytes),
      random: Random(2),
    );
    await session.start(authKey);
    final reply = await _peerReply(sent.first, authKey, watchNonce);
    final wrongKey = Uint8List.fromList(_hex('ffeeddccbbaa99887766554433221100'));
    final badSession = BleAuthSession(
      send: (bytes) async => sent.add(bytes),
      random: Random(2),
    );
    await badSession.start(wrongKey);
    await expectLater(
      badSession.handlePacket(reply),
      throwsA(isA<BleAuthException>()),
    );
    expect(badSession.stage, BleAuthStage.failed);
  });

  test('非 deviceVerify 包被忽略，不改变状态', () async {
    final session = BleAuthSession(send: (_) async {}, random: Random(3));
    await session.start(authKey);
    final ok = await session.handlePacket(
      XiaomiProto.wearPacket(id: 5, account: Uint8List.fromList([0x08, 0x01])),
    );
    expect(ok, isFalse);
    expect(session.stage, BleAuthStage.appVerifySent);
  });
}

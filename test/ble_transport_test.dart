import 'dart:typed_data';

import 'package:chaos_connect/chaos/ble_auth.dart';
import 'package:chaos_connect/chaos/ble_connection.dart';
import 'package:chaos_connect/chaos/ble_frame.dart';
import 'package:chaos_connect/chaos/ble_transport.dart';
import 'package:chaos_connect/chaos/connect_settings.dart';
import 'package:chaos_connect/chaos/session.dart';
import 'package:chaos_connect/chaos/spp_transport.dart';
import 'package:chaos_connect/chaos/xiaomi_proto.dart';
import 'package:chaos_connect/chaos/xiaomi_thirdparty.dart';
import 'package:chaos_connect/chaos/xiaomi_thirdparty_unwrap.dart';
import 'package:chaos_connect/protocol/cc_client.dart';
import 'package:chaos_connect/protocol/ccn1.dart';
import 'package:chaos_connect/protocol/ops.dart';
import 'package:flutter_test/flutter_test.dart';

List<int> _hex(String s) => [
      for (var i = 0; i < s.length; i += 2) int.parse(s.substring(i, i + 2), radix: 16),
    ];

/// 一台最小的“手环”：完成 AuthKey 三步，然后对 BLE 上的 CCN1 请求回包。
class _FakeWatch implements RawBleCarrier {
  _FakeWatch({required this.authKey, required this.watchNonce});

  final Uint8List authKey;
  final List<int> watchNonce;

  void Function(Uint8List chunk)? _onChunk;
  void Function(String reason)? _onClosed;
  bool _authed = false;
  Uint8List? _phoneToWatchKey;
  Uint8List? _watchToPhoneKey;
  int _seq = 1;
  final receivedCcn1 = <Uint8List>[];

  @override
  void setHandlers({
    required void Function(Uint8List chunk) onChunk,
    required void Function(String reason) onClosed,
  }) {
    _onChunk = onChunk;
    _onClosed = onClosed;
  }

  @override
  Future<void> connect(String address) async {}

  @override
  Future<void> close() async {
    _onClosed?.call('测试关闭');
  }

  @override
  Future<void> send(Uint8List bytes) async {
    final frame = XiaomiV2Frame.tryParse(bytes);
    if (frame == null || frame.type != XiaomiV2Frame.typeData) return;
    if (!_authed) {
      _handleAuth(frame.payload);
      return;
    }
    final plain = aesCtrTransform(key: _phoneToWatchKey!, data: frame.payload);
    final ccn1 = extractCcn1(plain);
    if (ccn1 == null) return;
    receivedCcn1.add(ccn1);
    final request = ccDecode(ccn1);
    if (request.op != CcOp.hello) return;
    final response = ccEncode(
      flags: Ccn1.flagResponse,
      op: CcOp.hello,
      status: CcStatus.ok,
      req: request.req,
      payload: <int>[1, 0, 8, 63, 0, 255, 0, 8, 0, 0, 0],
    );
    _emit(ChaosBleEnvelope.wrap(ccn1: response, packetId: request.req), encrypted: true);
  }

  void _handleAuth(Uint8List payload) {
    final account = XiaomiProto.packetAccountBytes(payload);
    if (account == null) return;
    final phoneNonce = XiaomiProto.parseAppVerifyNonce(account);
    if (phoneNonce != null) {
      final keys = deriveSessionKeys(
        authKey: authKey,
        phoneNonce: phoneNonce,
        watchNonce: watchNonce,
      );
      _phoneToWatchKey = keys.encryptionKey;
      _watchToPhoneKey = keys.decryptionKey;
      final hmac = expectedDeviceHmac(
        keys: keys,
        phoneNonce: phoneNonce,
        watchNonce: watchNonce,
      );
      final reply = XiaomiProto.wearPacket(
        id: 77,
        account: XiaomiProto.accountDeviceVerify(
          nonce: Uint8List.fromList(watchNonce),
          hmac: hmac,
        ),
      );
      _emit(reply, encrypted: false);
      return;
    }
    if (XiaomiProto.parseAppConfirm(account) != null) {
      _authed = true;
    }
  }

  void _emit(Uint8List wearPacket, {required bool encrypted}) {
    final payload = encrypted
        ? aesCtrTransform(key: _watchToPhoneKey!, data: wearPacket)
        : wearPacket;
    _onChunk?.call(
      XiaomiV2Frame(type: XiaomiV2Frame.typeData, seq: _seq++, payload: payload).encode(),
    );
  }
}

/// 只需要给会话提供适配器状态；BLE 测试不扫经典蓝牙。
class _FakePlatform implements SppPlatform {
  @override
  Future<String> adapterState() async => 'on';

  @override
  Future<bool> requestPermissions() async => true;

  @override
  Future<List<({String address, String name})>> bondedDevices() async => const [];

  @override
  Future<List<SppPeer>> discover({Duration timeout = const Duration(seconds: 12)}) async =>
      const [];

  @override
  Future<bool> pair(String address) async => true;

  @override
  Future<void> connect(String address, String uuid) async {}

  @override
  Future<void> send(Uint8List bytes) async {}

  @override
  Future<void> close() async {}

  @override
  void setHandlers({
    required void Function(Uint8List chunk) onChunk,
    required void Function(String reason) onClosed,
  }) {}
}

const _band = BandDevice(address: 'AA:BB:CC:DD:EE:FF', name: 'BLE 测试手环');

void main() {
  final authKey = Uint8List.fromList(_hex('00112233445566778899aabbccddeeff'));
  final watchNonce = _hex('a0a1a2a3a4a5a6a7a8a9aaabacadaeaf');

  test('BLE 载波把 CCN1 封进 thirdparty_app 并完成 HELLO', () async {
    final watch = _FakeWatch(authKey: authKey, watchNonce: watchNonce);
    final transport = BleTransport(BleConnection(watch));
    await transport.connect(_band.address, authKey);

    final client = CcClient(transport);
    final response = await client.request(
      CcOp.hello,
      const <int>[],
      const Duration(seconds: 2),
    );
    expect(response.status, CcStatus.ok);
    expect(response.flags, Ccn1.flagResponse);
    expect(watch.receivedCcn1, hasLength(1));
    expect(String.fromCharCodes(watch.receivedCcn1.single.sublist(0, 4)), 'CCN1');

    await client.close();
  });

  test('错误 AuthKey 在认证阶段失败，不进入 CCN1 会话', () async {
    final watch = _FakeWatch(
      authKey: Uint8List.fromList(_hex('ffeeddccbbaa99887766554433221100')),
      watchNonce: watchNonce,
    );
    final transport = BleTransport(BleConnection(watch));
    await expectLater(
      transport.connect(_band.address, authKey),
      throwsA(isA<BleConnectException>()
          .having((e) => e.stage, '阶段', BleConnectStage.auth)
          .having((e) => e.toString(), '文案', contains('认证失败'))),
    );
    expect(watch.receivedCcn1, isEmpty);
    await transport.close();
  });

  test('会话切换到 BLE 后能用 AuthKey 完成握手并断开', () async {
    final watch = _FakeWatch(authKey: authKey, watchNonce: watchNonce);
    final platform = _FakePlatform();
    final session = ChaosSession(
      platform: platform,
      blePlatform: platform,
      bleConnection: () => BleConnection(watch),
    );
    addTearDown(session.dispose);
    session.setMethod(ConnectMethod.ble);
    expect(session.method, ConnectMethod.ble);

    await session.connectBle(_band, AuthKey.tryParse('00112233445566778899aabbccddeeff')!);
    expect(session.isReady, isTrue, reason: session.error);
    expect(session.hello?.chunk, 2048);
    expect(session.connected, _band);

    await session.disconnect();
    expect(session.state, LinkState.idle);
  });
}

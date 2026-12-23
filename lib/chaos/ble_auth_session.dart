import 'dart:math';
import 'dart:typed_data';

import 'ble_auth.dart';
import 'xiaomi_proto.dart';

/// 认证失败：通常是 AuthKey 不对、设备未绑定或协议字段不匹配。
class BleAuthException implements Exception {
  BleAuthException(this.message);
  final String message;
  @override
  String toString() => message;
}

enum BleAuthStage { idle, appVerifySent, confirmed, failed }

/// 小米穿戴 BLE V2 认证状态机（净室）。
///
/// 只处理认证三步，不碰 CCN1 业务帧：
///   appVerify(nonce) → deviceVerify(nonce, hmac) → appConfirm(proof, deviceInfo)
/// 完成后再由上层用 [keys] 打开 AES-CTR 通道。
class BleAuthSession {
  BleAuthSession({
    required this.send,
    Random? random,
    this.deviceName = 'Chaos Sync',
    this.deviceType = 0,
  }) : _random = random ?? Random.secure();

  /// 发送一包 WearPacket 字节。
  final Future<void> Function(Uint8List bytes) send;
  final Random _random;
  final String deviceName;
  final int deviceType;

  BleAuthStage _stage = BleAuthStage.idle;
  BleAuthStage get stage => _stage;

  Uint8List? _authKey;
  Uint8List? _phoneNonce;
  BleAuthKeys? _keys;
  BleAuthKeys? get keys => _keys;

  int _packetId = 1;

  /// 发第一步。调用前需保证 BLE 链路已连接并打开通知。
  Future<void> start(Uint8List authKey) async {
    if (authKey.length != 16) throw ArgumentError('AuthKey 必须是 16 字节');
    _authKey = authKey;
    _phoneNonce = Uint8List.fromList(
      List<int>.generate(16, (_) => _random.nextInt(256)),
    );
    final account = XiaomiProto.accountAppVerify(_phoneNonce!);
    // 先把状态切到“等 deviceVerify”，再发：设备应答可能比 send 的 Future
    // 还先落进通知流，晚一步设置会把合法的 deviceVerify 当无关包丢掉。
    _stage = BleAuthStage.appVerifySent;
    try {
      await send(XiaomiProto.wearPacket(id: _packetId++, account: account));
    } catch (_) {
      _stage = BleAuthStage.idle;
      rethrow;
    }
  }

  /// 处理手环发来的一包 WearPacket 字节。返回 true 表示认证完成。
  Future<bool> handlePacket(Uint8List packet) async {
    if (_stage != BleAuthStage.appVerifySent) return _stage == BleAuthStage.confirmed;
    final account = XiaomiProto.packetAccountBytes(packet);
    if (account == null) return false;
    final verify = XiaomiProto.parseDeviceVerify(account);
    if (verify == null) return false; // 不是 deviceVerify，交给上层忽略

    final keys = deriveSessionKeys(
      authKey: _authKey!,
      phoneNonce: _phoneNonce!,
      watchNonce: verify.nonce,
    );
    final expected = expectedDeviceHmac(
      keys: keys,
      phoneNonce: _phoneNonce!,
      watchNonce: verify.nonce,
    );
    if (!_constantTimeEquals(expected, verify.hmac)) {
      _stage = BleAuthStage.failed;
      throw BleAuthException('认证失败：AuthKey 与设备不匹配');
    }

    final proof = phoneProof(
      keys: keys,
      phoneNonce: _phoneNonce!,
      watchNonce: verify.nonce,
    );
    final deviceInfo = aesCcmEncrypt(
      key: keys.encryptionKey,
      nonce12: ccmNonce(keys.encryptionNonce),
      plaintext: XiaomiProto.companionDevice(
        name: deviceName,
        deviceType: deviceType,
      ),
    );
    final confirm = XiaomiProto.accountAppConfirm(
      encryptedNonces: proof,
      encryptedDeviceInfo: deviceInfo,
    );
    await send(XiaomiProto.wearPacket(id: _packetId++, account: confirm));

    _keys = keys;
    _stage = BleAuthStage.confirmed;
    return true;
  }

  bool _constantTimeEquals(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }
}

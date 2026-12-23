import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:pointycastle/export.dart';

/// 小米穿戴 BLE V2 认证的密钥派生与校验（净室实现）。
///
/// 行为规格见 docs/CONNECT-TRANSPORTS.md；协议事实来自公开协议记录，
/// 实现为独立编写，不复制第三方源码。
///
/// 流程：
/// 1. 手机生成 16 字节 phoneNonce，随 `auth.appVerify` 发给手环。
/// 2. 手环返回 16 字节 watchNonce 与它的 HMAC。
/// 3. 双方用 HKDF-SHA256(salt = phoneNonce || watchNonce, IKM = AuthKey,
///    info = "miwear-auth", L = 64) 派生会话密钥。
/// 4. 手机校验手环 HMAC；发送 HMAC-SHA256(encKey, phoneNonce || watchNonce)
///    与 AES-CCM 加密的 CompanionDevice。
class BleAuthKeys {
  BleAuthKeys._(this.decryptionKey, this.encryptionKey, this.decryptionNonce, this.encryptionNonce);

  /// 手环 → 手机方向的 AES-128-CTR 密钥。
  final Uint8List decryptionKey;

  /// 手机 → 手环方向的 AES-128-CTR 密钥。
  final Uint8List encryptionKey;

  /// 手环 → 手机方向的 CTR 初始计数器（4 字节）。
  final Uint8List decryptionNonce;

  /// 手机 → 手环方向的 CTR 初始计数器（4 字节）。
  final Uint8List encryptionNonce;
}

const String _hkdfInfo = 'miwear-auth';

/// RFC 5869 HKDF-SHA256，输出 [length] 字节。
Uint8List hkdfSha256({
  required List<int> ikm,
  required List<int> salt,
  required List<int> info,
  required int length,
}) {
  final prk = Hmac(sha256, salt).convert(ikm).bytes;
  final out = BytesBuilder(copy: false);
  var previous = <int>[];
  for (var counter = 1; out.length < length; counter++) {
    final input = <int>[...previous, ...info, counter];
    previous = Hmac(sha256, prk).convert(input).bytes;
    out.add(previous);
  }
  return Uint8List.fromList(out.toBytes().sublist(0, length));
}

/// 由双方 nonce 与 AuthKey 派生会话密钥。
BleAuthKeys deriveSessionKeys({
  required List<int> authKey,
  required List<int> phoneNonce,
  required List<int> watchNonce,
}) {
  if (authKey.length != 16) throw ArgumentError('AuthKey 必须是 16 字节');
  if (phoneNonce.length != 16 || watchNonce.length != 16) {
    throw ArgumentError('nonce 必须是 16 字节');
  }
  final material = hkdfSha256(
    ikm: authKey,
    salt: <int>[...phoneNonce, ...watchNonce],
    info: _hkdfInfo.codeUnits,
    length: 64,
  );
  Uint8List slice(int start, int end) => Uint8List.fromList(material.sublist(start, end));
  return BleAuthKeys._(slice(0, 16), slice(16, 32), slice(32, 36), slice(36, 40));
}

/// 手环发来的 deviceVerify.hmac 的期望值。
Uint8List expectedDeviceHmac({
  required BleAuthKeys keys,
  required List<int> phoneNonce,
  required List<int> watchNonce,
}) =>
    Uint8List.fromList(
      Hmac(sha256, keys.decryptionKey).convert(<int>[...watchNonce, ...phoneNonce]).bytes,
    );

/// 手机在第 3 步提交的 encryptedNonces。
Uint8List phoneProof({
  required BleAuthKeys keys,
  required List<int> phoneNonce,
  required List<int> watchNonce,
}) =>
    Uint8List.fromList(
      Hmac(sha256, keys.encryptionKey).convert(<int>[...phoneNonce, ...watchNonce]).bytes,
    );

/// 第 3 步的 AES-CCM 参数：12 字节 nonce = encNonce(4) || 0u32 || 0u32，tag 4 字节。
Uint8List ccmNonce(Uint8List encryptionNonce) =>
    Uint8List.fromList(<int>[...encryptionNonce, 0, 0, 0, 0, 0, 0, 0, 0]);

/// AES-CCM 加密（tag 4 字节，附加数据为空）。
Uint8List aesCcmEncrypt({
  required Uint8List key,
  required Uint8List nonce12,
  required Uint8List plaintext,
  int tagLength = 4,
}) {
  final cipher = CCMBlockCipher(AESEngine())
    ..init(
      true,
      AEADParameters(KeyParameter(key), tagLength * 8, nonce12, Uint8List(0)),
    );
  final output = Uint8List(cipher.getOutputSize(plaintext.length));
  final written = cipher.processBytes(plaintext, 0, plaintext.length, output, 0);
  cipher.doFinal(output, written);
  return output;
}

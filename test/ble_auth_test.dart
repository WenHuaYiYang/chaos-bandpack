import 'dart:typed_data';

import 'package:chaos_connect/chaos/ble_auth.dart';
import 'package:flutter_test/flutter_test.dart';

List<int> _hex(String s) => [
      for (var i = 0; i < s.length; i += 2) int.parse(s.substring(i, i + 2), radix: 16),
    ];

void main() {
  group('HKDF-SHA256', () {
    test('RFC 5869 test case 1', () {
      final okm = hkdfSha256(
        ikm: List<int>.filled(22, 0x0b),
        salt: _hex('000102030405060708090a0b0c'),
        info: _hex('f0f1f2f3f4f5f6f7f8f9'),
        length: 42,
      );
      expect(
        okm,
        _hex(
          '3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf'
          '34007208d5b887185865',
        ),
      );
    });
  });

  group('会话密钥', () {
    final authKey = _hex('0123456789abcdef0123456789abcdef');
    final phoneNonce = _hex('101112131415161718191a1b1c1d1e1f');
    final watchNonce = _hex('202122232425262728292a2b2c2d2e2f');

    test('64 字节材料按方向切分', () {
      final keys = deriveSessionKeys(
        authKey: authKey,
        phoneNonce: phoneNonce,
        watchNonce: watchNonce,
      );
      expect(keys.decryptionKey, hasLength(16));
      expect(keys.encryptionKey, hasLength(16));
      expect(keys.decryptionNonce, hasLength(4));
      expect(keys.encryptionNonce, hasLength(4));
      expect(keys.decryptionKey, isNot(keys.encryptionKey));
    });

    test('相同输入得到相同密钥，不同 nonce 得到不同密钥', () {
      BleAuthKeys k1() => deriveSessionKeys(
            authKey: authKey,
            phoneNonce: phoneNonce,
            watchNonce: watchNonce,
          );
      expect(k1().encryptionKey, k1().encryptionKey);
      final other = deriveSessionKeys(
        authKey: authKey,
        phoneNonce: phoneNonce,
        watchNonce: _hex('202122232425262728292a2b2c2d2e30'),
      );
      expect(other.encryptionKey, isNot(k1().encryptionKey));
    });

    test('HMAC 校验与手机证明方向不同', () {
      final keys = deriveSessionKeys(
        authKey: authKey,
        phoneNonce: phoneNonce,
        watchNonce: watchNonce,
      );
      final device = expectedDeviceHmac(
        keys: keys,
        phoneNonce: phoneNonce,
        watchNonce: watchNonce,
      );
      final phone = phoneProof(
        keys: keys,
        phoneNonce: phoneNonce,
        watchNonce: watchNonce,
      );
      expect(device, hasLength(32));
      expect(phone, hasLength(32));
      expect(device, isNot(phone));
    });
  });

  group('AES-CCM', () {
    test('nonce 布局为 encNonce(4) || 8 个 0', () {
      final nonce = ccmNonce(Uint8List.fromList([1, 2, 3, 4]));
      expect(nonce, hasLength(12));
      expect(nonce.sublist(0, 4), [1, 2, 3, 4]);
      expect(nonce.sublist(4), List<int>.filled(8, 0));
    });

    test('密文长度 = 明文 + tag，且相同输入结果稳定', () {
      final key = Uint8List.fromList(List<int>.filled(16, 7));
      final nonce = ccmNonce(Uint8List.fromList([9, 9, 9, 9]));
      final plain = Uint8List.fromList(List<int>.filled(20, 0x42));
      final a = aesCcmEncrypt(key: key, nonce12: nonce, plaintext: plain);
      final b = aesCcmEncrypt(key: key, nonce12: nonce, plaintext: plain);
      expect(a.length, plain.length + 4);
      expect(a, b);
      expect(a.sublist(0, plain.length), isNot(plain));
    });
  });
}

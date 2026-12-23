import 'package:chaos_connect/chaos/connect_settings.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('AuthKey.tryParse', () {
    const hex = '0123456789abcdef0123456789abcdef';

    test('accepts plain 32-hex and normalizes case', () {
      expect(AuthKey.tryParse(hex.toUpperCase())?.hex, hex);
    });

    test('accepts 0x prefix, spaces, dashes and colons', () {
      expect(AuthKey.tryParse('0x 0123 4567-89AB:CDEF 0123 4567 89ab cdef')?.hex, hex);
    });

    test('rejects wrong length and non-hex characters', () {
      expect(AuthKey.tryParse(''), isNull);
      expect(AuthKey.tryParse('0123'), isNull);
      expect(AuthKey.tryParse('z123456789abcdef0123456789abcdef'), isNull);
      expect(AuthKey.tryParse('0123456789abcdef0123456789abcde'), isNull);
    });

    test('exposes 16 raw bytes', () {
      final key = AuthKey.tryParse(hex)!;
      expect(key.bytes, hasLength(16));
      expect(key.bytes.first, 0x01);
      expect(key.bytes.last, 0xef);
    });

    test('masked never shows the whole key', () {
      final key = AuthKey.tryParse(hex)!;
      expect(key.masked, '0123…cdef');
      expect(key.masked.contains(hex), isFalse);
    });

    test('fingerprint is stable and short', () {
      final a = AuthKey.tryParse(hex)!;
      final b = AuthKey.tryParse(hex.toUpperCase())!;
      expect(authKeyFingerprint(a), authKeyFingerprint(b));
      expect(authKeyFingerprint(a), hasLength(12));
    });
  });
}

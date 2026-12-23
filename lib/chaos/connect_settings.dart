import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 连接手环的方式。两种方式最终都承载同一套 ChaosConnect 帧，
/// 只是传输层不同。行为规格见 docs/CONNECT-TRANSPORTS.md。
enum ConnectMethod {
  /// 经典蓝牙 SPP：ChaosConnect v1 over RFCOMM，需要系统配对。
  spp,

  /// BLE V2：Xiaomi FE95 通道 + AuthKey 认证，需要 16 字节 AuthKey。
  ble,
}

/// AuthKey 的格式校验。只接受 32 位十六进制（可带 0x 前缀、可含分隔符）。
///
/// 手环的 AuthKey 是 16 字节，来自小米运动健康绑定；格式不对时应尽早报错，
/// 而不是等到认证阶段才失败。
class AuthKey {
  const AuthKey._(this.hex);

  /// 规范形式：32 位小写十六进制，无前缀。
  final String hex;

  static final RegExp _hex32 = RegExp(r'^[0-9a-fA-F]{32}$');

  /// 解析用户输入。无法解析时返回 null。
  static AuthKey? tryParse(String raw) {
    final cleaned = raw
        .trim()
        .replaceFirst(RegExp(r'^0[xX]'), '')
        .replaceAll(RegExp(r'[\s:_-]'), '');
    if (!_hex32.hasMatch(cleaned)) return null;
    return AuthKey._(cleaned.toLowerCase());
  }

  /// 16 字节原始密钥。
  List<int> get bytes => [
        for (var i = 0; i < 32; i += 2) int.parse(hex.substring(i, i + 2), radix: 16),
      ];

  /// 日志/诊断里只显示首尾各 4 位，不泄露完整密钥。
  String get masked {
    if (hex.length < 8) return '****';
    return '${hex.substring(0, 4)}…${hex.substring(hex.length - 4)}';
  }

  @override
  String toString() => 'AuthKey($masked)';
}

/// 连接设置的本地持久化。AuthKey 只存在应用私有存储里，不进日志。
class ConnectSettings {
  ConnectSettings(this._prefs);

  static const _methodKey = 'connect.method';
  static const _authKeyKey = 'connect.authKey';
  static const _lastBleAddressKey = 'connect.lastBleAddress';

  final SharedPreferences _prefs;

  static Future<ConnectSettings> load() async =>
      ConnectSettings(await SharedPreferences.getInstance());

  ConnectMethod get method {
    final raw = _prefs.getString(_methodKey);
    return raw == ConnectMethod.ble.name ? ConnectMethod.ble : ConnectMethod.spp;
  }

  Future<void> setMethod(ConnectMethod value) => _prefs.setString(_methodKey, value.name);

  AuthKey? get authKey {
    final raw = _prefs.getString(_authKeyKey);
    return raw == null ? null : AuthKey.tryParse(raw);
  }

  Future<bool> saveAuthKey(AuthKey key) => _prefs.setString(_authKeyKey, key.hex);

  Future<void> clearAuthKey() => _prefs.remove(_authKeyKey);

  String? get lastBleAddress => _prefs.getString(_lastBleAddressKey);

  Future<void> setLastBleAddress(String address) =>
      _prefs.setString(_lastBleAddressKey, address);
}

/// AuthKey 的稳定指纹，用于「是不是同一把钥匙」的界面提示，不可逆。
String authKeyFingerprint(AuthKey key) =>
    sha256.convert(utf8.encode('chaos-authkey:${key.hex}')).toString().substring(0, 12);

import 'dart:typed_data';

/// 小米穿戴 protobuf 的最小编码器（净室）。
///
/// 只实现认证需要的几个字段。protobuf 线格式是公开规范，字段编号来自
/// 公开协议 schema（仅作为互操作事实），编码逻辑自行实现。
///
/// 外层：WearPacket { type = 1, id = 2, account = 3 }
/// 内层：Account { auth_app_verify = 30 | auth_device_verify = 31 |
///                auth_app_confirm = 32 }
/// 认证子消息字段：
///   AppVerify     { nonce = 1 }
///   DeviceVerify  { nonce = 1, hmac = 2 }
///   AppConfirm    { encrypted_nonces = 1, encrypted_device_info = 2 }
class XiaomiProto {
  // WearPacket / Account 的固定编号。
  static const int packetAccount = 1; // WearPacket.Type.ACCOUNT
  static const int accountAuthAppVerify = 30;
  static const int accountAuthDeviceVerify = 31;
  static const int accountAuthAppConfirm = 32;

  static Uint8List _varint(int value) {
    if (value < 0) throw ArgumentError('不支持负数');
    final out = <int>[];
    var v = value;
    while (true) {
      final b = v & 0x7f;
      v >>= 7;
      if (v == 0) {
        out.add(b);
        return Uint8List.fromList(out);
      }
      out.add(b | 0x80);
    }
  }

  static Uint8List _tag(int field, int wire) => _varint((field << 3) | wire);

  static void _bytesField(BytesBuilder out, int field, List<int> value) {
    out
      ..add(_tag(field, 2))
      ..add(_varint(value.length))
      ..add(value);
  }

  static void _varintField(BytesBuilder out, int field, int value) {
    out
      ..add(_tag(field, 0))
      ..add(_varint(value));
  }

  /// Account.auth_app_verify { nonce }
  static Uint8List accountAppVerify(Uint8List nonce) {
    final appVerify = BytesBuilder(copy: false);
    _bytesField(appVerify, 1, nonce);
    final account = BytesBuilder(copy: false);
    _bytesField(account, accountAuthAppVerify, appVerify.toBytes());
    return account.toBytes();
  }

  /// Account.auth_app_confirm { encrypted_nonces, encrypted_device_info }
  static Uint8List accountAppConfirm({
    required Uint8List encryptedNonces,
    required Uint8List encryptedDeviceInfo,
  }) {
    final confirm = BytesBuilder(copy: false);
    _bytesField(confirm, 1, encryptedNonces);
    _bytesField(confirm, 2, encryptedDeviceInfo);
    final account = BytesBuilder(copy: false);
    _bytesField(account, accountAuthAppConfirm, confirm.toBytes());
    return account.toBytes();
  }

  /// WearPacket { type = ACCOUNT, id, account }
  static Uint8List wearPacket({
    required int id,
    required Uint8List account,
    int type = packetAccount,
  }) {
    final out = BytesBuilder(copy: false);
    _varintField(out, 1, type);
    _varintField(out, 2, id);
    _bytesField(out, 3, account);
    return out.toBytes();
  }

  /// Account.auth_device_verify { nonce, hmac }（仅用于自测/诊断）。
  static Uint8List accountDeviceVerify({
    required Uint8List nonce,
    required Uint8List hmac,
  }) {
    final verify = BytesBuilder(copy: false);
    _bytesField(verify, 1, nonce);
    _bytesField(verify, 2, hmac);
    final account = BytesBuilder(copy: false);
    _bytesField(account, accountAuthDeviceVerify, verify.toBytes());
    return account.toBytes();
  }

  /// 解析 Account.auth_app_verify 的 nonce（自测用）。
  static Uint8List? parseAppVerifyNonce(Uint8List account) {
    final fields = _decode(account);
    final verify = fields[accountAuthAppVerify];
    if (verify is! Uint8List) return null;
    final inner = _decode(verify);
    final nonce = inner[1];
    return nonce is Uint8List ? nonce : null;
  }

  /// 解析 WearPacket 的 account 字段（自测用）。
  static Uint8List? packetAccountBytes(Uint8List packet) {
    final account = _decode(packet)[3];
    return account is Uint8List ? account : null;
  }

  /// CompanionDevice { device_type=1, device_name=3 }。
  static Uint8List companionDevice({
    required String name,
    int deviceType = 0,
  }) {
    final out = BytesBuilder(copy: false);
    _varintField(out, 1, deviceType);
    _bytesField(out, 3, name.codeUnits);
    return out.toBytes();
  }

  /// 解析 Account.auth_app_confirm 的两个字段（自测用）。
  static ({Uint8List encryptedNonces, Uint8List encryptedDeviceInfo})? parseAppConfirm(
    Uint8List account,
  ) {
    final fields = _decode(account);
    final confirm = fields[accountAuthAppConfirm];
    if (confirm is! Uint8List) return null;
    final inner = _decode(confirm);
    final nonces = inner[1];
    final info = inner[2];
    if (nonces is! Uint8List || info is! Uint8List) return null;
    return (encryptedNonces: nonces, encryptedDeviceInfo: info);
  }

  ///
  /// 输入是 WearPacket 解出的 Account 字节；只找需要的那一个字段。
  static ({Uint8List nonce, Uint8List hmac})? parseDeviceVerify(Uint8List account) {
    final fields = _decode(account);
    final verify = fields[accountAuthDeviceVerify];
    if (verify is! Uint8List) return null;
    final inner = _decode(verify);
    final nonce = inner[1];
    final hmac = inner[2];
    if (nonce is! Uint8List || hmac is! Uint8List) return null;
    return (nonce: nonce, hmac: hmac);
  }

  /// 极简 protobuf 解码：只保留 length-delimited / varint 原始值，够认证使用。
  static Map<int, Object> _decode(Uint8List data) {
    final out = <int, Object>{};
    var i = 0;
    int readVarint() {
      var shift = 0;
      var value = 0;
      while (true) {
        if (i >= data.length) throw const FormatException('protobuf 截断');
        final b = data[i++];
        value |= (b & 0x7f) << shift;
        if (b < 0x80) return value;
        shift += 7;
        if (shift > 63) throw const FormatException('varint 过长');
      }
    }

    while (i < data.length) {
      final key = readVarint();
      final field = key >> 3;
      final wire = key & 7;
      switch (wire) {
        case 0:
          out[field] = readVarint();
          break;
        case 2:
          final length = readVarint();
          if (i + length > data.length) throw const FormatException('长度越界');
          out[field] = Uint8List.sublistView(data, i, i + length);
          i += length;
          break;
        default:
          throw const FormatException('不支持的 wire type');
      }
    }
    return out;
  }
}

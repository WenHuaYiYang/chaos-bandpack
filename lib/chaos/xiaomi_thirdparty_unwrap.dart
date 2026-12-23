import 'dart:typed_data';

/// 从 WearPacket(thirdparty_app) 里取回 CCN1 帧（净室）。
///
/// 只解析需要的字段：WearPacket(22) → ThirdpartyApp(9) → MessageContent(2)。
/// 任何一层缺失都返回 null，交给上层忽略。
///
/// 同时带回 WearPacket 的 id：设备用它核对 CCN1 的 req 低 16 位，重新封装
/// 时必须保留，不能另生成一个新号。
({int id, Uint8List ccn1})? extractCcn1Packet(Uint8List packet) {
  try {
    final top = _decode(packet);
    final id = top[2];
    final thirdparty = top[22];
    if (id is! int || thirdparty is! Uint8List) return null;
    final messageContent = _field(thirdparty, 9);
    if (messageContent == null) return null;
    final basicInfo = _field(messageContent, 1);
    if (basicInfo == null) return null;
    final name = _decode(basicInfo)[1];
    if (name is! Uint8List || String.fromCharCodes(name) != 'ChaosConnect') return null;
    final ccn1 = _field(messageContent, 2);
    if (ccn1 == null || ccn1.isEmpty) return null;
    return (id: id, ccn1: ccn1);
  } on FormatException {
    return null;
  }
}

/// 只要 CCN1 字节的便捷版本。
Uint8List? extractCcn1(Uint8List packet) => extractCcn1Packet(packet)?.ccn1;

Map<int, Object> _decode(Uint8List data) {
  final out = <int, Object>{};
  var i = 0;
  int varint() {
    var shift = 0;
    var value = 0;
    while (true) {
      if (i >= data.length) throw const FormatException('截断');
      final b = data[i++];
      value |= (b & 0x7f) << shift;
      if (b < 0x80) return value;
      shift += 7;
      if (shift > 63) throw const FormatException('varint 过长');
    }
  }

  while (i < data.length) {
    final key = varint();
    final field = key >> 3;
    final wire = key & 7;
    if (wire == 0) {
      out[field] = varint();
    } else if (wire == 2) {
      final len = varint();
      if (i + len > data.length) throw const FormatException('越界');
      out[field] = Uint8List.sublistView(data, i, i + len);
      i += len;
    } else {
      throw const FormatException('wire type 不支持');
    }
  }
  return out;
}

Uint8List? _field(Uint8List data, int field) {
  try {
    final value = _decode(data)[field];
    return value is Uint8List ? value : null;
  } on FormatException {
    return null;
  }
}

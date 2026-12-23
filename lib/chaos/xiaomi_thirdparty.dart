import 'dart:typed_data';

import '../protocol/wear_packet.dart';

/// CCN1 → WearPacket(thirdparty_app) 的最小封装（净室）。
///
/// 字段编号来自公开 schema，编码复用 SPP 路径已验证的 [PbEnvelope]：
///   WearPacket         { type=1, id=2, thirdparty_app=22 }
///   ThirdpartyApp      { message_content=9 }
///   MessageContent     { basic_info=1, content=2 }
///   BasicInfo          { package_name=1, fingerprint=2 }
///
/// 外层 type 必须是 `OTHER = 0`：设备侧 `cc_pb_unwrap` 只认这个值，
/// 私有身份放在 CCN1 帧里，而不是靠 WearPacket 的类型字段区分。
class ChaosBleEnvelope {
  static const int wearPacketTypeOther = 0;
  static const String packageName = PbEnvelope.packageName;

  /// 把一帧 CCN1 包进 WearPacket。
  ///
  /// [packetId] 会写进 WearPacket 的 id 字段；设备要求它与 CCN1 的 req
  /// 低 16 位一致，所以调用方必须原样保留请求号，不能自己另起一个。
  static Uint8List wrap({required Uint8List ccn1, required int packetId}) =>
      PbEnvelope.wrap(ccn1, packetId);
}

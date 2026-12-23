import 'dart:async';

import 'package:flutter/services.dart';

import '../protocol/frame_link.dart';
import '../protocol/wear_packet.dart';
import 'ble_connection.dart';
import 'ble_frame.dart';
import 'diagnostics.dart';
import 'spp_transport.dart';
import 'xiaomi_thirdparty.dart';
import 'xiaomi_thirdparty_unwrap.dart';

/// BLE V2 载波（净室实现）。
///
/// 与 [MethodChannelSpp] 实现同一个 [SppPlatform] 接口，因此设备发现、
/// 适配器状态和权限流程可以复用；区别只有连接与收发（FE95 / 005E / 005F）。
///
/// 链路规格见 docs/CONNECT-TRANSPORTS.md。
class MethodChannelBle implements SppPlatform {
  MethodChannelBle([MethodChannel? channel])
      : _ch = channel ?? const MethodChannel(channelName) {
    _ch.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'chunk':
          final data = call.arguments;
          if (data is Uint8List) _onChunk?.call(data);
          break;
        case 'closed':
          _onClosed?.call(call.arguments?.toString() ?? 'BLE 连接中断');
          break;
        case 'log':
          logDiagnostic('native(ble): ${call.arguments}');
          break;
      }
      return null;
    });
  }

  static const String channelName = 'com.chaos.chaosconnect/ble';

  /// 扫描时用来匹配手环的前缀（与固件广播名一致）。
  static const String namePrefix = 'Xiaomi Smart Band 10 Pro';

  final MethodChannel _ch;
  void Function(Uint8List chunk)? _onChunk;
  void Function(String reason)? _onClosed;

  @override
  void setHandlers({
    required void Function(Uint8List chunk) onChunk,
    required void Function(String reason) onClosed,
  }) {
    _onChunk = onChunk;
    _onClosed = onClosed;
  }

  @override
  Future<String> adapterState() async {
    // BLE 与经典蓝牙共用同一个适配器；原生侧按 CONNECT 权限报告状态。
    try {
      return (await _ch.invokeMethod<String>('adapter')) ?? 'unsupported';
    } on MissingPluginException {
      return 'unsupported';
    }
  }

  @override
  Future<bool> requestPermissions() async {
    try {
      return (await _ch.invokeMethod<bool>('permissions')) ?? false;
    } on MissingPluginException {
      return false;
    }
  }

  /// BLE 没有“已配对列表”的概念：返回空，设备发现走 [discover]。
  @override
  Future<List<({String address, String name})>> bondedDevices() async => const [];

  @override
  Future<List<SppPeer>> discover({Duration timeout = const Duration(seconds: 12)}) async {
    final List<Object?> raw;
    try {
      raw = await _ch.invokeMethod<List<Object?>>(
            'scan',
            <String, Object?>{'timeoutMs': timeout.inMilliseconds},
          ) ??
          const <Object?>[];
    } on MissingPluginException {
      return const <SppPeer>[];
    } on PlatformException catch (e) {
      throw StateError(e.message ?? e.code);
    }
    return raw
        .whereType<Map<Object?, Object?>>()
        .map((m) => SppPeer(
              address: m['address']?.toString() ?? '',
              name: m['name']?.toString() ?? '',
              paired: true,
            ))
        .where((p) => p.address.isNotEmpty)
        .toList(growable: false);
  }

  /// BLE V2 不需要系统经典配对。
  @override
  Future<bool> pair(String address) async => true;

  @override
  Future<void> connect(String address, String uuid) =>
      _ch.invokeMethod<void>('connect', <String, Object?>{'address': address});

  @override
  Future<void> send(Uint8List bytes) =>
      _ch.invokeMethod<void>('send', <String, Object?>{'bytes': bytes});

  @override
  Future<void> close() => _ch.invokeMethod<void>('close');
}

/// 把 [MethodChannelBle] 适配成 [BleConnection] 需要的裸载波。
class MethodChannelBleCarrier implements RawBleCarrier {
  MethodChannelBleCarrier([MethodChannelBle? platform]) : _ble = platform ?? MethodChannelBle();

  final MethodChannelBle _ble;

  @override
  Future<void> connect(String address) => _ble.connect(address, '');

  @override
  Future<void> send(Uint8List bytes) => _ble.send(bytes);

  @override
  Future<void> close() => _ble.close();

  @override
  void setHandlers({
    required void Function(Uint8List chunk) onChunk,
    required void Function(String reason) onClosed,
  }) =>
      _ble.setHandlers(onChunk: onChunk, onClosed: onClosed);
}

/// BLE 上的 ChaosConnect 载波。
///
/// 与 SPP 的 [SppTransport] 一样对 [CcClient] 暴露“完整的 WearPacket 字节”：
/// - 发：从 WearPacket 取出 CCN1，改用 thirdparty_app 信封再加密发送；
/// - 收：解密后的 WearPacket 取出 CCN1，重新包成与 SPP 相同的信封。
///
/// 这样文件、插件、设置等上层代码完全不需要知道底下是 SPP 还是 BLE。
class BleTransport implements CcTransport {
  BleTransport(this.connection) {
    _sub = connection.frames.listen(
      _onFrame,
      onError: _fail,
    );
    unawaited(connection.closed.then((_) => _closeIncoming()));
  }

  final BleConnection connection;
  final _in = StreamController<Uint8List>.broadcast();
  final _closed = Completer<void>();
  late final StreamSubscription<XiaomiV2Frame> _sub;
  Future<void>? _closing;
  bool _incomingClosed = false;
  Object? _failure;

  /// 底层断开的原因（正常 close 时为 null）。
  @override
  Object? get failure => _failure;

  @override
  Stream<Uint8List> get incoming => _in.stream;

  @override
  Future<void> get closed => _closed.future;

  /// 建立链路并完成 AuthKey 认证。失败时抛 [BleConnectException]。
  Future<void> connect(String address, Uint8List authKey) =>
      connection.connect(address, authKey);

  @override
  void send(Uint8List packet) {
    if (_closed.isCompleted) throw StateError('载波已关闭');
    final extracted = extractCcn1Packet(packet);
    if (extracted == null) throw StateError('不是 ChaosConnect 信封');
    final wearPacket = ChaosBleEnvelope.wrap(
      ccn1: extracted.ccn1,
      packetId: extracted.id,
    );
    unawaited(
      connection.sendEncrypted(wearPacket).catchError((Object e) {
        _fail(e);
      }),
    );
  }

  void _onFrame(XiaomiV2Frame frame) {
    if (frame.type != XiaomiV2Frame.typeData) return;
    final extracted = extractCcn1Packet(frame.payload);
    if (extracted == null) return;
    if (_incomingClosed) return;
    // 重新包成与 SPP 完全相同的信封，CcClient 只认这一种形状。
    _in.add(PbEnvelope.wrap(extracted.ccn1, extracted.id));
  }

  @override
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    await _sub.cancel();
    try {
      await connection.close();
    } catch (_) {
      // 原生侧可能已经断开。
    }
    _closeIncoming();
  }

  void _closeIncoming() {
    if (_incomingClosed) return;
    _incomingClosed = true;
    unawaited(_in.close());
    if (!_closed.isCompleted) _closed.complete();
  }

  void _fail(Object e) {
    if (_incomingClosed) return;
    _failure = e;
    _in.addError(e);
    unawaited(close());
  }
}

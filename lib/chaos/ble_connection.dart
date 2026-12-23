import 'dart:async';
import 'dart:typed_data';

import 'ble_auth.dart';
import 'ble_auth_session.dart';
import 'ble_frame.dart';
import 'ble_framing.dart';

/// 原始 BLE 载波：只负责把字节送进 005F / 把 005E 的通知抛上来。
abstract class RawBleCarrier {
  Future<void> connect(String address);
  Future<void> send(Uint8List bytes);
  Future<void> close();
  void setHandlers({
    required void Function(Uint8List chunk) onChunk,
    required void Function(String reason) onClosed,
  });
}

/// BLE 连接失败的阶段。界面要能区分“连不上”和“钥匙不对”，
/// 这两种情况的下一步操作完全不同。
enum BleConnectStage {
  /// 扫描/GATT/服务发现失败。
  link,

  /// AuthKey 握手失败或超时。
  auth,
}

class BleConnectException implements Exception {
  BleConnectException(this.stage, this.message);

  final BleConnectStage stage;
  final String message;

  String get stageName => switch (stage) {
        BleConnectStage.link => '连接失败',
        BleConnectStage.auth => '认证失败',
      };

  @override
  String toString() => message;
}

/// BLE V2 连接：链路 → 认证 → 加密会话。
///
/// 认证阶段的数据帧是明文（协议规定），认证完成后 DATA 帧才用会话密钥解密。
/// 这里只处理 WearPacket 的收发与加解密，CCN1 的 thirdparty_app 封装由
/// `BleTransport` 负责，两层分开后与 SPP 的上层接口保持一致。
class BleConnection {
  BleConnection(this.carrier);

  final RawBleCarrier carrier;
  final _assembler = XiaomiFrameAssembler();
  final _frames = StreamController<XiaomiV2Frame>.broadcast();
  final _closed = Completer<void>();
  BleAuthSession? _auth;
  XiaomiCryptoChannel? _crypto;
  int _seq = 1;
  BleAuthKeys? _keys;
  String? _closeReason;

  /// GATT 写入必须串行：Android 的 GATT 队列不能同时压入两笔写，
  /// 认证应答、业务帧和 ACK 都走高优先级队列。
  Future<void> _writeTail = Future<void>.value();

  BleAuthKeys? get keys => _keys;
  bool get authenticated => _keys != null;
  String? get closeReason => _closeReason;

  /// 认证后解出来的业务 WearPacket（已解密，尚未拆 CCN1）。
  Stream<XiaomiV2Frame> get frames => _frames.stream;

  /// 链路关闭（本地 close 或原生侧通知）时完成。
  Future<void> get closed => _closed.future;

  Future<void> connect(String address, Uint8List authKey) async {
    final ready = Completer<void>();
    carrier.setHandlers(
      onChunk: (chunk) {
        for (final frame in _assembler.feed(chunk)) {
          unawaited(_onFrame(frame, ready));
        }
      },
      onClosed: (reason) {
        _closeReason = reason;
        _markClosed();
        if (!ready.isCompleted) ready.completeError(StateError(reason));
      },
    );
    try {
      await carrier.connect(address);
    } catch (e) {
      throw BleConnectException(BleConnectStage.link, 'GATT 连接失败：${_readable(e)}');
    }

    final auth = _auth = BleAuthSession(send: _sendPlain);
    try {
      await auth.start(authKey);
      await ready.future.timeout(const Duration(seconds: 20));
    } on BleAuthException catch (e) {
      throw BleConnectException(BleConnectStage.auth, e.message);
    } on TimeoutException {
      throw BleConnectException(BleConnectStage.auth, '认证超时：手环没有响应');
    } catch (e) {
      if (e is BleConnectException) rethrow;
      throw BleConnectException(BleConnectStage.auth, '认证失败：${_readable(e)}');
    }
  }

  Future<void> _onFrame(XiaomiV2Frame frame, Completer<void> ready) async {
    if (_crypto == null) {
      // 认证阶段：明文 WearPacket。
      try {
        final done = await _auth!.handlePacket(frame.payload);
        if (done) {
          _keys = _auth!.keys;
          // 必须在完成 ready 之前建好加密通道：设备可能在 app_confirm 之后
          // 立刻发第一条业务帧，晚一步就会把它当明文认证包吞掉。
          _crypto = XiaomiCryptoChannel(
            encryptionKey: _keys!.encryptionKey,
            decryptionKey: _keys!.decryptionKey,
          );
          if (!ready.isCompleted) ready.complete();
        }
      } catch (e) {
        if (!ready.isCompleted) ready.completeError(e);
      }
      return;
    }
    switch (frame.type) {
      case XiaomiV2Frame.typeData:
        unawaited(_queueWrite(_crypto!.ackFrame(seq: frame.seq)).catchError((Object _) {}));
        if (_frames.isClosed) return;
        _frames.add(
          XiaomiV2Frame(
            type: frame.type,
            seq: frame.seq,
            payload: _crypto!.decrypt(frame.payload),
          ),
        );
        break;
      case XiaomiV2Frame.typeAck:
        break;
      default:
        if (!_frames.isClosed) _frames.add(frame);
    }
  }

  Future<void> _sendPlain(Uint8List wearPacket) => _queueWrite(
        XiaomiV2Frame(type: XiaomiV2Frame.typeData, seq: _seq++, payload: wearPacket).encode(),
      );

  /// 认证后发送业务包（加密 DATA 帧）。
  Future<void> sendEncrypted(Uint8List wearPacket) {
    final crypto = _crypto;
    if (crypto == null) throw StateError('尚未完成认证');
    return _queueWrite(crypto.dataFrame(seq: _seq++, payload: wearPacket));
  }

  Future<void> _queueWrite(Uint8List bytes) {
    final next = _writeTail.then((_) {
      if (_closed.isCompleted) throw StateError('BLE 已关闭');
      return carrier.send(bytes);
    });
    // 链本身不能因为单次失败而断掉；错误仍会传给真正等待这一笔的调用方。
    _writeTail = next.catchError((Object _) {});
    return next;
  }

  void _markClosed() {
    if (!_closed.isCompleted) _closed.complete();
  }

  Future<void> close() async {
    try {
      await carrier.close();
    } catch (_) {
      // 原生侧可能已经断开。
    }
    _markClosed();
    if (!_frames.isClosed) await _frames.close();
  }

  static String _readable(Object e) {
    final text = e.toString().replaceFirst('Bad state: ', '');
    return text.isEmpty ? '未知错误' : text;
  }
}

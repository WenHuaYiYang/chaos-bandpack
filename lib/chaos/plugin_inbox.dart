import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../pack/chaos_plugin_pack.dart';

/// 接收 Android 通过 ACTION_VIEW 打开的 `.chx`。
///
/// Android 侧只负责把 content:// / file:// 拷进 cache，然后通过
/// `com.chaos.chaosconnect/intent` 交付路径；解码和安装仍在 Dart 侧完成，
/// 这样文件头、长度和 SHA-256 校验不会被绕过。
abstract final class PluginInbox {
  static const MethodChannel _channel =
      MethodChannel('com.chaos.chaosconnect/intent');

  /// 由 MaterialApp 挂到 scaffoldMessengerKey，导入成功/失败时给一条全局提示。
  static final GlobalKey<ScaffoldMessengerState> messengerKey =
      GlobalKey<ScaffoldMessengerState>();

  /// 设备页监听这个值，显示“已导入插件”入口。
  static final ValueNotifier<PluginPack?> pending =
      ValueNotifier<PluginPack?>(null);

  static bool _ready = false;

  static Future<void> init() async {
    if (_ready) return;
    _ready = true;
    _channel.setMethodCallHandler((MethodCall call) async {
      if (call.method != 'plugin' || call.arguments is! Map) return;
      await _accept(Map<String, Object?>.from(call.arguments as Map));
    });
    try {
      final Map<Object?, Object?>? map =
          await _channel.invokeMethod<Map<Object?, Object?>>('take');
      if (map != null) await _accept(Map<String, Object?>.from(map));
    } on MissingPluginException {
      // 桌面/测试环境没有 Android 通道。
    } on PlatformException {
      // 权限或 URI 读取失败由 Android 侧记录；这里不阻断启动。
    }
  }

  static Future<void> _accept(Map<String, Object?> map) async {
    final String? path = map['path'] as String?;
    if (path == null || path.isEmpty) return;
    try {
      final PluginPack pack =
          PluginPack.decode(await File(path).readAsBytes());
      pending.value = pack;
      _toast('已导入插件包「${pack.name}」，到设备页安装');
    } on Object catch (error) {
      _toast('插件包无法读取：$error');
    }
  }

  static void _toast(String text) {
    final ScaffoldMessengerState? messenger = messengerKey.currentState;
    if (messenger == null) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  /// 设备页取走当前待安装包；取走后清空通知值。
  static PluginPack? take() {
    final PluginPack? pack = pending.value;
    pending.value = null;
    return pack;
  }
}

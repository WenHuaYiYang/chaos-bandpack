import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';

import '../icon/device_target.dart';
import '../pack/chaos_plugin_pack.dart';
import '../protocol/cc_client.dart';
import '../protocol/ops.dart';
import 'delivery.dart';
import 'file_engine.dart';
import 'session.dart';

class InstalledNativePlugin {
  const InstalledNativePlugin._(this.slot, this.name, this.enabled, {this.id, this.deleting = false});

  final String slot;
  final String name;
  final bool enabled;
  final String? id;
  final bool deleting;
}

enum NativeLoadResult { ready, deferred, restart, failed, olderRelease, unconfirmed }

/// 插件包投递。和美化包共用 0x60..0x66 安装通道，只是 kind 不同。
///
/// 手环收到后落到 /data/chaos/plugins/<id>/，不会碰字体和图标目录，
/// 所以插件装坏了也不会影响已有的美化资源。
abstract final class PluginSync {
  static final _tenProName = RegExp(
    r'^(?:Xiaomi Smart Band|Mi Band|小米(?:智能)?手环)\s*10\s*Pro(?:[\s_-][0-9a-f]{4})?$',
    caseSensitive: false,
  );

  /// 返回不能安装的原因；null 表示可以装。
  static String? unavailableReason(
    ChaosSession session,
    DeviceTarget target,
  ) {
    if (target != DeviceTarget.tenPro) {
      return '插件目前只支持小米手环 10 Pro。';
    }
    if (!session.isReady || session.releasing || session.delivery == null) {
      return '请先在设备页连接手环。';
    }
    final device = session.connected;
    if (device == null || !_tenProName.hasMatch(device.name.trim())) {
      return '当前连接未识别为小米手环 10 Pro，不能安装插件。';
    }
    if (session.hello?.hasDelivery != true || session.hello?.androidCarrier != true) {
      return '手环上的 ChaosConnect 不支持资源安装，无法安装插件。';
    }
    return null;
  }

  /// 这份插件能不能装到当前固件上。机型或固件对不上就直接拒绝，
  /// 而不是装上去再在调用原生接口时崩。
  static String? compatibility(
    PluginPack pack,
    DeviceTarget target,
    String firmware,
  ) {
    final match = pack.targetFor(target, firmware);
    if (match != null) return null;
    final known = pack.targets
        .map((t) => '${t.device.label} $t.firmware')
        .join('、');
    return '这份插件支持的机型是 $known，当前设备是 ${target.label} $firmware。';
  }

  static Future<DeliveryTicket> send(
    ChaosSession session,
    PluginPack pack, {
    DeviceTarget target = DeviceTarget.tenPro,
    String firmware = '3.101.043',
    Set<PluginCapability>? granted,
    void Function(int sent, int total)? onProgress,
    void Function(DeliveryTicket)? onState,
  }) async {
    final reason = unavailableReason(session, target) ??
        compatibility(pack, target, firmware);
    if (reason != null) throw PluginPackError(reason);

    final delivery = session.delivery!;
    final access = await session.engine!.access();
    if (!session.isReady || session.releasing || !identical(session.delivery, delivery)) {
      throw const PluginPackError('连接已切换，请确认手环后再安装。');
    }
    if (access.authState == 1) {
      throw const PluginPackError('请先在手环上允许本次连接，再点「安装到手环」。');
    }
    if (!access.granted) {
      throw const PluginPackError('手环尚未授权本次连接，请检查手环上的连接权限。');
    }

    // 清单必须随包一起投递: 安装通道只搬文件, 不解释内容。手环靠 plugin.cfg
    // 才知道这份插件叫什么、入口是哪个文件、用户勾了哪些权限。没有它,
    // 文件落盘了但宿主永远认不出来（id/name 缺失会让装载直接失败）。
    final files = <String, Uint8List>{
      ...pack.files,
      manifestName: buildManifest(pack, granted: granted),
    };

    final result = await delivery.upload(
      kind: DeliveryKind.plugin,
      // 投递名走协议层短名（≤12 字节），不是界面显示名。中文显示名很容易超限
      // （"演示原生插件" 是 18 字节），直接用会报"投递名长度必须在 1~12 字节"。
      name: pack.deliveryName,
      files: files,
      onProgress: onProgress,
      onState: onState,
    );
    if (result.state != DeliveryState.done) {
      throw PluginPackError('手环没有确认安装完成：${DeliveryState.name(result.state)}。');
    }
    return result;
  }

  /// 宿主读的清单文件名。
  static const manifestName = 'plugin.cfg';

  /// 生成宿主清单（每行 `key=value`，UTF-8，无 BOM）。
  ///
  /// 字段：`id` / `name` / `kind` / `entry` / `granted` / `events`。
  /// `kind` 是两类插件的分界：`vm`（默认）走字节码装载，`native` 交给
  /// 原生插件探测（`/dev/chaos_plugin_NN`）。
  ///
  /// 格式必须和固件 `plugin_loader::value_of` 逐字节对上：它按行首找 `key=`，
  /// 读到换行或 NUL 为止。**不要**在这里加空格、引号或注释 —— 宿主不是
  /// JSON 解析器，它只认这一个形状。
  ///
  /// [granted] 是用户在授权对话框里勾选的集合；不传则按"仅普通能力、高危默认
  /// 不勾"处理，与对话框默认值一致。只会授予插件清单里真正声明过的能力，
  /// 对话框没法凭空多给。
  static Uint8List buildManifest(
    PluginPack pack, {
    Set<PluginCapability>? granted,
    String? entry,
  }) {
    final allow = granted ??
        <PluginCapability>{
          for (final c in pack.capabilities)
            if (!c.dangerous) c,
        };
    var mask = 0;
    for (final c in allow) {
      if (pack.capabilities.contains(c)) {
        mask |= 1 << c.index;
      }
    }
    var events = 0;
    for (final name in pack.events) {
      events |= PluginEvent.byName[name] ?? 0;
    }
    final target = pack.targets.where((t) => t.device == DeviceTarget.tenPro);
    final entryName = entry ??
        (target.isNotEmpty ? target.first.entry : pack.targets.first.entry);
    // kind 必须在 entry 之前：设备侧读到 kind=native 就不再读 entry，
    // 直接交给原生插件探测路径。
    final text = StringBuffer()
      ..write('id=')..write(pack.id)..write('\n')
      ..write('name=')..write(pack.name)..write('\n')
      ..write('kind=')..write(pack.kind.id)..write('\n')
      ..write('entry=')..write(entryName)..write('\n')
      ..write('version=')..write(pack.versionName)..write('\n')
      ..write('granted=')..write(mask)..write('\n')
      ..write('events=')..write(events)..write('\n');
    return Uint8List.fromList(utf8.encode(text.toString()));
  }

  static String readableError(Object error) {
    if (error is PluginPackError) return error.message;
    if (error is CcException) {
      if (error.detail.isNotEmpty) return error.detail;
      return switch (error.status) {
        CcStatus.exist => '同名插件已在手环。加载情况请查看「插件诊断」。',
        CcStatus.access => '手环尚未授权该操作，请检查连接权限。',
        CcStatus.busy => '手环正忙或插件槽位已满。',
        CcStatus.io => '手环读写插件文件失败。',
        CcStatus.noSpace => '手环存储空间不足。',
        CcStatus.crc => '插件文件校验失败。',
        _ => '手环返回 ${error.statusName}。',
      };
    }
    return error.toString().replaceFirst('Bad state: ', '');
  }

  static const _data = '/data/chaos';
  static const _plugins = '$_data/plugins';
  static final _slotName = RegExp(r'^(0[1-9]|[12][0-9]|3[0-2])$');

  static Future<List<CcEntry>> _listIfExists(FileEngine engine, String path) async {
    try {
      return await engine.listAll(path);
    } on CcException catch (error) {
      if (error.status != CcStatus.notFound) rethrow;
      return const [];
    }
  }

  static Future<List<InstalledNativePlugin>> installedNative(FileEngine engine) async {
    if (engine.hello?.hasNativePluginManagement == true) {
      return _nativeInventory(engine);
    }
    final installed = <InstalledNativePlugin>[];
    for (final slot in await _listIfExists(engine, _plugins)) {
      if (!slot.isDir || !_slotName.hasMatch(slot.name)) continue;
      final path = '$_plugins/${slot.name}';
      final files = await _listIfExists(engine, path);
      if (!files.any((file) => !file.isDir && file.name == 'plugin.ko')) continue;
      var name = '原生插件 ${slot.name}';
      if (files.any((file) => !file.isDir && file.name == manifestName)) {
        final manifest = utf8.decode(await engine.readFile('$path/$manifestName', limit: 512), allowMalformed: true);
        final displayName = RegExp(r'^name=([^\n\r]+)', multiLine: true).firstMatch(manifest)?.group(1);
        if (displayName != null) name = displayName;
      }
      final disabled = files.any((file) => !file.isDir && file.name == 'disabled' && file.size > 0);
      installed.add(InstalledNativePlugin._(slot.name, name, !disabled));
    }
    installed.sort((a, b) => a.slot.compareTo(b.slot));
    return installed;
  }

  static Future<List<InstalledNativePlugin>> _nativeInventory(FileEngine engine) async {
    final installed = <InstalledNativePlugin>[];
    var start = 1;
    while (start != 0) {
      final bytes = await engine.client.call(CcOp.nativePluginList, [start]);
      const invalid = PluginPackError('手环返回了不完整的插件列表。');
      if (bytes.isEmpty) throw invalid;
      final next = bytes[0];
      if (next != 0 && (next <= start || next > 32)) throw invalid;
      var cursor = 1;
      var lastSlot = start - 1;
      while (cursor < bytes.length) {
        if (bytes.length - cursor < 4) throw invalid;
        final slot = bytes[cursor++];
        final state = bytes[cursor++];
        final idLength = bytes[cursor++];
        final nameLength = bytes[cursor++];
        if (slot <= lastSlot || slot > 32 || (next != 0 && slot >= next) ||
            state > 2 || idLength == 0 || idLength > 32 || nameLength == 0 || nameLength > 48 ||
            idLength + nameLength > bytes.length - cursor) {
          throw invalid;
        }
        final id = String.fromCharCodes(bytes.sublist(cursor, cursor + idLength));
        cursor += idLength;
        final name = utf8.decode(bytes.sublist(cursor, cursor + nameLength), allowMalformed: true);
        cursor += nameLength;
        installed.add(InstalledNativePlugin._(
          slot.toString().padLeft(2, '0'), name, state == 0, id: id, deleting: state == 2,
        ));
        lastSlot = slot;
      }
      start = next;
    }
    return installed;
  }

  static Future<void> setNativeEnabled(FileEngine engine, InstalledNativePlugin plugin, bool enabled) async {
    if (plugin.id != null) {
      await _changeNative(engine, plugin, enabled ? 1 : 2);
      return;
    }
    final path = '$_plugins/${plugin.slot}';
    await engine.stat('$path/plugin.ko');
    await engine.writeFile('$path/disabled', enabled ? Uint8List(0) : Uint8List.fromList([1]));
  }

  static Future<void> deleteNative(FileEngine engine, InstalledNativePlugin plugin) =>
      _changeNative(engine, plugin, 3);

  static Future<void> loadNative(FileEngine engine, InstalledNativePlugin plugin) =>
      _changeNative(engine, plugin, 4);

  static Future<NativeLoadResult> waitForNativeLoad(FileEngine engine, String id) async {
    if (engine.hello?.hasNativePluginLiveLoad != true) return NativeLoadResult.deferred;
    final request = ascii.encode(id);
    final elapsed = Stopwatch()..start();
    while (elapsed.elapsed < const Duration(seconds: 20)) {
      try {
        final result = await engine.client.call(
          CcOp.nativePluginStatus, request, const Duration(seconds: 2),
        );
        switch (result.singleOrNull) {
          case 0: return NativeLoadResult.deferred;
          case 1: break;
          case 2: return NativeLoadResult.ready;
          case 3: return NativeLoadResult.restart;
          case 4: return NativeLoadResult.failed;
          case 5: return NativeLoadResult.olderRelease;
          default: return NativeLoadResult.unconfirmed;
        }
      } on CcException catch (error) {
        if (error.status != CcStatus.busy) return NativeLoadResult.unconfirmed;
      } on CcRequestTimeout {
        return NativeLoadResult.unconfirmed;
      } on StateError {
        return NativeLoadResult.unconfirmed;
      }
      await Future<void>.delayed(const Duration(milliseconds: 350));
    }
    return NativeLoadResult.unconfirmed;
  }

  static Future<void> _changeNative(FileEngine engine, InstalledNativePlugin plugin, int action) async {
    final id = plugin.id;
    if (id == null) throw const PluginPackError('请更新手环上的 Chaos 后再删除插件。');
    await engine.client.call(CcOp.nativePluginChange, [int.parse(plugin.slot), action, ...ascii.encode(id)]);
  }

  static Future<String> readDiagnostics(FileEngine engine) async {
    const logLimit = 4096;
    final report = StringBuffer();

    // 先问宿主自己的原生插件表：文件在不在、insmod 日志写了什么，
    // 都不等于宿主已经登记了这个插件。这一行才是入口是否存在的直接依据。
    try {
      final installed = await installedNative(engine);
      if (installed.isEmpty) {
        report.writeln('host.native=none');
      } else {
        report.writeln(
          'host.native=' +
              installed
                  .map((p) =>
                      '${p.slot}:${p.id ?? '-'}:${p.name}:${p.enabled ? 'enabled' : 'disabled'}')
                  .join(' | '),
        );
      }
    } catch (error) {
      report.writeln('host.native=error $error');
    }
    report.writeln();

    Future<void> addLog(String path) async {
      report.writeln(path);
      try {
        final bytes = await engine.readFile(path, limit: logLimit + 1);
        final text = utf8.decode(bytes.take(logLimit).toList(), allowMalformed: true).trim();
        report.writeln(text.isEmpty ? '日志为空' : text);
        if (bytes.length > logLimit) report.writeln('（仅显示前 4 KiB）');
      } on CcException catch (error) {
        if (error.status != CcStatus.notFound) rethrow;
        report.writeln('尚未生成');
      }
      report.writeln();
    }

    await addLog('$_data/plugins.state');
    await addLog('$_data/sup-insmod.log');
    await addLog('$_data/autostart.log');
    var found = false;
    for (final slot in await _listIfExists(engine, _plugins)) {
      if (!slot.isDir || !_slotName.hasMatch(slot.name)) continue;
      final path = '$_plugins/${slot.name}';
      final files = await _listIfExists(engine, path);
      final modules = files.where((file) => !file.isDir && file.name.endsWith('.ko'));
      if (modules.isEmpty) continue;
      found = true;
      for (final module in modules) {
        report.writeln('$path/${module.name}（${module.size} B）');
      }
      if (files.any((file) => !file.isDir && file.name == manifestName)) {
        try {
          final manifest = utf8.decode(
            await engine.readFile('$path/$manifestName', limit: 512),
            allowMalformed: true,
          );
          report.writeln('plugin.cfg:');
          report.writeln(manifest.trimRight());
        } catch (_) {
          report.writeln('plugin.cfg 读取失败');
        }
      } else {
        report.writeln('缺少 plugin.cfg');
      }
      if (files.any((file) => !file.isDir && file.name == 'disabled' && file.size > 0)) {
        report.writeln('已设为停用');
      }
      await addLog('$path/insmod.log');
    }
    if (!found) report.writeln('插件目录里没有原生模块文件。');
    return report.toString().trimRight();
  }

  static Future<String?> save(PluginPack pack) async {
    final bytes = await compute(_encode, pack);
    final fileName =
        'Chaos-plugin-${pack.id}-${_safeFileStem(pack.name)}.${PluginPack.extension}';
    final path = await FilePicker.platform.saveFile(
      dialogTitle: '保存插件包',
      fileName: fileName,
      type: Platform.isAndroid ? FileType.any : FileType.custom,
      allowedExtensions: Platform.isAndroid ? null : const [PluginPack.extension],
      bytes: bytes,
    );
    if (path != null && (Platform.isWindows || Platform.isLinux || Platform.isMacOS)) {
      await File(path).writeAsBytes(bytes, flush: true);
    }
    return path;
  }

  static Future<({List<PluginPack> packs, List<String> problems})?> pickMany() async {
    final selected = await FilePicker.platform.pickFiles(
      dialogTitle: '选择插件包',
      // Android 的 MIME 映射表不认识 .chx，让它显示全部文件；
      // 魔数、长度、摘要都由解码器自己校验。
      type: Platform.isAndroid ? FileType.any : FileType.custom,
      allowedExtensions: Platform.isAndroid ? null : const [PluginPack.extension],
      withReadStream: true,
      allowMultiple: true,
    );
    if (selected == null || selected.files.isEmpty) return null;
    final packs = <PluginPack>[];
    final problems = <String>[];
    final seen = <String>{};
    for (final file in selected.files) {
      try {
        if (file.size > PluginPack.maxBytes) {
          throw const PluginPackError('插件包太大，无法打开。');
        }
        final stream = file.readStream ??
            (file.path == null ? null : File(file.path!).openRead());
        final bytes = await readBounded(
          stream ?? (throw const PluginPackError('读不到插件包内容。')),
        );
        final pack = await compute(PluginPack.decode, bytes);
        if (seen.add(pack.id)) {
          packs.add(pack);
        } else {
          problems.add('「${file.name}」与另一份插件包的 ID 相同，已跳过。');
        }
      } catch (error) {
        final message = error is FileSystemException ? '无法读取插件包。' : readableError(error);
        problems.add('「${file.name}」$message');
      }
    }
    return (packs: packs, problems: problems);
  }

  @visibleForTesting
  static Future<Uint8List> readBounded(Stream<List<int>> stream) async {
    final data = BytesBuilder(copy: false);
    await for (final chunk in stream) {
      if (chunk.length > PluginPack.maxBytes - data.length) {
        throw const PluginPackError('插件包太大，无法打开。');
      }
      data.add(chunk);
    }
    return data.takeBytes();
  }

  static Uint8List _encode(PluginPack pack) => pack.encode();

  static String _safeFileStem(String name) {
    final safe = name.replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f]'), '_').trim();
    return safe.replaceFirst(RegExp(r'[ .]+$'), '');
  }
}

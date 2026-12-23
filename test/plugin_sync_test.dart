import 'dart:convert';
import 'dart:typed_data';

import 'package:chaos_connect/chaos/file_engine.dart';
import 'package:chaos_connect/chaos/plugin_sync.dart';
import 'package:chaos_connect/icon/device_target.dart';
import 'package:chaos_connect/pack/chaos_plugin_pack.dart';
import 'package:chaos_connect/protocol/cc_client.dart';
import 'package:chaos_connect/protocol/frame_link.dart';
import 'package:chaos_connect/protocol/ops.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_device.dart';

Uint8List code([int fill = 0]) {
  final out = Uint8List(16);
  out.setAll(0, <int>[0x43, 0x58, 0x42, 0x31]);
  out[4] = 0x01;
  out[15] = fill;
  return out;
}

PluginPack pack({
  List<PluginTarget>? targets,
  Set<PluginCapability>? capabilities,
}) {
  return PluginPack(
    id: 'demo',
    name: '演示',
    versionName: '1.0.0',
    targets: targets ??
        <PluginTarget>[
          const PluginTarget(
            device: DeviceTarget.tenPro,
            firmware: '3.101.043',
            entry: 'main.cxb',
          ),
        ],
    capabilities: capabilities ?? <PluginCapability>{PluginCapability.uiPage},
    events: const <String>{},
    files: <String, Uint8List>{'main.cxb': code()},
  );
}

void main() {
  test('机型与固件都匹配时才放行', () {
    final p = pack();
    expect(PluginSync.compatibility(p, DeviceTarget.tenPro, '3.101.043'), isNull);
  });

  test('固件补丁号不同就拒绝，并说明支持范围', () {
    final reason = PluginSync.compatibility(pack(), DeviceTarget.tenPro, '3.101.044');
    expect(reason, isNotNull);
    expect(reason, contains('3.101.043'));
    expect(reason, contains('3.101.044'));
  });

  test('免重启加载等待就绪，并区分失败和已驻留版本', () async {
    final (a, b) = LoopbackTransport.pair();
    final client = CcClient(a);
    final device = FakeDevice(b);
    addTearDown(() async {
      await client.close();
      await device.dispose();
    });
    final engine = FileEngine(client);
    await engine.handshake();
    expect(await PluginSync.waitForNativeLoad(engine, 's541launcher'), NativeLoadResult.deferred);
    expect(device.ops, isNot(contains(CcOp.nativePluginStatus)));
    device.nativeLoadReplies['s541launcher'] = [-1, 1, 2];
    device.nativeLoadReplies['floatingball'] = [3];
    device.nativeLoadReplies['blur-buffers'] = [4];
    device.nativeLoadReplies['cc-atlas'] = [5];
    await engine.handshake();
    expect(await PluginSync.waitForNativeLoad(engine, 's541launcher'), NativeLoadResult.ready);
    expect(await PluginSync.waitForNativeLoad(engine, 'floatingball'), NativeLoadResult.restart);
    expect(await PluginSync.waitForNativeLoad(engine, 'blur-buffers'), NativeLoadResult.failed);
    expect(await PluginSync.waitForNativeLoad(engine, 'cc-atlas'), NativeLoadResult.olderRelease);
  });

  test('机型不同也拒绝', () {
    final reason = PluginSync.compatibility(pack(), DeviceTarget.ninePro, '3.101.043');
    expect(reason, isNotNull);
  });

  test('多机型段时任一匹配即可', () {
    final p = pack(targets: <PluginTarget>[
      const PluginTarget(device: DeviceTarget.tenPro, firmware: '3.101.043', entry: 'main.cxb'),
      const PluginTarget(device: DeviceTarget.ninePro, firmware: '3.1.187', entry: 'main.cxb'),
    ]);
    expect(PluginSync.compatibility(p, DeviceTarget.ninePro, '3.1.187'), isNull);
    expect(PluginSync.compatibility(p, DeviceTarget.ninePro, '3.101.043'), isNotNull);
  });

  test('错误文案不会把内部异常原样抛给用户', () {
    final text = PluginSync.readableError(const PluginPackError('手环没有完成安装'));
    expect(text, '手环没有完成安装');
    expect(text, isNot(contains('Exception')));
  });

  test('同名插件提示保留已有安装并查看诊断', () {
    final error = CcException(CcOp.deliveryOpenFile, CcStatus.exist);
    expect(PluginSync.readableError(error), contains('插件诊断'));
  });

  test('诊断报告包含已落盘模块、缺失日志及有上限的日志内容', () async {
    final (a, b) = LoopbackTransport.pair();
    final client = CcClient(a);
    final device = FakeDevice(b);
    addTearDown(() async {
      await client.close();
      await device.dispose();
    });
    final engine = FileEngine(client);
    await engine.handshake();
    const data = '/data/chaos';
    const plugins = '$data/plugins';
    device.dirs.addAll([plugins, '$plugins/01', '$plugins/02']);
    device.files['$data/plugins.state'] = Uint8List.fromList(utf8.encode('p00=fail\n'));
    device.files['$plugins/01/plugin.ko'] = Uint8List(2336);
    device.files['$plugins/02/main.cxb'] = code();
    device.files['$plugins/01/insmod.log'] =
        Uint8List.fromList(utf8.encode('insmod: error\n${'x' * 5000}'));

    final report = await PluginSync.readDiagnostics(engine);

    expect(report, contains('$data/plugins.state\np00=fail'));
    expect(report, contains('$data/sup-insmod.log\n尚未生成'));
    expect(report, contains('$plugins/01/plugin.ko（2336 B）'));
    expect(report, contains('$plugins/01/insmod.log\ninsmod: error'));
    expect(report, contains('仅显示前 4 KiB'));
    expect(report, isNot(contains('$plugins/02/insmod.log')));
  });

  test('读取流有上限，超过就中止', () async {
    final big = Stream<List<int>>.fromIterable(<List<int>>[
      List<int>.filled(PluginPack.maxBytes, 0),
      <int>[1, 2, 3],
    ]);
    expect(
      () => PluginSync.readBounded(big),
      throwsA(isA<PluginPackError>()),
    );
  });

  test('停用和重新启用原生插件会保留模块和清单', () async {
    final (a, b) = LoopbackTransport.pair();
    final client = CcClient(a);
    final device = FakeDevice(b);
    addTearDown(() async {
      await client.close();
      await device.dispose();
    });
    final engine = FileEngine(client);
    await engine.handshake();
    const parent = '/data/chaos/plugins';
    const slot = '$parent/03';
    device.dirs.addAll([parent, slot, '$parent/04']);
    final module = Uint8List(210096);
    final manifest = Uint8List.fromList(utf8.encode('name=灵动点\nkind=native\n'));
    device.files['$slot/plugin.ko'] = module;
    device.files['$slot/plugin.cfg'] = manifest;
    device.files['$parent/04/main.cxb'] = code();

    final plugin = (await PluginSync.installedNative(engine)).single;
    expect(plugin.name, '灵动点');
    expect(plugin.slot, '03');
    expect(plugin.enabled, isTrue);
    await PluginSync.setNativeEnabled(engine, plugin, false);
    expect((await PluginSync.installedNative(engine)).single.enabled, isFalse);
    expect(await PluginSync.readDiagnostics(engine), contains('已设为停用'));

    await PluginSync.setNativeEnabled(engine, plugin, true);
    expect((await PluginSync.installedNative(engine)).single.enabled, isTrue);
    expect(device.files['$slot/disabled'], isEmpty);
    expect(device.files['$slot/plugin.ko'], same(module));
    expect(device.files['$slot/plugin.cfg'], same(manifest));
  });

  test('新版固件批量返回插件列表，操作携带槽位和插件 ID', () async {
    final (a, b) = LoopbackTransport.pair();
    final client = CcClient(a);
    final device = FakeDevice(b);
    addTearDown(() async {
      await client.close();
      await device.dispose();
    });
    List<int> entry(int slot, int state, String id, String name) {
      final title = utf8.encode(name);
      return [slot, state, id.length, title.length, ...ascii.encode(id), ...title];
    }
    device.nativePluginPages[1] = Uint8List.fromList([
      17, ...entry(1, 0, 'floatingball', '灵动点'), ...entry(3, 2, 'cc-atlas', '按钮图集'),
    ]);
    device.nativePluginPages[17] = Uint8List.fromList([
      0, ...entry(18, 1, 's541launcher', 'Super Launcher'),
    ]);
    final engine = FileEngine(client);
    await engine.handshake();
    final plugins = await PluginSync.installedNative(engine);
    expect(plugins.map((p) => p.slot), ['01', '03', '18']);
    expect(plugins.map((p) => p.name), ['灵动点', '按钮图集', 'Super Launcher']);
    expect(plugins.map((p) => p.enabled), [true, false, false]);
    expect(plugins[1].deleting, isTrue);
    expect(device.ops, [CcOp.hello, CcOp.nativePluginList, CcOp.nativePluginList]);

    await PluginSync.setNativeEnabled(engine, plugins.first, false);
    await PluginSync.deleteNative(engine, plugins[1]);
    await PluginSync.setNativeEnabled(engine, plugins.last, true);
    expect(device.nativePluginChanges, [
      [1, 2, ...'floatingball'.codeUnits],
      [3, 3, ...'cc-atlas'.codeUnits],
      [18, 1, ...'s541launcher'.codeUnits],
    ]);
  });

  // ---- 清单（plugin.cfg）生成：宿主的 value_of 只认这一个形状 ----

  test('清单字段与固件解析口径一致', () {
    final text = utf8.decode(PluginSync.buildManifest(pack()));
    expect(text, contains('id=demo\n'));
    expect(text, contains('name=演示\n'));
    expect(text, contains('entry=main.cxb\n'));
    expect(text, contains('granted='));
    expect(text, contains('events=0\n'));
    // 固件按行首找 key=，读到换行止。多一个空格就会解析成带空格的值。
    for (final line in text.split('\n').where((l) => l.isNotEmpty)) {
      expect(line.contains('='), isTrue, reason: '每行都是 key=value: $line');
      expect(line.trimLeft(), line, reason: '行首不能有空白: $line');
    }
  });

  test('清单的 granted 位序与 PluginCapability 枚举一致', () {
    // 只勾 ui.page(bit0) + chaos.config(bit2) = 5
    // pack() 默认只声明 ui.page；要测 chaos.config 的位，先把它声明上。
    final text = utf8.decode(PluginSync.buildManifest(
      pack(capabilities: <PluginCapability>{
        PluginCapability.uiPage,
        PluginCapability.chaosConfig,
      }),
      granted: <PluginCapability>{
        PluginCapability.uiPage,
        PluginCapability.chaosConfig,
      },
    ));
    expect(text, contains('granted=5'));
  });

  test('清单不授予插件未声明的能力', () {
    // 插件只声明 ui.page，对话框却传来 fs.write（高危）—— 必须被过滤掉
    final text = utf8.decode(PluginSync.buildManifest(
      pack(capabilities: <PluginCapability>{PluginCapability.uiPage}),
      granted: <PluginCapability>{
        PluginCapability.uiPage,
        PluginCapability.fsWrite,
      },
    ));
    expect(text, contains('granted=1'), reason: '只有 ui.page 生效');
  });

  test('清单默认不勾高危能力', () {
    final text = utf8.decode(PluginSync.buildManifest(
      pack(capabilities: <PluginCapability>{
        PluginCapability.uiPage,
        PluginCapability.fsWrite,
      }),
    ));
    // ui.page = bit0 = 1；fs.write 默认不勾
    expect(text, contains('granted=1'));
  });

  test('清单的 events 位与 PluginEvent 一致', () {
    final p = PluginPack(
      id: 'demo',
      name: '演示',
      versionName: '1.0.0',
      targets: <PluginTarget>[
        const PluginTarget(
          device: DeviceTarget.tenPro,
          firmware: '3.101.043',
          entry: 'main.cxb',
        ),
      ],
      capabilities: <PluginCapability>{PluginCapability.uiPage},
      events: <String>{'screen', 'battery'},
      files: <String, Uint8List>{'main.cxb': code()},
    );
    final text = utf8.decode(PluginSync.buildManifest(p));
    // screen = 1<<0, battery = 1<<3 => 9
    expect(text, contains('events=9'));
  });

  test('清单文件名就是宿主读的那个', () {
    expect(PluginSync.manifestName, 'plugin.cfg');
  });

  test('读取流在限额内正常拼装', () async {
    final data = await PluginSync.readBounded(
      Stream<List<int>>.fromIterable(<List<int>>[
        <int>[1, 2],
        <int>[3, 4],
      ]),
    );
    expect(data, <int>[1, 2, 3, 4]);
  });
}

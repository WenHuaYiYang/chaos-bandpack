import 'dart:convert';
import 'dart:typed_data';

import 'package:chaos_connect/icon/device_target.dart';
import 'package:chaos_connect/pack/chaos_plugin_pack.dart';
import 'package:flutter_test/flutter_test.dart';

/// 最小的合法字节码：CXB1 头 + 一个 HALT。
Uint8List code([int fill = 0]) {
  final out = Uint8List(16);
  out.setAll(0, <int>[0x43, 0x58, 0x42, 0x31]);
  out[4] = 0x01;
  out[8] = 0x01;
  out[9] = 0xff;
  out[15] = fill;
  return out;
}

PluginPack pack({
  String id = 'demo',
  String name = '演示',
  String versionName = '1.0.0',
  List<PluginTarget>? targets,
  Set<PluginCapability>? capabilities,
  Set<String> events = const <String>{},
  Map<String, Uint8List>? files,
}) {
  return PluginPack(
    id: id,
    name: name,
    versionName: versionName,
    targets: targets ??
        <PluginTarget>[
          const PluginTarget(
            device: DeviceTarget.tenPro,
            firmware: '3.101.043',
            entry: 'main.cxb',
          ),
        ],
    capabilities: capabilities ?? <PluginCapability>{PluginCapability.uiPage},
    events: events,
    files: files ?? <String, Uint8List>{'main.cxb': code()},
  );
}

void main() {
  test('往返：编码后能原样解回来', () {
    final original = pack(
      capabilities: <PluginCapability>{
        PluginCapability.uiPage,
        PluginCapability.uiCard,
        PluginCapability.chaosConfig,
      },
      events: <String>{'screen', 'battery'},
      files: <String, Uint8List>{'main.cxb': code(), 'icon.png': Uint8List.fromList(<int>[1, 2, 3])},
    );
    final decoded = PluginPack.decode(original.encode());
    expect(decoded.id, 'demo');
    expect(decoded.name, '演示');
    expect(decoded.versionName, '1.0.0');
    expect(decoded.capabilities, original.capabilities);
    expect(decoded.events, original.events);
    expect(decoded.files.keys.toList(), <String>['icon.png', 'main.cxb']);
    expect(decoded.encode(), original.encode());
  });

  test('魔数识别不看扩展名', () {
    final bytes = pack().encode();
    expect(PluginPack.recognizes(bytes), isTrue);
    expect(PluginPack.recognizes(Uint8List.fromList(<int>[0x43, 0x48, 0x50, 0x31])), isFalse);
    expect(PluginPack.recognizes(Uint8List(2)), isFalse);
  });

  test('机型+固件精确匹配，不做范围判断', () {
    final p = pack(
      targets: <PluginTarget>[
        const PluginTarget(device: DeviceTarget.tenPro, firmware: '3.101.043', entry: 'main.cxb'),
        const PluginTarget(device: DeviceTarget.ninePro, firmware: '3.1.187', entry: 'main.cxb'),
      ],
    );
    expect(p.targetFor(DeviceTarget.tenPro, '3.101.043'), isNotNull);
    expect(p.targetFor(DeviceTarget.ninePro, '3.1.187'), isNotNull);
    // 同一个机型，补丁号不同也必须不匹配。
    expect(p.targetFor(DeviceTarget.tenPro, '3.101.044'), isNull);
    expect(p.targetFor(DeviceTarget.ninePro, '3.101.043'), isNull);
  });

  test('高危能力有明确标记', () {
    expect(PluginCapability.uiPage.dangerous, isFalse);
    expect(PluginCapability.chaosConfig.dangerous, isFalse);
    expect(PluginCapability.eventSubscribe.dangerous, isFalse);
    for (final c in <PluginCapability>[
      PluginCapability.fsWrite,
      PluginCapability.shellExec,
      PluginCapability.settingsWrite,
      PluginCapability.capture,
      PluginCapability.radio,
      PluginCapability.appsRead,
    ]) {
      expect(c.dangerous, isTrue, reason: c.id);
    }
  });

  test('拒绝非法 ID、名称与版本号', () {
    expect(() => pack(id: 'Demo'), throwsA(isA<PluginPackError>()));
    expect(() => pack(id: 'a'), throwsA(isA<PluginPackError>()));
    expect(() => pack(id: 'demo_x'), throwsA(isA<PluginPackError>()));
    expect(() => pack(name: ''), throwsA(isA<PluginPackError>()));
    expect(() => pack(name: 'x' * 25), throwsA(isA<PluginPackError>()));
    expect(() => pack(versionName: 'v1'), throwsA(isA<PluginPackError>()));
    expect(() => pack(versionName: '1'), throwsA(isA<PluginPackError>()));
  });

  // 回归：投递名和显示名是两个不同上限，混用会直接装不上。
  // 固件侧是 pack_name[13]（12 字节 + NUL），索引行也只有 12 个字符位，
  // 所以"演示原生插件"这种 18 字节的中文名当投递名会被拒：
  // 「投递名长度必须在 1~12 个 UTF-8 字节」。
  group('投递名 ≤12 字节（与固件 pack_name[13] 对齐）', () {
    test('短 id 直接用 id，不用显示名', () {
      final p = pack(id: 'demoplug', name: '演示原生插件');
      expect(utf8.encode(p.name).length, 18); // 显示名确实超限
      expect(p.deliveryName, 'demoplug');
      expect(utf8.encode(p.deliveryName).length, lessThanOrEqualTo(12));
    });

    test('各种中文显示名都不影响投递名', () {
      for (final name in <String>['演示插件', '演示原生插件', '我的第一个插件', 'x' * 24]) {
        final p = pack(id: 'demo', name: name);
        expect(
          utf8.encode(p.deliveryName).length,
          lessThanOrEqualTo(PluginPack.deliveryNameMaxBytes),
          reason: name,
        );
        expect(p.deliveryName, isNotEmpty, reason: name);
      }
    });

    test('id 本身超 12 字节时按字节截断（id 全是 ASCII，不会切坏序列）', () {
      // id 允许到 32 位；13 个 ASCII 字符就会超 12。
      final p = pack(id: 'abcdefghijklmnopqrstuvwxyz012345', name: 'x');
      final bytes = utf8.encode(p.deliveryName);
      expect(bytes.length, lessThanOrEqualTo(PluginPack.deliveryNameMaxBytes));
      expect(utf8.decode(bytes), p.deliveryName); // 仍是合法 UTF-8
      expect(p.deliveryName, 'abcdefghijkl'); // 前 12 个 ASCII 字符
    });

    test('id 是纯 ASCII，所以投递名永不含多字节字符', () {
      // 这条约束让截断可以安全地按字符做。_idPattern 只允许 [a-z0-9-]。
      final p = pack(id: 'a-b-c-d-e-f-g-h', name: '中文名字');
      for (final rune in p.deliveryName.runes) {
        expect(rune, lessThan(128), reason: '投递名必须是纯 ASCII');
      }
      expect(p.deliveryName.length, lessThanOrEqualTo(12));
    });
  });

  test('拒绝缺入口、非 cxb 入口、重复机型段', () {
    expect(
      () => pack(files: <String, Uint8List>{'other.cxb': code()}),
      throwsA(isA<PluginPackError>()),
    );
    expect(
      () => pack(files: <String, Uint8List>{'main.bin': code()}),
      throwsA(isA<PluginPackError>()),
    );
    expect(
      () => pack(targets: <PluginTarget>[
        const PluginTarget(device: DeviceTarget.tenPro, firmware: '3.101.043', entry: 'main.cxb'),
        const PluginTarget(device: DeviceTarget.tenPro, firmware: '3.101.043', entry: 'main.cxb'),
      ]),
      throwsA(isA<PluginPackError>()),
    );
  });

  test('拒绝缺少 CXB1 头的入口', () {
    final fake = Uint8List(16);
    fake[0] = 0x00;
    expect(
      () => pack(files: <String, Uint8List>{'main.cxb': fake}),
      throwsA(isA<PluginPackError>()),
    );
  });

  test('拒绝未知能力与未知事件', () {
    expect(
      () => PluginPack.decode(pack().encode()),
      returnsNormally,
    );
    // 直接改清单里的能力字符串，必须被拒。
    final bytes = pack().encode();
    final text = utf8.decode(Uint8List.sublistView(bytes, 8, 8 + ByteData.sublistView(bytes).getUint32(4, Endian.little)));
    final broken = text.replaceFirst('"ui.page"', '"ui.unknown"');
    final manifest = utf8.encode(broken);
    final patched = Uint8List.fromList(<int>[...bytes.sublist(0, 4), ...manifest.length.toBytes(), ...manifest, ...bytes.sublist(8 + ByteData.sublistView(bytes).getUint32(4, Endian.little))]);
    expect(() => PluginPack.decode(patched), throwsA(isA<PluginPackError>()));
  });

  test('拒绝被篡改的素材字节', () {
    final bytes = pack().encode();
    final copy = Uint8List.fromList(bytes);
    copy[copy.length - 1] ^= 0xff;
    expect(() => PluginPack.decode(copy), throwsA(isA<PluginPackError>()));
  });

  test('拒绝截断、尾部多余字节与错误魔数', () {
    final bytes = pack().encode();
    expect(() => PluginPack.decode(Uint8List.sublistView(bytes, 0, bytes.length - 1)), throwsA(isA<PluginPackError>()));
    expect(() => PluginPack.decode(Uint8List.fromList(<int>[...bytes, 0])), throwsA(isA<PluginPackError>()));
    final wrong = Uint8List.fromList(bytes);
    wrong[0] = 0x58;
    expect(() => PluginPack.decode(wrong), throwsA(isA<PluginPackError>()));
    expect(() => PluginPack.decode(Uint8List(4)), throwsA(isA<PluginPackError>()));
  });

  test('拒绝非规范清单（多余空白）', () {
    final bytes = pack().encode();
    final size = ByteData.sublistView(bytes).getUint32(4, Endian.little);
    final text = utf8.decode(Uint8List.sublistView(bytes, 8, 8 + size));
    final spaced = text.replaceFirst('{"version"', '{ "version"');
    final manifest = utf8.encode(spaced);
    final patched = Uint8List.fromList(<int>[...bytes.sublist(0, 4), ...manifest.length.toBytes(), ...manifest, ...bytes.sublist(8 + size)]);
    expect(() => PluginPack.decode(patched), throwsA(isA<PluginPackError>()));
  });

  test('文件大小上限', () {
    expect(PluginPack.maxBytes, greaterThan(0));
    expect(PluginPack.maxCodeBytes, 64 * 1024);
    final huge = Uint8List(PluginPack.maxBytes + 1);
    expect(() => PluginPack.decode(huge), throwsA(isA<PluginPackError>()));
  });
}

extension on int {
  List<int> toBytes() => <int>[this & 0xff, (this >> 8) & 0xff, (this >> 16) & 0xff, (this >> 24) & 0xff];
}

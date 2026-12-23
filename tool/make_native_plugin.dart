// 生成原生插件包（.chx，kind=native），用于手机端投递到真机测试。
//
// 与 make_demo_plugin.dart 的区别：那个生成的是 VM 插件（入口是 .cxb 字节码），
// 这个生成的是原生插件（入口是 .ko 内核模块）。两者共用同一套 .chx 容器和
// 同一条安装通道，只在清单的 kind= 字段和入口文件类型上不同。
//
// 用法：
//   dart run tool/make_native_plugin.dart <plugin.ko> <输出目录> [id 名称 版本]
//
// 产物：chaos-plugin-<id>-<ver>.chx

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:chaosconnect/icon/device_target.dart';
import 'package:chaosconnect/pack/chaos_plugin_pack.dart';

void main(List<String> args) {
  if (args.length != 2 && args.length != 5) {
    stderr.writeln('用法: dart run tool/make_native_plugin.dart <plugin.ko> <输出目录> [id 名称 版本]');
    exit(2);
  }
  final koPath = args[0];
  final outDir = Directory(args[1]);
  final id = args.length == 5 ? args[2] : 'demoplug';
  final name = args.length == 5 ? args[3] : '演示原生插件';
  final version = args.length == 5 ? args[4] : '1.0.0';
  outDir.createSync(recursive: true);

  final koFile = File(koPath);
  if (!koFile.existsSync()) {
    stderr.writeln('找不到 $koPath');
    exit(1);
  }
  final bytes = koFile.readAsBytesSync();

  // ELF 头校验：.ko 必须是 ET_REL。手机端和固件端都会再校验一次，
  // 这里先挡一道，避免把明显不是模块的文件打进包里。
  if (bytes.length < 20 ||
      bytes[0] != 0x7F ||
      bytes[1] != 0x45 ||
      bytes[2] != 0x4C ||
      bytes[3] != 0x46) {
    stderr.writeln('$koPath 不是 ELF 文件（.ko 必须是 ELF 模块）');
    exit(1);
  }
  final eType = bytes[16] | (bytes[17] << 8);
  if (eType != 1) {
    // 1 = ET_REL（可重定位），这是内核模块的正确类型。
    stderr.writeln('$koPath 不是 ET_REL（e_type=$eType），'
        '可能不是可加载的内核模块');
    exit(1);
  }

  final pack = PluginPack(
    id: id,
    name: name,
    versionName: version,
    kind: PluginKind.native,
    targets: const [
      PluginTarget(
        device: DeviceTarget.tenPro,
        firmware: '3.101.043',
        entry: 'plugin.ko',
      ),
    ],
    // 原生插件的能力由它自己直接调固件，不走 VM 的能力位门。
    // 这里声明 0 是刻意的：本样本只注册节点、不碰任何系统状态。
    capabilities: const {},
    events: const {},
    files: {
      'plugin.ko': Uint8List.fromList(bytes),
    },
  );

  // 往返自检：用同一个解码器读回来，确保产物真的能被手机端接受。
  final encoded = pack.encode();
  final round = PluginPack.decode(encoded);
  if (round.id != pack.id ||
      round.kind != PluginKind.native ||
      round.files['plugin.ko']?.length != bytes.length) {
    stderr.writeln('自检失败：编码/解码往返不一致');
    exit(1);
  }
  // 投递名必须 ≤12 字节（固件 pack_name[13]），否则安装时报
  // 「投递名长度必须在 1~12 个 UTF-8 字节」。显示名可以到 24 字节, 两者不同。
  final deliveryBytes = utf8.encode(round.deliveryName).length;
  if (deliveryBytes < 1 || deliveryBytes > PluginPack.deliveryNameMaxBytes) {
    stderr.writeln('自检失败：投递名 "${round.deliveryName}" 是 $deliveryBytes 字节, '
        '超出 1~${PluginPack.deliveryNameMaxBytes} 的限制');
    exit(1);
  }

  final out = File('${outDir.path}/chaos-plugin-$id-$version.chx');
  out.writeAsBytesSync(encoded);

  stdout.writeln('已生成 ${out.path} (${encoded.length} 字节)');
  stdout.writeln('  id=${round.id} name=${round.name} kind=${round.kind.id}');
  stdout.writeln('  投递名=${round.deliveryName} ($deliveryBytes 字节)');
  stdout.writeln('  entry=${round.targets.first.entry} '
      '(${bytes.length} B)');
  stdout.writeln('  device=${round.targets.first.device.label} '
      'firmware=${round.targets.first.firmware}');
}

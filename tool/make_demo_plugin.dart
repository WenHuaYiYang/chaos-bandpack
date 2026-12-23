// 生成一份用于真机/模拟器验证的演示插件包（.chx）。
//
// 为什么要有这个脚本：仓库里此前**没有任何 .chx**，只有 _deploy/demo01 下
// 手搓的 plugin.cfg + main.cxb（那是直接摆进 /data 的调试残留）。
// 要验证"手机上选包 -> 投递 -> 手环装出来"这条链路，必须有真正走
// PluginPack 编码器的包 —— 手写字节流会绕过校验，测不出真实行为。
//
// 用法：
//   dart run tool/make_demo_plugin.dart <输出目录>
//
// 产物：chaos-plugin-demo-1.0.0.chx
import 'dart:io';
import 'dart:typed_data';

import 'package:chaosconnect/icon/device_target.dart';
import 'package:chaosconnect/pack/chaos_plugin_pack.dart';

/// 与 _deploy/demo01/main.cxb 逐字节相同的一份字节码。
///
/// 指令流（5 字节定长：opcode + u32 LE）：
///   PUSH 0x2B  / UI_SECTION 0      -> 分组标题「演示插件」
///   PUSH 0x38  / UI_SWITCH 0x0100  -> 开关行「开关」，动作号 = 1
///   PUSH 0x3F  / UI_ROW   0x0200   -> 普通行「状态」，动作号 = 2
///   HALT
/// 字符串池从 0x2B 起，NUL 分隔：演示插件 / 开关 / 状态。
///
/// UI_SWITCH 的 imm = id<<8 | state：id=1、state=0（初始关）。
/// UI_ROW 的 imm = kind<<8 | id：kind=2(ROW)、id=2。
const _demoBytecode = <int>[
  0x43, 0x58, 0x42, 0x31, 0x01, 0x00, 0x00, 0x00, // CXB1 + 版本 1 + 保留
  0x01, 0x2B, 0x00, 0x00, 0x00, 0x40, 0x00, 0x00, // PUSH 0x2B ; UI_SECTION 0
  0x00, 0x00, 0x01, 0x38, 0x00, 0x00, 0x00, 0x43, // ... PUSH 0x38 ; UI_SWITCH
  0x00, 0x01, 0x00, 0x00, 0x01, 0x3F, 0x00, 0x00, // imm=0x0100 ; PUSH 0x3F
  0x00, 0x42, 0x00, 0x02, 0x00, 0x00, 0xFF, 0x00, // UI_ROW imm=0x0200 ; HALT
  0x00, 0x00, 0x00,
  // 字符串池
  0xE6, 0xBC, 0x94, 0xE7, 0xA4, 0xBA, 0xE6, 0x8F, 0x92, 0xE4, 0xBB, 0xB6, 0x00, // 演示插件
  0xE5, 0xBC, 0x80, 0xE5, 0x85, 0xB3, 0x00,                                     // 开关
  0xE7, 0x8A, 0xB6, 0xE6, 0x80, 0x81, 0x00,                                     // 状态
];

void main(List<String> args) {
  final outDir = Directory(args.isEmpty ? '.' : args.first);
  outDir.createSync(recursive: true);

  final pack = PluginPack(
    id: 'demo',
    name: '演示插件',
    versionName: '1.0.0',
    targets: const [
      PluginTarget(
        device: DeviceTarget.tenPro,
        firmware: '3.101.043',
        entry: 'main.cxb',
      ),
    ],
    // ui.page：注册页面（设置页入口 / 插件页）
    // chaos.config：读写自己的 KV（开关状态要能存住）
    // 不给 ui.card：首页卡片槽只有一个，先验页面这条主路径。
    capabilities: const {PluginCapability.uiPage, PluginCapability.chaosConfig},
    events: const {},
    files: {
      'main.cxb': Uint8List.fromList(_demoBytecode),
    },
  );

  // 自检：用同一份解码器读回来，确保产物真的能被手机端接受。
  final bytes = pack.encode();
  final round = PluginPack.decode(bytes);
  if (round.id != pack.id || round.files['main.cxb']?.length != _demoBytecode.length) {
    stderr.writeln('自检失败：编码/解码往返不一致');
    exit(1);
  }

  final file = File('${outDir.path}/chaos-plugin-demo-1.0.0.chx');
  file.writeAsBytesSync(bytes);
  stdout.writeln('已生成 ${file.path} (${bytes.length} 字节)');
  stdout.writeln('  id=${round.id} name=${round.name} '
      'caps=${round.capabilities.map((c) => c.name).join(",")}');
  stdout.writeln('  entry=${round.targets.first.entry} '
      'device=${round.targets.first.device.label} '
      'firmware=${round.targets.first.firmware}');
}

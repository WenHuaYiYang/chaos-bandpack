import 'dart:async';
import 'dart:typed_data';

import 'package:chaos_connect/icon/device_target.dart';
import 'package:chaos_connect/pack/chaos_plugin_pack.dart';
import 'package:chaos_connect/ui/component/feedback_banner.dart';
import 'package:chaos_connect/ui/component/plugin_install_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

PluginInstallChoice _choice(String id, {String? disabledReason}) => (
      pack: PluginPack(
        id: id,
        name: id,
        versionName: '1.0.0',
        kind: PluginKind.native,
        targets: const [
          PluginTarget(
              device: DeviceTarget.tenPro,
              firmware: '3.101.043',
              entry: 'plugin.ko'),
        ],
        capabilities: const {},
        events: const {},
        files: {
          'plugin.ko': Uint8List(52)..setRange(0, 4, [0x7f, 0x45, 0x4c, 0x46])
        },
      ),
      profile: null,
      disabledReason: disabledReason,
    );

Future<void> _open(WidgetTester tester, PluginInstallSheet sheet) async {
  await tester.pumpWidget(MaterialApp(
    home: Builder(
      builder: (context) => Scaffold(
        body: TextButton(
          onPressed: () => showModalBottomSheet<ActionFeedback>(
            context: context,
            isScrollControlled: true,
            useSafeArea: true,
            isDismissible: false,
            enableDrag: false,
            showDragHandle: false,
            builder: (_) => sheet,
          ),
          child: const Text('打开目录'),
        ),
      ),
    ),
  ));
  await tester.tap(find.text('打开目录'));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('从底部多选后逐项发送，中间一项失败仍处理后续', (tester) async {
    final calls = <String>[];
    final first = Completer<ActionFeedback>();
    await _open(
        tester,
        PluginInstallSheet(
          title: '官方插件',
          plugins: [
            _choice('app-manager'),
            _choice('file-manager'),
            _choice('bluetooth-pan', disabledReason: '请先更新手环'),
          ],
          unavailableReason: null,
          canContinue: () => true,
          install: (_, pack, progress) async {
            calls.add(pack.id);
            progress((label: '正在传输', fraction: 0.5));
            if (pack.id == 'file-manager') return first.future;
            return const ActionFeedback.success('应用管理已加载。');
          },
        ));
    final installButton = tester
        .widget<FilledButton>(find.widgetWithText(FilledButton, '安装所选插件'));
    expect(installButton.onPressed, isNull);
    expect(
        tester
            .widget<CheckboxListTile>(
                find.byKey(const ValueKey('bluetooth-pan')))
            .onChanged,
        isNull);
    final sheet = tester.getRect(find.byType(PluginInstallSheet));
    final bottom = tester.getBottomLeft(find.byType(Scaffold)).dy;
    expect(sheet.bottom, bottom);
    expect(sheet.height / bottom, closeTo(0.6, 0.001));

    await tester.tap(find.byKey(const ValueKey('file-manager')));
    await tester.tap(find.byKey(const ValueKey('app-manager')));
    await tester.pump();
    await tester.tap(find.text('安装所选 2 项'));
    await tester.pump();
    expect(calls, ['file-manager']);
    expect(find.textContaining('1/2 · file-manager'), findsOneWidget);

    final handle = find.bySemanticsLabel('调整抽屉高度');
    await tester.drag(handle, const Offset(0, -80));
    await tester.pump();
    expect(tester.getSize(find.byType(PluginInstallSheet)).height,
        greaterThan(sheet.height));
    expect(calls, ['file-manager']);
    expect(find.textContaining('1/2 · file-manager'), findsOneWidget);

    first.complete(const ActionFeedback.error('文件管理器校验失败。'));
    await tester.pumpAndSettle();
    expect(calls, ['file-manager', 'app-manager']);
    expect(find.text('已安装 1 项，失败 1 项。'), findsOneWidget);
    expect(find.text('文件管理器校验失败。'), findsOneWidget);
    expect(find.text('应用管理已加载。'), findsOneWidget);
  });

  testWidgets('连接切换后不把剩余导入包发送到新设备', (tester) async {
    var connected = true;
    final calls = <String>[];
    final active = Completer<ActionFeedback?>();
    await _open(
        tester,
        PluginInstallSheet(
          title: '导入插件包',
          plugins: [_choice('one'), _choice('two')],
          unavailableReason: null,
          preselect: true,
          canContinue: () => connected,
          install: (_, pack, progress) {
            calls.add(pack.id);
            return active.future;
          },
        ));
    await tester.tap(find.text('安装所选 2 项'));
    await tester.pump();
    connected = false;
    active.complete(null);
    await tester.pumpAndSettle();
    expect(calls, ['one']);
    expect(find.textContaining('连接已断开'), findsWidgets);
    expect(find.text('未开始'), findsOneWidget);
  });

  testWidgets('顶部横条调整抽屉高度，列表滚动与已选插件保持独立', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(400, 800);
    tester.view.padding = const FakeViewPadding(top: 24, bottom: 24);
    addTearDown(tester.view.reset);
    await _open(
      tester,
      PluginInstallSheet(
        title: '官方插件',
        plugins: [for (var i = 1; i <= 20; i++) _choice('plugin-$i')],
        unavailableReason: null,
        canContinue: () => true,
        install: (_, __, ___) async => null,
      ),
    );

    final sheet = find.byType(PluginInstallSheet);
    final handle = find.bySemanticsLabel('调整抽屉高度');
    expect(tester.getSize(sheet).height, 480);
    await tester.tap(find.byKey(const ValueKey('plugin-1')));
    await tester.pump();

    await tester.drag(handle, const Offset(0, -400));
    await tester.pumpAndSettle();
    expect(tester.getRect(sheet).top, 24);
    expect(tester.getRect(sheet).bottom, 800);

    final scroll = tester.state<ScrollableState>(find.byType(Scrollable));
    expect(scroll.position.pixels, 0);
    await tester.drag(find.byType(ListView), const Offset(0, -180));
    await tester.pumpAndSettle();
    expect(scroll.position.pixels, greaterThan(0));
    expect(tester.getRect(sheet).top, 24);

    await tester.drag(handle, const Offset(0, 700));
    await tester.pumpAndSettle();
    expect(tester.getSize(sheet).height, 320);
    expect(find.text('安装所选 1 项'), findsOneWidget);
  });
}

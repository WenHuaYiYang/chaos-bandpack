import 'dart:typed_data';

import 'package:chaos_connect/chaos/connect_settings.dart';
import 'package:chaos_connect/chaos/session.dart';
import 'package:chaos_connect/chaos/session_scope.dart';
import 'package:chaos_connect/chaos/spp_transport.dart';
import 'package:chaos_connect/ui/screen/device_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 只提供扫描结果的平台：不真正连手环，只验证设备页的 BLE 切换与 AuthKey 流程。
class _Platform implements SppPlatform {
  @override
  Future<String> adapterState() async => 'on';

  @override
  Future<bool> requestPermissions() async => true;

  @override
  Future<List<({String address, String name})>> bondedDevices() async => const [];

  @override
  Future<List<SppPeer>> discover({Duration timeout = const Duration(seconds: 12)}) async => const [
        SppPeer(
          address: 'AA:BB:CC:DD:EE:FF',
          name: 'Xiaomi Smart Band 10 Pro AB12',
          paired: true,
        ),
      ];

  @override
  Future<bool> pair(String address) async => true;

  @override
  Future<void> connect(String address, String uuid) async {}

  @override
  Future<void> send(Uint8List bytes) async {}

  @override
  Future<void> close() async {}

  @override
  void setHandlers({
    required void Function(Uint8List chunk) onChunk,
    required void Function(String reason) onClosed,
  }) {}
}

void main() {
  testWidgets('设备页切换到 BLE 时先要求 AuthKey，然后列出扫描结果', (tester) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    tester.view.physicalSize = const Size(480, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final platform = _Platform();
    final session = ChaosSession(platform: platform, blePlatform: platform);
    addTearDown(session.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Material(
          child: SessionScope(session: session, child: const DeviceScreen()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Chaos 协议配对'), findsOneWidget);
    await tester.tap(find.text('经典配对（BLE）'));
    await tester.pumpAndSettle();
    expect(find.text('BLE AuthKey'), findsOneWidget);

    await tester.enterText(find.byType(TextField), '00112233445566778899aabbccddeeff');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(session.method, ConnectMethod.ble);
    expect(find.textContaining('已保存 0011…eeff'), findsOneWidget);
    expect(find.text('Xiaomi Smart Band 10 Pro AB12'), findsOneWidget);
  });
}

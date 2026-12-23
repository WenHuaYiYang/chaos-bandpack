import 'package:chaos_connect/chaos/delivery.dart';
import 'package:chaos_connect/chaos/file_engine.dart';
import 'package:chaos_connect/chaos/plugin_sync.dart';
import 'package:chaos_connect/chaos/session.dart';
import 'package:chaos_connect/icon/device_target.dart';
import 'package:chaos_connect/pack/chaos_plugin_pack.dart';
import 'package:chaos_connect/pack/official_plugins.dart';
import 'package:chaos_connect/protocol/cc_client.dart';
import 'package:chaos_connect/protocol/frame_link.dart';
import 'package:chaos_connect/protocol/ops.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_device.dart';

class _CatalogSession extends ChaosSession {
  _CatalogSession(this.engine, this.access)
      : delivery = (DeliveryClient(engine.client)
          ..chunk = engine.chunk
          ..transferWindow = engine.transferWindow);

  @override
  final FileEngine engine;
  @override
  final DeliveryClient delivery;
  @override
  final CcAccess access;

  @override
  CcHello? get hello => engine.hello;
  @override
  LinkState get state => LinkState.ready;
  @override
  bool get isReady => true;
  @override
  BandDevice get connected => const BandDevice(
        address: '00:01:02:03:04:05',
        name: 'Xiaomi Smart Band 10 Pro 63B6',
      );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('APK 内置的官方插件全部能解析并匹配 043', () async {
    final plugins = await OfficialPlugins.load();
    expect({
      for (final plugin in plugins) plugin.pack.id: plugin.pack.versionName
    }, {
      's541launcher': '1.0.1',
      'floatingball': '1.0.0',
      'blur-buffers': '1.0.0',
      'cc-atlas': '1.0.0',
      'connect-log': '1.0.0',
      'app-manager': '1.0.0',
      'file-manager': '1.0.0',
      'icon-animation': '1.0.0',
      'nsh-terminal': '1.0.0',
      'bluetooth-pan': '1.0.0',
      'font-hot': '1.0.0',
    });
    expect(plugins.map((plugin) => plugin.profile.group).toSet(),
        OfficialPluginGroup.values.toSet());
    expect(plugins.first.profile.memoryLabel, '静态内存高 · 546 KiB');
    final connectLog = plugins
        .singleWhere((plugin) => plugin.pack.id == 'connect-log')
        .profile;
    expect(connectLog.memoryLabel, '静态内存低 · 68 KiB');
    expect(connectLog.energyUse, PluginEnergyUse.onEvent);
    expect(connectLog.catalogLevel, 1);
    expect(plugins.where((plugin) => plugin.profile.catalogLevel == 2),
        hasLength(5));
    for (final plugin in plugins) {
      final pack = plugin.pack;
      expect(pack.kind, PluginKind.native);
      expect(
        pack
            .targetFor(DeviceTarget.tenPro, DeviceTarget.tenPro.firmware)
            ?.entry,
        'plugin.ko',
      );
    }
  });

  test('官方插件经过现有投递通道校验并安装', () async {
    final (phone, band) = LoopbackTransport.pair();
    final client = CcClient(phone);
    final device = FakeDevice(band);
    final engine = FileEngine(client);
    await engine.handshake();
    final access = await engine.access();
    final session = _CatalogSession(engine, access);
    addTearDown(() async {
      session.dispose();
      await client.close();
      await device.dispose();
    });

    for (final plugin in await OfficialPlugins.load()) {
      final pack = plugin.pack;
      final states = <int>[];
      var bytesWritten = 0;
      device.ops.clear();
      final ticket = await PluginSync.send(
        session,
        pack,
        onState: (ticket) {
          states.add(ticket.state);
          if (ticket.state == DeliveryState.awaitingConsent) {
            expect(device.ops, isNot(contains(CcOp.deliveryWrite)));
          }
        },
        onProgress: (sent, total) => bytesWritten = sent,
      );
      expect(states.first, DeliveryState.awaitingConsent);
      expect(ticket.state, DeliveryState.done);
      expect(bytesWritten, ticket.total);
      expect(device.delivered,
          contains('FILE plugin.ko bytes=${pack.files['plugin.ko']!.length}'));
      expect(device.delivered.last, startsWith('COMMIT files=2'));
    }
  });
}

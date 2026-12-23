import 'dart:io';

import 'package:chaos_connect/chaos/file_engine.dart';
import 'package:chaos_connect/chaos/file_export.dart';
import 'package:chaos_connect/protocol/cc_client.dart';
import 'package:chaos_connect/protocol/frame_link.dart';
import 'package:chaos_connect/protocol/ops.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_device.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.chaos.chaosconnect/documents');
  const plugins = '/data/chaos/plugins';
  const destination = 'content://documents/导出数据';
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory cache;
  late FileExport exporter;
  late FakeDevice device;
  late List<String> dirs;
  late Map<String, Uint8List> written;
  late List<String> deleted;
  String? selected;
  String? failingName;

  setUp(() async {
    final (a, b) = LoopbackTransport.pair();
    final client = CcClient(a);
    device = FakeDevice(b)..dirs.add(plugins);
    addTearDown(() async {
      await client.close();
      await device.dispose();
    });
    final engine = FileEngine(client);
    await engine.handshake();
    exporter = FileExport(engine, android: true);
    cache = await Directory.systemTemp.createTemp('chaos-export-test-');
    addTearDown(() => cache.delete(recursive: true));

    selected = destination;
    failingName = null;
    dirs = [];
    written = {};
    deleted = [];
    messenger.setMockMethodCallHandler(channel, (call) async {
      final args = call.arguments as Map?;
      final parent = args?['uri'] as String?;
      final name = args?['name'] as String?;
      switch (call.method) {
        case 'pickDirectory':
        case 'pickFile':
          return selected;
        case 'cachePath':
          return cache.path;
        case 'createDirectory':
          final uri = '$parent/$name';
          dirs.add(uri);
          return uri;
        case 'writeDocument':
          if (name != null && name == failingName) {
            throw PlatformException(code: 'storage');
          }
          final data = await File(args!['source'] as String).readAsBytes();
          written[name == null ? parent! : '$parent/$name'] = data;
          return null;
        case 'deleteDocument':
          deleted.add(parent!);
          return null;
        default:
          fail('Unexpected documents method ${call.method}');
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  });

  test('目录导出用文档 URI 保留嵌套目录、空目录和文件内容', () async {
    device.dirs.addAll(['$plugins/01', '$plugins/01/empty']);
    final log = Uint8List.fromList(List.generate(5000, (i) => i & 0xff));
    device.files['$plugins/01/insmod.log'] = log;
    device.files['$plugins/index.txt'] = Uint8List(0);

    final result = await exporter.saveDirectory(plugins);

    expect(result, (files: 2, bytes: 5000));
    expect(dirs, [
      '$destination/plugins',
      '$destination/plugins/01',
      '$destination/plugins/01/empty',
    ]);
    expect(written['$destination/plugins/01/insmod.log'], log);
    expect(written['$destination/plugins/index.txt'], isEmpty);
    expect(device.ops.where((op) => op == CcOp.read), hasLength(3));
    expect(await cache.list().toList(), isEmpty);
  });

  test('取消保存位置时没有发起手环读取', () async {
    selected = null;
    device.ops.clear();
    expect(await exporter.saveDirectory(plugins), isNull);
    expect(await exporter.saveFile('$plugins/index.txt', 'index.txt'), isFalse);
    expect(device.ops, isEmpty);
  });

  test('后续文件写入失败时已保存的文件仍在', () async {
    device.files['$plugins/index.txt'] = Uint8List.fromList([1, 2, 3]);
    device.files['$plugins/z.log'] = Uint8List.fromList([4, 5, 6]);
    failingName = 'z.log';

    await expectLater(
        exporter.saveDirectory(plugins), throwsA(isA<PlatformException>()));
    expect(written, {
      '$destination/plugins/index.txt': [1, 2, 3]
    });
    expect(await cache.list().toList(), isEmpty);
  });

  test('单个文件保存到系统创建的文档，读取失败时清理该文件', () async {
    device.files['$plugins/index.txt'] = Uint8List.fromList([3, 1]);
    expect(await exporter.saveFile('$plugins/index.txt', 'index.txt'), isTrue);
    expect(written[destination], [3, 1]);

    selected = '$destination/missing.txt';
    await expectLater(
      exporter.saveFile('$plugins/missing.txt', 'missing.txt'),
      throwsA(isA<CcException>()),
    );
    expect(deleted, ['$destination/missing.txt']);
  });
}

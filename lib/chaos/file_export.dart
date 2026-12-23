import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';

import 'file_engine.dart';

/// 把手环文件保存到用户选的位置。Android 的保存目标由文档 URI 表示。
class FileExport {
  FileExport(this._engine, {bool? android})
      : _android = android ?? Platform.isAndroid;

  static const _documents = MethodChannel('com.chaos.chaosconnect/documents');

  final FileEngine _engine;
  final bool _android;

  Future<bool> saveFile(String path, String name,
      {UploadProgress? onProgress}) async {
    _checkName(name);
    final target = _android
        ? await _documents.invokeMethod<String>('pickFile', {'name': name})
        : await FilePicker.platform
            .saveFile(dialogTitle: '保存 $name', fileName: name);
    if (target == null) return false;

    try {
      await _save(path, target, onProgress: onProgress);
    } catch (_) {
      // ACTION_CREATE_DOCUMENT 已经创建了一个文件，下载失败时把它清理掉。
      if (_android) {
        try {
          await _documents
              .invokeMethod<void>('deleteDocument', {'uri': target});
        } on PlatformException catch (_) {
          // 继续报告传输失败，部分文档提供方不支持删除。
        }
      }
      rethrow;
    }
    return true;
  }

  Future<({int files, int bytes})?> saveDirectory(
    String path, {
    UploadProgress? onProgress,
    void Function(int files)? onFileSaved,
  }) async {
    final parent = _android
        ? await _documents.invokeMethod<String>('pickDirectory')
        : await FilePicker.platform.getDirectoryPath(dialogTitle: '选择保存位置');
    if (parent == null) return null;

    final name =
        path == '/' ? 'root' : path.substring(path.lastIndexOf('/') + 1);
    final root = await _createDirectory(parent, name);
    var files = 0;
    var bytes = 0;

    Future<void> walk(String remote, String local) async {
      for (final entry in await _engine.listAll(remote)) {
        _checkName(entry.name);
        final from = remote.endsWith('/')
            ? '$remote${entry.name}'
            : '$remote/${entry.name}';
        if (entry.isDir) {
          await walk(from, await _createDirectory(local, entry.name));
        } else {
          bytes += await _save(from, local,
              name: entry.name, onProgress: onProgress);
          files++;
          onFileSaved?.call(files);
        }
      }
    }

    await walk(path, root);
    return (files: files, bytes: bytes);
  }

  Future<String> _createDirectory(String parent, String name) async {
    _checkName(name);
    if (_android) {
      return (await _documents.invokeMethod<String>(
          'createDirectory', {'uri': parent, 'name': name}))!;
    }
    return (await Directory(_childPath(parent, name)).create(recursive: true))
        .path;
  }

  Future<int> _save(String path, String target,
      {String? name, UploadProgress? onProgress}) async {
    final localFile = _android
        ? null
        : File(name == null ? target : _childPath(target, name));
    final parent = localFile?.parent ??
        Directory((await _documents.invokeMethod<String>('cachePath'))!);
    final temp = await parent.createTemp('chaos-export-');
    final file = File(_childPath(temp.path, 'data'));
    try {
      final writer = await file.open(mode: FileMode.write);
      final int size;
      try {
        size = await _engine.readFileTo(path, (block) async {
          await writer.writeFrom(block);
        }, onProgress: onProgress);
      } finally {
        await writer.close();
      }
      if (localFile == null) {
        await _documents.invokeMethod<void>('writeDocument', {
          'uri': target,
          'name': name,
          'source': file.path,
        });
      } else {
        await file.rename(localFile.path);
      }
      return size;
    } finally {
      try {
        await temp.delete(recursive: true);
      } on FileSystemException catch (_) {
        // 临时文件的清理失败不应覆盖传输结果。
      }
    }
  }

  static String _childPath(String parent, String name) =>
      '$parent${Platform.pathSeparator}$name';

  static void _checkName(String name) {
    if (name.isEmpty ||
        name == '.' ||
        name == '..' ||
        name.contains(RegExp(r'[/\\\x00]'))) {
      throw StateError('手机无法保存文件名「$name」。');
    }
  }
}

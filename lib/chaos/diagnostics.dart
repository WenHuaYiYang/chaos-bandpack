import 'package:flutter/foundation.dart';

/// 应用内运行日志。只在内存里保留最近几百行，供设备页的「运行日志」复制。
///
/// 不记录 AuthKey、配对密钥或文件内容；只记录阶段、设备地址/名称、错误和
/// 原生回调。日志跨页面保留，退出应用即清空。
class DiagnosticLog extends ChangeNotifier {
  DiagnosticLog._();

  static final DiagnosticLog instance = DiagnosticLog._();
  static const int maxLines = 500;

  final List<String> _lines = <String>[];

  List<String> get lines => List<String>.unmodifiable(_lines);
  String get text => _lines.join('\n');
  bool get isEmpty => _lines.isEmpty;

  void add(String message) {
    final now = DateTime.now();
    final stamp = '${_two(now.hour)}:${_two(now.minute)}:${_two(now.second)}'
        '.${now.millisecond.toString().padLeft(3, '0')}';
    final line = '[$stamp] $message';
    _lines.add(line);
    if (_lines.length > maxLines) {
      _lines.removeRange(0, _lines.length - maxLines);
    }
    notifyListeners();
  }

  void clear() {
    _lines.clear();
    notifyListeners();
  }

  static String _two(int value) => value.toString().padLeft(2, '0');
}

/// 全局便捷入口。
void logDiagnostic(String message) => DiagnosticLog.instance.add(message);

import 'package:chaos_connect/chaos/diagnostics.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('诊断日志保留最近若干行并可清空', () {
    final log = DiagnosticLog.instance;
    log.clear();
    for (var i = 0; i < DiagnosticLog.maxLines + 20; i++) {
      log.add('line $i');
    }
    expect(log.lines, hasLength(DiagnosticLog.maxLines));
    expect(log.lines.first.contains('line 20'), isTrue);
    expect(log.lines.last.contains('line ${DiagnosticLog.maxLines + 19}'), isTrue);
    expect(log.text, contains('line ${DiagnosticLog.maxLines + 19}'));

    log.clear();
    expect(log.isEmpty, isTrue);
  });
}

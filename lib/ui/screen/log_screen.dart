import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_info.dart';
import '../../chaos/diagnostics.dart';
import '../component/maker_scaffold.dart';
import '../component/paper_card.dart';
import '../theme/tone.dart';

/// 应用内运行日志。设备页右上角进入，底部一键复制整份日志。
class LogScreen extends StatefulWidget {
  const LogScreen({super.key});

  @override
  State<LogScreen> createState() => _LogScreenState();
}

class _LogScreenState extends State<LogScreen> {
  final ScrollController _scroll = ScrollController();
  final DiagnosticLog _log = DiagnosticLog.instance;

  @override
  void initState() {
    super.initState();
    _log.addListener(_onLog);
  }

  @override
  void dispose() {
    _log.removeListener(_onLog);
    _scroll.dispose();
    super.dispose();
  }

  void _onLog() {
    if (!mounted) return;
    setState(() {});
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scroll.hasClients) return;
      _scroll.jumpTo(_scroll.position.maxScrollExtent);
    });
  }

  Future<void> _copy() async {
    final text = 'ChaosConnect $appVersionLabel 运行日志\n\n${_log.text}';
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('已复制 ${_log.lines.length} 行日志')),
    );
  }

  @override
  Widget build(BuildContext context) {
    final PageTone tone = ToneScope.of(context);
    final double height = MediaQuery.sizeOf(context).height * 0.56;
    return MakerScaffold(
      title: '运行日志',
      subtitle: '复现问题后点底部「复制全部日志」',
      navReserve: false,
      actions: <Widget>[
        IconButton(
          tooltip: '清空',
          onPressed: _log.isEmpty
              ? null
              : () {
                  _log.clear();
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('日志已清空')),
                  );
                },
          icon: const Icon(Icons.delete_outline),
        ),
      ],
      bottomBar: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
          child: SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: _log.isEmpty ? null : _copy,
              icon: const Icon(Icons.copy_all_outlined),
              label: Text(_log.isEmpty ? '暂无日志' : '复制全部日志'),
            ),
          ),
        ),
      ),
      children: <Widget>[
        PaperCard(
          child: Text(
            '记录扫描、设备过滤、系统配对、连接和原生回调。不包含 AuthKey 或文件内容。'
            '复现问题后回来复制，整份日志会带版本号。',
            style: TextStyle(fontSize: 12.5, color: tone.muted),
          ),
        ),
        PaperCard(
          padding: const EdgeInsets.all(12),
          child: SizedBox(
            height: height,
            child: _log.isEmpty
                ? Center(
                    child: Text(
                      '还没有日志。回到设备页操作一次再回来。',
                      style: TextStyle(fontSize: 12.5, color: tone.muted),
                    ),
                  )
                : Scrollbar(
                    controller: _scroll,
                    child: ListView.builder(
                      controller: _scroll,
                      itemCount: _log.lines.length,
                      itemBuilder: (context, index) => Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: SelectableText(
                          _log.lines[index],
                          style: const TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 11.5,
                            height: 1.35,
                          ),
                        ),
                      ),
                    ),
                  ),
          ),
        ),
      ],
    );
  }
}

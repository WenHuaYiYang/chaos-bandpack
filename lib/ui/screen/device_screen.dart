import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../chaos/delivery.dart';
import '../../chaos/diagnostics.dart';
import '../../chaos/file_engine.dart';
import '../../chaos/connect_settings.dart';
import '../../chaos/session.dart';
import '../../chaos/session_scope.dart';
import '../../chaos/spp_transport.dart' show SppPeer;
import '../../icon/device_target.dart';
import '../../protocol/cc_client.dart';
import '../../protocol/ops.dart';
import '../component/app_icons.dart';
import '../component/feedback_banner.dart';
import '../component/link_pulse.dart';
import '../component/maker_route.dart';
import '../component/plugin_install_sheet.dart';
import '../component/segmented.dart';
import '../../project/project_store.dart';
import '../../chaos/beauty_sync.dart';
import '../../chaos/plugin_sync.dart';
import '../../pack/chaos_plugin_pack.dart';
import '../../pack/official_plugins.dart';
import '../component/plugin_grant_dialog.dart';
import 'files_screen.dart';
import 'log_screen.dart';
import 'nsh_screen.dart';
import '../component/maker_scaffold.dart';
import '../component/paper_card.dart';
import '../theme/tone.dart';

/// 设备页: 配对 -> 连接 -> 握手 -> 权限 -> 文件浏览 -> NSH。
///
/// 真机通信的每一步在页面上都有可见反馈, 因为 SPP 出问题(配对丢了、能力位不够、
/// 权限位没开)在别处完全看不出来 —— 表现只是“投递失败”。
class DeviceScreen extends StatefulWidget {
  const DeviceScreen({super.key});

  @override
  State<DeviceScreen> createState() => _DeviceScreenState();
}

enum _DeviceAction { link, files, install, plugin, nsh }
enum _NativeAction { enable, disable, delete, load }

class _DeviceScreenState extends State<DeviceScreen> with WidgetsBindingObserver {
  /// 会话归应用外壳所有 —— 切到别的页再回来链路还在, 不必重新握手。
  late final ChaosSession _session;
  FileEngine? _readyEngine;
  Object? _operation;
  final _notes = <_DeviceAction, ActionFeedback>{};
  final _progress = <_DeviceAction, ({double? fraction, String label})>{};
  bool get _busy => _operation != null;
  bool get _ready => _readyEngine != null;
  /// 这一次进页面后有没有真的搜过。用来区分"还没搜"和"搜了但附近没有"。
  bool _searched = false;

  /// 连接方式与 AuthKey 的本地副本。会话只负责当前链路，持久化留在设置里。
  ConnectSettings? _settings;
  ConnectMethod _method = ConnectMethod.spp;
  AuthKey? _authKey;
  bool _settingsLoaded = false;
  DateTime? _lastAutoRefresh;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _session = SessionScope.read(context);
    _readyEngine = _activeEngine;
    _session.addListener(_onSession);
    // 转成连接方式与 AuthKey 需要异步读本地存储；读完后才决定扫哪条链路。
    unawaited(_loadConnectSettings());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    if (state != AppLifecycleState.resumed) return;
    if (!mounted || !_settingsLoaded || _busy) return;
    if (_session.state != LinkState.idle) return;
    final now = DateTime.now();
    // 从系统蓝牙设置配对完回来时自动刷新，不用再手动点一次搜索。
    if (_lastAutoRefresh != null &&
        now.difference(_lastAutoRefresh!) < const Duration(seconds: 3)) {
      return;
    }
    _lastAutoRefresh = now;
    logDiagnostic('应用回到前台，自动刷新设备列表');
    unawaited(_guard((_) => _session.scan(), action: _DeviceAction.link));
  }

  Future<void> _loadConnectSettings() async {
    ConnectSettings? settings;
    try {
      settings = await ConnectSettings.load();
    } catch (_) {
      // 没有插件（测试/桌面预览）时仍可用默认的 SPP。
    }
    if (!mounted) return;
    setState(() {
      _settings = settings;
      _method = settings?.method ?? ConnectMethod.spp;
      _authKey = settings?.authKey;
      _settingsLoaded = true;
    });
    _session.setMethod(_method);
    // 只在还没连上时扫一次: 断开重进页面不该把已连的链路打断。
    // 必须推迟到首帧之后 —— scan() 会立刻 notifyListeners, 而 initState 处于
    // build 阶段, 当场通知会让 SessionScope 在构建中标记为需要重建并断言失败。
    if (_session.state == LinkState.idle) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_session.releasing && _session.state == LinkState.idle) {
          unawaited(_session.scan());
        }
      });
    }
  }

  FileEngine? get _activeEngine =>
      _session.isReady && !_session.releasing ? _session.engine : null;

  void _onSession() {
    if (!mounted) return;
    final engine = _activeEngine;
    final lostLink = _ready && !identical(_readyEngine, engine);
    setState(() {
      _readyEngine = engine;
      if (lostLink) {
        // 旧连接的 Future 可能还没结束，不能让它改下一条连接的界面。
        _operation = null;
        _notes.clear();
        _progress.clear();
      }
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _session.removeListener(_onSession);
    super.dispose();
  }

  Future<void> _guard(
    Future<void> Function(bool Function() current) job, {
    _DeviceAction action = _DeviceAction.link,
  }) async {
    if (_busy || _session.releasing) return;
    final operation = Object();
    bool current() => mounted && identical(_operation, operation);
    setState(() {
      _operation = operation;
      _notes.remove(action);
    });
    try {
      await job(current);
    } catch (e) {
      if (current()) {
        final message = switch (action) {
          _DeviceAction.plugin => PluginSync.readableError(e),
          _DeviceAction.install => BeautySync.readableError(e),
          _ => _actionError(e),
        };
        setState(() => _notes[action] = ActionFeedback.error(message));
      }
    } finally {
      if (current()) setState(() {
        _operation = null;
        _progress.remove(action);
      });
    }
  }

  static String _actionError(Object error) => switch (error) {
    CcRequestTimeout(op: CcOp.list) => '手环未回复目录读取。若仍显示已连接，可点「刷新」重试。',
    CcException(op: CcOp.nshOpen, status: CcStatus.busy) =>
      '手环终端正忙，蓝牙仍已连接。请关闭其他终端会话，或稍后再试。',
    _ => error.toString().replaceFirst('Bad state: ', ''),
  };

  /// 按当前连接方式接一台手环。BLE 要求先有 AuthKey，缺了就当场输入，
  /// 不把“认证失败”拖到链路建立之后才告诉用户。
  Future<void> _connect(BandDevice device) async {
    if (_method == ConnectMethod.ble) {
      AuthKey? key = _authKey;
      key ??= await _promptAuthKey();
      if (key == null) {
        if (mounted) {
          setState(() => _notes[_DeviceAction.link] = const ActionFeedback.info(
                'BLE 连接需要 AuthKey。请先填写 32 位十六进制密钥。',
              ));
        }
        return;
      }
      final authKey = key;
      await _guard((_) async {
        await _session.connectBle(device, authKey);
        if (_session.isReady) await _settings?.setLastBleAddress(device.address);
      });
      return;
    }
    await _guard((_) => _session.connect(device));
  }

  @override
  Widget build(BuildContext context) {
    final PageTone tone = ToneScope.of(context);
    return MakerScaffold(
      title: '设备',
      subtitle: _subtitle(),
      actions: <Widget>[
        IconButton(
          tooltip: '运行日志',
          onPressed: _openLog,
          icon: const Icon(AppIcons.info),
        ),
        if (_ready)
          IconButton(
            tooltip: '断开',
            onPressed: _busy ? null : () => _guard((_) => _session.disconnect()),
            icon: const Icon(AppIcons.unlinked),
          ),
      ],
      children: <Widget>[
        if (_session.error case final error?) FeedbackBanner(ActionFeedback.error(error)),
        _linkCard(tone),
        if (_notes[_DeviceAction.link] case final note?) FeedbackBanner(note),
        if (_ready) ...<Widget>[
          _helloCard(tone),
          _accessCard(tone),
          _filesCard(tone),
          _installCard(tone),
        ],
        _pluginCard(tone),
        if (_ready) _nshCard(tone),
      ],
    );
  }

  String _subtitle() {
    final bool ble = _method == ConnectMethod.ble;
    return _session.releasing
        ? '正在释放旧连接…'
        : switch (_session.state) {
            LinkState.idle => _session.adapter == 'on'
                ? (ble ? '选择一台 BLE 手环（需要 AuthKey）' : '选择一台已配对的手环')
                : '蓝牙不可用',
            LinkState.scanning => ble ? '正在搜索 BLE 手环…' : '正在读已配对设备…',
            LinkState.connecting => _session.canceling
                ? '正在取消…'
                : (ble ? '正在建立 BLE 并认证…' : '正在打开蓝牙串口…'),
            LinkState.handshaking => _session.canceling
                ? '正在取消…'
                : (ble ? 'BLE 已认证，正在等待手环握手…' : '正在等待手环握手…'),
            LinkState.ready => _session.connected?.name ?? '已连接',
            LinkState.failed => '未连接',
          };
  }

  /// 切换连接方式并保存。已连接的链路不允许被偷偷换掉。
  Future<void> _changeMethod(ConnectMethod value) async {
    if (value == _method || _busy || _session.isConnecting || _session.isReady || _session.releasing) {
      return;
    }
    setState(() {
      _method = value;
      _notes.remove(_DeviceAction.link);
    });
    _session.setMethod(value);
    try {
      final settings = _settings ??= await ConnectSettings.load();
      await settings.setMethod(value);
    } catch (_) {
      // 存储不可用时仍允许本次会话使用所选方式。
    }
    if (value == ConnectMethod.ble && _authKey == null) {
      await _promptAuthKey();
    }
    if (!mounted) return;
    unawaited(_guard((_) => _session.scan(), action: _DeviceAction.link));
  }

  /// 输入/更换 AuthKey。保存后返回解析好的密钥；取消或格式错返回 null。
  Future<AuthKey?> _promptAuthKey({AuthKey? initial}) async {
    final raw = await showDialog<String>(
      context: context,
      builder: (_) => _AuthKeyDialog(initial: initial?.hex),
    );
    if (!mounted || raw == null) return null;
    final key = AuthKey.tryParse(raw);
    final messenger = ScaffoldMessenger.of(context);
    if (key == null) {
      messenger.showSnackBar(const SnackBar(content: Text('AuthKey 格式不对，需要 32 位十六进制')));
      return null;
    }
    try {
      final settings = _settings ??= await ConnectSettings.load();
      await settings.saveAuthKey(key);
    } catch (_) {
      messenger.showSnackBar(const SnackBar(content: Text('AuthKey 保存失败，仅本次会话有效')));
    }
    if (mounted) {
      setState(() {
        _authKey = key;
        _notes.remove(_DeviceAction.link);
      });
    }
    return key;
  }

  Future<void> _editAuthKey() async {
    await _promptAuthKey(initial: _authKey);
  }

  /// 配对流程的说明与快捷入口。经典蓝牙的“可发现窗口”和系统配对弹窗
  /// 都不归应用控制，只能把正确顺序讲清楚，并直接送到系统设置。
  Future<void> _showPairingGuide() async {
    final action = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('配对手环'),
        scrollable: true,
        content: const Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text('1. 手环：ChaosConnect → 蓝牙配对 → 点「发起蓝牙配对」。'),
            SizedBox(height: 6),
            Text('2. 确认状态行是「配对窗口已开启（60秒）」。'),
            SizedBox(height: 6),
            Text(
              '如果显示「正在配对，请在手机确认」，先把「启用蓝牙配对」关掉再打开，'
              '不要在手环上选手机；那是手环主动连手机，手环不会对外可发现。',
            ),
            SizedBox(height: 12),
            Text('3. 手机：点下面的「打开系统蓝牙设置」，搜索 Xiaomi Smart Band 10 Pro … 并配对。'),
            SizedBox(height: 6),
            Text('4. 配对完回到本应用，设备列表会自动刷新，点手环连接。'),
          ],
        ),
        actions: <Widget>[
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('关闭')),
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'refresh'),
            child: const Text('刷新设备'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, 'settings'),
            child: const Text('打开系统蓝牙设置'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    if (action == 'settings') {
      await _session.openBluetoothSettings();
    } else if (action == 'refresh') {
      await _guard((_) => _session.scan(), action: _DeviceAction.link);
    }
  }

  Widget _linkCard(PageTone tone) {
    final bool ready = _ready;
    final bool searching = _session.searching;
    final bool releasing = _session.releasing;
    final bool scanning = _session.state == LinkState.scanning;
    final bool ble = _method == ConnectMethod.ble;
    final bool locked = _busy || searching || releasing || _session.isConnecting || scanning;
    final BandDevice? reconnect = _session.state == LinkState.failed
        ? _session.reconnectDevice
        : null;
    final bool canCancel = !kIsWeb && defaultTargetPlatform == TargetPlatform.windows && _session.isConnecting;
    return PaperCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: <Widget>[
              LinkPulse(
                active: ready,
                busy: _session.isConnecting || searching || scanning || releasing,
                size: 58,
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    AnimatedSwitcher(
                      duration: const Duration(milliseconds: 260),
                      transitionBuilder: (child, anim) => FadeTransition(
                        opacity: anim,
                        child: SlideTransition(
                          position: Tween(begin: const Offset(0, 0.25), end: Offset.zero).animate(anim),
                          child: child,
                        ),
                      ),
                      child: Text(
                        (ready ? _session.connected?.name : reconnect?.name) ??
                            (ble ? 'BLE 手环' : '已配对的手环'),
                        key: ValueKey<String>(
                          (ready ? _session.connected?.address : reconnect?.address) ?? 'none',
                        ),
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                    ),
                    const SizedBox(height: 4),
                    _StatusBadge(
                      label: ready
                          ? '已握手'
                          : _session.isConnecting
                              ? '正在接通'
                              : (searching || scanning)
                                  ? '正在搜索'
                                  : reconnect != null
                                      ? '连接已断开'
                                      : '待连接',
                      color: ready
                          ? const Color(0xFF30A46C)
                          : _session.state == LinkState.failed
                              ? const Color(0xFFB3261E)
                              : tone.deep,
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Opacity(
            opacity: locked ? 0.55 : 1,
            child: IgnorePointer(
              ignoring: locked,
              child: Segmented<ConnectMethod>(
                value: _method,
                height: 38,
                items: const <ConnectMethod, String>{
                  ConnectMethod.spp: 'Chaos 协议配对',
                  ConnectMethod.ble: '经典配对（BLE）',
                },
                onChanged: (value) => unawaited(_changeMethod(value)),
              ),
            ),
          ),
          if (ble) ...<Widget>[
            const SizedBox(height: 6),
            SettingRow(
              title: 'AuthKey',
              subtitle: _authKey == null
                  ? '未保存 · BLE 连接前需要 32 位十六进制密钥'
                  : '已保存 ${_authKey!.masked} · 指纹 ${authKeyFingerprint(_authKey!)}',
              trailing: TextButton(
                onPressed: locked ? null : _editAuthKey,
                child: Text(_authKey == null ? '填写' : '更换'),
              ),
            ),
          ],
          const SizedBox(height: 6),
          if (canCancel)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: _session.canceling ? null : () => unawaited(_session.disconnect()),
                child: const Text('取消连接'),
              ),
            ),
          if (reconnect != null)
            Align(
              alignment: Alignment.centerLeft,
              child: FilledButton.icon(
                onPressed: locked ? null : () => _connect(reconnect),
                icon: const Icon(AppIcons.refresh, size: 18),
                label: const Text('重连'),
              ),
            ),
          if (!ready && !ble && _session.devices.isEmpty && !searching)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: locked ? null : () => _guard((_) => _session.scan()),
                icon: const Icon(AppIcons.refresh, size: 18),
                label: Text(_session.adapter == 'on' ? '重新读取已配对' : '检查蓝牙'),
              ),
            ),
          if (!ready && ble)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: locked ? null : () => _guard((_) => _session.scan()),
                icon: const Icon(AppIcons.search, size: 18),
                label: Text(scanning ? '正在搜索…' : '搜索 BLE 手环'),
              ),
            ),
          for (final BandDevice d in _session.devices)
            SettingRow(
              title: d.name,
              subtitle: d.address,
              onTap: locked || ready ? null : () => _connect(d),
              trailing: ready && _session.connected?.address == d.address
                  ? const Icon(AppIcons.ok, size: 20)
                  : const Icon(AppIcons.linked, size: 20),
            ),
          if (!ready) ...<Widget>[
            const SizedBox(height: 6),
            if (ble)
              _bleHint(tone, searching: searching, scanning: scanning)
            else
              _searchBlock(tone, searching: searching, locked: locked),
          ],
          if (ready)
            Text(
              '块 ${_session.engine?.chunk ?? 0} B · 窗口 ${_session.hello?.window ?? 0} · 路径上限 ${_session.hello?.maxPath ?? 0}',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(color: tone.muted),
            ),
        ],
      ),
    );
  }

  /// BLE 没有“配对”这一步，说明项要讲清楚前提，否则搜不到时用户会以为是
  /// 手机或 ChaosConnect 坏了。
  Widget _bleHint(PageTone tone, {required bool searching, required bool scanning}) {
    final bool noKey = _authKey == null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        if (searching || scanning)
          Row(
            children: <Widget>[
              const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
              const SizedBox(width: 8),
              Text('正在搜索附近的 BLE 手环，最多约 8 秒…', style: TextStyle(fontSize: 12, color: tone.muted)),
            ],
          )
        else if (_session.devices.isEmpty)
          Text(
            '还没搜到 BLE 手环。手环需曾被小米运动健康绑定；Mi Fitness 必须完全退出，'
            '否则同一台手环会被它占着。手环停在哪个界面都可以连。',
            style: TextStyle(fontSize: 12, color: tone.muted),
          ),
        if (noKey)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              '还没有 AuthKey：点上面的「填写」。没有密钥只能走 Chaos 协议配对。',
              style: TextStyle(fontSize: 12, color: tone.muted),
            ),
          ),
      ],
    );
  }

  /// 主动搜索那一块。与上面的"已配对"列表分开: 上面是历史, 这里是此刻空气里
  /// 有什么。搜一次要十几秒, 所以按钮和进度条都得说清楚现在在干嘛。
  Widget _searchBlock(PageTone tone, {required bool searching, required bool locked}) {
    // 已配对的设备在上面的列表里已经有了, 这里只列新的, 免得同一台手环出现两次。
    final Set<String> known = <String>{
      for (final BandDevice d in _session.devices) d.address,
    };
    final List<SppPeer> fresh = <SppPeer>[
      for (final SppPeer p in _session.peers)
        if (!p.paired && !known.contains(p.address)) p,
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Divider(height: 22, color: tone.muted.withValues(alpha: 0.18)),
        Padding(
          padding: const EdgeInsets.only(bottom: 4),
          child: Text(
            '已配对列表只显示检测到 ChaosConnect 服务的手环；附近搜索只保留小米手环。',
            style: TextStyle(fontSize: 11.5, color: tone.muted),
          ),
        ),
        Row(
          children: <Widget>[
            Expanded(
              child: Text(
                searching ? '正在搜索附近的小米手环…' : '附近的小米手环',
                style: Theme.of(context).textTheme.titleSmall,
              ),
            ),
            if (searching)
              const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
          ],
        ),
        if (searching)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              '大约十秒。手环先打开 ChaosConnect 并点「发起蓝牙配对」。如果手环显示“请在手机确认”，'
              '配对请求可能在系统通知栏；下拉通知栏，或点下面的「打开系统蓝牙设置」完成配对。',
              style: TextStyle(fontSize: 11.5, color: tone.muted),
            ),
          ),
        if (!searching && _searched && fresh.isEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              '附近没有搜到小米手环。先在手环上点「发起蓝牙配对」，确认状态行是'
              '「配对窗口已开启（60秒）」，再在 60 秒内搜索；手机系统蓝牙设置里'
              '也应能看到「Xiaomi Smart Band 10 Pro …」。',
              style: TextStyle(fontSize: 12, color: tone.muted),
            ),
          ),
        for (final SppPeer p in fresh)
          SettingRow(
            leading: Icon(AppIcons.device, size: 20, color: tone.muted),
            title: p.name.isEmpty ? p.address : p.name,
            subtitle: p.name.isEmpty ? '未配对' : p.address + ' · 未配对',
            trailing: locked
                ? null
                : TextButton(
                    onPressed: () => _guard((current) async {
                      if (current()) {
                        setState(() => _notes[_DeviceAction.link] = const ActionFeedback.info(
                          '正在等待系统配对确认。如果手机没有弹窗，请下拉通知栏查看蓝牙配对请求，'
                          '或点下面的「打开系统蓝牙设置」。',
                        ));
                      }
                      final bool ok = await _session.pair(p);
                      if (!current()) return;
                      setState(() => _notes[_DeviceAction.link] = ok
                          ? const ActionFeedback.success('配对完成，可以点手环连接了。')
                          : const ActionFeedback.info(
                              '系统还没有完成配对。请下拉通知栏确认，或点「打开系统蓝牙设置」。',
                            ));
                    }),
                    child: const Text('配对'),
                  ),
          ),
        const SizedBox(height: 4),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: locked
                ? null
                : () async {
                    if (_session.releasing) return;
                    setState(() => _notes.remove(_DeviceAction.link));
                    await _session.search();
                    if (mounted) setState(() => _searched = true);
                  },
            icon: const Icon(AppIcons.search, size: 18),
            label: Text(_searched ? '再搜一次' : '搜索附近设备'),
          ),
        ),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: locked ? null : () => unawaited(_showPairingGuide()),
            icon: const Icon(AppIcons.info, size: 18),
            label: const Text('配对向导'),
          ),
        ),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: locked ? null : () => unawaited(_session.openBluetoothSettings()),
            icon: const Icon(AppIcons.settings, size: 18),
            label: const Text('打开系统蓝牙设置'),
          ),
        ),
        if (_session.adapter != 'on')
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Text(
              '蓝牙没打开的时候搜不到任何东西。',
              style: TextStyle(fontSize: 11.5, color: tone.muted),
            ),
          ),
      ],
    );
  }

  Widget _helloCard(PageTone tone) {
    final CcHello? h = _session.hello;
    if (h == null) return const SizedBox.shrink();
    final List<String> caps = <String>[
      if (h.hasRmdir) '递归删除',
      if (h.hasDelivery) '投递包',
      if (h.hasNsH) 'NSH',
      if (h.androidCarrier) 'Android 载波',
      if (h.devMode) '开发者模式',
    ];
    return PaperCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            const SectionLabel('握手'),
            Text(
              '协议 v${h.version} · 能力 ${caps.isEmpty ? '无' : caps.join(' / ')}',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(color: tone.muted),
            ),
            if (!h.androidCarrier)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  '模块版本太旧: 传文件还行, NSH 和投递包用不了。',
                  style: TextStyle(fontSize: 12, color: tone.muted),
                ),
              ),
          ],
        ),
    );
  }

  Widget _accessCard(PageTone tone) {
    final CcAccess? a = _session.access;
    return PaperCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            const SectionLabel('权限'),
            SettingRow(
              title: '读取文件',
              subtitle: _permSub(a, CcPerm.read),
              trailing: _permIcon(a, CcPerm.read),
            ),
            SettingRow(
              title: '写入 / 投递',
              subtitle: _permSub(a, CcPerm.write),
              trailing: _permIcon(a, CcPerm.write),
            ),
            SettingRow(
              title: '删除与重命名',
              subtitle: _permSub(a, CcPerm.deleteRename),
              trailing: _permIcon(a, CcPerm.deleteRename),
            ),
            SettingRow(
              title: 'NSH 终端',
              subtitle: _permSub(a, CcPerm.nsh),
              trailing: _permIcon(a, CcPerm.nsh),
            ),
            SettingRow(
              title: '开发者模式',
              subtitle: a == null ? '未知' : (a.allows(CcPerm.devMode) ? '已开启' : '已关闭'),
              trailing: Switch(
                value: a?.allows(CcPerm.devMode) ?? false,
                onChanged: _busy || a == null ? null : (v) => _guard((_) => _session.setDevMode(v)),
              ),
            ),
            if (a != null)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  '策略 ${_policyName(a.policy)} · 判定 ${a.authName} · 载波 ${a.android ? 'Android' : '文件桥'}',
                  style: TextStyle(fontSize: 11.5, color: tone.muted),
                ),
              ),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: _busy ? null : () => _guard((_) => _session.refreshAccess()),
                icon: const Icon(AppIcons.refresh, size: 17),
                label: const Text('刷新权限'),
              ),
            ),
          ],
        ),
    );
  }

  String _policyName(int policy) => switch (policy) {
        CcPolicy.allow => '允许',
        CcPolicy.deny => '拒绝',
        _ => '询问',
      };

  String _permSub(CcAccess? a, int bit) {
    if (a == null) return '设备没有返回权限表(旧模块)';
    return a.allows(bit) ? '已授予' : '未授予 —— 在手环的 Chaos 应用里开';
  }

  Widget _permIcon(CcAccess? a, int bit) {
    final bool on = a?.allows(bit) ?? false;
    return Icon(
      on ? AppIcons.ok : AppIcons.clear,
      size: 20,
      color: on ? const Color(0xFF30A46C) : Colors.grey,
    );
  }

  Widget _filesCard(PageTone tone) {
    final CcAccess? a = _session.access;
    final bool canRead = a?.allows(CcPerm.read) ?? false;
    return PaperCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const SectionLabel('文件'),
          const SizedBox(height: 2),
          Text(
            canRead ? '浏览、下载、上传、改名和删除手环上的文件' : '手环没给读取权限, 到 ChaosConnect 的 Android 端权限里打开',
            style: TextStyle(fontSize: 12.5, color: tone.muted),
          ),
          if (_notes[_DeviceAction.files] case final note?)
            Padding(padding: const EdgeInsets.only(top: 10), child: FeedbackBanner(note)),
          const SizedBox(height: 12),
          Align(
            alignment: Alignment.centerLeft,
            child: FilledButton.tonalIcon(
              onPressed: !canRead || _busy ? null : _openFiles,
              icon: const Icon(AppIcons.folder, size: 18),
              label: const Text('打开文件管理'),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _openLog() async {
    final session = _session;
    final project = ProjectScope.read(context);
    final tone = TonePalette.device(context);
    await Navigator.of(context).push(
      makerRoute(
        label: '运行日志',
        page: const LogScreen(),
        tone: (_) => tone,
        session: session,
        project: project,
      ),
    );
  }

  Future<void> _openFiles() async {    final session = _session;
    final project = ProjectScope.read(context);
    final tone = TonePalette.device(context);
    await Navigator.of(context).push(
      makerRoute(
        label: '文件',
        page: const FilesScreen(),
        tone: (_) => tone,
        session: session,
        project: project,
      ),
    );
  }

  /// 安装资源包: 直接选一份 .chp 同步过去。
  ///
  /// 制作页也能同步, 但"从别处拿到一个美化包, 想装上"是更常见的场景, 那时
  /// 用户手上没有工程, 只有一个文件。这里走同一条安装通道, 不重复实现。
  Widget _installCard(PageTone tone) {
    final CcHello? h = _session.hello;
    final bool supported = h?.hasDelivery == true && h?.androidCarrier == true;
    return PaperCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const SectionLabel('安装资源包'),
          const SizedBox(height: 2),
          Text(
            supported
                ? '选一份 .chp 美化包, 手环确认后安装到空闲槽位'
                : '这份固件不支持资源直传, 可用旧版 .bin 投递表盘',
            style: TextStyle(fontSize: 12.5, color: tone.muted),
          ),
          if (_notes[_DeviceAction.install] case final note?)
            Padding(padding: const EdgeInsets.only(top: 10), child: FeedbackBanner(note)),
          _operationProgress(_DeviceAction.install),
          const SizedBox(height: 12),
          Align(
            alignment: Alignment.centerLeft,
            child: FilledButton.tonalIcon(
              onPressed: !supported || _busy ? null : _installPack,
              icon: const Icon(AppIcons.build, size: 18),
              label: const Text('选择美化包'),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _installPack() => _guard((current) async {
    final selected = await BeautySync.pick();
    if (selected == null || !current()) return;
    final pack = selected.pack;
    _setProgress(_DeviceAction.install, '正在检查手环');
    await BeautySync.send(
      _session,
      pack,
      onState: (ticket) {
        if (current()) _deliveryStatus(_DeviceAction.install, ticket);
      },
      onProgress: (sent, total) {
        if (current()) _deliveryBytes(_DeviceAction.install, sent, total);
      },
    );
    if (current()) {
      setState(() => _notes[_DeviceAction.install] = ActionFeedback.success(
          '已安装「${pack.name}」。在手环的字体或图标列表中选择。'));
    }
  }, action: _DeviceAction.install);

  void _setProgress(_DeviceAction action, String label, [double? fraction]) {
    setState(() => _progress[action] = (fraction: fraction, label: label));
  }

  static PluginInstallProgress? _deliveryStateProgress(DeliveryTicket ticket) =>
      switch (ticket.state) {
        DeliveryState.awaitingConsent =>
          (label: '请在手环上确认安装', fraction: null),
        DeliveryState.allowed => (label: '准备传输', fraction: 0),
        DeliveryState.transferring => _bytesProgress(ticket.done, ticket.total),
        _ => null,
      };

  static PluginInstallProgress? _bytesProgress(int sent, int total) {
    if (total <= 0) return null;
    final fraction = (sent / total).clamp(0.0, 1.0);
    final label = sent >= total
        ? '手环正在校验并安装'
        : '正在传输 ${(fraction * 100).floor()}%';
    return (label: label, fraction: fraction);
  }

  void _deliveryStatus(_DeviceAction action, DeliveryTicket ticket) {
    if (_deliveryStateProgress(ticket) case final progress?) {
      _setProgress(action, progress.label, progress.fraction);
    }
  }

  void _deliveryBytes(_DeviceAction action, int sent, int total) {
    if (_bytesProgress(sent, total) case final progress?) {
      _setProgress(action, progress.label, progress.fraction);
    }
  }

  Widget _operationProgress(_DeviceAction action) {
    final progress = _progress[action];
    if (progress == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          LinearProgressIndicator(value: progress.fraction),
          const SizedBox(height: 6),
          Text(progress.label, style: Theme.of(context).textTheme.bodySmall),
        ],
      ),
    );
  }

  /// 安装插件: 从内置目录或 .chx 文件选择，确认权限后再同步。
  ///
  /// 权限确认放在手机这一侧是刻意的: 手环屏幕小, 一次列六项高危能力没法读。
  /// 真正的高危项还会在手环上再确认一次, 这里只是先把"它要什么"讲清楚。
  Widget _pluginCard(PageTone tone) {
    final CcHello? h = _session.hello;
    final bool supported = h?.hasDelivery == true && h?.androidCarrier == true;
    return PaperCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const SectionLabel('安装插件'),
          if (_notes[_DeviceAction.plugin] case final note?)
            Padding(padding: const EdgeInsets.only(top: 10), child: FeedbackBanner(note)),
          _operationProgress(_DeviceAction.plugin),
          const SizedBox(height: 12),
          Align(
            alignment: Alignment.centerLeft,
            child: Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                FilledButton.tonalIcon(
                  onPressed: _busy ? null : _browseOfficialPlugins,
                  icon: const Icon(AppIcons.download, size: 18),
                  label: const Text('官方插件'),
                ),
                if (_ready) ...[
                  TextButton(
                    onPressed: !supported || _busy ? null : _installPlugin,
                    child: const Text('选择插件包'),
                  ),
                  TextButton(
                    onPressed: _busy || _session.access?.allows(CcPerm.read) != true
                        ? null
                        : _manageNativePlugins,
                    child: const Text('管理原生插件'),
                  ),
                  TextButton(
                    onPressed: _busy || _session.access?.allows(CcPerm.read) != true
                        ? null
                        : _showPluginDiagnostics,
                    child: const Text('插件诊断'),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _browseOfficialPlugins() => _guard((current) async {
    final plugins = await OfficialPlugins.load();
    if (!current()) return;
    final level = _session.hello?.officialPluginCatalogLevel ?? 0;
    await _showPluginQueue(
      current,
      title: '官方插件',
      plugins: [
        for (final (:pack, :profile) in plugins)
          (
            pack: pack,
            profile: profile,
            disabledReason: level < profile.catalogLevel
                ? '更新手环上的 Chaos 后可安装。'
                : null,
          ),
      ],
      official: true,
    );
  }, action: _DeviceAction.plugin);

  Future<void> _installPlugin() => _guard((current) async {
    final selected = await PluginSync.pickMany();
    if (selected == null || !current()) return;
    await _showPluginQueue(
      current,
      title: '导入插件包',
      plugins: [
        for (final pack in selected.packs)
          (
            pack: pack,
            profile: null,
            disabledReason: PluginSync.compatibility(
              pack, DeviceTarget.tenPro, DeviceTarget.tenPro.firmware,
            ),
          ),
      ],
      importProblems: selected.problems,
    );
  }, action: _DeviceAction.plugin);

  Future<void> _showPluginQueue(
    bool Function() current, {
    required String title,
    required List<PluginInstallChoice> plugins,
    List<String> importProblems = const [],
    bool official = false,
  }) async {
    final summary = await showModalBottomSheet<ActionFeedback>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      isDismissible: false,
      enableDrag: false,
      showDragHandle: false,
      builder: (context) => PluginInstallSheet(
        title: title,
        plugins: plugins,
        importProblems: importProblems,
        preselect: !official,
        unavailableReason: PluginSync.unavailableReason(_session, DeviceTarget.tenPro),
        canContinue: current,
        install: (context, pack, progress) async {
          // The queue button confirms bundled plugins that request no grants.
          // Future releases with capabilities still show the per-plugin dialog.
          final grant = official && pack.capabilities.isEmpty
              ? <PluginCapability>{}
              : await _confirmPlugin(context, pack);
          if (grant == null || !current()) return null;
          return _sendPlugin(pack, grant, current, progress);
        },
      ),
    );
    if (summary != null && current()) {
      setState(() => _notes[_DeviceAction.plugin] = summary);
    }
  }

  Future<Set<PluginCapability>?> _confirmPlugin(BuildContext context, PluginPack pack) =>
      showDialog<Set<PluginCapability>>(
        context: context,
        builder: (context) => PluginGrantDialog(pack: pack),
      );

  Future<ActionFeedback?> _sendPlugin(
    PluginPack pack,
    Set<PluginCapability> grant,
    bool Function() current,
    ValueChanged<PluginInstallProgress> progress,
  ) async {
    final engine = _activeEngine;
    if (engine == null || !current()) return null;
    void report(PluginInstallProgress? value) {
      if (value != null && current()) progress(value);
    }

    report((label: '正在检查手环', fraction: null));
    await PluginSync.send(
      _session,
      pack,
      granted: grant,
      onState: (ticket) => report(_deliveryStateProgress(ticket)),
      onProgress: (sent, total) => report(_bytesProgress(sent, total)),
    );
    if (!current()) return null;
    if (pack.kind == PluginKind.native) {
      if (engine.hello?.hasNativePluginLiveLoad == true) {
        report((label: '已写入手环，正在加载插件', fraction: null));
      }
      final result = await PluginSync.waitForNativeLoad(engine, pack.id);
      if (!current()) return null;
      return result == NativeLoadResult.ready
          ? ActionFeedback.success('「${pack.name}」已加载，可立即使用。')
          : ActionFeedback('「${pack.name}」已写入手环。${_nativeLoadMessage(result)}', _nativeLoadKind(result));
    }
    final dangerous = grant.where((c) => c.dangerous).length;
    return dangerous == 0
        ? ActionFeedback.success('已安装「${pack.name}」，可在手环的 Chaos 设置里打开。')
        : ActionFeedback.info('已安装「${pack.name}」。有 $dangerous 项高危权限，还要在手环上确认。');
  }

  String _nativeLoadMessage(NativeLoadResult result) => switch (result) {
    NativeLoadResult.ready => '已加载。',
    NativeLoadResult.deferred => '手环尚未报告加载状态，可在「插件诊断」中查看。',
    NativeLoadResult.restart => '重启手环后才能加载此插件。',
    NativeLoadResult.failed => '加载失败，详情见「插件诊断」。',
    NativeLoadResult.olderRelease => '请从「官方插件」重新投递当前版本。',
    NativeLoadResult.unconfirmed => '加载结果尚待确认，请查看「插件诊断」。',
  };

  FeedbackKind _nativeLoadKind(NativeLoadResult result) => switch (result) {
    NativeLoadResult.ready => FeedbackKind.success,
    NativeLoadResult.deferred || NativeLoadResult.unconfirmed => FeedbackKind.info,
    NativeLoadResult.restart || NativeLoadResult.olderRelease => FeedbackKind.warning,
    NativeLoadResult.failed => FeedbackKind.error,
  };

  Future<void> _manageNativePlugins() async {
    final engine = _activeEngine;
    if (engine == null) return;
    await _guard((current) async {
      _setProgress(_DeviceAction.plugin, '正在读取插件');
      final plugins = await PluginSync.installedNative(engine);
      if (!mounted || !current()) return;
      setState(() => _progress.remove(_DeviceAction.plugin));
      final canWrite = _session.access?.allows(CcPerm.write) == true;
      final canLoad = canWrite && engine.hello?.hasNativePluginLiveLoad == true;
      final supportsDelete = engine.hello?.hasNativePluginManagement == true;
      final canDelete = supportsDelete && _session.access?.allows(CcPerm.deleteRename) == true;
      final checked = <InstalledNativePlugin>{};
      final selection = await showDialog<({List<InstalledNativePlugin> plugins, _NativeAction action})>(
        context: context,
        builder: (context) => StatefulBuilder(
          builder: (context, setDialogState) {
            final enable = checked.where((p) => !p.deleting && !p.enabled).toList();
            final disable = checked.where((p) => !p.deleting && p.enabled).toList();
            final deletable = checked.where((p) => p.id != null).toList();
            void choose(_NativeAction action, List<InstalledNativePlugin> selected) {
              Navigator.pop(context, (plugins: selected, action: action));
            }
            return AlertDialog(
              title: Text(checked.isEmpty ? '管理原生插件' : '已选 ${checked.length} 项'),
              scrollable: true,
              content: plugins.isEmpty
                  ? const Text('手环上还没有原生插件。')
                  : Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (!supportsDelete)
                          const Text('更新手环上的 Chaos 后可删除插件。')
                        else if (!canDelete || !canWrite)
                          Text(!canDelete && !canWrite
                              ? '在手环上开启「写入文件」和「删除/重命名」权限。'
                              : (canDelete ? '启停需要「写入文件」权限。' : '删除需要「删除/重命名」权限。')),
                        for (final plugin in plugins)
                          CheckboxListTile(
                            contentPadding: EdgeInsets.zero,
                            controlAffinity: ListTileControlAffinity.leading,
                            title: Text(plugin.name),
                            subtitle: Text(plugin.deleting ? '删除待完成' : (plugin.enabled ? '已启用' : '已停用')),
                            value: checked.contains(plugin),
                            onChanged: canDelete || (canWrite && !plugin.deleting)
                                ? (value) => setDialogState(() {
                                      if (value == true) {
                                        checked.add(plugin);
                                      } else {
                                        checked.remove(plugin);
                                      }
                                    })
                                : null,
                          ),
                      ],
                    ),
              actions: [
                TextButton(onPressed: () => Navigator.pop(context), child: const Text('关闭')),
                if (plugins.isNotEmpty) ...[
                  TextButton(
                    onPressed: canWrite && enable.isNotEmpty ? () => choose(_NativeAction.enable, enable) : null,
                    child: const Text('启用'),
                  ),
                  TextButton(
                    onPressed: canWrite && disable.isNotEmpty ? () => choose(_NativeAction.disable, disable) : null,
                    child: const Text('停用'),
                  ),
                  if (canLoad)
                    TextButton(
                      onPressed: disable.isEmpty ? null : () => choose(_NativeAction.load, disable),
                      child: const Text('立即加载'),
                    ),
                  TextButton(
                    onPressed: canDelete && deletable.isNotEmpty ? () => choose(_NativeAction.delete, deletable) : null,
                    child: const Text('删除'),
                  ),
                ],
              ],
            );
          },
        ),
      );
      if (selection == null || !mounted || !current() || !identical(_activeEngine, engine)) return;
      final action = switch (selection.action) {
        _NativeAction.enable => '启用',
        _NativeAction.disable => '停用',
        _NativeAction.delete => '删除',
        _NativeAction.load => '加载',
      };
      final total = selection.plugins.length;
      if (selection.action == _NativeAction.delete) {
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text('删除 $total 个原生插件？'),
            scrollable: true,
            content: Text(selection.plugins.map((p) => p.name).join('、')),
            actions: [
              TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
              TextButton(onPressed: () => Navigator.pop(context, true), child: const Text('删除')),
            ],
          ),
        );
        if (confirmed != true || !current()) return;
      }
      var succeeded = 0;
      var loaded = 0;
      var processed = 0;
      var needsAction = false;
      final loadNotes = <String>[];
      final failed = <String>[];
      for (final plugin in selection.plugins) {
        if (!current() || !identical(_activeEngine, engine)) return;
        _setProgress(_DeviceAction.plugin, '正在$action ${plugin.name}', processed / total);
        try {
          switch (selection.action) {
            case _NativeAction.delete:
              await PluginSync.deleteNative(engine, plugin);
            case _NativeAction.load:
              await PluginSync.loadNative(engine, plugin);
            case _NativeAction.enable:
            case _NativeAction.disable:
              await PluginSync.setNativeEnabled(engine, plugin, selection.action == _NativeAction.enable);
          }
          if (selection.action != _NativeAction.load) succeeded++;
          final id = plugin.id;
          if (id != null && (selection.action == _NativeAction.load ||
              (selection.action == _NativeAction.enable && canLoad))) {
            final result = await PluginSync.waitForNativeLoad(engine, id);
            switch (_nativeLoadKind(result)) {
              case FeedbackKind.success:
                loaded++;
              case FeedbackKind.error:
                failed.add('${plugin.name} · ${_nativeLoadMessage(result)}');
              case FeedbackKind.warning:
                needsAction = true;
                loadNotes.add('${plugin.name} · ${_nativeLoadMessage(result)}');
              case FeedbackKind.info:
                loadNotes.add('${plugin.name} · ${_nativeLoadMessage(result)}');
            }
          }
        } on Object catch (error) {
          failed.add('${plugin.name}（${PluginSync.readableError(error)}）');
        }
        processed++;
      }
      if (current()) {
        final done = switch (selection.action) {
          _NativeAction.load => loaded == 0 ? '' : '已加载 $loaded 项。',
          _NativeAction.enable when canLoad =>
            '已启用 $succeeded 项，其中 $loaded 项已加载。',
          _NativeAction.enable => '已启用 $succeeded 项。重启手环后加载。',
          _ => '已$action $succeeded 项。重启手环后释放内存。',
        };
        final changes = selection.action == _NativeAction.load ? loaded : succeeded;
        final success = changes == 0 ? '' : done;
        final live = loadNotes.join('\n');
        final errors = failed.isEmpty ? '' : '处理失败：${failed.join('、')}';
        final kind = failed.isNotEmpty
            ? (changes > 0 || loadNotes.isNotEmpty ? FeedbackKind.warning : FeedbackKind.error)
            : needsAction
                ? FeedbackKind.warning
                : loadNotes.isNotEmpty ? FeedbackKind.info : FeedbackKind.success;
        final message = [success, live, errors].where((text) => text.isNotEmpty).join('\n');
        setState(() => _notes[_DeviceAction.plugin] = ActionFeedback(message, kind));
      }
    }, action: _DeviceAction.plugin);
  }

  Future<void> _showPluginDiagnostics() async {
    final engine = _activeEngine;
    if (engine == null) return;
    await _guard((current) async {
      final report = await PluginSync.readDiagnostics(engine);
      if (!current() || !mounted) return;
      final copy = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('插件诊断'),
          scrollable: true,
          content: SelectableText(report),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context), child: const Text('关闭')),
            TextButton(onPressed: () => Navigator.pop(context, true), child: const Text('复制日志')),
          ],
        ),
      );
      if (copy == true) {
        await Clipboard.setData(ClipboardData(text: report));
        if (current()) {
          setState(() => _notes[_DeviceAction.plugin] = const ActionFeedback.success('已复制插件诊断日志。'));
        }
      }
    }, action: _DeviceAction.plugin);
  }

  Widget _nshCard(PageTone tone) {
    final bool hasNsh = _session.access?.allows(CcPerm.nsh) ?? false;
    final NshStatus? status = _session.nshStatus;
    return PaperCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const SectionLabel('NSH 终端'),
          const SizedBox(height: 2),
          Text(
            hasNsh
                ? (status?.running == true ? '会话运行中，进入终端继续操作' : '可以在手环上执行系统命令')
                : '需要先开 NSH 权限位(设备侧 /data/chaos/connect-android.cfg)',
            style: TextStyle(fontSize: 12.5, color: tone.muted),
          ),
          if (_notes[_DeviceAction.nsh] case final note?)
            Padding(padding: const EdgeInsets.only(top: 10), child: FeedbackBanner(note)),
          const SizedBox(height: 12),
          Align(
            alignment: Alignment.centerLeft,
            child: FilledButton.tonalIcon(
              onPressed: !hasNsh || _busy ? null : _openTerminal,
              icon: const Icon(AppIcons.forward, size: 18),
              label: const Text('打开终端'),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _openTerminal() async {
    final NavigatorState nav = Navigator.of(context);
    final session = _session;
    final project = ProjectScope.read(context);
    final tone = TonePalette.device(context);
    nav.push(
      makerRoute(
        label: '终端',
        page: const NshScreen(),
        tone: (_) => tone,
        session: session,
        project: project,
      ),
    );
  }

}

/// AuthKey 输入框。控制器由对话框自己持有：对话框还在退场动画里时，
/// 调用方 Future 已经返回，提前 dispose 会让仍在树上的 TextField 崩溃。
class _AuthKeyDialog extends StatefulWidget {
  const _AuthKeyDialog({this.initial});

  final String? initial;

  @override
  State<_AuthKeyDialog> createState() => _AuthKeyDialogState();
}

class _AuthKeyDialogState extends State<_AuthKeyDialog> {
  late final TextEditingController _controller =
      TextEditingController(text: widget.initial ?? '');

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('BLE AuthKey'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              '16 字节密钥，即小米运动健康绑定日志里的 encryptKey（32 位十六进制）。'
              '只保存在本机应用私有存储，不会上传。',
              style: TextStyle(fontSize: 12.5),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _controller,
              autocorrect: false,
              decoration: const InputDecoration(
                labelText: 'AuthKey（32 位十六进制）',
                hintText: '00112233445566778899aabbccddeeff',
              ),
            ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
        FilledButton(
          onPressed: () => Navigator.pop(context, _controller.text),
          child: const Text('保存'),
        ),
      ],
    );
  }
}

/// 链路阶段的小胶囊。颜色只承担"通/没通"，文字负责说清在哪一步，
/// 免得用户把"正在接通"和"已握手"看成同一个状态。
class _StatusBadge extends StatelessWidget {
  const _StatusBadge({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return AnimatedContainer(
      duration: const Duration(milliseconds: 240),
      curve: Curves.easeOut,
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Container(
            width: 6,
            height: 6,
            decoration: BoxDecoration(shape: BoxShape.circle, color: color),
          ),
          const SizedBox(width: 6),
          AnimatedSwitcher(
            duration: const Duration(milliseconds: 200),
            child: Text(
              label,
              key: ValueKey<String>(label),
              style: TextStyle(fontSize: 11.5, color: color, fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }
}




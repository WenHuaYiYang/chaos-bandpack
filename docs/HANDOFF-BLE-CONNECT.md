# 交接：BLE V2 + AuthKey 连接方式（集成完成，待真机验证）

日期：2026-11-30。目标：同步器提供两种连接手环方式——① 现有经典蓝牙 SPP；② 新增 BLE V2 + AuthKey（手动输入 / 后续小米账号同步），净室实现。

## 当前结论

- 协议层、通道整合与设备页切换均已完成；BLE 现在与 SPP 共用同一套 `CcClient` / 文件 / 插件 / 设置功能。
- 单测覆盖：认证、帧、CRC、CTR、CCM、信封、状态机、BLE 载波收发、BLE 会话握手、设备页 BLE 切换与 AuthKey 输入。
- 当前 `flutter test test`：248 项通过，1 项跳过（缺 Kotlin 金标准的字体比对；与本功能无关）。
- **尚未做真机回归**：认证 → CCN1 HELLO → 读目录 → 装 `.chx` 需要在手机和手环上实测；文档里的验收清单仍按未勾选处理。

## 本轮补齐（已落盘）

| 文件 | 内容 |
| --- | --- |
| `lib/chaos/xiaomi_thirdparty.dart` | 外层类型改为 `OTHER = 0`（设备侧 `cc_pb_unwrap` 只认这个值），复用 `PbEnvelope.wrap` |
| `lib/chaos/xiaomi_thirdparty_unwrap.dart` | 新增 `extractCcn1Packet`，同时取回 CCN1 与 WearPacket packet id |
| `lib/chaos/ble_connection.dart` | 阶段化错误、链路关闭通知、写入串行队列、认证完成即建加密通道 |
| `lib/chaos/ble_transport.dart` | 新增 `BleTransport`：CCN1 ⇄ thirdparty_app 信封 ⇄ 加解密，向 `CcClient` 暴露与 SPP 相同的流 |
| `lib/chaos/session.dart` | `connectBle`、`setMethod`、BLE 扫描分支、统一 CcTransport 类型 |
| `lib/ui/screen/device_screen.dart` | 「经典蓝牙 / BLE（AuthKey）」切换、AuthKey 填写/更换、BLE 搜索与连接提示 |
| `android/.../BleLink.kt` | BLE 权限/适配器状态、MTU 协商、按 MTU 分片写入、GATT 写队列 |
| `android/.../MainActivity.kt` | 把 BLE 权限请求接到现有运行时权限流程 |
| `test/ble_transport_test.dart` | 模拟手环完成 AuthKey 三步 + CCN1 HELLO；错误 Key 失败；会话切换 BLE 后握手/断开 |
| `test/device_screen_ble_test.dart` | 设备页切到 BLE → 弹出 AuthKey 输入 → 保存后列出扫描结果 |
| `test/ble_auth_session_test.dart` | 修正 start() 的时序：先进入等待态再发送，避免极快应答被丢弃 |

## 关键实现约束

- BLE 的 WearPacket 外层必须是 `type = OTHER = 0`；私有身份在 CCN1 帧里。
- 收包时从 WearPacket 取 CCN1 后**重新包成与 SPP 相同的信封**再交给 `CcClient`，所以上层不需要分支。
- 发包时保留 WearPacket packet id；设备用它核对 CCN1 的 `req` 低 16 位，不能重新编号。
- GATT 写入必须串行：认证应答、业务帧和 ACK 共用一条写队列；单次写按 `MTU-3` 分片。
- 认证包是明文 DATA 帧；认证完成后 DATA 帧用会话密钥 AES-128-CTR。

## 仍需做（按顺序）

1. 真机验证：正确 AuthKey 连接 → CCN1 HELLO → 读目录 → 上传/下载 → 装 `.chx`。
2. 真机验证：错误 AuthKey 明确报「认证失败」，不崩溃、不无限重试。
3. 真机验证：手环停在非 Chaos 界面时 BLE 仍可连接。
4. 小米账号同步 AuthKey（可选，最后做）。

## 关键协议事实（核对自公开 schema/记录，仅作互操作事实）

- GATT：服务 `FE95`，RX `005E`(notify)，TX `005F`(write)；广播名 `Xiaomi Smart Band 10 Pro XXXX`。
- AuthKey：16 字节，绑定小米运动健康时生成（Mi Fitness 日志 `encryptKey`）。
- 认证：
  - 手机发 `appVerify{nonce}`（Account 字段 30）
  - 手环回 `deviceVerify{nonce,hmac}`（字段 31）
  - HKDF-SHA256：salt=`phoneNonce||watchNonce`，IKM=AuthKey，info=`miwear-auth`，L=64；字节 0–15 decKey、16–31 encKey、32–35 decNonce、36–39 encNonce
  - 手环 HMAC = HMAC(decKey, watchNonce||phoneNonce)
  - 手机证明 = HMAC(encKey, phoneNonce||watchNonce)
  - `appConfirm{encryptedNonces, encryptedDeviceInfo}`（字段 32）；deviceInfo = AES-CCM(encKey, nonce=encNonce||8×0, tag=4)，内容 `CompanionDevice{device_type=1, device_name=3}`（Android 用 0）
- 帧：`a5a5 | type | seq | len(u16) | crc16 | payload`；CRC-16/ARC 只覆盖 payload；类型 0 NACK/1 ACK/2 SessionConfig/3 Data。
- 加密：DATA 载荷 AES-128-CTR，IV=密钥本身，每条消息重置；认证包为明文。
- 外壳：`WearPacket{type=1,id=2,thirdparty_app=22}` → `ThirdpartyApp{message_content=9}` → `MessageContent{basic_info=1, content=2}` → `BasicInfo{package_name=1, fingerprint=2}`；CCN1 放入 `content`，`package_name="ChaosConnect"`，外层 type 为 `OTHER=0`。
- 设备侧 `cc_pb_unwrap` 负责取出 CCN1，与 SPP 路径共用 `chaos_files`。

## 已知坑

- 手环必须曾绑定过（AuthKey 存在）；“连接新手机”只能用小米运动健康完成，Chaos/AstroBox 都替不了。
- Mi Fitness 必须完全退出，否则 BLE 会话冲突。
- 设备侧 ChaosConnect 必须在手环上启用；SPP 还需要系统配对。
- 构建用 `ANDROID_PREFS_ROOT` 指向 `.tools/home/.android`，并把 `APPDATA` / `LOCALAPPDATA` / `USERPROFILE` 指到 `.tools/home`，否则 Flutter/Gradle 会去写默认用户目录。
- `flutter build apk` 不能直接接 `-P...`（会被当成 target 文件）；NDK 已通过 `android/gradle.properties` 的 `flutter.installedNdkVersions` 声明。

## 构建环境（工作区 `.tools/`）

```powershell
$env:ANDROID_PREFS_ROOT='E:\vibecoding\codex\chaos\.tools\home\.android'
$env:ANDROID_HOME='E:\vibecoding\codex\chaos\.tools\android-sdk'
$env:JAVA_HOME='E:\vibecoding\codex\chaos\.tools\jdk\jdk-21.0.13.1+2'
$env:GRADLE_USER_HOME='E:\vibecoding\codex\chaos\.tools\gradle-home'
$env:APPDATA='E:\vibecoding\codex\chaos\.tools\home\AppData\Roaming'
$env:LOCALAPPDATA='E:\vibecoding\codex\chaos\.tools\home\AppData\Local'
$env:USERPROFILE='E:\vibecoding\codex\chaos\.tools\home'
$env:FLUTTER_STORAGE_BASE_URL='https://storage.flutter-io.cn'
$env:PUB_HOSTED_URL='https://pub.flutter-io.cn'
cd E:\vibecoding\codex\chaos\projects\ChaosConnect
E:\vibecoding\codex\chaos\.tools\flutter\flutter\bin\flutter.bat test test
E:\vibecoding\codex\chaos\.tools\flutter\flutter\bin\flutter.bat build apk --release
```

可安装产物：`deliverables/chaos-connect/chaosconnect-2.0.13+21.apk`（手机端已改名 ChaosConnect，applicationId `com.chaos.chaosconnect`；已配对列表只显示带 Chaos 服务的设备；设备页右上角有「运行日志」，可一键复制；设备页有「配对向导」，从系统蓝牙设置返回会自动刷新）。

GitHub 直连不通：`git -c http.proxy=http://127.0.0.1:10808 -c http.version=HTTP/1.1 ...`。

## 新会话建议开场

“继续 ChaosConnect 的 BLE 连接真机验证，先读 `projects/ChaosConnect/docs/HANDOFF-BLE-CONNECT.md`；用 `deliverables/chaos-connect/chaosconnect-2.0.13+21.apk` 连接手环，跑通认证 → CCN1 HELLO → 读目录 → 装 `.chx`。”

# 连接手环的两种方式（净室规格 v0.1）

状态：规格草案，先于实现。实现方只依据本文的行为约定和公开协议事实写代码，不复制 AstroBox、Gadgetbridge、Freeband 或其它项目的源码；引用仅用于核对行为与常量。

实现状态（2026-11-30）：方式 A 已可用；方式 B 的 GATT 链路、AuthKey 认证、加密通道与 CCN1 承载已实现，设备页可切换连接方式；第 5 节的真机验收项尚未全部执行。

目标设备：小米手环 10 Pro（p67），固件 3.101.043。

## 1. 为什么有两种

| | 方式 A：经典蓝牙 SPP | 方式 B：BLE V2 + AuthKey |
| --- | --- | --- |
| 对应实现 | ChaosConnect v1（CCN1 over RFCOMM） | 小米穿戴 BLE V2 通道（FE95 / 005E / 005F） |
| 是否需要 AuthKey | 否 | 是（16 字节，绑定时由小米服务生成） |
| 是否需要小米账号 | 否 | 可选：手动输入 AuthKey，或登录账号同步 |
| 系统配对 | 必须（Android bond） | 不需要经典配对，BLE 层连接即可 |
| 手环侧前提 | Chaos 运行且 ChaosConnect 启用 | 无（只要 BLE 可连、设备已绑定过） |
| 典型用途 | 文件、插件、设置 | 同左；手环不在 Chaos 界面时也能连 |
| 失败特征 | `read ret: -1`（服务不存在/未授权） | 认证失败（HMAC 不匹配/device_type 错） |

两种方式最终都承载 **ChaosConnect CCN1 帧**：方式 A 直接放进 RFCOMM；方式 B 放进 WearPacket 的 `thirdparty_app.message_content` 字节字段（`type = OTHER = 0`），由设备侧 `cc_pb_unwrap` 取出。

## 2. 方式 A：经典蓝牙 SPP（已有）

1. Android 系统配对（bond）。
2. `createRfcommSocketToServiceRecord("43434e31-0001-4a10-8000-4348414f5301")`，设备侧通道 19。
3. 外层：`u32LE 长度 + WearPacket`；内层：CCN1 帧（16B 头：`CCN1` + version + flags + op + status + req + len，尾部 CRC32；单块 2048B，窗口 8）。
4. 手环弹「允许 Android ChaosConnect 连接」，60 秒内确认；权限位逐请求校验。
5. 失败重试：配对后 3 次、每次 2.5 秒（已实现）。

## 3. 方式 B：BLE V2 + AuthKey

### 3.1 前提

- 手环曾被小米运动健康绑定，存在 16 字节 AuthKey（Mi Fitness 日志里的 `encryptKey`，32 位 hex）。
- Mi Fitness 必须完全退出（同一设备只允许一个会话）。
- 手机授予「附近设备」权限。

### 3.2 链路

- 扫描：按广播名称 `^Xiaomi Smart Band 10 Pro [0-9A-F]{4}$` 或 service data 中的 `FE95` 匹配。
- 连接 GATT 服务 `0xFE95`：
  - `0x005E`：notify（设备 → 手机）
  - `0x005F`：write（手机 → 设备）
- 若设备只提供 BLE V1（`0051/0052/0053`），本规格不覆盖。

### 3.3 认证握手（BLE V2）

行为描述（不绑定实现语言）：

1. 手机与手环交换随机数（nonce）。
2. 用 AuthKey 与双方 nonce，经 HKDF-SHA256（info 字符串 `miwear-auth`）派生会话密钥。
3. 手环用 HMAC 证明它持有同一 AuthKey；手机校验。
4. 手机发送 `CompanionDevice`，声明 `device_type = IOS(1)` 或 `ANDROID(0)`，该消息用 AES-CCM 加密。
5. 认证完成，进入加密命令通道。

约束：
- 任一步校验失败立即断开，不得降级重试。
- 认证消息的字段顺序、长度、帧头以公开协议资料为准，实现方需用抓包/真机回归验证，不得猜测。

### 3.4 加密命令通道

- 命令为 protobuf 消息，封装在 `a5 a5` 帧中，尾部 CRC16。
- 帧载荷用 AES-128-CTR 加密，计数/IV 规则随会话。
- 设备信息、电量等命令走同一通道。
- 会话序号按连接递增，重连不得复用旧序号。

### 3.5 承载 ChaosConnect

- 认证完成后，按设备侧约定把 CCN1 帧放进 `thirdparty_app.message_content`（`type = OTHER = 0`，BasicInfo 名称 `ChaosConnect`，fingerprint 空）。
- 主机（手环）侧 `cc_pb_unwrap` 识别后交给 `chaos_files.c`，与 SPP 路径完全一致。
- 因此插件安装、文件、设置在两种方式下行为必须一致。

### 3.6 AuthKey 的来源

- **手动输入**：32 位十六进制，App 内校验长度与字符集，保存在应用私有存储（不写日志、不上传）。
- **小米账号同步**：登录后拉取同账号设备列表，取每台设备的 `encrypt_key`。仅作为便利功能；没有账号也能用。
  - 行为要求：登录失败/网络不可用时可回落手动输入；不把明文密钥写入日志或崩溃报告。
- 两种来源产生的密钥等价，不区分处理。

## 4. App 侧行为

1. 设备页提供「连接方式」选择：自动 / 经典蓝牙 / BLE（AuthKey）。
   - 自动：优先 BLE（若已保存 AuthKey 且设备可连），否则回落到 SPP。
2. 未保存 AuthKey 时，BLE 选项引导输入；输入后立即校验格式（32 hex）。
3. 连接失败展示具体阶段：扫描失败 / GATT 连接失败 / 认证失败（密钥不对）/ 会话建立超时 / CCN1 握手无应答。
4. 两种方式共用同一套上层功能（文件、插件、设置），仅传输层不同。

## 5. 验收

- [ ] 方式 A 在已配对设备上连接成功，读取文件列表。
- [ ] 方式 B 用正确 AuthKey 连接成功，读取同一文件列表。
- [ ] 方式 B 用错误 AuthKey 时明确报「认证失败」，不崩溃、不无限重试。
- [ ] 手环停在非 Chaos 界面时，方式 B 仍可连接。
- [ ] 两种方式安装同一个 `.chx` 结果一致。
- [ ] 小米账号登录可选：不登录不影响手动 AuthKey 使用。

## 6. 参考事实（只用于核对，不作为代码来源）

- BLE V2 服务/特征值、握手步骤、`a5a5` 帧与 AES-CTR：Freeband 公开协议记录（Freeband README / findings）。
- 小米穿戴认证字段与 GATT 通道：Gadgetbridge 的 Xiaomi BLE V2 实现说明。
- CCN1 帧格式与设备侧行为：本仓库 `docs/CHAOSCONNECT-ANDROID.md`、`docs/24-FILE-BRIDGE.md`。
- AuthKey 提取方式：Mi Fitness 日志中的 `encryptKey`（公开讨论与工具）。

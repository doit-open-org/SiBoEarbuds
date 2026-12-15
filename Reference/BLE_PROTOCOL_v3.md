# BLE 设备通用协议 V3

[English guide](Protocol.en.md) · [iOS 扩展与新固件字段](iOS-extensions.md) · [中文接入说明](../README.zh-CN.md)

一套面向多品类智能设备的 BLE 私有协议。App / 小程序与设备之间的发现、绑定、控制、文件传输、事件上报均由本协议定义。

- 传输层：BLE GATT，一个主服务、两对特征（控制通道 + 数据通道）
- 设备身份：6 字节 PID（产品型号）+ 6 字节 MAC（设备 ID）
- 属性模型:DP（Data Point），一套统一的可扩展编号空间
- 文件传输：字节水位滑动窗口 + PRN 流控，支持断点续传
- 安全模型：应用层 16 字节 key 鉴权，不使用 BLE 系统配对，业务数据明文

---

## 1. 通道与分层

协议有两条独立通道：

| 通道 | 特征 | 承载 | 帧格式 |
|---|---|---|---|
| **CTRL** | CTRL_TX / CTRL_RX | 命令、响应、事件、DP、PRN | L1 分包 + L2 逻辑包 + TLV |
| **DATA** | DATA_TX / DATA_RX | 文件块 | 5 字节专有帧，不分包、不带 TLV |

```
CTRL:  [L2 逻辑包: VER/TYPE | CMD | SEQ | TLV...]
         ↓ 按 MTU 切片
       [L1 分片: FLAG+PKT_ID | FRAG_SEQ | payload]

DATA:  [SESSION 1B | OFFSET 4B | data]   ← 单包永不超 MTU，无需分片
```

---

## 2. GATT

主服务 UUID：`0000FF00-0000-1000-8000-00805F9B34FB`（16-bit `0xFF00`）

| 特征 | UUID | 属性 | 方向 | 用途 |
|---|---|---|---|---|
| **CTRL_TX** | `0xFF01` | Write, Write Without Response | App → 设备 | 控制命令 |
| **CTRL_RX** | `0xFF02` | Notify（带 CCCD） | 设备 → App | 响应、事件、DP 上报、PRN |
| **DATA_TX** | `0xFF03` | Write Without Response | App → 设备 | 下行文件块 |
| **DATA_RX** | `0xFF04` | Notify（带 CCCD） | 设备 → App | 上行文件块 |

- App 必须在鉴权前完成 CTRL_RX、DATA_RX 两个 Notify 订阅。
- 控制命令默认用 Write（有 ATT 层确认）；DATA_TX 只用 Write Without Response。
- 不使用 BLE 系统配对与链路加密。

---

## 3. 广播与发现

### 3.1 广播包（ADV_IND，26 / 31 字节）

```
偏移  字节                  含义
──────────────────────────────────────────────────────
 0    02 01 06              Flags: LE General + No BR/EDR
 3    03 02 00 FF           Service UUIDs: 0xFF00（小端）
 7    12 16                 Service Data: len=18, type=0x16
 9    00 FF                 └ UUID 0xFF00（小端）
11    30                    └ PROTO_VER = v3.0（高4位主/低4位次）
12    PP PP PP PP PP PP     └ PID，6 字节 ASCII
18    MM MM MM MM MM MM     └ DEVICE_ID = MAC，大端
24    SS                    └ STATUS 位图
25    BB                    └ BATTERY 0–100
──────────────────────────────────────────────────────
合计 26 字节，余 5 字节供扩展（在 Service Data 末尾追加）
```

字节序规则：AD 结构里的 UUID 按蓝牙规范小端；Service Data 载荷内部的多字节整数一律**大端**；PID 是字符，按书写顺序原样搬运。

App 解析必须按实际长度做边界检查（含 UUID 至少 17 字节，CoreBluetooth 去掉 UUID 后至少 15 字节），不能假设长度恒为 17 —— 未来扩展在末尾追加，老 App 按长度截断即可。

**STATUS 位图：**

| Bit | 名称 | 含义（=1） |
|---|---|---|
| 0 | `BOUND` | 已被绑定 |
| 1 | `CHARGING` | 正在充电 |
| 2 | `BATTERY_LOW` | 电量低（< 20%） |
| 3 | 保留 | 必须为 0 |
| 4 | `OTA_BUSY` | 正在 OTA |
| 5 | `CONNECTED` | 已有连接（正常扫不到，调试用） |
| 6–7 | 保留 | 必须为 0 |

### 3.2 PID

**6 字节定长 ASCII**，字母表 `[0-9A-Za-z]`（base62），**大小写敏感**，不带结束符。全 `0x00` 为未烧录哨兵。

- 每款产品一个 PID，云端签发，全局唯一。
- 云端不得签发只差大小写的两个 PID。

### 3.3 白名单发现模型

**App 靠 PID 向服务器取该产品的面板（UI 与属性 schema）。未知 PID 的设备一律不显示、不连接。**

```
PID 命中本地缓存       → 显示（绝大多数情况）
PID 未知，服务器可查到 → 显示并缓存
PID 未知，查不到       → 不显示
```

- PID → 面板必须是服务端查询，不允许 App 内硬编码白名单。
- App 必须区分「附近没有设备」与「取不到产品清单」（断网），分别提示。
- 产测/售后使用工程模式，显示全部 `0xFF00` 设备（含未烧录 PID）。

### 3.4 Scan Response

只放设备名，不放任何协议必需信息：

| AD 项 | Type | 内容 |
|---|---|---|
| Complete Local Name | `0x09` | 设备名，≤ 20 字节 UTF-8，超长按字节截断 |

设备名可通过 DP `device_name` 修改，写入后设备立即刷新 Scan Response。任何流程不得依赖设备名（被动扫描收不到 Scan Response）。

### 3.5 广播参数

| 参数 | 值 |
|---|---|
| Advertising Interval | 100 ms（未绑定）/ 500 ms（已绑定） |
| Advertising Type | `ADV_IND` |
| 连接后 | **停止广播**（实现单连接约束），断开后恢复 |

---

## 4. CTRL 分包层（L1）

仅作用于 CTRL 通道。DATA 通道不经过本层。

### 4.1 分片格式

```
┌────────────────────────┬──────────┬───────────┐
│ HDR 1B                 │ FRAG_SEQ │  PAYLOAD  │
│  FLAG 2bit + PKT_ID 6bit│   1B     │  0..N 字节 │
└────────────────────────┴──────────┴───────────┘
```

| 字段 | 说明 |
|---|---|
| `FLAG` | `0b11` SOLO（不分片）/ `0b01` FIRST / `0b00` MIDDLE / `0b10` LAST |
| `PKT_ID` | 0..63 循环，每个新逻辑包 +1 |
| `FRAG_SEQ` | 包内分片序号，从 0 开始严格连续；SOLO 固定 0 |

单分片载荷 = `ATT MTU − 3 − 2`（MTU 23 → 18 B；MTU 247 → 242 B；MTU 512 → 507 B）。

### 4.2 重组规则

- `FRAG_SEQ` 必须严格连续，任何跳变整包丢弃（回 `ERR_REASSEMBLY`），不做局部恢复。
- 收到 FIRST 时若已有未完成上下文，丢弃旧上下文、计一次失败。
- FLAG=MIDDLE/LAST 但无上下文：静默丢弃。
- 重组超时 **5 s**，超时丢弃上下文。
- 收发方向各维护独立的重组上下文。
- **单逻辑包上限 1024 字节**（`MAX_PDU`，具体以 `CAPABILITY` 响应为准），超限回 `ERR_TOO_LONG`。超过上限的响应由 L2 分页解决。
- 单位时间重组失败超过 16 次：断开连接。

### 4.3 MTU 变更

- 双方立即丢弃 CTRL 重组上下文，设备发 `EVENT(MTU_CHANGED)`。
- 文件会话不中止：设备在下一个 `FILE_PRN` 里带新的 `MAX_CHUNK`，发送方从 `RECV_OFFSET` 按新块大小继续。

---

## 5. 逻辑包层（L2）

### 5.1 通用头（3 字节）

```
┌─────────┬─────────┬───────┬───────┬────────────┐
│ VER 4bit│TYPE 4bit│ CMD 1B│ SEQ 1B│  TLV BODY  │
└─────────┴─────────┴───────┴───────┴────────────┘
```

| 字段 | 说明 |
|---|---|
| `VER` | 协议主版本，当前 `3`。不认识的主版本丢弃并回 `ERR_VERSION` |
| `TYPE` | `0x0` REQ / `0x1` RSP / `0x2` NTF / `0x3` ACK（保留） |
| `CMD` | 命令字，见 §7 |
| `SEQ` | `0x01..0xFF` 循环（跳过 0）。RSP 使用与 REQ 相同的 SEQ；NTF 用发送方独立 SEQ 空间 |

没有长度字段（L1 重组后总长已知）。请求与响应共用同一 CMD，由 TYPE 区分。

### 5.2 TLV

```
┌────────┬─────────────┬──────────────┐
│ TAG 1B │ LEN 2B (BE) │ VALUE LEN 字节│
└────────┴─────────────┴──────────────┘
```

- TAG 作用域是**命令内局部**，不同 CMD 下同一 TAG 含义不同。
- **未知 TAG 必须跳过，不得报错**（前向兼容的基础）。
- TLV 顺序无关；同一 TAG 在一个包内只出现一次（数组语义的命令会显式注明「可重复」）。
- 全局保留 TAG：`0x00 T_RESULT`（u8 错误码），所有 RSP 的第一个 TLV 必须是它。

### 5.3 整数与字符串编码

- 多字节整数一律**大端**，无例外。
- 布尔 1 字节：`0x00` / `0x01`。
- 字符串 UTF-8，不带结束符，长度由 LEN 给出。

### 5.4 编号空间分段

凡是可枚举的编号空间，统一切两段：

| 段 | 归属 | 分配者 |
|---|---|---|
| 平台段 | **全局唯一**，同一编号在所有产品上是同一个含义 | 平台 |
| 产品段 | **产品特有**，含义由 PID 决定，只有该产品的面板认识 | 产品方 |

| 空间 | 平台段 | 产品段 |
|---|---|---|
| DP id | `1–63` | `64–255` |
| `EVENT_ID` | `0x01–0x3F` | `0x40–0xFF` |
| `FILE_TYPE` | `0x01–0x3F` | `0x40–0xFF` |

**核心约束：平台段的同一个编号在所有产品上必须是同一个含义。** 设备只发对自己适用的编号，不适用的直接不发；多模态设备把适用的编号全部用上即可。产品段编号对通用工具是不透明数据，原样透传，不做语义假设。

> 平台段内部按设备形态成组分配（显示一组、音频一组……）只是登记台账的组织方式，
> 便于维护和查表，**不是协议语义** —— 解析器不需要、也不应该关心一个编号属于哪个组。

---

## 6. DATA 通道帧格式

```
┌───────────┬───────────────┬───────────────────┐
│ SESSION 1B│ OFFSET 4B (BE)│ DATA (0..MAX_CHUNK)│
└───────────┴───────────────┴───────────────────┘
```

| 字段 | 说明 |
|---|---|
| `SESSION` | 会话 ID（`0x01–0xFF`），由 `FILE_*_START` 响应分配。不符的包静默丢弃 |
| `OFFSET` | 该块首字节在文件中的绝对偏移 |
| `DATA` | 长度 = ATT 包长 − 5。除最后一块外必须恰好等于 `MAX_CHUNK` |

接收端防护（统一原则：**静默丢弃 + 靠 PRN 纠正**）：

| 场景 | 处理 |
|---|---|
| 包长 < 5 / 无会话 / SESSION 不符 / 超过 MAX_CHUNK / OFFSET ≠ 期望 | 静默丢弃 |
| `OFFSET + len > TOTAL_SIZE` | 丢弃并中止会话，CTRL 回 `EVENT(SESSION_ABORTED)` |
| 未鉴权 | 静默丢弃 |

---

## 7. 命令总表

| CMD | 名称 | TYPE | 鉴权 | 说明 |
|---|---|---|---|---|
| `0x01` | `DEVICE_INFO` | REQ/RSP | 否 | 设备身份（固定六字段） |
| `0x02` | `CAPABILITY` | REQ/RSP | 否 | 版本与能力协商 |
| `0x03` | `TIME_SYNC` | REQ/RSP | 是 | 时间同步 |
| `0x04` | `FACTORY_RESET` | REQ/RSP | 是 | 恢复出厂 |
| `0x10` | `BIND` | REQ/RSP | 否* | 绑定，设备生成并返回 key |
| `0x11` | `AUTH` | REQ/RSP | 否 | 鉴权 |
| `0x12` | `UNBIND` | REQ/RSP | 是 | 解绑 |
| `0x20` | `DP_SET` | REQ/RSP | 是 | 批量写 DP |
| `0x21` | `DP_GET` | REQ/RSP | 是 | 批量读 DP（空参 = 读全部） |
| `0x22` | `DP_REPORT` | NTF | 是 | DP 变更上报 |
| `0x30` | `FILE_LIST` | REQ/RSP | 是 | 分页列出文件 |
| `0x31` | `FILE_INFO` | REQ/RSP | 是 | 单文件信息 |
| `0x32` | `FILE_DELETE` | REQ/RSP | 是 | 删除（支持批量） |
| `0x38` | `FILE_DOWN_START` | REQ/RSP | 是 | 开启下行会话 |
| `0x39` | `FILE_DOWN_END` | REQ/RSP | 是 | 结束下行会话并校验 |
| `0x3A` | `FILE_UP_START` | REQ/RSP | 是 | 开启上行会话 |
| `0x3B` | `FILE_UP_END` | REQ/RSP | 是 | 结束上行会话 |
| `0x3D` | `FILE_PRN` | NTF | 是 | 流控回执（双向） |
| `0x3E` | `FILE_ABORT` | REQ/RSP | 是 | 中止/暂停会话（双向） |
| `0x50` | `OTA_INFO` | REQ/RSP | 是 | 版本与 OTA 能力 |
| `0x51` | `OTA_START` | REQ/RSP | 是 | 触发升级 |
| `0x52` | `OTA_PROGRESS` | NTF | 是 | 升级进度 |
| `0x53` | `OTA_RESULT` | NTF | 是 | 升级结果 |
| `0x60` | `EVENT` | NTF | 是 | 统一事件上报 |

\* `BIND` 仅在未绑定时放行，已绑定回 `ERR_ALREADY_BOUND`。文件块不占命令码（走 DATA 通道）。分段：系统 `0x01–0x0F`、绑定鉴权 `0x10–0x1F`、DP `0x20–0x2F`、文件管理 `0x30–0x37`、文件传输 `0x38–0x3F`、OTA `0x50–0x5F`、事件 `0x60–0x6F`、保留 `0x70–0xFF`。

---

## 8. 系统命令

### `DEVICE_INFO (0x01)`

免鉴权。只承载身份信息，**固定六字段、不随产品扩展**。硬件规格一律走 DP（鉴权后取）。

REQ 为空。RSP：

| TAG | 名称 | 类型 | 说明 |
|---|---|---|---|
| `0x01` | `PID` | 6B ASCII | 与广播一致 |
| `0x02` | `MAC` | 6B | 设备 ID |
| `0x03` | `SN` | string | 出厂序列号 |
| `0x04` | `FW_VER` | string | 固件版本 |
| `0x05` | `HW_VER` | string | 硬件版本 |
| `0x06` | `BOUND` | u8 | 绑定状态 |

### `CAPABILITY (0x02)`

免鉴权。REQ：

| TAG | 名称 | 类型 |
|---|---|---|
| `0x01` | `APP_PROTO_VER` | u8，App 支持的协议主版本 |

RSP（主版本不兼容时 `T_RESULT = ERR_VERSION`）：

| TAG | 名称 | 类型 | 说明 |
|---|---|---|---|
| `0x01` | `PROTO_VER` | u16 | 高字节主 / 低字节次 |
| `0x02` | `CAP_BITMAP` | 4B | 能力位图，见下 |
| `0x03` | `MTU_MAX` | u16 | 设备支持的最大 ATT MTU |
| `0x04` | `MTU_CUR` | u16 | 本次连接实际协商的 MTU |
| `0x05` | `MAX_PDU` | u16 | 单逻辑包上限。App 必须读它，不要硬编码 |
| `0x06` | `PRN_INTERVAL` | u8 | 连接期提示值；会话内以 `FILE_*_START` 响应的 `PRN_N` 为准 |

**CAP_BITMAP（32 位）：**

| Bit | 能力 |
|---|---|
| 0 | 文件下发 |
| 1 | 文件拉取 |
| 2 | OTA |
| 3 | 录音 |
| 4 | 2M PHY |
| 5 | DLE |
| 6 | 断点续传 |
| 7 | `HAS_DISPLAY` 有屏幕 |
| 8 | `HAS_CAMERA` 有摄像头 |
| 9 | `HAS_MIC` 有麦克风 |
| 10 | `HAS_SPEAKER` 有扬声器 |
| 11 | BLE 语音，见 [V3.1 增补](BLE_VOICE_v3.1.md) |
| 12–31 | 保留 |

bit7–10 是形态位，多模态设备把适用的位全部点亮。能力判断一律看位图，不要从字段缺席推断。

### `TIME_SYNC (0x03)`

REQ：`0x01 UTC_SEC` u32 + `0x02 TZ_OFFSET` i16（分钟，北京 = 480）。RSP：`T_RESULT`。

### `FACTORY_RESET (0x04)`

REQ：`0x01 SCOPE` u8 —— `0x01` 仅清绑定；`0x02` 清绑定 + 全部设置（不删除用户文件，文件清理用 `FILE_DELETE`）。
RSP：`T_RESULT`。响应发出后设备延迟 500 ms 执行。重置不改变设备 MAC。

---

## 9. 绑定与鉴权

### 9.1 身份与凭据

| 项 | 定义 |
|---|---|
| 设备 ID | 6 字节 BLE 公共地址（MAC），大端，广播明文携带 |
| PID | 6 字节 ASCII 产品型号，广播明文携带 |
| 绑定 key | **16 字节，设备用硬件随机源生成**，`BIND` 响应回传。终身不轮换，明文传输 |

设备将 key 与绑定标志持久化（掉电不丢，恢复出厂清除）。App 将 key 上报服务器（设备 ↔ 用户 ↔ key），本地缓存用于快速重连。设备不与服务器交互。

### 9.2 命令流程

**`BIND (0x10)`** —— 仅未绑定设备有效。

- REQ：`0x01 USER_TAG` 8B（可选，设备只存不解释）
- RSP：`T_RESULT` + `0x01 BIND_KEY` 16B
- 绑定成功后本连接**自动进入已鉴权态**，无需再发 `AUTH`。

**`AUTH (0x11)`**

- REQ：`0x01 KEY` 16B
- RSP：`T_RESULT`（`OK` / `ERR_AUTH_FAILED` / `ERR_NOT_BOUND`）

**`UNBIND (0x12)`** —— REQ 空，RSP `T_RESULT`。设备清除 key、中止所有会话、恢复可配对状态。设备不在线时 App 向服务器解绑即可，设备端 key 在下次成功 `BIND` 时被覆盖。

### 9.3 未鉴权白名单

未鉴权连接只放行 `DEVICE_INFO` / `CAPABILITY` / `BIND` / `AUTH`，其余回 `ERR_UNAUTHORIZED`。未鉴权状态下 DATA 通道的一切写入静默丢弃。

### 9.4 超时与失败

| 场景 | 处理 |
|---|---|
| key 不匹配 | 回 `ERR_AUTH_FAILED`，失败计数 +1 |
| 失败 3 次 | 断开连接 |
| 连接后 30 s 未鉴权 | 断开 |
| 已鉴权、空闲超时（默认 300 s）无任何 CTRL/DATA 活动 | 断开。时长由 DP 13 配置，**`0` = 永不因空闲断开**；传输/OTA 中暂停计时 |

任何 CTRL 命令都会重置空闲计时，因此不设专门的心跳命令 —— 长连接场景（DP 13 = 0）下建议 App 周期性发一次轻量 `DP_GET` 证明自己仍在管理该设备。链路本身的存活由 BLE supervision timeout 保证，与本超时无关。

### 9.5 连接策略

同一时间只允许一个连接：**连接建立即停止广播**，断开后恢复。

控制通道优先级：设备侧 CTRL_RX 队列对 DATA_RX 队列有绝对优先级；App 侧有控制命令待发时先发完 CTRL_TX 再继续 DATA_TX。

### 9.6 设备状态机

```
UNBOUND（未绑定，广播 BOUND=0）
  └─ 连接 → UNBOUND_CONN ─ BIND 成功 → AUTHED
BOUND_IDLE（已绑定未连接，广播 BOUND=1）
  └─ 连接 → BOUND_CONN ─ AUTH 成功 → AUTHED
AUTHED ─ FILE_*_START → TRANSFER ─ END/ABORT/超时 → AUTHED
AUTHED ─ OTA_START → OTA
AUTHED ─ UNBIND / FACTORY_RESET → UNBOUND
任意已连接态 ─ 断开 / 未鉴权超时 → 回到对应 IDLE 态
```

| 状态 | 允许的命令 |
|---|---|
| `UNBOUND_CONN` | `DEVICE_INFO` `CAPABILITY` `BIND` `AUTH` |
| `BOUND_CONN` | `DEVICE_INFO` `CAPABILITY` `AUTH`（`BIND` 回 `ERR_ALREADY_BOUND`） |
| `AUTHED` | 全部 |
| `TRANSFER` | 全部，但 `FILE_*_START` / `OTA_START` 回 `ERR_BUSY`（单会话） |
| `OTA` | 仅 `DEVICE_INFO` `OTA_INFO` `OTA_PROGRESS` `OTA_RESULT` |

---

## 10. DP（设备属性）

### 10.1 DP 单元

```
┌──────────┬─────────┬─────────────┬────────────────┐
│ DP_ID 1B │ TYPE 1B │ LEN 2B (BE) │ VALUE LEN 字节  │
└──────────┴─────────┴─────────────┴────────────────┘
```

| TYPE | 名称 | 长度 | 说明 |
|---|---|---|---|
| `0x00` | `RAW` | 变长 | 原始字节 |
| `0x01` | `BOOL` | 1 | `0x00` / `0x01` |
| `0x02` | `INT` | 4 | 有符号 32 位大端 |
| `0x03` | `ENUM` | 1 | 枚举 |
| `0x04` | `STRING` | 变长 | UTF-8 |
| `0x05` | `BITMAP` | 1/2/4 | 位图 |

### 10.2 命令

**`DP_SET (0x20)`** —— REQ：DP 单元序列。RSP：`T_RESULT` + 每个失败 DP 的 `0x01 FAILED_DP`（u8 dpid + u8 errcode，可重复）。部分成功时 `T_RESULT = ERR_PARTIAL`。

**`DP_GET (0x21)`** —— REQ：`0x01 DP_LIST`（dpid 列表，每字节一个；**省略 = 读全部**）。RSP：`T_RESULT` + DP 单元序列。全量响应超过 `MAX_PDU` 时回 `ERR_TOO_LONG`，App 改为分批读。

**`DP_REPORT (0x22)` NTF** —— Body 为变更的 DP 单元序列。同一 DP 连续变更合并，最小上报间隔 200 ms；慢变量（如电量）按阈值上报。

错误码：不存在的 dpid 回 `ERR_DP_NOT_FOUND`；写只读回 `ERR_DP_READONLY`；类型/范围不符回 `ERR_DP_TYPE` / `ERR_DP_RANGE`。

### 10.3 平台段 DP 分配 —— 通用属性

| DP | 名称 | 类型 | 读写 | 说明 |
|---|---|---|---|---|
| 1 | `battery` | INT | R | 电量 0–100 |
| 2 | `charging` | BOOL | R | 充电中 |
| 3 | `storage_total_kb` | INT | R | 存储总容量，0 = 未知 |
| 4 | `storage_free_kb` | INT | R | 剩余空间 |
| 5 | `rssi` | INT | R | 当前连接 RSSI（−127..0） |
| 6 | `device_name` | STRING | RW | ≤20 B。写入后立即更新 Scan Response |
| 7 | `file_count` | INT | R | 文件总数 |
| 8 | `max_file_size` | INT | R | 单文件大小上限（字节） |
| 9 | `coproc_state` | ENUM | R | 协处理器状态：0=断电, 1=启动中, 2=就绪, 3=无响应, 4=故障 |
| 10 | `coproc_fw_ver` | STRING | R | 协处理器固件版本 |
| 12 | `volume` | INT | RW | 音量 0–100 |
| 13 | `idle_disconnect_s` | INT | RW | 空闲断连超时 60–3600 s；**`0` = 永不因空闲断开**（长连接设备） |

DP 9/10 只对**多芯片设备**有意义：主控之外还有一颗协处理器（WiFi/影像/算力芯片），设备的部分能力由它提供。协处理器未就绪时，依赖它的 DP 与控制一律回 `ERR_BUSY` —— 没有这两个 DP，App 只能看到「点了没反应」而无从解释。单芯片设备不实现它们。

### 10.4 平台段 DP 分配 —— 按形态成组的属性

设备只实现适用的组；编号与 10.3 同属平台段，全局唯一。

| 编号段 | 组 |
|---|---|
| 20–31 | 显示 |
| 32–39 | 网络/连接 |
| 40–49 | 音频/录音 |
| 50–63 | 影像/摄像 |

未列出的编号为该组预留，新增属性向组内空位追加，不重排已分配编号。


**显示组：**

| DP | 名称 | 类型 | 读写 | 说明 |
|---|---|---|---|---|
| 20 | `screen_w` | INT | R | 屏幕宽（像素） |
| 21 | `screen_h` | INT | R | 屏幕高（像素） |
| 22 | `screen_shape` | ENUM | R | 0=方形, 1=圆形 |
| 23 | `media_coded_w` | INT | R | **素材编码宽度**（可能大于屏幕宽，见下） |
| 24 | `media_coded_h` | INT | R | 素材编码高度 |
| 25 | `jpeg_constraint` | BITMAP | R | JPEG 约束位图，见下 |
| 26 | `brightness` | INT | RW | 亮度 0–100 |
| 27 | `screen_timeout_s` | INT | RW | 熄屏超时，0=常亮 |
| 28 | `current_media_id` | INT | RW | 当前显示素材（= file_id，**按不透明 u32 搬运**，不做范围解释），写入即切换 |
| 29 | `play_interval_s` | INT | RW | 轮播间隔（秒） |
| 30 | `play_mode` | ENUM | RW | 播放模式 |

素材必须按 `media_coded_w/h` 编码，不是 `screen_w/h` —— 解码流水线可能要求 16 像素对齐（如屏 360×360、编码 368×368），尺寸不符在 `FILE_DOWN_END` 被拒（`ERR_FILE_TYPE`）。

`jpeg_constraint` 位（=1 为强制）：bit0 Baseline（SOF0）；bit1 8-bit 精度；bit2 YUV420（采样 22-11-11）；bit3 完整 SOI/EOI。

**网络/连接组：**

设备自带 WiFi 热点 + HTTP 服务时使用。BLE 只负责引导 —— 下发热点接入参数，文件的列举与下载在 HTTP 侧完成。

| DP | 名称 | 类型 | 读写 | 说明 |
|---|---|---|---|---|
| 32 | `net_ctrl` | ENUM | W | 0=关闭热点, 1=开启热点 |
| 33 | `net_state` | ENUM | R | 0=关闭, 1=启动中, 2=就绪, 3=故障 |
| 34 | `net_ssid` | STRING | R | 热点名 |
| 35 | `net_password` | STRING | R | 热点密码，空串 = 开放网络 |
| 36 | `net_base_url` | STRING | R | HTTP 服务基址，如 `http://192.168.4.1:80` |

**`net_ctrl` 是异步请求，`net_state` 才是权威状态。** `DP_SET {32:1}` 的响应只表示指令已受理，不表示热点已可用 —— 从上电到 HTTP 服务就绪通常是秒级。设备在状态变化时主动 `DP_REPORT` 上报 DP 33，App 据此推进，不要轮询。

`net_state ≠ 2` 时，DP 34/35/36 一律返回空串。App 以此判断参数尚未就绪，无需额外错误码。


**音频/录音组：**

| DP | 名称 | 类型 | 读写 | 说明 |
|---|---|---|---|---|
| 40 | `rec_format` | ENUM | R | 1=MP3, 2=WAV, 3=OPUS |
| 41 | `rec_sample_rate` | INT | R | Hz |
| 42 | `rec_channels` | INT | R | 声道数 |
| 43 | `rec_bitrate` | INT | R | bps |
| 44 | `record_state` | ENUM | R | 0=空闲, 1=录音中, 2=保存中, 3=播放中 |
| 45 | `record_ctrl` | ENUM | W | 1=开始录音, 2=停止录音 |
| 46 | `record_elapsed_s` | INT | R | 当前录音时长 |
| 47 | `record_count` | INT | R | 录音文件数 |

**影像/摄像组：**

| DP | 名称 | 类型 | 读写 | 说明 |
|---|---|---|---|---|
| 50 | `cam_state` | ENUM | R | 0=空闲, 1=录像中, 2=拍照中 |
| 51 | `cam_ctrl` | ENUM | W | 1=开始录像, 2=停止录像, 3=拍照 |
| 52 | `video_elapsed_s` | INT | R | 当前录像已录时长 |
| 53–59 | *预留* | | | 录制参数（分辨率、帧率、码率、分段时长） |
| 60 | `photo_count` | INT | R | 图片文件数 |
| 61 | `video_count` | INT | R | 视频文件数 |

摄像头同一时刻只做一件事，故 `cam_ctrl` 为单一枚举而非拍照/录像两套控制。

**只写 DP 的读取行为：** `net_ctrl` / `record_ctrl` / `cam_ctrl` 均为只写。`DP_GET` 显式列出只写 DP 时跳过该单元、不返回，且不因此使整条命令失败；省略 `DP_LIST` 读全部时同样不返回只写 DP。

**分类计数与容量：** `photo_count` / `video_count` / `record_count` 之和等于通用段 `file_count`（DP 7）；容量直接复用通用段 `storage_total_kb` / `storage_free_kb`（DP 3/4）。这几项不依赖热点即可读取。设备若把文件托管在协处理器上（如 WiFi 芯片），由主控经内部链路代查后填充。

---

## 11. 文件管理

本章与第 12 章由 `CAPABILITY` 的 `FILE_DOWN` / `FILE_UP` 位门控。两位皆为 0 的设备（例如文件走带外通道下载的设备）不实现本章命令，一律回 `ERR_UNSUPPORTED`；此类设备仍应提供 DP 3/4/7 等容量与计数摘要。

### `FILE_LIST (0x30)`

REQ：

| TAG | 名称 | 类型 | 说明 |
|---|---|---|---|
| `0x01` | `FILE_TYPE` | u8 | 过滤类型，`0x00` = 全部 |
| `0x02` | `CURSOR` | u16 | 分页游标，首次传 0 |
| `0x03` | `LIMIT` | u8 | 本页最多条数（设备可自行下调） |

RSP：

| TAG | 名称 | 类型 | 说明 |
|---|---|---|---|
| `0x01` | `NEXT_CURSOR` | u16 | **`0xFFFF` = 无下一页，这是唯一的终止判据** |
| `0x02` | `TOTAL` | u16 | 可选，0/省略 = 未知。不要用它做终止或进度判断 |
| `0x03` | `ENTRY` | 变长 | 文件条目，可重复 |

ENTRY 结构（定长前缀 + 变长名）：

```
file_id(4,BE) | type(1) | size(4,BE) | mtime(4,BE) | duration_s(2,BE) | name_len(1) | name(UTF-8)
```

- **返回条数少于 LIMIT 不代表结束**，必须翻到 `NEXT_CURSOR == 0xFFFF`。
- `file_id` 只在同一 `FILE_TYPE` 内唯一。`FILE_INFO` / `FILE_DELETE` / `FILE_UP_START` 均支持可选 `FILE_TYPE` TLV 消歧，**建议始终携带**。
- 设备保证单页响应不超过 `MAX_PDU`。

### `FILE_INFO (0x31)`

REQ：`0x01 FILE_ID` u32 + `0x02 FILE_TYPE` u8（可选）。
RSP：`T_RESULT` + `0x01 ENTRY`（同上）+ 类型相关扩展 TLV：

| TAG | 名称 | 类型 | 适用 | 说明 |
|---|---|---|---|---|
| `0x10` | `AUDIO_FORMAT` | u8 | 录音 | 1=MP3, 2=WAV, 3=OPUS |
| `0x11` | `SAMPLE_RATE` | u32 | 录音 | Hz |
| `0x12` | `CHANNELS` | u8 | 录音 | |
| `0x13` | `BITRATE` | u32 | 录音 | bps |
| `0x14` | `CRC32` | u32 | 全部 | 整文件 CRC32。可选，0 = 未计算 |

### `FILE_DELETE (0x32)`

REQ：`0x01 FILE_ID` u32（可重复，批量）+ `0x02 FILE_TYPE` u8（可选，作用于全部 id）。
RSP：`T_RESULT` + `0x01 FAILED_ID`（u32 + u8 errcode，可重复）。

---

## 12. 文件传输

### 12.1 可靠性机制

BLE 链路层已保证有序、无重复、无丢失。应用层「丢包」只来自接收方缓冲溢出（必然连续丢一串）或断连。因此采用**字节水位滑动窗口（连续 ARQ）+ PRN 回执 + Go-Back-N 回退**，不做 SACK。

发送方维护两个水位：`in_flight = sent_offset − acked_offset`。

```
只要 in_flight < WINDOW 且还有数据 → 持续发送，从不停下等回执
收到 PRN → acked_offset = RECV_OFFSET，窗口释放
PRN 的 RECV_OFFSET < 预期 → sent_offset 回退到 RECV_OFFSET（快速重传）
```

关键关系：**`PRN_N × MAX_CHUNK ≈ WINDOW / 2`**（半窗回执）—— 保证发送方在耗尽窗口前一定已收到新信用，发送循环永不阻塞。

### 12.2 会话参数

| 参数 | 值 | 说明 |
|---|---|---|
| `MAX_CHUNK` | `min(ATT_MTU − 3, 512) − 5` | 512 夹取来自 ATT 属性值上限（规范硬性 512 octets） |
| `WINDOW` | `min(16384, 32 × MAX_CHUNK)` 字节 | 在途未确认字节上限，接收方在 `*_START` 响应下发，可在 PRN 中动态调整 |
| 窗口下限 | `6 × MAX_CHUNK` | 拥塞降窗的地板 |
| `PRN_N` | `WINDOW / (2 × MAX_CHUNK)` 包，最小 1，**无额外下限钳位** | |
| 快速 PRN 抑制窗口 | 50 ms | 防错序包引发 PRN 风暴 |
| 接收方保活 PRN | ≥150 ms 无回执即补发 | 见 12.4 |
| PRN 超时 / 最大重试 | 500 ms / 5 轮 | 超限回 `ERR_TIMEOUT` |
| 会话无进展超时 | 30 s | 中止会话，保留已传部分供续传 |
| 并发会话数 | 1 | |

窗口按**字节**计量：MTU 中途变更时窗口语义不变，块数自动适应。

拥塞控制用真实信号：接收方落盘缓冲排满 → `WINDOW` 减半（下限 `6 × MAX_CHUNK`），随 PRN 告知；连续 8 轮无背压 → `WINDOW` ×1.5 缓增回上限。

### 12.3 下行（App → 设备）

```
App                                设备
 │  FILE_DOWN_START REQ             │
 │─────────────────────────────────>│  检查空间/类型，查续传指纹
 │  RSP(sid, max_chunk, window,     │
 │      prn_n, resume_offset)       │
 │<─────────────────────────────────│
 │  [DATA] 从 resume_offset 连续发   │
 │═════════════════════════════════>│
 │        FILE_PRN(recv_offset,     │
 │<─ ─ ─ ─ ─ crc_acc) 持续回执 ─ ─ ─│
 │  FILE_DOWN_END REQ               │
 │─────────────────────────────────>│  校验整文件 CRC32，临时文件转正
 │  RSP(OK, file_id)                │
 │<─────────────────────────────────│
```

#### `FILE_DOWN_START (0x38)`

REQ：

| TAG | 名称 | 类型 | 说明 |
|---|---|---|---|
| `0x01` | `FILE_TYPE` | u8 | |
| `0x02` | `NAME` | string | ≤64 B。仅用于显示与日志，设备落盘用自己生成的名字 |
| `0x03` | `TOTAL_SIZE` | u32 | |
| `0x04` | `CRC32` | u32 | 整文件 CRC32（IEEE 802.3） |
| `0x05` | `MTIME` | u32 | Unix 秒 |
| `0x06` | `OVERWRITE_ID` | u32 | 可选，覆盖指定 file_id |

RSP：

| TAG | 名称 | 类型 | 说明 |
|---|---|---|---|
| `0x01` | `SESSION_ID` | u8 | `0x01–0xFF` |
| `0x02` | `MAX_CHUNK` | u16 | 块数据长度上限（不含 5 字节头） |
| `0x03` | `WINDOW` | u16 | 在途字节上限 |
| `0x04` | `PRN_N` | u8 | PRN 间隔（包数） |
| `0x05` | `RESUME_OFFSET` | u32 | 断点续传起点，0 = 从头 |

**续传指纹 = `(FILE_TYPE, TOTAL_SIZE, CRC32)`**，`NAME` 不参与。存在同指纹的未完成临时文件时返回已落盘长度；否则返回 0 并清除旧临时文件。

**文件标识的权威来源是 `FILE_DOWN_END` 响应的 `FILE_ID`**，不是请求里的 `NAME`。

#### `FILE_PRN (0x3D)` NTF

| TAG | 名称 | 类型 | 说明 |
|---|---|---|---|
| `0x01` | `SESSION_ID` | u8 | |
| `0x02` | `RECV_OFFSET` | u32 | 已连续接收并落盘的字节数（= 下一个期望 offset） |
| `0x03` | `CRC32_ACC` | u32 | 本会话已收字节的累计 CRC32（中间态）。**起点是 `RESUME_OFFSET` 不是 0** |
| `0x04` | `WINDOW` | u16 | 可选，动态调整在途上限 |
| `0x05` | `MAX_CHUNK` | u16 | 可选，MTU 变更后的新块大小 |
| `0x06` | `FLAGS` | u8 | bit0 = 异常触发（快速重传）；bit1 = 接收方拥塞 |

发送方处理：

| 情况 | 动作 |
|---|---|
| `RECV_OFFSET` == 预期且 CRC 一致 | 释放窗口，继续发 |
| `RECV_OFFSET` < 预期 | `sent_offset = acked_offset = RECV_OFFSET`，快速重传 |
| `RECV_OFFSET` > 已发 | 协议错误，`FILE_ABORT` |
| `CRC32_ACC` 不一致 | 回退到**本会话起点**（`RESUME_OFFSET`）重传并复位增量 CRC |
| 带 `WINDOW` / `MAX_CHUNK` | 立即采用新值 |

接收方发 PRN 的时机：① 每收满 `PRN_N` 个连续包；② 收到 offset ≠ 期望（立即，bit0=1，受 50 ms 抑制）；③ 收到最后一块（立即）；④ 拥塞调窗（立即，bit1=1）；⑤ 保活：有已收未回执数据且距上次 PRN ≥ 150 ms。

**PRN 可能在任意时刻到达，发送方处理必须幂等** —— `RECV_OFFSET` 未推进的 PRN 不做任何事。

#### `FILE_DOWN_END (0x39)`

REQ：`0x01 SESSION_ID` u8。RSP：`T_RESULT` + `0x01 FILE_ID` u32。
设备重读落盘数据校验整文件 CRC32，通过后临时文件原子转正；失败回 `ERR_CRC` 并保留临时文件供重传。

### 12.4 上行（设备 → App）

结构与下行完全对称，方向相反：设备在 DATA_RX 上 Notify 数据帧，App 在 CTRL_TX 上回 PRN。

#### `FILE_UP_START (0x3A)`

REQ：

| TAG | 名称 | 类型 | 说明 |
|---|---|---|---|
| `0x01` | `FILE_ID` | u32 | |
| `0x02` | `RESUME_OFFSET` | u32 | 可选，App 已落盘的字节数 |
| `0x03` | `WINDOW` | u16 | 可选，App 声明自己的承受能力 |
| `0x04` | `FILE_TYPE` | u8 | 可选，消歧，建议携带 |

RSP：`T_RESULT` + `SESSION_ID` u8 (`0x01`) + `MAX_CHUNK` u16 (`0x02`) + `WINDOW` u16 (`0x03`，取设备建议与 App 声明的较小值) + `PRN_N` u8 (`0x04`) + `TOTAL_SIZE` u32 (`0x05`) + `CRC32` u32 (`0x06`，可选，0 = 未计算)。

上行方向窗口由 App（接收方）说了算；续传 offset 由 App 提供。

#### `FILE_UP_END (0x3B)`

REQ：`0x01 SESSION_ID`。RSP：`T_RESULT`。App 落盘后自行比对整文件 CRC32。

### 12.5 `FILE_ABORT (0x3E)` —— 双向

REQ：`0x01 SESSION_ID` u8 + `0x02 KEEP_PARTIAL` u8。
RSP：`T_RESULT`。

- `KEEP_PARTIAL=1` = **暂停**：保留已传部分，恢复时重发 `*_START` 拿 `RESUME_OFFSET`。
- `KEEP_PARTIAL=0` = **取消**：删除临时文件。

进度不需要专门命令：发送方看自己的 offset，接收方权威进度就是 PRN 的 `RECV_OFFSET`。

---

## 13. OTA

本协议不搬运固件包，只负责：查版本、判断能否升级、触发移交、回传进度与结果。固件字节怎么传由 `OTA_CHANNEL` 声明：

| 值 | 含义 |
|---|---|
| `0x00` | 不支持 OTA |
| `0x01` | 厂商私有通道（具体实现由 PID 决定，本协议不关心） |
| `0x02` | 走本协议的文件传输（§12），固件作为一个 `FILE_TYPE` 下发。预留 |

### `OTA_INFO (0x50)`

RSP：`0x01 FW_VER` string + `0x02 OTA_CHANNEL` u8 + `0x03 DOUBLE_BANK` u8 + `0x04 BATTERY_MIN` u8。

### `OTA_START (0x51)`

REQ：`0x01 TARGET_VER` string + `0x02 FW_SIZE` u32。
RSP：`T_RESULT`（`ERR_LOW_BATTERY` / `ERR_BUSY` / `ERR_NO_SPACE`）。

响应 OK 后设备进入 OTA 态：中止所有会话，仅接受 `DEVICE_INFO` 与 `OTA_*`，控制权移交 `OTA_CHANNEL` 指定的通道。

### `OTA_PROGRESS (0x52)` / `OTA_RESULT (0x53)` —— NTF

PROGRESS：`0x01 PERCENT` u8 + `0x02 STAGE` u8（1=传输, 2=校验, 3=写入, 4=重启）。
RESULT：`T_RESULT` + `0x01 NEW_VER` string。

---

## 14. 事件上报

### `EVENT (0x60)` —— NTF

| TAG | 名称 | 类型 | 说明 |
|---|---|---|---|
| `0x01` | `EVENT_ID` | u8 | 见下 |
| `0x02` | `TIMESTAMP` | u32 | Unix 秒 |
| `0x03` | `PARAM` | 变长 | 含义随 EVENT_ID |

**平台段 EVENT_ID：**

| ID | 名称 | PARAM |
|---|---|---|
| `0x01` | `KEY_PRESS` | u8 键码 + u8 动作（1=短按, 2=长按, 3=双击） |
| `0x02` | `BATTERY_LOW` | u8 当前电量 |
| `0x03` | `BATTERY_CRITICAL` | u8 当前电量，即将关机 |
| `0x04` | `CHARGE_STATE` | u8（0=拔出, 1=插入, 2=充满） |
| `0x05` | `RECORD_DONE` | u32 新录音 file_id |
| `0x06` | `RECORD_ERROR` | u8 错误码 |
| `0x07` | `STORAGE_FULL` | u32 剩余 KB |
| `0x08` | `MTU_CHANGED` | u16 新 MTU |
| `0x0A` | `FACTORY_RESET_DONE` | 空，重置前最后一条 |
| `0x0B` | `SESSION_ABORTED` | u8 session_id + u8 原因码 |

App 对未收到的事件保持容忍，不要依赖事件做状态机推进。

---

## 15. 错误码

| 码 | 名称 | 含义 |
|---|---|---|
| `0x00` | `OK` | 成功 |
| `0x01` | `ERR_UNKNOWN_CMD` | 未知命令字 |
| `0x02` | `ERR_VERSION` | 协议主版本不兼容 |
| `0x03` | `ERR_UNAUTHORIZED` | 未鉴权，或当前状态不允许 |
| `0x04` | `ERR_AUTH_FAILED` | 鉴权 key 不匹配 |
| `0x05` | `ERR_NOT_BOUND` | 设备未绑定 |
| `0x06` | `ERR_ALREADY_BOUND` | 已被绑定 |
| `0x07` | `ERR_BUSY` | 设备忙 |
| `0x08` | `ERR_INVALID_PARAM` | 参数错误 |
| `0x09` | `ERR_TOO_LONG` | 超出单逻辑包上限 |
| `0x0A` | `ERR_UNSUPPORTED` | 能力不支持（对照 `CAP_BITMAP`） |
| `0x0B` | `ERR_PARTIAL` | 批量操作部分失败 |
| `0x20` | `ERR_NO_SPACE` | 空间不足 |
| `0x21` | `ERR_FILE_NOT_FOUND` | 文件不存在 |
| `0x22` | `ERR_FILE_TYPE` | 文件类型/格式不支持 |
| `0x23` | `ERR_STORAGE_IO` | 存储读写失败 |
| `0x24` | `ERR_FILE_TOO_LARGE` | 超出单文件上限 |
| `0x25` | `ERR_FILE_IN_USE` | 文件被占用 |
| `0x30` | `ERR_NO_SESSION` | 会话不存在 |
| `0x31` | `ERR_SESSION_EXISTS` | 已有进行中会话 |
| `0x32` | `ERR_OFFSET` | offset 越界或不连续 |
| `0x33` | `ERR_CRC` | 校验失败 |
| `0x34` | `ERR_TIMEOUT` | 重试耗尽 |
| `0x35` | `ERR_RESUME_MISMATCH` | 续传指纹不匹配 |
| `0x36` | `ERR_REASSEMBLY` | 分包重组失败 |
| `0x40` | `ERR_DP_NOT_FOUND` | dpid 不存在 |
| `0x41` | `ERR_DP_READONLY` | 写只读 DP |
| `0x42` | `ERR_DP_TYPE` | DP 类型不匹配 |
| `0x43` | `ERR_DP_RANGE` | DP 取值越界 |
| `0x50` | `ERR_LOW_BATTERY` | 电量低于升级门限 |
| `0x51` | `ERR_OTA_VERSION` | 固件版本不允许 |
| `0x52` | `ERR_OTA_FAILED` | 升级失败 |

---

## 16. 常量表

### 16.1 FILE_TYPE

| 值 | 名称 | 说明 |
|---|---|---|
| `0x00` | `ANY` | 仅用于 `FILE_LIST` 过滤 |
| `0x01` | `IMAGE` | 静态图片 |
| `0x02` | `ANIMATION` | 动画素材 |
| `0x03` | `RECORD` | 录音 |
| `0x04` | `CONFIG` | 设备配置文件 |
| `0x05` | `VIDEO` | 真视频，预留 |
| `0x06–0x3F` | 平台段保留 | 全局唯一分配 |
| `0x40–0xFF` | 产品特有类型 | 含义由 PID 决定 |

具体的媒体封装格式不在本协议定义范围：协议只负责把字节流完整送达，格式校验由设备媒体层负责，失败在 `FILE_DOWN_END` 回 `ERR_FILE_TYPE`。

### 16.2 协议常量

| 常量 | 值 |
|---|---|
| Service UUID | `0xFF00` |
| 协议版本 | 广播 `0x30`（v3.0）；`CAPABILITY` `0x0300` |
| 单逻辑包上限 `MAX_PDU` | 1024 B（以 `CAPABILITY` 响应为准） |
| L1 重组超时 / 失败上限 | 5 s / 16 次（超限断开） |
| ATT 属性值上限 | 512 B（`MAX_CHUNK` 夹取用） |
| 鉴权超时 / 失败上限 | 30 s / 3 次 |
| 空闲断连超时 | 默认 300 s（DP 13 可调 60–3600，0 = 永不超时） |
| 窗口 `WINDOW` | `min(16384, 32 × MAX_CHUNK)` B，下限 `6 × MAX_CHUNK` |
| `PRN_N` | `WINDOW / (2 × MAX_CHUNK)` 包，最小 1 |
| 保活 PRN / 快速 PRN 抑制 | 150 ms / 50 ms |
| PRN 超时 / 最大重试 | 500 ms / 5 |
| 会话无进展超时 | 30 s |
| DP 上报节流 | 200 ms |
| 低电阈值（STATUS.bit2） | 20% |
| 绑定 key | 16 B |
| PID | 6 B ASCII，`[0-9A-Za-z]`，大小写敏感 |
| 设备 ID | 6 B（MAC，大端） |
| 广播包总长 | 26 B（余 5） |
| 设备名 | ≤ 20 B UTF-8 |
| `FILE_LIST` 结束游标 | `0xFFFF` |

### 16.3 CRC-32

IEEE 802.3 标准 CRC-32：多项式 `0xEDB88320`（反射），初值 `0xFFFFFFFF`，结果取反。`FILE_PRN.CRC32_ACC` 传中间态（未取反、未做最终异或），且起点为会话的 `RESUME_OFFSET`。

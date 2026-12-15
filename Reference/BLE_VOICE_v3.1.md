# BLE 语音增补（V3.1）

[English guide](Protocol.en.md) · [iOS 扩展与新固件字段](iOS-extensions.md) · [中文接入说明](../README.zh-CN.md)

本文是 [BLE_PROTOCOL_v3.md](BLE_PROTOCOL_v3.md) 的增补，定义纯 BLE（不用 PAN）方案下 AI 对话、对讲、通话录音的命令和音频流。V3 原有内容不变，主版本仍是 3，`CAPABILITY.PROTO_VER` 报 `0x0301`，`CAP_BITMAP` 的 bit11 = 支持本增补（App 据此决定发不发 `VOICE_HELLO`）。

分工：

- **耳机**：采集、编解码、抖动缓冲和播放（含 TWS 双耳同步）、按键、提示音、电话优先等本地规则。只通过 BLE 收发编码好的音频帧和少量控制消息。
- **手机（小程序 / App）**：所有网络和服务器逻辑。包括小智 OTA 检查和 WebSocket 会话、对讲中继的注册保活和呼叫状态机、录音包上传。

---

## 1. 设计原则

1. **控制和数据分开走。** 控制消息走 CTRL 通道（L1 分片 + L2 + TLV）；音频帧走 DATA 通道，用固定格式的二进制帧，不分片、不带 TLV。
2. **不做应用层重传。** 同一条 BLE 连接上，链路层已经保证不丢、不乱、不重。应用层丢数据只有两种情况：发送方自己的缓冲满了（发送方知道），或者连接断了（双方都知道）。所以：
   - 控制消息发出即可，不需要 ACK 和重试；
   - 连接一断，所有语音会话由两端各自就地结束，不续传。
3. **实时优先。** 音频按截止时间丢帧：发送方排队超过期限的帧直接丢，并在下一包标出断档。BLE 链路层本身也是"不丢包、只排队"，不在应用层丢，延迟就会越积越大。
4. **方向固定，不用通用 RPC。**
   - 手机 → 耳机：用 REQ/RSP（命令，需要知道耳机收没收、能不能做）。
   - 耳机 → 手机：只用 NTF（事件）。耳机上的事件都是"用户做了什么 / 本地发生了什么"，手机收到后按自己的状态机处理，结果再用 REQ 告诉耳机。
   - 这样耳机不需要维护"等响应"的表和超时，手机侧的状态机是唯一权威。
5. **加密**：本期不加密，与 V3 相同。DATA 帧 FLAGS 留了位，以后可以按会话打开。

---

## 2. 命令总表（`0x40–0x4F`，V3 §7 的空闲段）

| CMD | 名称 | TYPE | 方向 | 说明 |
|---|---|---|---|---|
| `0x40` | `VOICE_HELLO` | REQ/RSP | App → 设备 | 声明 App 能承担的语音业务，换取设备身份与音频参数 |
| `0x41` | `VOICE_STATE` | REQ/RSP | App → 设备 | App 侧的网络 / 中继状态 |
| `0x42` | `VOICE_EVENT` | NTF | 设备 → App | 设备侧事件（按键意图、录音起止、链路参数等） |
| `0x43` | `MEDIA_CREDIT` | NTF | 设备 → App | 下行流的接收窗口 |
| `0x44` | `MEDIA_STAT` | NTF | 设备 → App | 流统计，会话中每 2 秒一条 |
| `0x45` | `AI_CTRL` | REQ/RSP | App → 设备 | AI 会话的服务器侧事件 |
| `0x46` | `IC_CTRL` | REQ/RSP | App → 设备 | 对讲呼叫状态 |

都要求已鉴权。设备不认识的 CMD 回 `ERR_UNKNOWN_CMD`；固件没编进某项业务时，对应命令回 `ERR_UNSUPPORTED`。

### 2.1 `VOICE_HELLO (0x40)`

App 鉴权后发一次。每次重连都要重新发，设备在断开时会清掉语音状态。

REQ：

| TAG | 名称 | 类型 | 说明 |
|---|---|---|---|
| `0x01` | `FEATURES` | u8 | App 能承担的业务：bit0 AI 对话，bit1 对讲，bit2 通话录音 |
| `0x02` | `NET` | u8 | App 当前能不能上网（1 = 能） |

RSP（`T_RESULT` 之后）：

| TAG | 名称 | 类型 | 说明 |
|---|---|---|---|
| `0x01` | `FEATURES` | u8 | 实际生效的业务（App 声明的 ∩ 固件支持的） |
| `0x02` | `MAC` | 6B | 经典蓝牙地址，显示顺序（与广播一致）；对讲 `dev_id` 是它**倒过来**的 6 字节（与 PAN 固件 `bt_get_mac_addr()`、服务器 `devices.dev_id` 一致），顺序错了服务器分配的对讲码会拒绝注册 |
| `0x03` | `CLIENT_ID` | string | 小智 `Client-Id`（UUID） |
| `0x04` | `DEVICE_ID` | string | 小智 `CL-Device-Id`，与 DP 75 相同 |
| `0x05` | `DEVICE_KEY` | string | 小智 `CL-Device-Key` |
| `0x06` | `AI_FORMAT` | 4B | `codec u8 \| sample_rate u16 \| frame_ms u8`，上下行相同；codec 取对讲的 codec_id 编号（1 = OPUS） |
| `0x07` | `IC_CODEC` | 7B，可重复 | `codec_id u8 \| bit_rate u16 \| frame_dms u16 \| pkt_frames u8 \| max_frame u8`，按设备偏好排序 |
| `0x08` | `PAIR_ID` | u32 | 对讲码，与 DP 69 相同 |
| `0x09` | `MEDIA_MAX` | u16 | 设备 DATA_TX 单帧能收的最大字节数（含 5 字节头） |
| `0x0A` | `PRODUCT` | string | 小智 `CL-Product-Id` |
| `0x0B` | `BOARD_TYPE` | string | OTA 请求体 `board.type` |
| `0x0C` | `BOARD_NAME` | string | OTA 请求体 `board.name`，也用于 User-Agent |
| `0x0D` | `FW_VER` | string | OTA 请求体 `application.version` |
| `0x0E` | `CHIP` | string | OTA 请求体 `chip_model_name` |
| `0x0F` | `LANGUAGE` | string | 如 `zh-CN` |
| `0x10` | `ASSISTANT` | string | OTA 请求体 `web_config.assistant_name` |
| `0x11` | `FLASH_SIZE` | u32 | OTA 请求体 `flash_size` |

`DEVICE_KEY` 只在鉴权后下发。

HELLO 成功之后，设备认为"语音主机在线"：AI 对话和对讲可用；通话录音的开关仍然看 DP 73。

### 2.2 `VOICE_STATE (0x41)`

App 的状态变了就发，没变不用发。

| TAG | 名称 | 类型 | 说明 |
|---|---|---|---|
| `0x01` | `NET` | u8 | App 能不能上网 |
| `0x02` | `IC_REG` | u8 | 中继已注册（1 = 是）。通话录音只在它为 1 时开录 |
| `0x03` | `IC_PEER` | u8 | 对讲对端在线 |

RSP：`T_RESULT`。设备用它来报 DP 68 / 70 / 71，并决定按键时给什么提示音。

### 2.3 `VOICE_EVENT (0x42)` NTF

| TAG | 名称 | 类型 | 说明 |
|---|---|---|---|
| `0x01` | `EVT` | u8 | 事件码，见下表 |
| `0x02` | `REASON` | u8 | 随事件 |
| `0x03` | `REC_ID` | u32 | 录音 |
| `0x04` | `CODEC` | u8 | 录音帧编码（codec_id） |
| `0x05` | `FRAME_US` | u16 | 录音帧长（微秒） |
| `0x06` | `FRAME_LEN` | u8 | 录音帧字节数，0 = 变长 |
| `0x07` | `COUNTS` | 12B | `up u32 \| down u32 \| drop u32` |
| `0x08` | `OWNER` | u8 | 语音功能占用方：0 无，1 AI 对话，2 对讲 |
| `0x09` | `LINK` | 9B | `interval u16(1.25ms) \| latency u16 \| timeout u16(10ms) \| tx_octets u16 \| phy u8` |
| `0x0A` | `TEXT` | string | 日志用文字 |

| EVT | 名称 | 参数 | App 动作 |
|---|---|---|---|
| `0x01` | `OWNER` | `OWNER` | AI 对话占用期间对讲算离线：App 停止中继保活并发 UNREG；回到 0 时重新注册 |
| `0x02` | `LINK` | `LINK` | 连接参数、DLE、PHY 有变化。只做诊断 |
| `0x10` | `AI_OPEN` | — | 用户要开始对话：做 OTA 检查（有缓存可跳过）、连 WebSocket、发 hello；服务器 hello 到后回 `AI_CTRL(HELLO)` |
| `0x11` | `AI_LISTEN` | — | 发 `listen start`（mode 用 App 配置，默认 `auto`） |
| `0x12` | `AI_ABORT` | — | 发 `abort` |
| `0x13` | `AI_CLOSE` | `REASON` | 关 WebSocket。0 用户结束，1 来电，2 本地错误，3 空闲超时 |
| `0x20` | `IC_DIAL` | — | 问中继对端在不在（KA），在线就发 INVITE；失败以 `IC_CTRL(IDLE, END)` 告诉设备 |
| `0x21` | `IC_ANSWER` | — | 振铃中接听 |
| `0x22` | `IC_REJECT` | — | 振铃中拒接 |
| `0x23` | `IC_HANGUP` | `REASON` | 取消 / 挂断。0 用户，1 来电抢占（BYE 原因填 `PHONE_CALL`），2 本地错误（开不了编解码） |
| `0x30` | `REC_START` | `REC_ID` `CODEC` `FRAME_US` `FRAME_LEN` `REASON` | 发 3 次 `REC_START` 包。`REASON` 在这里表示模式：0 原始帧（两路 0xC5/0xC6），1 从耳混音 Opus（一路 0xC7） |
| `0x31` | `REC_END` | `REC_ID` `REASON` `COUNTS` | 发 3 次 `REC_END` 包，`REASON` 即中继协议的 `REC_END_*` |

### 2.4 `MEDIA_CREDIT (0x43)` NTF

| TAG | 名称 | 类型 | 说明 |
|---|---|---|---|
| `0x01` | `SID` | u8 | 流 |
| `0x02` | `WINDOW_END` | u16 | App 只能发 `SEQ` 在 `WINDOW_END` 之前的帧（按 16 位序号回绕比较） |
| `0x03` | `BUF_MS` | u16 | 设备侧当前缓冲了多少毫秒，诊断用 |

窗口只会前移。设备在这几种时机发：开流时、窗口前移超过 5 帧、每 200ms 至少一次。App 收到更大的 `WINDOW_END` 直接覆盖，更小的忽略。所以丢了一条也没关系。

### 2.5 `MEDIA_STAT (0x44)` NTF

| TAG | 名称 | 类型 | 说明 |
|---|---|---|---|
| `0x01` | `SID` | u8 | |
| `0x02` | `FRAMES` | u32 | 本周期收发的帧 |
| `0x03` | `LOST` | u32 | 接收方按序号推算的缺帧 |
| `0x04` | `DROPPED` | u32 | 发送方过期丢掉的帧 |
| `0x05` | `LATE` | u32 | 接收方因到得太晚丢掉的帧（抖动缓冲） |

### 2.6 `AI_CTRL (0x45)`

| TAG | 名称 | 类型 | 说明 |
|---|---|---|---|
| `0x01` | `EVT` | u8 | 1 `HELLO` 服务器 hello 已到；2 `TTS_START`；3 `TTS_STOP`；4 `CLOSED` 连接断了 / 服务器关了；5 `FAIL` 连不上（OTA 或 WebSocket 失败）；6 `KEEPALIVE` 会话还在（WebSocket 打开期间每 10 秒一次） |
| `0x02` | `TEXT` | string | 可选：stt / tts 句子，设备只打日志 |

RSP：`T_RESULT`。设备不在会话中时回 `ERR_BUSY`，App 应关掉自己的 WebSocket。

### 2.7 `IC_CTRL (0x46)`

| TAG | 名称 | 类型 | 说明 |
|---|---|---|---|
| `0x01` | `STATE` | u8 | 0 IDLE，1 CALLING，2 RINGBACK，3 RINGING，4 CONNECTING，5 ACTIVE（与固件 `ic_call.h` 一致） |
| `0x02` | `END` | u8 | 回到 IDLE 时的结束原因，取值同 `ic_call.h` 的 `IC_END_*`；另加 14 `PEER_OFFLINE`（对端不在线）和 15 `NOT_REGISTERED`（中继没注册上） |
| `0x03` | `CODEC` | 5B | `codec_id u8 \| bit_rate u16 \| frame_dms u16`，进入 CONNECTING / ACTIVE 时必带 |
| `0x04` | `CALL_ID` | u16 | 日志用 |

RSP：`T_RESULT`。

- **对方打进来**：App 必须先发 `IC_CTRL(RINGING)`，设备回 OK 后，App 才能回 `SIG_RINGING`。
  - 设备回 `ERR_BUSY`（手机通话中、AI 对话中），表示不接。App 不回任何信令，主叫方靠超时收场，这和 PAN 版的行为一致。
- **状态推进**：只要设备处于某个状态，App 就按自己的状态机推进。设备只做本地动作：
  - 提示音：拨号音、回铃音、振铃音、结束音、失败音；
  - 语音功能占用；
  - 开 / 关编解码：进入 CONNECTING 或 ACTIVE 时开，回到 IDLE 时关。

---

## 3. DATA 通道音频帧

```
SID u8 | SEQ u16 | FLAGS u8 | NF u8 | [TS u32] | NF × ( LEN u8 | DATA )
```

| 字段 | 说明 |
|---|---|
| `SID` | 流 ID，见下表。`0xC0–0xDF` 留给语音流，不经 `*_START` 分配；文件会话只能分配 `0x01–0xBF` |
| `SEQ` | 本包第一帧的帧序号；包内各帧依次加 1。设备 → App 的流每次开流从 0 开始；App → 设备的流在同一条连接上一直接着编（设备按它算窗口），新连接从 0 开始 |
| `FLAGS` | bit0 `GAP`：上一包和本包之间，发送方丢过帧；bit2 `TS`：带 `TS` 字段；其余位置 0 |
| `NF` | 帧数，≥1 |
| `TS` | 本包第一帧相对开流时刻的毫秒数。录音流第一包必带；其余流可省略 |
| `LEN` / `DATA` | 一帧编码数据，≤ 255 字节 |

- 一包不能超过 `ATT_MTU − 3`，下行还不能超过 `MEDIA_MAX`（设备取 512 封顶）。不分片：一帧放不进一包时，这一帧直接丢掉。
- 两个方向都**攒满一整包再发**，不一帧一包：手机每个连接事件往往只带 1 包，一帧一包时每秒只发得出 30 多帧（10-14 实测，50 帧/秒的对讲丢了三分之一）。攒不满时，最老的一帧最多等 160ms（且不超过该流截止的一半）就发。设备交给协议栈、还没发出去的音频最多一包。
- 帧号一律用 16 位、按回绕比较（差值转成有符号 16 位）。录音帧号是 32 位：App 以 0 为起点自己展开回绕。

| SID | 名称 | 方向 | 内容 | 截止 |
|---|---|---|---|---|
| `0xC1` | `AI_UP` | 设备 → App | 麦克风 Opus（`AI_FORMAT`） | 2000ms |
| `0xC2` | `AI_DOWN` | App → 设备 | 服务器 TTS 的 Opus 包，原样 | 按窗口发，不丢 |
| `0xC3` | `IC_UP` | 设备 → App | 对讲编码帧（协商好的 codec） | 400ms |
| `0xC4` | `IC_DOWN` | App → 设备 | 对端的帧，`SEQ` 就是中继 MEDIA 里的 `frame_seq` | 400ms |
| `0xC5` | `REC_UP` | 设备 → App | 录音：本机麦克风原始 eSCO 帧 | 2000ms |
| `0xC6` | `REC_DOWN` | 设备 → App | 录音：手机发来的原始 eSCO 帧 | 2000ms |
| `0xC7` | `REC_MIX` | 设备 → App | 录音：从耳混好的 Opus（变长帧） | 2000ms |

**发送规则：**
- 每条流一个 FIFO，按顺序发。轮到发某帧时，若它已在 FIFO 里待超过"截止"时间，就丢掉，并在下一包置 `GAP`。
- 打包：把 FIFO 头部序号连续的帧尽量多地塞进一包，再发。
- 设备侧另有一条：ATT 发送缓冲满时停止往下塞，等 `CAN_SEND_NOW` 再继续。CTRL 通道优先，有控制消息在排队时先发控制消息。

**接收规则：**
- 设备：
  - `AI_DOWN` 进播放预缓冲；
  - `IC_DOWN` 进抖动缓冲（`ic_jbuf`），由它重排、去重、补帧；
  - 不认识的 SID 静默丢弃。
- App：
  - `AI_UP` 每帧一条 WebSocket 二进制消息发给服务器；
  - `IC_UP` 按 `pkt_frames` 攒成中继 MEDIA 包；
  - `REC_*` 按序号连续的一段拼成 `REC_DATA` 包（每包不超过中继的 1024 字节）。

**下行流控：**
- `AI_DOWN`：服务器下发 TTS 比实时快，App 先缓存在手机上，只发 `SEQ < WINDOW_END` 的帧。
  - 设备按"已缓冲毫秒数"给窗口，目标约 1 秒。设备播放器起来之前（收到 `TTS_START` 之后）不给窗口，所以 CTRL 和 DATA 两条特征的先后顺序不影响。
  - 服务器的 `tts stop` 到了以后，App 要先把这一轮缓存的帧按窗口全部写出去，再发 `AI_CTRL(TTS_STOP)`；设备收到后等播放队列放空就收尾。
  - 设备发 `AI_ABORT` / `AI_LISTEN` / `AI_CLOSE` 时，App 清掉还没发的下行帧。
- `IC_DOWN`：不用窗口。App 每次写入前，丢掉在自己队列里待了超过 400ms 的帧（设备抖动缓冲 TARGET 400ms）。

---

## 4. 三种业务的流程

### 4.1 AI 对话

```
耳机                                   App                                服务器
 │ 按键 / 唤醒词                        │                                    │
 │── VOICE_EVENT(AI_OPEN) ─────────────>│ OTA 检查(可缓存) ─────────────────>│
 │                                      │ wss 连接 + hello ─────────────────>│
 │                                      │<───────────────────── hello ───────│
 │<── AI_CTRL(HELLO) ───────────────────│                                    │
 │ 播就绪音, 播完:                       │                                    │
 │── VOICE_EVENT(AI_LISTEN) ───────────>│── listen start ───────────────────>│
 │== AI_UP 0xC1 (Opus 20ms) ==========>│── 二进制帧 ───────────────────────>│
 │                                      │<───────────────────── tts start ───│
 │<── AI_CTRL(TTS_START) ───────────────│                                    │
 │ 停麦, 开播放                          │<────────────────────── 二进制帧 ───│
 │<== AI_DOWN 0xC2 (按 MEDIA_CREDIT) ===│                                    │
 │                                      │<───────────────────── tts stop ────│
 │<── AI_CTRL(TTS_STOP) ────────────────│ (剩余帧继续按窗口发完)              │
 │ 队列放空 → AI_LISTEN …               │                                    │
 │── VOICE_EVENT(AI_CLOSE) ────────────>│── close ──────────────────────────>│
```

- 设备收到 `AI_OPEN` 后 10 秒内没等到 `HELLO`，算连接失败，放失败音。
- 播报中再按一次键或听到唤醒词：设备发 `AI_ABORT` + `AI_LISTEN`，App 照转给服务器。之后到的 `TTS_STOP` 设备会忽略，迟到的下行帧也会丢掉。
- 60 秒内没收到 App 的任何 `AI_CTRL` 或下行帧（`KEEPALIVE` 也算），设备结束会话。

### 4.2 对讲

**主叫：**
```
耳机 双击 → 占用语音功能, 拨号音 → VOICE_EVENT(IC_DIAL)
App: KA 问对端 → 在线 → INVITE(候选 = HELLO 的 IC_CODEC) → IC_CTRL(CALLING)
     RINGING → IC_CTRL(RINGBACK)；ACCEPT → IC_CTRL(ACTIVE, CODEC)
     不在线 / 无回应 / 被拒 → IC_CTRL(IDLE, END)
耳机 ACTIVE: 停回铃, 开编解码; IC_UP / IC_DOWN 开始
```

**被叫：**
```
App 收到 INVITE → 选编解码 → IC_CTRL(RINGING, CODEC)
   ├ 设备 OK → 回 SIG_RINGING, 设备响铃
   └ 设备 BUSY → 不回信令
耳机 单击 → VOICE_EVENT(IC_ANSWER) → App 发 ACCEPT → IC_CTRL(CONNECTING, CODEC)（设备开编解码）
App 收到第一个 MEDIA → IC_CTRL(ACTIVE)
```

**挂断：** 耳机按键 → `IC_HANGUP` → App 发 CANCEL / BYE → `IC_CTRL(IDLE, HANGUP)`；对方挂断 → `IC_CTRL(IDLE, PEER_HANGUP)`。

**设备侧自保：**
- 发出 `IC_DIAL` 后 3 秒内没有收到任何 `IC_CTRL`，就当失败：放失败音，释放语音功能。
- 手机来电时，设备先就地关掉编解码，再发 `IC_HANGUP(1)`。
- BLE 断开：通话中就放失败音，结束本地会话。

### 4.3 通话录音

- 开录条件：DP 73 打开、本机是主耳、`VOICE_STATE.IC_REG = 1`、eSCO 通话音频开着。
- 开录：设备发 `VOICE_EVENT(REC_START)`，然后开始发 `REC_*` 流。
- 结束：设备发 `VOICE_EVENT(REC_END)`。
- App 把流里的帧原样拼成中继的 `REC_DATA` 包，经同一个 UDP 套接字（已用 MAC 和对讲码注册）发给服务器。服务器侧不用改。
- 录音期间 App 若断开 BLE，设备按 `REC_END_NET` 结束。这一通里已经上传的部分，服务器照常生成文件。

---

## 5. 链路参数（设备侧）

| 时机 | 请求 |
|---|---|
| 语音会话开始（AI 开始建连、对讲进 CONNECTING/ACTIVE、开录） | 连接间隔 15–30ms（`min 12, max 24`），从机延迟 0，超时 4s；DLE 251 字节；2M PHY。不支持就保持原样 |
| 全部会话结束 | 30–50ms（`min 24, max 40`），延迟 0，超时 6s |

- 参数按 iOS 的要求取：最小间隔不低于 15ms，最大间隔至少比最小间隔大 15ms，超时在 2–6s 之间。7.5ms 的间隔会和 eSCO 正面冲突，也不用。
- 实际生效的参数以 `HCI LE Connection Update Complete` 为准，设备用 `VOICE_EVENT(LINK)` 报给 App 并打日志。
- 主从切换会断开 BLE：语音会话期间锁住自动主从切换（与 PAN 版相同）。

---

## 6. BLE 注意事项（App 侧）

| 项 | 要求 |
|---|---|
| MTU | 安卓要主动申请（`wx.setBLEMTU`，从 247 往下试）；iOS 读实际值。打包上限以 `getBLEMTU` 读回的值为准，不要按申请值算 |
| 写入 | 小程序每次写都要等回调，再写下一包；10008 错误退避后重试同一包。DATA 用 Write Without Response |
| 串行 | CTRL 写入排在 DATA 前面（控制优先），两者共用同一个原生写队列 |
| 后台 | 小程序切到后台后 JS 停止运行。语音会话期间用 `wx.setKeepScreenOn` 保持亮屏；切后台时由 App 主动结束会话 |
| 服务缓存 | 安卓 GATT 缓存可能过期：缺服务时按现有逻辑重读 |
| 身份 | iOS 拿不到 MAC：对讲 `dev_id` 用 HELLO 的 `MAC`，小智身份用 `DEVICE_ID` |

---

## 7. 错误与边界

| 场景 | 处理 |
|---|---|
| 没发 HELLO 就发 `AI_CTRL` / `IC_CTRL` / `VOICE_STATE` | `ERR_BUSY` |
| `IC_CTRL` 状态跳变不合法（如 IDLE 直接到 ACTIVE） | 设备照做：按目标状态开编解码，并打警告日志。App 是权威 |
| DATA 帧长度不足 5 / NF 为 0 / 帧越界 | 整包丢弃 |
| 设备 FIFO 满 | 丢新帧，记 `DROPPED`，下一包置 `GAP` |
| BLE 断开 | 两端各自结束所有语音会话，不续传；重连后重新 HELLO |

---

## 8. BLE 与 PAN 共存（V3.2，701 版本）

701 固件同时编进 PAN 和 BLE 两条语音通道。PAN 只要手机支持就照常连着，但用不用由耳机按"通道模式"决定。`PROTO_VER` 报 `0x0302`。

### 8.1 通道模式与当前通道

| DP | 名称 | 类型 | 权限 | 说明 |
|---|---|---|---|---|
| 79 | `voice_route_mode` | ENUM | RW | 0 PAN 优先，1 BLE 优先（出厂），2 仅 BLE，3 仅 PAN。两只耳机都保存 |
| 80 | `voice_route` | ENUM | R | 当前生效的通道：0 无，1 PAN，2 BLE |

"BLE 可用" = 有手机 App / 小程序发了 `VOICE_HELLO` 且 `FEATURES` 非 0（语音主机在线）。"PAN 可用" = PAN 拿到了 IP。

| 模式 | 选路 |
|---|---|
| PAN 优先 | PAN 可用走 PAN，否则 BLE 可用走 BLE |
| BLE 优先 | BLE 可用走 BLE，否则 PAN 可用走 PAN |
| 仅 BLE | BLE 可用走 BLE，否则无 |
| 仅 PAN | PAN 可用走 PAN，否则无 |

- AI 对话、对讲、通话录音三项业务共用一条通道。
- 条件变化（主机上线 / 下线、PAN 通断、改模式）时重新选路；有会话进行中（AI 对话、对讲占用、录音中）时不切，等会话结束再切。
- 切到 BLE 时耳机先停掉 PAN 侧的中继注册（发 UNREG），切走时 PAN 侧重新注册。中继只认本人地址发来的 UNREG，手机和耳机先后注册同一个 `dev_id` 不会互相踢掉。

### 8.2 手机侧

- `VOICE_HELLO` RSP 增加 TAG `0x12 ROUTE`（u8，取值同 DP 80）。
- `VOICE_EVENT` 增加 EVT `0x03 ROUTE`，参数 TAG `0x0B ROUTE`（u8）。HELLO 之后和每次通道变化时发。
- 手机只在 `ROUTE = 2` 时承担语音业务：注册中继并保活、响应 `AI_OPEN` / `IC_DIAL` 等事件、上传录音。变成其他值时：关掉 WebSocket，中继发 UNREG 并停止保活。
- 手机不想再当语音主机时（小程序切后台、用户关掉），重发一次 `VOICE_HELLO`，`FEATURES = 0`；回来时再按正常 `FEATURES` 发一次。耳机据此重新选路，不必断开 BLE。
- 安卓 App 由前台服务常驻，切后台仍是语音主机；小程序切后台 JS 会停，必须按上一条主动让出。

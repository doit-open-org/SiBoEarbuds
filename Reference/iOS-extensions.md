# iOS 协议扩展 · iOS protocol extensions

以下字段来自本仓库的 iOS 读写逻辑。它们补充[早期耳机 DP 表](BLE_DP_EARPHONE.md)和[语音增补](BLE_VOICE_v3.1.md)。请按实际回包判断支持情况，不能只看 PID 或版本号。

These fields describe what this client reads and writes. Check actual firmware reports and capabilities. Availability varies by build.

| DP | 类型 / Type | iOS 行为 / Client semantics |
| --- | --- | --- |
| 81 | ENUM RW | 对话服务 / AI backend · 0 小智 Xiaozhi, 1 京东 JoyInside |
| 82 | BOOL RW | 通话降噪 / Call noise reduction. 以固件应答为准 / Check the firmware response |
| 83 | BOOL RW | 好友对讲 / Intercom enabled. 关闭时移除手势选项 7 / Hides action 7 when off |
| 84, 85, 86 | ENUM RW | 通话中单击、双击、三击 / In-call single, double, triple tap |
| 87, 88 | INT R | 左耳、右耳固件版本 / Left and right firmware. `(major << 16) + (minor << 8) + patch` (three bytes). −2 旧版本 / legacy, −1 未连接 / disconnected |
| 89 | BOOL W | 升级流程中写 true 请求切换主耳 / The paired OTA flow writes true to request a primary switch |
| 90 | BOOL RW | 离线语音识别 / Offline voice recognition |
| 91, 93 | INT R | 通话、会议录音秒数，按需读取 / Elapsed call and meeting recording seconds, read on demand |
| 92 | BOOL RW | 开始或结束会议录音 / Start or stop meeting recording |
| 94 | ENUM W | 1 开始，2 打断，3 结束 / Start, interrupt, end AI conversation |
| 95 | ENUM R | AI 会话状态，旧设备回退到 72 / AI phase, with 72 as the legacy fallback |
| 96 | ENUM R | 0 空闲，1 等待接通，2 通话音频已接入耳机 / Idle, waiting, in call through earbuds. DP 67 alone does not indicate active call audio. |
| 97 | RAW RW | 十段 EQ，14 字节 / 10-band EQ, 14 bytes. `01 enabled preset 0A` followed by ten signed gains in 0.5 dB steps (−24…24). |
| 98 | BOOL RW | 低音增强 / Bass boost |
| 99 | ENUM W | 1 呼叫，2 接听，3 拒接或挂断 / Call, answer, decline or hang up |
| 100 | BOOL W | 请求或关闭副耳 OTA 广播 / Request or stop secondary OTA advertising |
| 101 | BOOL W | 请求连接经典蓝牙音频 / Request a Bluetooth audio connection |
| 102 | BOOL RW | 实时对话 / Real-time AI mode |

广播状态位 `0x80` 表示支持播码换绑，`0x40` 标记副耳升级广播，`0x10` 表示升级忙。仅在用户确认换绑后请求 `0x13` 播码。BIND 的标签 2 使用六位 ASCII 数字，保留前导零。请勿记录配对码。

Advertisement flags `0x80`, `0x40` and `0x10` indicate spoken pairing code support, an OTA peer and OTA busy. For an authorized rebind, command `0x13` requests a spoken code. Send all six ASCII digits in BIND tag 2, including leading zeros. Keep the code out of logs.

空闲手势 DP 76、77、78 的值依次为 0 无、1 播放暂停、2 上一曲、3 下一曲、4 音量加、5 音量减、6 AI、7 对讲、8 手机语音助手。仅在设备支持 DP 92 时提供动作 10 会议录音。

Idle actions for DP 76, 77 and 78 are 0 none, 1 play/pause, 2 previous, 3 next, 4 volume up, 5 volume down, 6 AI, 7 intercom and 8 phone assistant. Action 10 triggers meeting recording on devices supporting DP 92.

通话手势 DP 84–86 使用独立枚举。0 无、1 切换降噪、2 切换录音、3 挂断、4 音量加、5 音量减。

In-call actions for DP 84–86 are 0 none, 1 toggle noise reduction, 2 toggle recording, 3 hang up, 4 volume up and 5 volume down.

## 语音扩展 · Voice extensions

以下事件及标签均为十六进制。All numbers below for events and tags use hexadecimal.

- `VOICE_EVENT 42` 的事件类型在标签 01。事件 10 的标签 0C 选后端，值 01 为 JoyInside，其他值走小智。标签 0D 的值 10 表示 JoyInside MP3 下行。 / Event 10 uses tag 0C for the backend (01 JoyInside, otherwise Xiaozhi). A value of 10 in tag 0D selects MP3 downlink for JoyInside.
- 事件 14 用标签 0E 传递 MCP 分段，标签 0F 等于 01 时等待下一段。最多拼接 64 KiB，结束后按 UTF-8 解析。 / Event 14 carries MCP chunks in tag 0E. Tag 0F equal to 01 means more chunks follow. Reassemble up to 64 KiB and decode UTF-8.
- `AI_CTRL 45` 使用标签 01 的值 07 传 MCP、08 传技能指令，标签 02 为 JSON 文本。当前客户端限制整个命令体为 500 字节。 / Tag 01 selects MCP (07) or skill instructions (08). Tag 02 carries JSON text. The client caps this control body at 500 bytes.

- `VOICE_HELLO` 的 0x04、0x08 位分别声明通话和会议录音。录音开始事件的标签 0x10 为 1 时保存为会议录音，缺省为通话录音。 / Feature bits 0x04 and 0x08 offer call and meeting recording. REC_START tag 0x10 equal to 1 selects meeting audio. Missing tags default to call audio.

## Intercom

iOS 1.0.3 先确认控制通知 FF02，再订阅数据通知 FF04。两者均已启用后发起握手。恢复连接时保留已启用的订阅。

The iOS 1.0.3 client confirms FF02 notifications before subscribing to FF04. It starts the handshake once both are enabled and reuses active subscriptions on restored connections.

[BLE 对讲上行 C3](../Core/VoiceFrames.swift) 和 [UDP 对讲媒体 0x20](../Core/IntercomProtocol.swift) 按包内声明的帧数与每帧长度解包。最后一帧之后的填充字节不转发。帧被截断时拒绝整包。其他 BLE 语音流仍要求包长严格匹配。

For [BLE uplink C3](../Core/VoiceFrames.swift) and [UDP intercom media 0x20](../Core/IntercomProtocol.swift), parse the declared number of frames using each frame’s length. Ignore padding after the last complete frame. Reject the packet if a frame is truncated. Other BLE audio streams still require an exact length match.

对应代码 / Sources · [DeviceView](../UI/DeviceView.swift) · [FirmwareVersion](../Data/OnlineFirmware.swift) · [VoiceHost](../BLE/VoiceHost.swift) · [JoyInsideSession](../Data/JoyInside.swift)

# iOS 协议扩展 · iOS protocol extensions

以下字段来自本仓库的 iOS 读写逻辑。它们补充[早期耳机 DP 表](BLE_DP_EARPHONE.md)和[语音增补](BLE_VOICE_v3.1.md)。请按实际回包判断支持情况，不能只看 PID 或版本号。

These fields describe what this client reads and writes. Check actual firmware reports and capabilities. Availability varies by build.

| DP | 类型 / Type | iOS 行为 / Client semantics |
| --- | --- | --- |
| 81 | ENUM RW | 对话服务 / AI backend · 0 小智 Xiaozhi, 1 京东 JoyInside |
| 82 | BOOL RW | 通话降噪 / Call noise reduction. DP 73 开启时禁用 / Disabled while automatic recording is on |
| 83 | BOOL RW | 好友对讲 / Intercom enabled. 关闭时移除手势选项 7 / Hides action 7 when off |
| 84, 85, 86 | ENUM RW | 通话中单击、双击、三击 / In-call single, double, triple tap |
| 87, 88 | INT R | 左耳、右耳固件版本 / Left and right firmware. `(major << 16) + (minor << 8) + patch` (three bytes). −2 旧版本 / legacy, −1 未连接 / disconnected |
| 89 | BOOL W | 升级流程中写 true 请求切换主耳 / The paired OTA flow writes true to request a primary switch |

空闲手势 DP 77、78 的值依次为 0 无、1 播放暂停、2 上一曲、3 下一曲、4 音量加、5 音量减、6 AI、7 对讲、8 手机语音助手。旧版 DP 76 在当前 UI 中不可编辑。

Idle actions for DP 77 and 78 are 0 none, 1 play/pause, 2 previous, 3 next, 4 volume up, 5 volume down, 6 AI, 7 intercom and 8 phone assistant. This client leaves legacy DP 76 unchanged.

通话手势 DP 84–86 使用独立枚举。0 无、1 切换降噪、2 切换录音、3 挂断、4 音量加、5 音量减。

In-call actions for DP 84–86 are 0 none, 1 toggle noise reduction, 2 toggle recording, 3 hang up, 4 volume up and 5 volume down.

## 语音扩展 · Voice extensions

以下事件及标签均为十六进制。All numbers below for events and tags use hexadecimal.

- `VOICE_EVENT 42` 的事件类型在标签 01。事件 10 的标签 0C 选后端，值 01 为 JoyInside，其他值走小智。标签 0D 的值 10 表示 JoyInside MP3 下行。 / Event 10 uses tag 0C for the backend (01 JoyInside, otherwise Xiaozhi). A value of 10 in tag 0D selects MP3 downlink for JoyInside.
- 事件 14 用标签 0E 传递 MCP 分段，标签 0F 等于 01 时等待下一段。最多拼接 64 KiB，结束后按 UTF-8 解析。 / Event 14 carries MCP chunks in tag 0E. Tag 0F equal to 01 means more chunks follow. Reassemble up to 64 KiB and decode UTF-8.
- `AI_CTRL 45` 使用标签 01 的值 07 传 MCP、08 传技能指令，标签 02 为 JSON 文本。当前客户端限制整个命令体为 500 字节。 / Tag 01 selects MCP (07) or skill instructions (08). Tag 02 carries JSON text. The client caps this control body at 500 bytes.

对应代码 / Sources · [DeviceView](../UI/DeviceView.swift) · [FirmwareVersion](../Data/OnlineFirmware.swift) · [VoiceHost](../BLE/VoiceHost.swift) · [JoyInsideSession](../Data/JoyInside.swift)

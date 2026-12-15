# Optional services · 可选服务

Leave all variables unset for local Bluetooth control. The simulator demo uses `--ui-demo`. To connect your own compatible services in development, set environment variables in **Edit Scheme → Run → Arguments → Environment Variables**. Restart the app after editing. The packaged app needs your own deployment configuration. See [ServiceConfiguration.swift](../App/ServiceConfiguration.swift).

默认不填任何变量即可使用本地 BLE。模拟器演示使用 `--ui-demo`。联调时，在上述 Xcode 菜单内添加环境变量并重新运行。发布应用时需自行提供部署配置。请勿把密钥、真实设备数据或账号凭据写入共享 scheme。

| Variable | Effect / 作用 |
| --- | --- |
| `SIBO_API_BASE` | HTTPS origin for account, product, pairing, firmware and recording APIs, e.g. `https://api.example.org`。账号、产品、对讲配对、固件和录音服务 |
| `SIBO_AI_BASE` | HTTPS origin for Xiaozhi-compatible configuration, history and voice bootstrap。小智兼容配置、历史与语音会话入口 |
| `SIBO_VOICE_HOST` | `1` enables negotiation on devices with capability bit 11 when at least one feature is configured。启用手机语音主机协商 |
| `SIBO_RELAY_HOST` | UDP relay host for intercom。对讲中继主机名或 IP，不含协议前缀 |
| `SIBO_RELAY_PORT` | UDP port, default 9100。对讲端口，默认 9100 |
| `SIBO_LOCAL_RECORDING` | `1` offers mixed Opus recording when hosting。启用手机语音主机时声明本地混音录音能力 |

### Account API · 账号服务

[Cloud.swift](../Data/Cloud.swift) defines the client contract. Examples include `GET /api/v1/products`, `POST /api/v1/auth/app-login`, `POST /api/v1/auth/account-login` and `POST /api/v1/devices/bind`. The login response includes `token`, `user` and a persistent `loginKey` or `accessKey` for a new login. Authenticated requests carry a Bearer token. Enabling sync can send device identifiers and binding keys to the configured server. Use a trusted endpoint and a separate development account.

账号接口的请求与返回字段以 [Cloud.swift](../Data/Cloud.swift) 为准。启用账号同步后，绑定请求可能向配置的后端发送 MAC、序列号和绑定密钥。请仅对接可信的测试后端。默认本地模式不做云端备份。切换环境时请使用独立的 Bundle ID，避免混用测试数据。

### Voice · 语音

When hosting is enabled, the app offers AI if either API or AI base is set, intercom if the relay host is set and recording if explicitly enabled. Configure the service for the selected backend. All three use the route chosen by the device. The phone handles voice on route 2 and yields when backgrounded. A new owner should check voice routing before testing.

开启语音主机后，API 或 AI 地址任一有效即声明 AI 能力。配置中继主机后声明对讲能力，录音需显式开启。请确保 DP 81 选择的后端与实际服务一致。语音通道由耳机决定，手机仅在路由为 2 时承载语音，进入后台后让出主机。

- **Xiaozhi / 小智** — [VoiceNetwork.swift](../Data/VoiceNetwork.swift) posts HELLO-derived identifiers and device credentials to `/api/user/ota/` on the configured AI origin. Return a JSON object with `websocket.url` (WSS) and `websocket.token`. 该接口用于获取语音会话，设备凭证仅应发送到可信服务。
- **JoyInside / 京东** — Implement the sample's own authenticated broker endpoint `POST /api/v1/voice/joyinside/session` on your API server. The request body is `{"deviceId":"<id>"}`. Validate device ownership, handle provider signing on the server and return `{"botId":"<bot>","accessToken":"<short-lived token>"}`. [JoyInsideSession](../Data/JoyInside.swift) opens the provider WSS session. 这是公开示例约定的后端接口，需自行实现设备归属校验和服务商签名。长期密钥只保留在服务端。
- **Intercom / 对讲** — [IntercomSession.swift](../Data/IntercomSession.swift) and [relay packets](Protocol.en.md#udp-relay) cover registration, signaling and audio forwarding. The example UDP transport is unencrypted. 请在可信测试网络使用，配对码由兼容后端分配。
- **Recording / 录音** — [LocalRecording.swift](../Data/LocalRecording.swift) converts C7 Opus frames to MP3. DP 73 controls automatic recording separately. When cloud sync is enabled, recording metadata can be reported. 本地录音能力与 DP 73 自动录音开关相互独立。录音前应获得许可。云端录音下载和元数据同步依赖后端。

### Firmware · 固件

[OnlineFirmware.swift](../Data/OnlineFirmware.swift) reads `/api/v1/firmware/latest?pid=…` and verifies the downloaded SHA-256. [FirmwareUpdater.swift](../BLE/FirmwareUpdater.swift) uses the bundled Jieli SDK. Test only with the correct vendor-supplied image. The optional local HTTP receiver is for trusted LANs.

在线升级依赖固件查询和下载服务。使用本地升级前请确认型号、固件来源和电量。仓库不提供固件镜像。仅在可信局域网内按需开启 HTTP 接收，传输结束后关闭。

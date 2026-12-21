# SiBoEarbuds 四博智能耳机

[English](README.md) · [协议接入指南（英文）](Reference/Protocol.en.md) · [MIT 许可证](LICENSE)

本仓库提供 BLE 协议、独立的 Swift 协议库，以及基于 SwiftUI 和 CoreBluetooth 的 iOS 工程。默认使用本地 BLE 模式，无需登录即可连接兼容耳机、读取左右耳状态、配置手势。

| 开发目标 | 从这里开始 |
| --- | --- |
| 用其他语言实现协议 | [V3 通用协议](Reference/BLE_PROTOCOL_v3.md) · [耳机 DP](Reference/BLE_DP_EARPHONE.md) · [控制与语音测试向量](Tests/vectors.json) |
| 接入现有 iOS 项目 | 通过 Swift Package Manager 引入 `SiBoProtocol`，见下方示例 |
| 跑通真机控制 | [应用组装](App/AppModel.swift) · [BLEManager 与 DeviceLink](BLE/BLEManager.swift) · [状态同步](BLE/DeviceStatusSync.swift) |
| 开发语音与对讲 | [V3.1 语音与 V3.2 共存](Reference/BLE_VOICE_v3.1.md) · [iOS 扩展](Reference/iOS-extensions.md) · [服务配置](Reference/Services.md) · [中继测试向量](Tests/relay-vectors.json) |

## 1.0.3 更新

服务端隐藏好友设备地址时，对讲页仍能显示好友昵称和在线状态。可下拉刷新，好友接受邀请后配对状态会自动更新。对方离线时也能解除配对，操作前会提示确认耳机和好友。

iOS 依次订阅 FF02 和 FF04。协议库兼容对讲上行 C3 的尾部填充，仍会拒绝截断帧。详见[协议说明](Reference/iOS-extensions.md#intercom)和[回归测试](Tests/VoiceAndTransferTests.swift)。

接入京东 JoyInside 时请自行实现[会话授权及角色接口](Reference/Services.md)，服务商凭证只保留在服务端。

## 运行 iOS 工程

```sh
git clone --branch 1.0.3 https://github.com/doit-open-org/SiBoEarbuds.git
cd SiBoEarbuds
swift test
open SiBoEarbuds.xcworkspace
```

在 Xcode 选择 **SiBoEarbuds** scheme，最低支持 iOS 16。工程已包含 OTA SDK 与 MP3 编码依赖。

- **模拟器演示** 在 Edit Scheme → Run → Arguments Passed On Launch 添加 `--ui-demo`。可再添加 `--ui-modern-firmware` 查看扩展 DP。演示数据保存在内存中，模拟器无法验证真实 BLE 链路。
- **真机连接** 移除演示参数，在 Signing & Capabilities 配置自己的 Team 和唯一 Bundle ID。允许蓝牙权限，让测试耳机进入配对模式，点击「设备 → 添加设备」。内置 PID 为 `EARP01`、`EARP02`、`EARP03`。其他兼容型号请先补充 [ProductCatalog](Data/Cloud.swift)。
- **首次绑定** 请使用有权操作的测试耳机。配对模式下重新绑定可能覆盖原密钥、重置配对设置。密钥保存在 iOS Keychain，本地模式无法通过云端恢复。

## 在现有 App 中读取左右耳电量

Xcode 选择 **File → Add Package Dependencies**，输入 `https://github.com/doit-open-org/SiBoEarbuds.git`，选择 `SiBoProtocol`。这个包仅编译 [Foundation 协议代码](Package.swift)，蓝牙传输层由接入方提供。

鉴权完成后，用以下函数组装写入 FF01 的请求。实际接入时传入协商后的写入上限，后续请求需要更新序号与分包 ID。

```swift
import Foundation
import SiBoProtocol

func batteryRequest(writeLimit: Int) throws -> [Data] {
  let ids = V3.tlv(1, Data([64, 65]))
  let pdu = V3.packet(type: 0, command: V3.Command.dpGet.rawValue, sequence: 1, body: ids)
  return try V3.fragments(pdu, packetID: 1, writeLimit: writeLimit)
}
```

写入上限为 20 时，结果为单帧 `C1 00 30 21 01 01 00 02 40 41`。FF02 双分片响应以及如何解析出左耳 84%、右耳离线，见 [testBatteryExchange](Tests/ProtocolTests.swift)。DP 64 固定对应左耳，65 固定对应右耳。`-1` 表示离线，缺失表示尚未上报，`0` 是有效电量。

## 可用范围与验证

工程保留账号、AI、对讲、录音、文件传输和固件升级的客户端代码。默认关闭手机语音主机。账号同步、在线固件和联网业务需要自行提供兼容服务，详见[服务配置与数据说明](Reference/Services.md)。仓库不含后端、量产凭证、固件包或崩溃上报 SDK。各型号支持的功能以耳机返回的能力位及 DP 为准。

V3 参考实现使用应用层鉴权，BLE 链路明文传输。请保护绑定密钥、设备标识、录音及抓包数据，提交 Issue 前先脱敏。录音前请征得相关人员同意。

```sh
swift test
bash Tools/verify_macos.sh
xcrun simctl list devices available
IOS_TEST_DESTINATION='platform=iOS Simulator,name=iPhone 17' bash Tools/verify_macos.sh
```

末行替换为本机已安装的模拟器。SwiftPM 覆盖 800 组控制和 200 组语音向量，Xcode 测试另含 250 组中继向量，以及设备状态、文件传输、本地 HTTP 上传和界面流程。欢迎用中文或英文提交 Issue 和 PR。互通问题请附 PID、固件版本、操作步骤以及脱敏后的预期和实际字节。

## 许可

本项目原创代码和协议文档采用 [MIT](LICENSE)。第三方组件保留原许可证，分发前请查看 [Jieli OTA SDK](Vendor/Jieli/NOTICE.md) 与 [LAME](Vendor/LAME/NOTICE.md)。发布自己的产品时请替换示例品牌素材。

## 联系我们

技术交流、硬件定制或商业合作：

- Email: [lihonggang@doit.am](mailto:lihonggang@doit.am)
- [购买 AI 耳机](https://www.doiting.com/product/ai-earphones/)
- YouTube: [耳机演示](https://youtu.be/FmskD-Ef4Kw?si=aTvkeTW5U4s8iViO) · [YouTube 短视频](https://youtube.com/shorts/MgogZIqFeKM?si=menJmvAih3FsCcPo)

微信：

![微信联系方式](docs/wechat_qrcode.jpg)

欢迎交流 ESP32、AI 硬件和嵌入式系统开发。

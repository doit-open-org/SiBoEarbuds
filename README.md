# SiBoEarbuds

[简体中文](README.zh-CN.md) · [BLE integration guide](Reference/Protocol.en.md) · [MIT license](LICENSE)

Read both batteries, configure gestures and exchange audio with compatible SiBo earbuds. This repository contains the BLE protocol specifications, a dependency-free Swift codec and the SwiftUI + CoreBluetooth iOS app. The app UI is in Chinese. Local BLE control works without an account.

| Your goal | Start here |
| --- | --- |
| Build a client in any language | [Wire format and worked exchange](Reference/Protocol.en.md) · [Control and voice fixtures](Tests/vectors.json) |
| Add the codec to your app | Install `SiBoProtocol` via Swift Package Manager and run the example below |
| Test with an iPhone | Open [SiBoEarbuds.xcworkspace](SiBoEarbuds.xcworkspace) and follow the device steps below |
| Implement voice or a relay | [Voice, routes and relay](Reference/Protocol.en.md#voice-and-routing) · [Service configuration](Reference/Services.md) · [Relay fixtures](Tests/relay-vectors.json) |

## What's new in 1.0.3

The intercom screen now shows your friend’s name and online status even when the server masks their device address. Pull to refresh or wait for an invite to be accepted. You can unpair an offline friend after confirming which earbuds to disconnect.

The iOS app subscribes to FF02 before FF04. The codec accepts trailing padding in C3 intercom uplinks while still rejecting truncated frames. See the [wire format](Reference/iOS-extensions.md#intercom) and [regression tests](Tests/VoiceAndTransferTests.swift).

For JoyInside, implement [session and role authorization](Reference/Services.md) on your own server. Keep provider credentials off the device.

## Run the app

```sh
git clone --branch 1.0.3 https://github.com/doit-open-org/SiBoEarbuds.git
cd SiBoEarbuds
swift test
open SiBoEarbuds.xcworkspace
```

Choose the **SiBoEarbuds** scheme in Xcode. The app targets iOS 16 or later. The workspace includes the OTA and MP3 dependencies.

- **Simulator** — Add `--ui-demo` in Edit Scheme → Run → Arguments Passed On Launch. Add `--ui-modern-firmware` for the newer data points. Demo data stays in memory. The simulator cannot test a physical BLE link.
- **iPhone** — Remove demo flags. Set your development team and unique bundle identifiers under Signing & Capabilities. Allow Bluetooth, put your own test earbuds into pairing mode, then select **设备 → 添加设备** (Devices → Add device). The built-in catalog recognizes `EARP01`, `EARP02` and `EARP03`. For another compatible PID update [ProductCatalog](Data/Cloud.swift).
- **First binding** — Use a spare pair or a device you control. Binding in pairing mode can replace a prior owner's key and reset pairing settings. Keys are stored in the iOS Keychain. The local build cannot recover them from a server.

## Use only the Swift codec

In Xcode choose **File → Add Package Dependencies**, paste `https://github.com/doit-open-org/SiBoEarbuds.git` and select `SiBoProtocol`. SwiftPM builds [three Foundation files](Package.swift) without the UI, SDKs or network code. Your app supplies the transport.

After authentication, request the left and right batteries (DP 64 and 65). This function returns the characteristic values for FF01. Use your negotiated write limit and increment the IDs for later requests.

```swift
import Foundation
import SiBoProtocol

func batteryRequest(writeLimit: Int) throws -> [Data] {
  let ids = V3.tlv(1, Data([64, 65]))
  let pdu = V3.packet(type: 0, command: V3.Command.dpGet.rawValue, sequence: 1, body: ids)
  return try V3.fragments(pdu, packetID: 1, writeLimit: writeLimit)
}
```

At a write limit of 20, the result is one value, `C1 00 30 21 01 01 00 02 40 41`. See [testBatteryExchange](Tests/ProtocolTests.swift) for the two-part reply and [DeviceLink](BLE/BLEManager.swift) for scanning, subscription, binding and flow control.

## What runs locally

Local control, the simulator demo and the codec tests require no cloud credentials. The repository includes the client code for optional account services, AI, intercom, recording, file transfer and firmware updates. Hosting voice is opt-in. Cloud features require compatible services you operate. Firmware images, backend servers, production credentials and crash reporting are excluded. See [configuration and data handling](Reference/Services.md).

The V3 reference uses application authentication over an unencrypted BLE link. Treat captures, binding keys, audio and device identifiers as sensitive. Never attach them to issues. Use only authorized test devices and obtain consent before recording.

## Protocol references and tests

The original Chinese specifications cover [V3 control and files](Reference/BLE_PROTOCOL_v3.md), [earbud data points](Reference/BLE_DP_EARPHONE.md) and [V3.1 voice with V3.2 routing](Reference/BLE_VOICE_v3.1.md). The [iOS addendum](Reference/iOS-extensions.md) documents newer fields from the app. Check the reported capabilities on each firmware version.

```sh
swift test
bash Tools/verify_macos.sh
xcrun simctl list devices available
IOS_TEST_DESTINATION='platform=iOS Simulator,name=iPhone 17' bash Tools/verify_macos.sh
```

Choose an installed simulator name for the last command. SwiftPM checks 800 control and 200 voice vectors. The Xcode suite adds 250 relay vectors, device state, file transfers, local HTTP uploads and UI flows. For an interoperability report, include the PID, firmware version, operation and redacted expected/actual bytes. Issues and pull requests are welcome in English or Chinese.

## License

Original source and protocol documents are available under [MIT](LICENSE). Bundled third-party components retain their own terms. Review [Jieli OTA SDK](Vendor/Jieli/NOTICE.md) and [LAME](Vendor/LAME/NOTICE.md) before distributing an app. Replace the sample branding for your product.

## Contact

For technical discussion, hardware customization, or business cooperation:

- Email: [lihonggang@doit.am](mailto:lihonggang@doit.am)
- [Buy the AI earbuds](https://www.doiting.com/product/ai-earphones/)
- YouTube: [Earbuds demo](https://youtu.be/FmskD-Ef4Kw?si=aTvkeTW5U4s8iViO) · [YouTube Shorts](https://youtube.com/shorts/MgogZIqFeKM?si=menJmvAih3FsCcPo)

WeChat:

![WeChat contact](docs/wechat_qrcode.jpg)

Discussions about ESP32, AI hardware, and embedded systems are welcome.

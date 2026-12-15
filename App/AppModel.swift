import Foundation
import SwiftUI

@MainActor final class AppModel: ObservableObject {
  let store: DeviceRepository
  let ble: BLEManager
  let cloud: Cloud
  let voice: VoiceHub
  let localRecordings: LocalRecordingService
  let firmware: FirmwareUpdater
  let onlineFirmware: OnlineFirmware
  let firmwareFiles = FirmwareStore()
  init() {
    let store = DeviceRepository()
    self.store = store
    let ble = BLEManager(store: store)
    self.ble = ble
    let cloud = Cloud(store: store)
    self.cloud = cloud
    let localRecordings = LocalRecordingService(cloud:cloud)
    self.localRecordings = localRecordings
    let voice = VoiceHub()
    self.voice = voice
    voice.makeRecorder = { mac in localRecordings.recorder(mac:mac) }
    localRecordings.onError = { [weak store] message in store?.notice = "录音保存失败：" + message }
    // 由自己的已鉴权后端验证设备归属并签发短期语音令牌，客户端不持有服务密钥。
    JoyInsideSession.authorize = { [weak cloud] deviceID in
      guard let cloud else { throw V3Error.disconnected }
      return try await cloud.authorized("/api/v1/voice/joyinside/session", method: "POST", body: ["deviceId": deviceID])
    }
    cloud.onAccountChanged = { [weak ble, weak voice, weak cloud] in
      guard let ble = ble, let voice = voice, let cloud = cloud else { return }
      voice.reattach(cloud.store.devices.compactMap { ble.link($0.mac) })
    }
    firmware = FirmwareUpdater(ble: ble)
    onlineFirmware = OnlineFirmware(cloud:cloud,ble:ble,store:store,updater:firmware)
    firmwareFiles.canModify = { [weak firmware = self.firmware] in firmware?.busy != true && firmware?.pairReservation == nil }
    cloud.ble = ble
    cloud.onAccountDeleted = { [weak self] owner in
      guard let self = self else { return "" }
      return await self.finishAccountDeletion(owner)
    }
    ble.onReady = { [weak cloud, weak ble, weak voice] mac in
      guard cloud?.deletingAccount != true else { return }
      if let link = ble?.link(mac) { voice?.attach(link) }
      guard !Cloud.base.isEmpty else { return }
      Task {
        await cloud?.reportBind(mac)
        await cloud?.synchronize(force:true)
      }
    }
    ble.onClosed = { [weak voice] mac in voice?.detach(mac) }
    if store.isDemo {
      var demo = VoiceSnapshot(); demo.hello = true; demo.active = true; demo.route = 2
      demo.features = 7; demo.registered = true; demo.peer = true; demo.mediaLimit = 244; demo.link = "15 ms · PHY 2"
      voice.snapshots["11:22:33:44:55:66"] = demo
    }
  }
  func deleteAccount(password: String) async throws {
    guard !firmware.busy, firmware.pairReservation == nil, !onlineFirmware.busy else {
      throw CloudError(message: "耳机正在升级，请完成后再注销账号")
    }
    try await cloud.deleteAccount(password: password)
  }
  private func finishAccountDeletion(_ owner: String) async -> String {
    let devices = store.devices.filter { $0.syncedUserID == owner || $0.syncedUserID == nil }
    // Stop async recording saves before closing hosts, which would otherwise recreate deleted files.
    let filesRemoved = store.isDemo ? true : localRecordings.deleteAccountData(owner)
    XiaozhiSession.clearCache()
    voice.reattach([])
    firmware.stopToolScan(); firmwareFiles.stopReceiving()
    let needsPairing = await ble.removeAfterAccountDeletion(devices)
    store.notice = ""
    store.deviceRemovalNotice = nil
    var notes: [String] = []
    if needsPairing { notes.append("部分耳机未完成本机解绑，再次添加时请按耳机说明进入配对模式。") }
    if !filesRemoved { notes.append("部分本地录音未能清除，请重新打开 App 完成清理。") }
    return notes.joined()
  }
  func setDP(_ mac: String, _ payload: Data) async throws {
    if store.isDemo {
      let values = try V3.parseDP(payload)
      store.apply(mac,values:values)
      if values[73]?.boolValue == true, store.snapshot(mac).values[82] != nil { store.apply(mac,values:[82:.bool(false)]) }
      if values[83]?.boolValue == false {
        for id: UInt8 in [77,78] where store.snapshot(mac).values[id]?.number == 7 { store.apply(mac,values:[id:.enumeration(0)]) }
      }
      return
    }
    guard let link = ble.link(mac), store.snapshot(mac).online else { throw V3Error.disconnected }
    try await link.setDP(payload)
  }
  func removeDevice(_ mac: String, reset: Bool) async throws {
    guard let device = store.device(mac) else { throw V3Error.invalidState("设备已解绑") }
    guard !firmware.isUpdating(mac), !onlineFirmware.isUpdating(mac) else { throw V3Error.invalidState("设备正在升级，请完成升级后再操作") }
    if !store.isDemo {
      if store.snapshot(mac).online, let link = ble.link(mac) {
        if reset { try await link.factoryReset() } else { try await link.unbind() }
      } else if reset { throw V3Error.invalidState("请先连接设备") }
      if !device.pendingBind { cloud.queueUnbind(mac) }
    }
    ble.forget(mac)
    cloud.peers.removeValue(forKey: mac)
    // Local removal and navigation must finish even if the account service is offline.
    if !store.isDemo { Task { await cloud.flushUnbind() } }
  }
  func start() async {
    guard !store.isDemo else {
      if ProcessInfo.processInfo.arguments.contains("--ui-other-end-removal") {
        cloud.removeDevicesUnboundElsewhere(store.devices.map(\.mac))
      }
      return
    }
    guard !Cloud.base.isEmpty else { return }
    async let products: Void = ProductCatalog.shared.load()
    async let account: Void = cloud.synchronize()
    _ = await (products, account)
  }
}
@main @MainActor struct SiBoEarbudsApp: App {
  @StateObject private var app = AppModel()
  @Environment(\.scenePhase) private var phase
  var body: some Scene {
    WindowGroup {
      RootView(app: app).task { await app.start() }.onChange(of: phase) { state in
        app.ble.setForeground(state == .active)
        if state == .active { app.voice.setHosting(true) }
        else if state == .background { app.voice.setHosting(false); app.firmware.stopToolScan(); app.firmwareFiles.stopReceiving() }
        if state == .active, !app.store.isDemo { Task { await app.cloud.synchronize() } }
      }
    }
  }
}

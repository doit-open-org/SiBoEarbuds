import Foundation
import SwiftUI

@MainActor final class AppModel: ObservableObject {
  let store: DeviceRepository
  let ble: BLEManager
  let cloud: Cloud
  let voice: VoiceHub
  let joy: JoyAccount
  let localRecordings: LocalRecordingService
  let firmware: FirmwareUpdater
  let onlineFirmware: OnlineFirmware
  let firmwareFiles = FirmwareStore()
  init() {
    let store = DeviceRepository()
    self.store = store
    if !store.isDemo {
      QulianServer.current.prepare(store:store,defaults:.standard,removeCredential:SecureStore.remove)
    }
    store.updateBindingAccess()
    let ble = BLEManager(store: store)
    self.ble = ble
    let cloud = Cloud(store: store)
    self.cloud = cloud
    let joy = JoyAccount(cloud:cloud)
    self.joy = joy
    let localRecordings = LocalRecordingService(cloud:cloud)
    self.localRecordings = localRecordings
    let voice = VoiceHub()
    self.voice = voice
    voice.setHosting(ble.policy.maintainConnection)
    voice.makeRecorder = { mac in localRecordings.recorder(mac:mac) }
    localRecordings.onError = { [weak store] message in store?.notice = "录音保存失败：" + message }
    voice.joy = joy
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
    ble.onReleased = { [weak cloud] mac in await cloud?.checkOwnership(mac) ?? false }
    ble.onClosed = { [weak voice] mac in voice?.detach(mac) }
    if store.isDemo {
      var demo = VoiceSnapshot(); demo.hello = true; demo.active = true; demo.route = 2
      demo.features = 7; demo.registered = true; demo.peer = true; demo.mediaLimit = 244; demo.link = "15 ms · PHY 2"
      voice.snapshots["11:22:33:44:55:66"] = demo
    }
  }
  func setBackgroundConnection(_ enabled: Bool) {
    store.configureBackground(enabled)
    ble.setForeground(ble.foreground)
    voice.setHosting(ble.policy.maintainConnection)
  }
  func sceneChanged(_ phase: ScenePhase) {
    // 系统配对框和相册会让界面短暂 inactive，不能在这时停掉连接。
    guard phase != .inactive else { return }
    if phase == .active { store.updateBindingAccess() }
    ble.setForeground(phase == .active)
    voice.setHosting(ble.policy.maintainConnection)
    if phase == .background { firmware.stopToolScan(); firmwareFiles.stopReceiving() }
    if phase == .active, !store.isDemo, !Cloud.base.isEmpty {
      Task { await cloud.synchronize() }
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
      if let action = values[94]?.number { store.apply(mac, values:[95:.enumeration(action == 3 ? 1 : 3)]) }
      if let action = values[99]?.number { store.apply(mac, values:[70:.enumeration(action == 1 ? 3 : action == 2 ? 5 : 2)]) }
      if values[101]?.boolValue == true { store.apply(mac, values:[67:.enumeration(1)]) }
      if values[83]?.boolValue == false {
        for id: UInt8 in [76,77,78] where store.snapshot(mac).values[id]?.number == 7 { store.apply(mac,values:[id:.enumeration(0)]) }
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
      RootView(app:app).task { app.sceneChanged(phase); await app.start() }
        .onChange(of:phase) { app.sceneChanged($0) }
    }
  }
}

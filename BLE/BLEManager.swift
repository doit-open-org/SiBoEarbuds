import CoreBluetooth
import CallKit
import Foundation
import Security
import OSLog
import UIKit

@MainActor final class BLEManager: NSObject, ObservableObject {
  @Published var nearby: [NearbyDevice] = []
  @Published var status = "正在初始化蓝牙"
  @Published var scanning = false
  let store: DeviceRepository
  private lazy var callObserver = CXCallObserver()
  @Published private(set) var phoneCallActive = false

  private func updatePhoneCall() {
    phoneCallActive = callObserver.calls.contains { $0.hasConnected && !$0.hasEnded && !$0.isOnHold }
  }
  @Published private(set) var pairPrompt: String?
  @Published private(set) var loaderIDs: [String:[String:UUID]] = [:]
  @Published var autoAudioMAC: String?
  @Published private(set) var needsReplay = false
  private var loaderSeen: [String:TimeInterval] = [:]
  private var waitingForCode: CheckedContinuation<String,Error>?
  func submitCode(_ code: String?) {
    let pending = waitingForCode
    pairPrompt = nil; waitingForCode = nil
    if let code { pending?.resume(returning: code) }
    else { pending?.resume(throwing: V3Error.invalidState("已取消换绑")) }
  }
  func readCode(_ mac: String, message: String, needsReplay: Bool = false) async throws -> String {
    self.needsReplay = needsReplay
    guard waitingForCode == nil else { throw V3Error.invalidState("已有设备正在配对") }
    status = message
    return try await withCheckedThrowingContinuation { waitingForCode = $0; pairPrompt = mac }
  }
  private var peerSearch: (mac:String, id:UUID?)?
  func findOTAPeer(_ mac: String) async -> UUID? {
    guard let expected = V3.peerMAC(mac), !store.isDemo, central.state == .poweredOn else { return nil }
    stopScan()
    peerSearch = (expected,nil)
    central.scanForPeripherals(withServices:[CBUUID(string:V3.service)],options:[CBCentralManagerScanOptionAllowDuplicatesKey:true])
    defer { central.stopScan(); peerSearch = nil }
    let until = ProcessInfo.processInfo.systemUptime + 10
    while !Task.isCancelled, peerSearch?.id == nil, ProcessInfo.processInfo.systemUptime < until {
      try? await Task.sleep(nanoseconds:100_000_000)
    }
    return peerSearch?.id
  }
  func clearLoaders(_ mac:String) { loaderIDs[mac] = nil }
  func loaders(_ mac: String) -> [UUID] {
    guard !suspended.contains(mac), !store.snapshot(mac).online || store.snapshot(mac).flag(66) != true else { return [] }
    return (loaderIDs[mac] ?? [:]).compactMap { old, id in
      ProcessInfo.processInfo.systemUptime - (loaderSeen[old] ?? 0) < 20 ? id : nil
    }
  }
  private func expireLoaders() {
    let expired = loaderSeen.filter { ProcessInfo.processInfo.systemUptime - $0.value >= 20 }
    for key in expired.keys {
      loaderSeen[key] = nil
      for mac in Array(loaderIDs.keys) where loaderIDs[mac]?[key] != nil { loaderIDs[mac]?[key] = nil }
    }
  }
  private var central: CBCentralManager!
  private var peripherals: [UUID: CBPeripheral] = [:]
  private var links: [String: DeviceLink] = [:]
  private var scanTimer: Timer?
  private var reconnectTimer: Timer?
  private var visible = true
  private var manualScan = false
  private var otaToolScanning = false
  private var accountDeletionInProgress = false
  private var suspended: Set<String> = []
  var foreground: Bool { visible }
  var policy: EarbudConnectionPolicy {
    EarbudConnectionPolicy(foreground:visible,backgroundEnabled:store.backgroundConnection)
  }
  // CoreBluetooth 的挂起连接由系统等待，不用定时扫描来寻找已知 UUID。
  private var pending: [String:CBPeripheral] = [:]
  private var restored: [CBPeripheral] = []
  private var failures: [String:Int] = [:]
  private var retryAt: [String:TimeInterval] = [:]
  private func backoff(_ mac: String) {
    failures[mac] = min(6,(failures[mac] ?? 0) + 1)
    retryAt[mac] = ProcessInfo.processInfo.systemUptime + EarbudConnectionPolicy.backoff(failures:failures[mac] ?? 1,released:false)
  }
  private func cancelPending(_ mac: String) {
    if let p = pending.removeValue(forKey:mac) { central.cancelPeripheralConnection(p) }
  }
  private func stopPending() {
    for mac in Array(pending.keys) { cancelPending(mac) }
  }
  private func canWait(_ mac:String) -> Bool {
    guard policy.maintainConnection, !accountDeletionInProgress, !suspended.contains(mac),
      store.device(mac) != nil, links[mac] == nil else { return false }
    let now = ProcessInfo.processInfo.systemUptime
    return now >= (released[mac]?.until ?? 0) && now >= (retryAt[mac] ?? 0)
  }
  private func attachKnown(_ p:CBPeripheral, device:SavedDevice, manual:Bool = false) {
    // 系统恢复只给 UUID。这里的 PID/MAC 仅作期望值，仍须 DEVICE_INFO 比对并重新 AUTH。
    let expected = Advertisement(version:0x30,pid:device.pid.uppercased(),mac:device.mac,status:1,battery:nil)
    peripherals[p.identifier] = p
    beginLink(p,advertisement:expected,pair:manual)
  }
  private func reconcileConnections() {
    guard !store.isDemo, central.state == .poweredOn else { return }
    for p in restored {
      guard let d = store.devices.first(where:{ UUID(uuidString:$0.peripheralID) == p.identifier }),
        canWait(d.mac), store.key(d.mac) != nil else { central.cancelPeripheralConnection(p); continue }
      if p.state == .connected { attachKnown(p,device:d) }
      else if p.state == .connecting { pending[d.mac] = p }
    }
    restored.removeAll()
    for mac in Array(pending.keys) where !canWait(mac) { cancelPending(mac) }
    guard policy.maintainConnection else { return }
    for d in store.devices where canWait(d.mac) && pending[d.mac] == nil {
      guard let id = UUID(uuidString:d.peripheralID), let p = central.retrievePeripherals(withIdentifiers:[id]).first,
        p.state != .disconnecting, store.key(d.mac) != nil else { continue }
      if p.state == .connected { attachKnown(p,device:d); continue }
      pending[d.mac] = p
      if p.state != .connecting { central.connect(p,options:nil) }
    }
  }
  func connectBound(_ mac: String) {
    guard !store.isDemo, central.state == .poweredOn, !accountDeletionInProgress,
      let device = store.device(mac), !suspended.contains(mac), links[mac] == nil else { return }
    if let item = nearby.first(where: { $0.id == mac }) { connect(item,pair:true); return }
    let known = UUID(uuidString:device.peripheralID).flatMap { central.retrievePeripherals(withIdentifiers:[$0]).first }
    if let p = pending[mac] ?? known { attachKnown(p,device:device,manual:true) }
    else { requestReconnect() }
  }
  var onReady: ((String) -> Void)?
  var onClosed: ((String) -> Void)?
  var onReleased: ((String) async -> Bool)?
  private var released: [String:(count:Int, until:TimeInterval)] = [:]

  // 配对模式和密钥失配时让出链路，给其他手机留出绑定窗口。仅限制自动回连。
  func releaseBinding(_ mac:String) {
    let count = min(3,(released[mac]?.count ?? 0) + 1)
    let until = ProcessInfo.processInfo.systemUptime + EarbudConnectionPolicy.backoff(failures:count,released:true)
    released[mac] = (count,until)
    Task { [weak self] in
      if await self?.onReleased?(mac) == true, self?.released[mac]?.until == until {
        self?.released[mac] = nil
        self?.autoScan()
      }
    }
  }
  init(store: DeviceRepository) {
    self.store = store
    super.init()
    visible = UIApplication.shared.applicationState != .background
    if !store.isDemo {
      callObserver.setDelegate(self, queue: .main)
      updatePhoneCall()
    }
    if store.isDemo, ProcessInfo.processInfo.arguments.contains("--ui-loader"), let mac = store.activeDevice?.mac {
      store.updateSnapshot(mac) { $0.online = false }
      loaderSeen[mac] = ProcessInfo.processInfo.systemUptime
      loaderIDs[mac] = [mac:UUID()]
    }
    central = CBCentralManager(delegate: self, queue: .main,
      options: [CBCentralManagerOptionRestoreIdentifierKey: "org.example.SiBoEarbuds.central"])
    reconnectTimer = Timer.scheduledTimer(withTimeInterval: 6, repeats: true) { [weak self] _ in
      Task { @MainActor in self?.autoScan() }
    }
  }
  func startScan(duration:TimeInterval = 12) {
    guard visible, !accountDeletionInProgress else { return }
    guard suspended.isEmpty, !otaToolScanning, peerSearch == nil else { status = "设备正在升级或扫描升级设备"; return }
    stopScan()
    manualScan = true
    nearby = []
    if store.isDemo, ProcessInfo.processInfo.arguments.contains("--ui-nearby") {
      nearby = [NearbyDevice(advertisement: Advertisement(version: 0x30, pid: "EARP02",
        mac: "11:22:33:44:55:66", status: 0, battery: 84), peripheralID: UUID(), name: "演示耳机", rssi: -45)]
    }
    scan(duration:duration)
  }
  private func scan(duration:TimeInterval = 12) {
    guard !store.isDemo else {
      status = "演示模式不连接真实设备"
      return
    }
    guard central.state == .poweredOn else {
      status = central.state == .unauthorized ? "请在系统设置中允许蓝牙权限" : "请开启蓝牙"
      return
    }
    // 只有用户发起的扫描驱动添加页。前台监听 loader 不能让已结束的扫描再次显示“正在寻找”。
    scanning = manualScan
    if manualScan { status = "正在搜索附近设备…" }
    let filtered = manualScan || !visible
    central.scanForPeripherals(withServices:filtered ? [CBUUID(string:V3.service)] : nil,
      options:visible ? [CBCentralManagerScanOptionAllowDuplicatesKey:true] : nil)
    scanTimer?.invalidate()
    guard manualScan else { return }
    scanTimer = Timer.scheduledTimer(withTimeInterval:duration, repeats: false) { [weak self] _ in
      Task { @MainActor in self?.stopScan() }
    }
  }
  func stopScan() {
    scanTimer?.invalidate()
    central.stopScan()
    scanning = false
    manualScan = false
    status = "扫描结束"
  }
  private func autoScan() {
    guard !store.isDemo, central.state == .poweredOn else { return }
    reconcileConnections()
    expireLoaders()
    guard peerSearch == nil, !manualScan, !otaToolScanning else { return }
    // 云端恢复的记录没有本机 UUID，需要先按 FF00 找回业务 MAC。loader 仅在前台监听。
    let missingID = store.devices.contains { canWait($0.mac) && pending[$0.mac] == nil }
    let needLoader = visible && store.devices.contains {
      !store.snapshot($0.mac).online || store.snapshot($0.mac).flag(66) != true
    }
    guard suspended.isEmpty, !accountDeletionInProgress, missingID || needLoader else {
      if central.isScanning { central.stopScan() }
      return
    }
    if !central.isScanning { scan() }
  }
  func setForeground(_ active: Bool) {
    let changed = active != visible
    visible = active
    if active && !store.isDemo { updatePhoneCall() }
    if changed, peerSearch == nil { stopScan() }
    if !active {
      loaderIDs.removeAll(); loaderSeen.removeAll()
      if !policy.maintainConnection { stopPending() }
    }
    autoScan()
    for link in links.values {
      if changed { link.startPolling() }
      if active && changed { link.refreshSoon() }
    }
  }
  func setOTAToolScanning(_ value: Bool) { otaToolScanning = value; if value { stopScan() } else { autoScan() } }
  func setAccountDeletionInProgress(_ value: Bool) {
    accountDeletionInProgress = value
    if value { stopPending(); stopScan() } else { autoScan() }
  }
  /// Cloud deletion is already confirmed. Failure to reach an earbud must not block local removal.
  func removeAfterAccountDeletion(_ devices: [SavedDevice]) async -> Bool {
    var jobs: [Task<Bool, Never>] = []
    for device in devices {
      let link = links[device.mac]
      let online = store.snapshot(device.mac).online
      jobs.append(Task { @MainActor in
        guard !self.store.isDemo else { return true }
        guard let link = link, online else { return false }
        do { _ = try await link.request(.unbind, Data(), timeout: 4); return true }
        catch { return false }
      })
    }
    var needsPairing = false
    for job in jobs { if !(await job.value) { needsPairing = true } }
    for device in devices {
      forget(device.mac)
      if !store.isDemo { SecureStore.remove("dead-bind-" + device.mac) }
    }
    return needsPairing
  }
  func requestReconnect() { autoScan() }
  func link(_ mac: String) -> DeviceLink? { links[mac] }
  func isConnecting(_ mac: String) -> Bool { links[mac] != nil && !store.snapshot(mac).online }
  func connect(_ item: NearbyDevice, pair: Bool) {
    guard !accountDeletionInProgress else { return }
    if store.isDemo {
      guard nearby.contains(where: { $0.id == item.id }) else { return }
      var record = store.device(item.id) ?? SavedDevice(mac: item.id, pid: item.advertisement.pid)
      if record.nickname.isEmpty { record.nickname = "智能耳机 Pro（演示）" }
      store.upsert(record)
      store.updateSnapshot(item.id) { $0.online = true; $0.status = "演示数据 · 已连接"; $0.error = nil }
      return
    }
    guard !suspended.contains(item.id) else { status = "设备正在升级"; return }
    guard item.advertisement.compatible else {
      status = "设备协议主版本不兼容"
      return
    }
    guard let peripheral = peripherals[item.peripheralID] else {
      status = "请重新扫描设备"
      return
    }
    guard links[item.id] == nil else { return }
    if manualScan { stopScan() }
    beginLink(peripheral,advertisement:item.advertisement,pair:pair)
  }
  private func beginLink(_ peripheral:CBPeripheral,advertisement:Advertisement,pair:Bool) {
    let mac = advertisement.mac
    if let old = pending.removeValue(forKey:mac), old.identifier != peripheral.identifier {
      central.cancelPeripheralConnection(old)
    }
    let link = DeviceLink(manager:self,peripheral:peripheral,advertisement:advertisement,pair:pair)
    links[mac] = link
    store.updateSnapshot(mac) {
      $0.resetConnection(status: "正在连接", clearReportedState: true)
    }
    if peripheral.state == .connected { link.connected() }
    else if peripheral.state != .connecting { central.connect(peripheral,options:nil) }
  }
  func disconnect(_ mac: String) {
    cancelPending(mac)
    guard let link = links[mac] else { return }
    link.intentional = true
    central.cancelPeripheralConnection(link.peripheral)
    link.close(V3Error.disconnected)
    onClosed?(mac)
    links.removeValue(forKey: mac)
    store.updateSnapshot(mac) {
      $0.resetConnection(status: "未连接")
    }
  }
  func forget(_ mac: String) {
    disconnect(mac)
    released[mac] = nil; failures[mac] = nil; retryAt[mac] = nil; clearLoaders(mac)
    store.remove(mac)
  }
  func suspendForOTA(_ mac: String) { clearLoaders(mac); suspended.insert(mac); disconnect(mac); stopScan() }
  func resumeAfterOTA(_ mac: String) { suspended.remove(mac); autoScan() }
  func cancel(_ link: DeviceLink, error: Error) {
    guard links[link.mac] === link else { return }
    let wasReady = store.snapshot(link.mac).online
    if !wasReady && !link.pair { backoff(link.mac) }
    central.cancelPeripheralConnection(link.peripheral)
    links.removeValue(forKey: link.mac)
    link.close(error)
    onClosed?(link.mac)
    store.updateSnapshot(link.mac) {
      $0.resetConnection(status: "连接失败", error: error.userMessage)
    }
    status = error.userMessage
    if wasReady { autoScan() }
  }
  func ready(_ link: DeviceLink) {
    guard links[link.mac] === link else { return }
    released[link.mac] = nil; failures[link.mac] = nil; retryAt[link.mac] = nil
    link.markReady()
    store.updateSnapshot(link.mac) {
      $0.online = true
      $0.status = "已连接"
      $0.error = nil
      $0.capability = link.capability
      $0.protocolVersion = link.version
    }
    onReady?(link.mac)
  }
}
extension BLEManager: @preconcurrency CXCallObserverDelegate {
  func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
    updatePhoneCall()
    for (mac, link) in links where store.snapshot(mac).online {
      Task { await link.refreshCallState() }
    }
  }
}

extension BLEManager: @preconcurrency CBCentralManagerDelegate {
  func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
    restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
    if central.state == .poweredOn { autoScan() }
  }
  func centralManagerDidUpdateState(_ central: CBCentralManager) {
    switch central.state {
    case .poweredOn:
      status = "蓝牙已开启"
      if manualScan { scan() } else { autoScan() }
    case .unauthorized: status = "蓝牙权限未开启"
    case .unsupported: status = "此环境不支持蓝牙，请用 iPhone 真机"
    default: status = "蓝牙未开启"
    }
    if central.state != .poweredOn {
      pending.removeAll(); scanning = false
      let message = central.state == .unauthorized ? "蓝牙权限未开启，请在系统设置中允许蓝牙访问" : "蓝牙不可用，请开启蓝牙后重新连接"
      for link in Array(links.values) { cancel(link, error: V3Error.invalidState(message)) }
    }
  }
  func centralManager(
    _ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
    advertisementData: [String: Any], rssi RSSI: NSNumber
  ) {
    if visible, suspended.isEmpty, let data = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
      let old = V3.loaderMAC(data), let owner = store.devices.first(where:{ $0.mac == old || V3.peerMAC($0.mac) == old }) {
      loaderSeen[old] = ProcessInfo.processInfo.systemUptime
      if loaderIDs[owner.mac]?[old] != peripheral.identifier { loaderIDs[owner.mac,default:[:]][old] = peripheral.identifier }
      return
    }
    guard let svc = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data],
      let raw = svc.first(where: { $0.key == CBUUID(string: V3.service) })?.value,
      let ad = V3.advertisement(raw), ad.compatible
    else { return }
    if ad.otaPeer {
      if peerSearch?.mac == ad.mac { peerSearch?.id = peripheral.identifier }
      return
    }
    guard !ad.otaBusy, peerSearch == nil else { return }
    guard ProductCatalog.shared.products[ad.pid] != nil || store.device(ad.mac) != nil else {
      return
    }
    peripherals[peripheral.identifier] = peripheral
    let name =
      advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name ?? "智能设备"
    let item = NearbyDevice(
      advertisement: ad, peripheralID: peripheral.identifier, name: name, rssi: RSSI.intValue)
    if manualScan || (store.device(ad.mac) != nil && pending[ad.mac] == nil && links[ad.mac] == nil) {
      if let i = nearby.firstIndex(where: { $0.id == item.id }) {
        if nearby[i].advertisement != ad || nearby[i].rssi / 10 != item.rssi / 10 || nearby[i].peripheralID != item.peripheralID {
          nearby[i] = item
        }
      } else { nearby.append(item) }
    }
    if !manualScan, ad.bound, canWait(ad.mac), pending[ad.mac] == nil, store.key(ad.mac) != nil {
      connect(item,pair:false)
    }
  }
  func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
    if let mac = pending.first(where:{ $0.value.identifier == peripheral.identifier })?.key {
      pending[mac] = nil
      guard canWait(mac), let device = store.device(mac) else { central.cancelPeripheralConnection(peripheral); return }
      attachKnown(peripheral,device:device)
      return
    }
    guard
      let link = links.values.first(where: { $0.peripheral.identifier == peripheral.identifier })
    else {
      central.cancelPeripheralConnection(peripheral)
      return
    }
    link.connected()
  }
  func centralManager(
    _ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?
  ) {
    if let link = links.values.first(where: { $0.peripheral.identifier == peripheral.identifier }) {
      cancel(link, error: error ?? V3Error.disconnected)
    } else if let mac = pending.first(where:{ $0.value.identifier == peripheral.identifier })?.key {
      pending[mac] = nil; backoff(mac)
    }
  }
  func centralManager(
    _ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?
  ) {
    if let link = links.values.first(where: { $0.peripheral.identifier == peripheral.identifier }) {
      // 播码后固件超时或离开蓝牙范围都会断开，结束旧输入并允许用户重新选择。
      let waiting = pairPrompt == link.mac
      cancel(link, error: error ?? V3Error.disconnected)
      if waiting, visible {
        startScan()
        status = "配对超时，请重新选择耳机"
      }
    } else if let mac = pending.first(where:{ $0.value.identifier == peripheral.identifier })?.key {
      pending[mac] = nil; backoff(mac)
    }
  }
}

@MainActor final class DeviceLink: NSObject, @preconcurrency CBPeripheralDelegate {
  private static let statusLog = Logger(subsystem: "org.example.SiBoEarbuds", category: "EarbudStatus")
  let peripheral: CBPeripheral
  private(set) var liveFirmware = ""
  let advertisement: Advertisement
  unowned let manager: BLEManager
  let pair: Bool
  var mac: String { advertisement.mac }
  var intentional = false
  var capability: UInt32 = 0
  var version: UInt16 = 0
  private var chars: [String: CBCharacteristic] = [:]
  private var discovering = false
  private var handshakeStarted = false
  #if DEBUG
  private var reportedMTU: UInt16 = 0
  private var intercomID: UInt16?
  private var dataNotifications = 0
  private var intercomNotifications = 0
  #endif
  private var rx = V3Reassembler()
  private var sequence: UInt8 = 0
  private var packetID: UInt8 = 0
  private struct Request {
    let cmd: UInt8
    let body: Data
    let notification: Bool
    let timeout: TimeInterval
    let callback: (Result<Data, Error>) -> Void
  }
  private var requests: [Request] = []
  private var pending: (cmd: UInt8, seq: UInt8, callback: (Result<Data, Error>) -> Void)?
  private var outgoing: [Data] = []
  private var writing = false
  private var timer: Timer?
  private var poll: Timer?
  private var connectTimer: Timer?
  private var closed = false
  private var ready = false
  private lazy var stateSync = DeviceStatusSync(earbuds: advertisement.pid.hasPrefix("EARP"),
    read: { [weak self] ids in
      guard let self = self, !self.closed else { throw V3Error.disconnected }
      let body = ids.map { V3.tlv(1, Data($0)) } ?? Data()
      let data = try await self.request(.dpGet, body)
      return try V3.parseDP(data)
    }, apply: { [weak self] values in
      guard let self = self, !self.closed else { return }
      let previous = self.manager.store.snapshot(self.mac)
      self.manager.store.apply(self.mac, values: values)
      for kind in RecordingKind.allCases where values[kind.stateDP]?.number == 1
        && previous.flag(kind.stateDP) != true && values[kind.durationDP] == nil {
        Task { [weak self] in await self?.readRecordingTime(kind) }
      }
    }, snapshot: { [weak self] in
      guard let self = self else { return DeviceSnapshot() }
      return self.manager.store.snapshot(self.mac)
    }, readsAppliedOnReceive: true)
  private var sendingNotification: ((Result<Data, Error>) -> Void)?
  private var dataQueue: [(Data, CheckedContinuation<Void, Error>)] = []
  private var dataTimer: Timer?
  var mediaSink: ((Data) -> Bool)?
  var notificationHandlers: [UInt8: (Data) -> Void] = [:]
  var dataLimit: Int { min(512, peripheral.maximumWriteValueLength(for: .withoutResponse)) }
  lazy var transfer = BLEFileTransfer(link: self)
  init(manager: BLEManager, peripheral: CBPeripheral, advertisement: Advertisement, pair: Bool) {
    self.manager = manager
    self.peripheral = peripheral
    self.advertisement = advertisement
    self.pair = pair
    super.init()
    peripheral.delegate = self
    connectTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: false) { [weak self] _ in
      Task { @MainActor in
        guard let self = self else { return }
        self.manager.cancel(self, error: V3Error.timeout)
      }
    }
  }
  func connected() {
    guard !closed, !discovering else { return }
    discovering = true
    manager.store.updateSnapshot(mac) { $0.status = "发现服务" }
    peripheral.discoverServices([CBUUID(string: V3.service)])
  }
  func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
    guard !closed else { return }
    guard error == nil,
      let service = peripheral.services?.first(where: { $0.uuid == CBUUID(string: V3.service) })
    else {
      manager.cancel(self, error: error ?? V3Error.invalidState("未发现 FF00 服务"))
      return
    }
    peripheral.discoverCharacteristics(
      [V3.controlTX, V3.controlRX, V3.dataTX, V3.dataRX].map { CBUUID(string: $0) }, for: service)
  }
  func peripheral(
    _ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?
  ) {
    guard !closed else { return }
    guard error == nil else {
      manager.cancel(self, error: error!)
      return
    }
    for c in service.characteristics ?? [] {
      if let key = [V3.controlTX, V3.controlRX, V3.dataTX, V3.dataRX].first(where: {
        c.uuid == CBUUID(string: $0)
      }) {
        chars[key] = c
      }
    }
    guard let tx = chars[V3.controlTX], let rx = chars[V3.controlRX], let dtx = chars[V3.dataTX],
      let drx = chars[V3.dataRX], tx.properties.contains(.write), rx.properties.contains(.notify),
      dtx.properties.contains(.writeWithoutResponse), drx.properties.contains(.notify)
    else {
      manager.cancel(self, error: V3Error.invalidState("设备缺少 FF01–FF04 或特征属性不匹配"))
      return
    }
    manager.store.updateSnapshot(mac) { $0.status = "订阅通知" }
    subscribeNext()
  }
  func peripheral(
    _ peripheral: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?
  ) {
    guard !closed else { return }
    guard error == nil, c.isNotifying else {
      manager.cancel(self, error: error ?? V3Error.invalidState("通知订阅失败"))
      return
    }
    subscribeNext()
  }
  private func subscribeNext() {
    guard !handshakeStarted else { return }
    // 与 Android 一致，先确认 FF02 再订阅 FF04。系统恢复时跳过仍有效的订阅。
    for key in [V3.controlRX, V3.dataRX] {
      guard let characteristic = chars[key] else { return }
      if !characteristic.isNotifying {
        peripheral.setNotifyValue(true, for: characteristic)
        return
      }
    }
    handshakeStarted = true
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.handshake() }
  }
  func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?)
  {
    guard !closed else { return }
    #if DEBUG
    if let id = intercomID, c.uuid == CBUUID(string: V3.dataRX) {
      dataNotifications += 1
      let sid = error == nil ? c.value?.first : nil
      if sid == 0xC3 { intercomNotifications += 1 }
      if dataNotifications == 1 || (sid == 0xC3 && intercomNotifications == 1) {
        let code = (error as NSError?)?.code ?? 0
        let stream = sid.map { String(format: "%02X", $0) } ?? "nil"
        Self.statusLog.debug("INTERCOM id=\(id) FF04 sid=\(stream, privacy: .public) bytes=\(c.value?.count ?? 0) error=\(code)")
      }
    }
    #endif
    guard error == nil, let data = c.value else { return }
    if c.uuid == CBUUID(string: V3.controlRX) {
      handle(data)
    } else if c.uuid == CBUUID(string: V3.dataRX) {
      if mediaSink?(data) != true { transfer.feed(data); onData?(data) }
    }
  }
  var onData: ((Data) -> Void)?
  var onNotification: ((V3Packet) -> Void)?
  func peripheral(_ peripheral: CBPeripheral, didWriteValueFor c: CBCharacteristic, error: Error?) {
    guard !closed, writing else { return }
    writing = false
    if let error = error {
      failPending(error)
      return
    }
    sendNextFragment()
  }
  private func sendNextFragment() {
    guard !writing, !closed else { return }
    guard !outgoing.isEmpty else {
      if let done = sendingNotification {
        sendingNotification = nil
        timer?.invalidate(); timer = nil
        done(.success(Data()))
      }
      startNext()
      pumpData()
      return
    }
    guard let c = chars[V3.controlTX] else { return }
    writing = true
    let fragment = outgoing.removeFirst()
    peripheral.writeValue(fragment, for: c, type: .withResponse)
  }
  func request(_ cmd: V3.Command, _ body: Data = Data(), timeout: TimeInterval = 7) async throws -> Data {
    guard !closed else { throw V3Error.disconnected }
    try Task.checkCancellation()
    #if DEBUG
    if cmd == .intercomControl, let fields = try? V3.fields(body), let state = fields[1]?.first,
       let id = fields[4].flatMap({ V3.read16($0) }) {
      if (state == 4 || state == 5) && intercomID != id {
        intercomID = id; dataNotifications = 0; intercomNotifications = 0
        let enabled = chars[V3.dataRX]?.isNotifying == true
        Self.statusLog.debug("INTERCOM id=\(id) FF04 notify=\(enabled) mtu=\(self.reportedMTU) limit=\(self.dataLimit) sink=\(self.mediaSink != nil) fw=\(self.liveFirmware, privacy: .public)")
      } else if state == 0, intercomID == id {
        Self.statusLog.debug("INTERCOM id=\(id) FF04 total=\(self.dataNotifications) C3=\(self.intercomNotifications)")
        intercomID = nil
      }
    }
    #endif
    return try await withCheckedThrowingContinuation { continuation in
      requests.append(
        Request(cmd: cmd.rawValue, body: body, notification: false, timeout: timeout,
          callback: { continuation.resume(with: $0) }))
      startNext()
    }
  }
  func notify(_ cmd: V3.Command, _ body: Data) async throws {
    guard !closed else { throw V3Error.disconnected }
    let _: Data = try await withCheckedThrowingContinuation { continuation in
      requests.append(Request(cmd: cmd.rawValue, body: body, notification: true, timeout: 7,
        callback: { continuation.resume(with: $0) }))
      startNext()
    }
  }
  func writeData(_ data: Data) async throws {
    guard !closed, data.count <= dataLimit, chars[V3.dataTX] != nil else { throw V3Error.disconnected }
    guard dataQueue.count < 256 else { throw V3Error.invalidState("蓝牙发送队列已满") }
    try Task.checkCancellation()
    try await withCheckedThrowingContinuation { continuation in
      dataQueue.append((data, continuation)); pumpData()
    }
  }
  func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) { pumpData() }
  private func pumpData() {
    guard !closed, !writing, outgoing.isEmpty, pending == nil, sendingNotification == nil,
      let characteristic = chars[V3.dataTX] else { return }
    while peripheral.canSendWriteWithoutResponse, !dataQueue.isEmpty {
      let item = dataQueue.removeFirst()
      peripheral.writeValue(item.0, for: characteristic, type: .withoutResponse)
      item.1.resume()
    }
    if dataQueue.isEmpty { dataTimer?.invalidate(); dataTimer = nil }
    else if dataTimer == nil {
      dataTimer = Timer.scheduledTimer(withTimeInterval: 8, repeats: false) { [weak self] _ in
        Task { @MainActor in
          guard let self = self else { return }
          self.manager.cancel(self, error: V3Error.timeout)
        }
      }
    }
  }
  private func startNext() {
    guard !closed, pending == nil, sendingNotification == nil, !writing, outgoing.isEmpty,
      !requests.isEmpty else { return }
    let req = requests.removeFirst()
    sequence = sequence == 255 ? 1 : sequence + 1
    packetID = (packetID + 1) & 63
    let seq = sequence
    if req.notification { sendingNotification = req.callback }
    else { pending = (req.cmd, seq, req.callback) }
    do {
      let limit = min(
        512, peripheral.maximumWriteValueLength(for: .withResponse),
        peripheral.maximumWriteValueLength(for: .withoutResponse))
      outgoing = try V3.fragments(
        V3.packet(type: req.notification ? 2 : 0, command: req.cmd, sequence: req.notification ? 0 : seq, body: req.body), packetID: packetID,
        writeLimit: limit)
      manager.store.updateSnapshot(mac) { $0.linkLimit = limit }
      sendNextFragment()
    } catch {
      failPending(error)
      return
    }
    timer?.invalidate()
    timer = Timer.scheduledTimer(withTimeInterval: req.timeout, repeats: false) { [weak self] _ in
      Task { @MainActor in
        guard let self = self else { return }
        self.manager.cancel(self, error: V3Error.timeout)
      }
    }
  }
  private func handle(_ raw: Data) {
    guard let bytes = rx.feed(raw), let packet = try? V3Packet(bytes) else {
      if rx.failures > 16 { manager.cancel(self, error: V3Error.malformed("分包错误过多")) }
      return
    }
    if packet.type == 1 {
      guard let current = pending, current.seq == packet.sequence, current.cmd == packet.command
      else { return }
      timer?.invalidate()
      timer = nil
      pending = nil
      do {
        let result = try packet.result()
        if packet.command == V3.Command.dpGet.rawValue {
          let units = try V3.parseDP(result)
          traceStatus(result, source: "DP_GET")
          // Apply on this receive turn, before waking any asynchronous reader.
          // A later DP_REPORT will then remain later in the state history.
          stateSync.receivedQuery(units)
          notificationHandlers[V3.Command.dpReport.rawValue]?(result)
        }
        current.callback(.success(result))
      } catch {
        current.callback(.failure(error))
      }
      startNext()
      pumpData()
    } else if packet.type == 2 {
      if packet.command == V3.Command.dpReport.rawValue, let units = try? V3.parseDP(packet.body) {
        traceStatus(packet.body, source: "DP_REPORT")
        // Both response and report updates use the same receive order, including
        // during authentication. Do not merge this again after an await.
        let before = manager.store.snapshot(mac)
        stateSync.reported(units)
        // 增量上报可能只带通话或录音其中一项，补读另一项及录音秒数。
        if DeviceStatusSync.needsCallRead(after: units, previous: before) {
          Task { [weak self] in await self?.refreshCallState() }
        }
      }
      onNotification?(packet)
      if packet.command == V3.Command.filePRN.rawValue { transfer.feedPRN(packet.body) }
      notificationHandlers[packet.command]?(packet.body)
    }
  }
  private func failPending(_ e: Error) {
    timer?.invalidate()
    timer = nil
    outgoing.removeAll()
    let p = pending
    pending = nil
    p?.callback(.failure(e))
    if !closed { manager.cancel(self, error: e) }
  }
  private func traceStatus(_ data: Data, source: String) {
    guard let values = try? V3.parseDP(data) else { return }
    #if DEBUG
    if let state = values[70]?.number, state != manager.store.snapshot(mac).values[70]?.number {
      Self.statusLog.debug("INTERCOM \(source, privacy: .public) DP70=\(state)")
    }
    if values[73] != nil || values[74] != nil || values[96] != nil ||
      (manager.phoneCallActive && (values[67] != nil || values[68] != nil)) {
      let fields = DeviceStatusSync.callDPs.compactMap { id in
        values[id]?.number.map { "DP\(id)=\($0)" }
      }.joined(separator: " ")
      let active = manager.phoneCallActive
      Self.statusLog.debug("CALL_REC \(source, privacy: .public) phoneActive=\(active) \(fields, privacy: .public)")
    }
    #endif
    guard [64,65,66,67,68].contains(where: { values[UInt8($0)] != nil }) else { return }
    let fields = [64,65,66,67,68].map { id in
      "DP\(id)=\(values[UInt8(id)]?.number.map(String.init) ?? "未包含")"
    }.joined(separator: " ")
    Self.statusLog.debug("\(source, privacy: .public) \(self.mac, privacy: .private) \(fields, privacy: .public)")
  }
  func markReady() {
    ready = true
    connectTimer?.invalidate()
    connectTimer = nil
  }
  func close(_ error: Error) {
    guard !closed else { return }
    closed = true
    if manager.pairPrompt == mac { manager.submitCode(nil) }
    ready = false
    connectTimer?.invalidate()
    timer?.invalidate()
    poll?.invalidate()
    stateSync.stop()
    dataTimer?.invalidate()
    sendingNotification?(.failure(error))
    sendingNotification = nil
    for item in dataQueue { item.1.resume(throwing: error) }
    dataQueue.removeAll()
    mediaSink = nil
    notificationHandlers.removeAll()
    transfer.disconnected()
    outgoing.removeAll()
    let current = pending
    pending = nil
    current?.callback(.failure(error))
    let waiting = requests
    requests.removeAll()
    for item in waiting { item.callback(.failure(error)) }
    rx.reset()
  }
  // 只有用户从添加页选择了支持播码的耳机，才允许发起换绑。
  private func bindWithCode(_ tag: Data) async throws -> Data {
    guard pair, advertisement.supportsPairCode else { throw V3Error.invalidState("请在原账号恢复或让耳机进入配对模式") }
    connectTimer?.invalidate()
    var failures = 0
    var replay = true
    var message = "请输入耳机播报的 6 位配对码"
    while !closed {
      if replay {
        do { _ = try await request(.pairCode); failures = 0 }
        catch V3Error.device(7) { message = "耳机正忙，请稍后点「重新播报」"; failures = 3 }
      }
      guard !closed else { throw V3Error.disconnected }
      let code = try await manager.readCode(mac,message:message,needsReplay:failures >= 3)
      replay = code.isEmpty
      if replay { message = "请听耳机播报的配对码"; continue }
      do { return try await request(.bind, V3.bindBody(tag:tag,code:code)) }
      catch V3Error.device(4) {
        failures += 1
        message = failures >= 3 ? "已输错 3 次，请点「重新播报」获取新码" : "配对码不正确，请重新输入"
      } catch V3Error.device(7) { message = "操作频繁，请稍后重试" }
    }
    throw V3Error.disconnected
  }
  private func handshake() {
    guard !closed else { return }
    Task {
      do {
        let caps = try await request(.capability, V3.tlv(1, Data([3])))
        let fields = try V3.parseTLV(caps)
        func value(_ tag: UInt8) -> Data? { fields.first { $0.0 == tag }?.1 }
        guard let verData = value(1), let ver = V3.read16(verData), ver >> 8 == 3 else {
          throw V3Error.invalidState("设备 V3 版本不兼容")
        }
        version = ver
        capability = value(2).flatMap { V3.read32($0) } ?? 0
        #if DEBUG
        // CAPABILITY.MTU_CUR 是耳机看到的 MTU，和 iOS 本地写入上限分开记录。
        reportedMTU = value(4).flatMap { V3.read16($0) } ?? 0
        #endif
        if let data = value(5), let size = V3.read16(data), size >= 3 {
          rx.maxSize = min(1024, Int(size))
        }
        let info = try await request(.deviceInfo)
        let detail = try V3.parseTLV(info)
        func field(_ tag: UInt8) -> Data? { detail.first { $0.0 == tag }?.1 }
        guard let pidData = field(1), String(data: pidData, encoding: .ascii)?.uppercased() == advertisement.pid,
          let macData = field(2),
          macData.hex == advertisement.mac.replacingOccurrences(of: ":", with: "")
        else { throw V3Error.invalidState("设备身份与广播不一致") }
        let isBound = (field(6)?.first ?? 0) != 0
        var record = manager.store.device(mac) ?? SavedDevice(mac: mac, pid: advertisement.pid)
        record.peripheralID = peripheral.identifier.uuidString
        record.serial = field(3).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        record.pid = advertisement.pid
        record.firmware = field(4).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        self.liveFirmware = record.firmware
        record.hardware = field(5).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        var newBinding = false
        if let key = manager.store.key(mac) {
          guard pair || isBound else {
            manager.releaseBinding(mac)
            throw V3Error.invalidState("耳机在配对模式，请在添加设备页重新绑定") }
          do { _ = try await request(.auth, V3.tlv(1, key)) } catch V3Error.device(5) {
            guard pair else {
              manager.releaseBinding(mac)
              throw V3Error.invalidState("耳机已重置，请手动重新绑定")
            }
            let tag = try randomTag()
            let bind = try await request(.bind, V3.tlv(1, tag))
            let newKey = try keyFromBind(bind)
            try manager.store.setKey(newKey, for: mac)
            record.userTag = tag.hex
            record.pendingBind = true; newBinding = true
          } catch V3Error.device(4) {
            manager.releaseBinding(mac)
            throw V3Error.invalidState("耳机密钥不匹配，请同步账号或重新添加设备")
          }
        } else {
          guard pair else { throw V3Error.invalidState("请在添加设备页重新绑定") }
          let tag = try randomTag()
          let bind = try await isBound ? bindWithCode(tag) : request(.bind, V3.tlv(1, tag))
          let key = try keyFromBind(bind)
          try manager.store.setKey(key, for: mac)
          record.userTag = tag.hex
          record.pendingBind = true; newBinding = true
        }
        manager.store.upsert(record)
        let now = UInt32(clamping: Int(Date().timeIntervalSince1970))
        let tz = Int16(clamping: -TimeZone.current.secondsFromGMT() / 60)
        _ = try? await request(
          .timeSync, V3.tlv(1, V3.u32(now)) + V3.tlv(2, V3.u16(UInt16(bitPattern: tz))))
        if newBinding {
          // 旧固件可能只实现其中一个 DP。默认值写入失败不影响绑定，下面以实际回读为准。
          _ = try? await request(.dpSet,V3.bindingDefaults)
        }
        try await refresh()
        if pair { manager.store.select(mac); manager.autoAudioMAC = mac }
        manager.ready(self)
        stateSync.connected()
        startPolling()
      } catch { manager.cancel(self, error: error) }
    }
  }
  func startPolling() {
    poll?.invalidate()
    guard ready, !closed else { return }
    poll = Timer.scheduledTimer(withTimeInterval: manager.policy.pollInterval, repeats: true) { [weak self] _ in
      Task { @MainActor in self?.refreshSoon() }
    }
  }
  private func randomTag() throws -> Data {
    var b = [UInt8](repeating: 0, count: 8)
    let count = b.count
    guard
      b.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) })
        == errSecSuccess
    else { throw V3Error.invalidState("安全随机数不可用") }
    return Data(b)
  }
  private func keyFromBind(_ data: Data) throws -> Data {
    guard let key = try V3.parseTLV(data).first(where: { $0.0 == 1 })?.1, key.count == 16 else {
      throw V3Error.malformed("BIND 返回的密钥无效")
    }
    return key
  }
  func refreshCallState() async {
    guard ready, !closed else { return }
    do { try await stateSync.refreshCall() }
    catch {
      #if DEBUG
      Self.statusLog.debug("CALL_REC DP_GET 失败 \(error.userMessage, privacy: .private)")
      #endif
    }
  }
  func readRecordingTime(_ kind: RecordingKind) async {
    guard !closed, manager.store.snapshot(mac).flag(kind.stateDP) == true else { return }
    _ = try? await request(.dpGet,V3.tlv(1,Data([kind.durationDP])))
  }
  func refresh() async throws {
    try await stateSync.refresh()
  }
  func refreshSoon() {
    guard !closed, ready else { return }
    Task { try? await refresh() }
  }
  static func intercomAction(_ payload: Data) -> UInt8? {
    guard let action = payload.last, (1...3).contains(action), payload == V3.dpEnum(99, action) else { return nil }
    return action
  }
  func setDP(_ payload: Data) async throws {
    let action = Self.intercomAction(payload)
    #if DEBUG
    if let action {
      Self.statusLog.debug("INTERCOM DP_SET DP99=\(action)")
    }
    #endif
    do { _ = try await request(.dpSet,payload) }
    catch { try? await refresh(); throw error }
    // DP99 是一次性动作，状态由 DP70 上报。与 Android 一致，避免在 IC_CTRL 前插入全量查询。
    if action != nil { return }
    try await refresh()
  }
  func unbind() async throws { _ = try await request(.unbind) }
  func factoryReset() async throws { _ = try await request(.factoryReset, V3.tlv(1, Data([2]))) }
}

import Combine
import CoreBluetooth
import Foundation
import JL_AdvParse
import JL_HashPair
import JL_OTALib
import JLLogHelper

struct OTACandidate: Identifiable {
  var id: String
  var name: String
  var rssi: Int
  var mac: String?
  func matches(_ keyword: String, minimum: Int?) -> Bool {
    if let minimum, rssi == 127 || rssi < minimum { return false }
    let query = keyword.trimmingCharacters(in:.whitespacesAndNewlines)
    if query.isEmpty || name.localizedCaseInsensitiveContains(query) { return true }
    func bare(_ text:String) -> String { text.uppercased().filter { $0 != ":" && $0 != "-" && !$0.isWhitespace } }
    return !bare(query).isEmpty && (bare(mac ?? "").contains(bare(query)) || bare(id).contains(bare(query)))
  }
}

/// 只在同一副耳机的两路传输期间共享。回连按 JLOTA 里的旧地址分流，不能靠发现顺序。
@MainActor final class OTAPairRun {
  private var owners: [UUID: String]
  private var finished = Set<String>()
  private(set) var inLoader = Set<String>()
  private var waitUntil: TimeInterval?
  var onFinished: (() -> Void)?

  init?(mac: String, primary: UUID, peer: UUID, recovering: Bool) {
    guard let other = V3.peerMAC(mac), primary != peer else { return nil }
    owners = [primary: mac, peer: other]
    if recovering { inLoader = [mac, other] }
  }
  func enteringLoader(_ origin: String, now: TimeInterval) {
    guard inLoader.insert(origin).inserted else { return }
    if waitUntil == nil { waitUntil = now + 60 }
  }
  func canScan(now: TimeInterval) -> Bool {
    inLoader.union(finished).count == 2 || now >= (waitUntil ?? .infinity)
  }
  func claim(_ id: UUID, old: String?, for origin: String) -> Bool {
    guard old == origin, inLoader.contains(origin), owners[id] == nil || owners[id] == origin else { return false }
    owners[id] = origin
    return true
  }
  func finish(_ origin: String) {
    guard finished.insert(origin).inserted, finished.count == 2 else { return }
    onFinished?()
    onFinished = nil
  }
}

/// Dedicated AE00/AE01/AE02 link. RCSP and authentication belong to Jieli's official SDK.
@MainActor final class FirmwareUpdater: NSObject, ObservableObject {
  private enum Phase { case idle, upgrading, awaitingReboot, finishing }
  @Published private var phase: Phase = .idle
  var busy: Bool { phase != .idle }
  private var active: Bool { phase == .upgrading || phase == .awaitingReboot }
  @Published private(set) var progress: Float = 0
  @Published private(set) var detail = "请选择耳机和对应型号的 .ufw 固件"
  @Published private(set) var canCancel = false
  @Published var pairReservation: String?
  @Published private(set) var nearby: [OTACandidate] = []
  @Published private(set) var toolScanning = false
  private var toolTimer: Timer?
  private var completed = false
  private let ble: BLEManager
  private let sdk: JL_OTAManager
  private var pairRun: OTAPairRun?
  private var waitingForPeer = false
  private let auth = JLHashHandler()
  private var central: CBCentralManager!
  private var peripheral: CBPeripheral?
  private var writeCharacteristic: CBCharacteristic?
  private var outgoing: [Data] = []
  private var writing = false
  private var authed = false
  private var subscribed = false
  private var reconnecting = false
  private var reconnectMAC: String?
  private var targetID: UUID?
  private var targetMAC = ""
  private var originMAC = ""
  private var preferLoaderUntil: TimeInterval = 0
  private var firmware = Data()
  private var watchdog: Timer?
  private var deadline: TimeInterval = 0
  private var scanAt: TimeInterval = 0
  func isUpdating(_ mac: String) -> Bool { busy && targetMAC == mac }
  init(ble: BLEManager, sdk: JL_OTAManager = .getOTAManager()) {
    self.ble = ble
    self.sdk = sdk
    super.init()
    JLLogManager.saveLog(asFile: false)
    JLLogManager.setLog(false, isMore: false, level: .COMPLETE)
    sdk.delegate = self; auth.delegate = self
  }
  func startToolScan() throws {
    guard !busy, pairReservation == nil else { throw V3Error.invalidState("已有升级任务正在进行") }
    guard !ble.store.isDemo else { return }
    stopToolScan(); nearby = []; toolScanning = true; ble.setOTAToolScanning(true)
    central = CBCentralManager(delegate:self,queue:.main)
    toolTimer = Timer.scheduledTimer(withTimeInterval:12,repeats:false) { [weak self] _ in Task { @MainActor in self?.stopToolScan() } }
  }
  func stopToolScan() {
    guard toolScanning else { return }
    toolTimer?.invalidate(); toolTimer = nil; toolScanning = false
    central?.stopScan(); ble.setOTAToolScanning(false)
  }
  // 官方只支持单例。独立初始化已被标为弃用，仅在离线验证过的版本开放并行升级入口。
  static var supportsParallelTrial: Bool {
    Bundle(for: JL_OTAManager.self).object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == "2.5.0"
  }
  static func independentManager() -> JL_OTAManager? {
    guard supportsParallelTrial else { return nil }
    let manager = JL_OTAManager()
    return manager === JL_OTAManager.getOTAManager() ? nil : manager
  }
  private func readFirmware(_ file: URL) throws -> Data {
    guard file.pathExtension.lowercased() == "ufw" else { throw V3Error.invalidState("请选择 .ufw 固件") }
    let bytes = try Data(contentsOf: file, options: .mappedIfSafe)
    guard !bytes.isEmpty, bytes.count <= 32 * 1024 * 1024 else { throw V3Error.invalidState("固件大小须为 1 B～32 MB") }
    return bytes
  }
  func start(device: SavedDevice, file: URL, pair: Bool = false, origin: String? = nil) throws {
    guard pair || pairReservation == nil else { throw V3Error.invalidState("正在升级整副耳机，请稍后再试") }
    guard !busy else { throw V3Error.invalidState("已有设备正在升级") }
    let bytes = try readFirmware(file)
    guard let uuid = UUID(uuidString: device.peripheralID) else { throw V3Error.invalidState("请先连接一次耳机，读取系统蓝牙身份") }
    stopToolScan()
    ble.suspendForOTA(device.mac)
    begin(bytes, id: uuid, mac: device.mac, origin: origin ?? device.mac)
  }

  /// 返回 false 仅表示未启动。开始后必须等两路退出 SDK 回调并清理，才能恢复普通连接。
  func upgradeTogether(mac: String, primary: UUID, peer: UUID, file: URL, recovering: Bool,
    peerManager: JL_OTAManager, report: @escaping (Float, String) -> Void) async throws -> Bool
  {
    guard !busy, pairReservation == mac else { throw V3Error.invalidState("已有设备正在升级") }
    guard let peerMAC = V3.peerMAC(mac),
      let run = OTAPairRun(mac: mac, primary: primary, peer: peer, recovering: recovering),
      peerManager !== sdk, Self.supportsParallelTrial else { return false }
    let bytes = try readFirmware(file)
    let other = FirmwareUpdater(ble: ble, sdk: peerManager)
    guard other.auth !== auth else { return false }
    stopToolScan()
    ble.suspendForOTA(mac)
    defer { ble.resumeAfterOTA(mac) }
    begin(bytes, id: primary, mac: mac, origin: mac, run: run)
    other.begin(bytes, id: peer, mac: mac, origin: peerMAC, run: run)
    let observer = Publishers.CombineLatest4($progress, other.$progress, $detail, other.$detail)
      .sink { a, b, first, second in
        report((a + b) / 2, "主耳 \(Int(a))%  \(first)\n副耳 \(Int(b))%  \(second)")
      }
    await withCheckedContinuation { continuation in
      run.onFinished = { continuation.resume() }
    }
    observer.cancel()
    let mainInterrupted = !completed && run.inLoader.contains(mac)
    let peerInterrupted = !other.completed && run.inLoader.contains(peerMAC)
    if mainInterrupted || peerInterrupted {
      let failed = mainInterrupted ? "主耳" : "副耳"
      let reason = mainInterrupted ? detail : other.detail
      throw CloudError(message: "\(failed)升级中断（\(reason)）。请将耳机靠近手机，发现升级模式后点「继续升级」")
    }
    return true
  }

  private func begin(_ bytes: Data, id: UUID, mac: String, origin: String, run: OTAPairRun? = nil) {
    completed = false; pairRun = run; waitingForPeer = false
    firmware = bytes; targetID = id; targetMAC = mac; originMAC = origin
    progress = 0; phase = .upgrading; canCancel = false; detail = "正在连接升级服务…"
    reconnecting = false; reconnectMAC = nil; preferLoaderUntil = 0; authed = false; subscribed = false
    sdk.resetOTAManager(); sdk.delegate = self; auth.delegate = self
    deadline = ProcessInfo.processInfo.systemUptime + 60
    watchdog = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
      Task { @MainActor in
        guard let self = self, self.active else { return }
        if ProcessInfo.processInfo.systemUptime > self.deadline {
          self.finish(self.phase == .awaitingReboot ? "等待耳机重启超时" : "升级连接或数据传输超时")
        } else if self.reconnecting, self.peripheral == nil, ProcessInfo.processInfo.systemUptime - self.scanAt > 3 {
          self.scan()
        }
      }
    }
    if !ble.store.isDemo { central = CBCentralManager(delegate: self, queue: .main) }
  }
  func upgrade(device: SavedDevice, file: URL, pair: Bool, origin: String? = nil, report: (Float,String) -> Void) async throws {
    try start(device:device,file:file,pair:pair,origin:origin)
    while busy {
      report(progress,detail)
      try await Task.sleep(nanoseconds:200_000_000)
    }
    report(progress,detail)
    guard completed else { throw V3Error.invalidState(detail) }
  }
  func cancel() {
    guard busy, canCancel, pairReservation == nil else { return }
    sdk.cmdOTACancelResult { [weak self] _, _, _ in Task { @MainActor in self?.finish("已取消升级") } }
  }
  private func finish(_ text: String, success: Bool = false) {
    guard active else { return }
    phase = .finishing; canCancel = false
    watchdog?.invalidate(); watchdog = nil
    // SDK 同步调用代理，回调返回后还会访问当前响应的 block。退出调用栈后才能重置。
    DispatchQueue.main.async { [self] in
      auth.stopAuthPair(); sdk.resetOTAManager()
      central?.stopScan()
      if let peripheral = peripheral { central?.cancelPeripheralConnection(peripheral) }
      peripheral = nil; outgoing = []; writeCharacteristic = nil; firmware = Data(); writing = false
      let run = pairRun
      pairRun = nil
      if run == nil { ble.resumeAfterOTA(targetMAC) }
      completed = success; detail = text
      if success { progress = 100 }
      phase = .idle
      run?.finish(originMAC)
    }
  }
  private func scan() {
    guard phase == .upgrading, central?.state == .poweredOn else { return }
    let now = ProcessInfo.processInfo.systemUptime
    if waitingForPeer, let run = pairRun {
      guard run.canScan(now: now) else { return }
      waitingForPeer = false
      deadline = now + 90
      detail = "正在回连升级模式…"
    }
    scanAt = now
    central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
  }
  private func connect(_ device: CBPeripheral) {
    guard phase == .upgrading, peripheral == nil else { return }
    peripheral = device; authed = false; subscribed = false; writeCharacteristic = nil; outgoing = []; writing = false
    central.stopScan(); device.delegate = self; central.connect(device, options: nil)
  }
  private func queue(_ data: Data) {
    guard active, let peripheral = peripheral, let c = writeCharacteristic else { return }
    let limit = min(512, peripheral.maximumWriteValueLength(for: c.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse))
    guard outgoing.count < 4096 else { finish("升级发送队列拥塞"); return }
    var offset = 0
    while offset < data.count { let end = min(data.count, offset + limit); outgoing.append(data.subdata(in: offset..<end)); offset = end }
    pump()
  }
  private func pump() {
    guard active, !writing, let peripheral = peripheral, let c = writeCharacteristic else { return }
    if c.properties.contains(.writeWithoutResponse) {
      while peripheral.canSendWriteWithoutResponse, !outgoing.isEmpty {
        peripheral.writeValue(outgoing.removeFirst(), for: c, type: .withoutResponse)
      }
    } else if !outgoing.isEmpty {
      writing = true; peripheral.writeValue(outgoing.removeFirst(), for: c, type: .withResponse)
    }
  }
}
extension FirmwareUpdater: @preconcurrency CBCentralManagerDelegate {
  func centralManagerDidUpdateState(_ central: CBCentralManager) {
    if toolScanning {
      if central.state == .poweredOn { central.scanForPeripherals(withServices:nil,options:[CBCentralManagerScanOptionAllowDuplicatesKey:true]) }
      else if central.state != .unknown && central.state != .resetting { detail = "蓝牙不可用，请开启蓝牙并允许权限"; stopToolScan() }
      return
    }
    guard active, self.central === central else { return }
    guard central.state == .poweredOn else {
      if central.state != .unknown && central.state != .resetting { finish("蓝牙不可用，请开启蓝牙并允许权限") }
      return
    }
    // Let the normal FF00 connection finish disconnecting before acquiring AE00.
    Task { [weak self, weak central] in
      try? await Task.sleep(nanoseconds:500_000_000)
      guard let self = self, let central = central, self.central === central, self.phase == .upgrading, self.peripheral == nil else { return }
      // 蓝牙重置后仍须按原地址匹配 loader，不能用缓存的普通连接绕过会合。
      if self.reconnecting { self.scan(); return }
      if let id = self.targetID, let p = central.retrievePeripherals(withIdentifiers:[id]).first { self.connect(p) }
      else { self.scan() }
    }
  }
  func centralManager(_ central: CBCentralManager, didDiscover device: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
    if toolScanning {
      guard let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? device.name, !name.isEmpty else { return }
      let service = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID:Data]
      let mac = service?[CBUUID(string:V3.service)].flatMap(V3.advertisement)?.mac
        ?? (advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data).flatMap(V3.loaderMAC)
      let item = OTACandidate(id:device.identifier.uuidString,name:name,rssi:RSSI.intValue,mac:mac)
      if let index = nearby.firstIndex(where: { $0.id == item.id }) {
        var latest = item
        latest.mac = mac ?? nearby[index].mac
        nearby[index] = latest
      } else { nearby.append(item) }
      return
    }
    guard self.central === central, phase == .upgrading, peripheral == nil, !waitingForPeer else { return }
    if reconnecting {
      let data = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data
      if let run = pairRun {
        if run.claim(device.identifier, old: data.flatMap(V3.loaderMAC), for: originMAC) { connect(device) }
        return
      }
      if let old = data.flatMap(V3.loaderMAC), V3.canonicalMAC(originMAC) != nil {
        if old == originMAC { connect(device) }
        return
      }
      // 共用原地址的另一只耳机可能先出现，优先等待带有旧 MAC 的 JLOTA 广播。
      if ProcessInfo.processInfo.systemUptime < preferLoaderUntil { return }
    }
    if let mac = reconnectMAC {
      if let data = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
        JLAdvParse.otaBleMacAddress(mac, isEqualToCBAdvDataManufacturerData: data) { connect(device) }
    } else if device.identifier == targetID { connect(device) }
  }
  func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
    guard phase == .upgrading, self.peripheral === peripheral else { central.cancelPeripheralConnection(peripheral); return }
    deadline = ProcessInfo.processInfo.systemUptime + 60
    peripheral.discoverServices([CBUUID(string: "AE00")])
  }
  func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
    guard phase == .upgrading, self.peripheral === peripheral else { return }
    self.peripheral = nil
    if reconnecting { scan() } else { finish(error?.userMessage ?? "无法连接耳机升级服务") }
  }
  func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
    guard active, self.peripheral === peripheral else { return }
    if phase == .awaitingReboot, !outgoing.isEmpty { finish("重启指令尚未发出，升级连接已断开") }
    self.peripheral = nil; writeCharacteristic = nil; authed = false; outgoing = []; writing = false
    // 耳机可能直接重启断连，SDK 会在这里同步回调 .reboot。
    sdk.noteEntityDisconnected()
    guard active else { return }
    if reconnecting { scan() }
    else {
      // RCSP may deliver the reconnect result just after CoreBluetooth's disconnect callback.
      DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self, weak central] in
        guard let self = self, self.central === central, self.active, self.peripheral == nil else { return }
        if self.reconnecting { self.scan() } else { self.finish("升级连接已断开，请重新连接耳机后重试") }
      }
    }
  }
}
extension FirmwareUpdater: @preconcurrency CBPeripheralDelegate {
  func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
    guard phase == .upgrading, self.peripheral === peripheral else { return }
    guard let service = peripheral.services?.first(where: { $0.uuid == CBUUID(string: "AE00") }), error == nil else { finish("设备没有 AE00 升级服务"); return }
    peripheral.discoverCharacteristics([CBUUID(string: "AE01"), CBUUID(string: "AE02")], for: service)
  }
  func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
    guard phase == .upgrading, self.peripheral === peripheral else { return }
    guard error == nil else { finish(error!.userMessage); return }
    writeCharacteristic = service.characteristics?.first { $0.uuid == CBUUID(string: "AE01") }
    guard let tx = writeCharacteristic, tx.properties.contains(.writeWithoutResponse) || tx.properties.contains(.write),
      let rx = service.characteristics?.first(where: { $0.uuid == CBUUID(string: "AE02") }), rx.properties.contains(.notify) else {
      finish("设备升级特征不完整"); return
    }
    peripheral.setNotifyValue(true, for: rx)
  }
  func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
    guard phase == .upgrading, self.peripheral === peripheral else { return }
    guard !subscribed, error == nil, characteristic.isNotifying else {
      if let error = error { finish(error.userMessage) }; return
    }
    subscribed = true
    sdk.mBLE_UUID = peripheral.identifier.uuidString; sdk.mBLE_NAME = peripheral.name ?? ""
    sdk.noteEntityConnected(); detail = "正在认证耳机…"
    auth.hashResetPair()
    auth.bluetoothPairingKey(nil) { [weak self] ok in
      Task { @MainActor in
        guard let self = self, self.phase == .upgrading, self.peripheral === peripheral else { return }
        if ok { self.authed = true; self.detail = "正在读取升级信息…"; self.sdk.cmdTargetFeature() }
        else { self.finish("耳机升级认证失败") }
      }
    }
  }
  func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
    guard active, self.peripheral === peripheral, error == nil, characteristic.uuid == CBUUID(string: "AE02"), let data = characteristic.value else { return }
    if phase == .upgrading { deadline = ProcessInfo.processInfo.systemUptime + 60 }
    if authed { sdk.cmdOtaDataReceive(data) } else { auth.inputPairData(data) }
  }
  func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) { pump() }
  func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
    guard active, self.peripheral === peripheral else { return }
    writing = false
    if let error = error { finish(error.userMessage) } else { pump() }
  }
}
extension FirmwareUpdater: @preconcurrency JLHashHandlerDelegate, @preconcurrency JL_OTAManagerDelegate {
  func hash(onPairOutputData data: Data) { queue(data) }
  func otaDataSend(_ data: Data) { queue(data) }
  func otaFeatureResult(_ manager: JL_OTAManager) {
    guard phase == .upgrading, manager === sdk else { return }
    reconnecting = false; canCancel = pairRun == nil && manager.otaPartition == .double
    detail = "正在开始固件升级…"
    sdk.cmdOTAData(firmware)
  }
  func otaCancel() { finish("已取消升级") }
  func otaUpgradeResult(_ result: JL_OTAResult, progress: Float) {
    guard active else { return }
    if phase == .upgrading { deadline = ProcessInfo.processInfo.systemUptime + 90 }
    switch result {
    case .success:
      // JL_OTALib 2.5.0 先报告校验成功，再通过 otaDataSend 发送重启指令。
      phase = .awaitingReboot; canCancel = false; self.progress = 99
      detail = "固件校验成功，等待耳机重启…"
    case .upgrading:
      // JL_OTALib 2.5.0 返回 0～1 的比例，两个升级页使用百分数。
      self.progress = max(self.progress, min(99, max(0, progress * 100)))
      detail = "正在传输升级数据…"
    case .preparing, .prepared: detail = "正在准备升级…"
    case .reboot:
      if phase == .awaitingReboot { finish("升级成功，耳机正在重新启动", success: true) }
      else { detail = "耳机正在重启…"; canCancel = false }
    case .reconnect, .reconnectUpdateSource, .reconnectWithMacAddr:
      phase = .upgrading
      reconnecting = true; canCancel = false; detail = "耳机正在进入升级模式，等待重新连接…"
      if let run = pairRun {
        let now = ProcessInfo.processInfo.systemUptime
        run.enteringLoader(originMAC, now: now)
        waitingForPeer = true
        if !run.canScan(now: now) { detail = "等待另一只耳机进入升级模式…" }
      }
      reconnectMAC = result == .reconnectWithMacAddr ? sdk.bleAddr : nil
      if let origin = V3.canonicalMAC(originMAC), reconnectMAC.flatMap(V3.canonicalMAC) ?? origin == origin {
        preferLoaderUntil = ProcessInfo.processInfo.systemUptime + 20
      } else { preferLoaderUntil = 0 }
      if let id = UUID(uuidString: sdk.mBLE_UUID) { targetID = id }
      if let peripheral = peripheral { central.cancelPeripheralConnection(peripheral) } else { scan() }
    case .cancel: finish("已取消升级")
    case .failCmdTimeout where phase == .awaitingReboot: finish("等待耳机重启超时")
    default:
      let messages: [UInt16: String] = [6: "耳机电量不足", 0xF3: "固件密钥不匹配", 0xF4: "固件文件无效",
        0xF5: "固件与耳机型号不匹配", 0xF9: "设备已是相同版本", 0xFA: "请连接双耳后重试", 0xFB: "请将耳机放回充电仓"]
      finish(messages[result.rawValue] ?? String(format: "升级失败（0x%02X）", result.rawValue))
    }
  }
}

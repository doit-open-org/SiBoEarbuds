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
}

/// Dedicated AE00/AE01/AE02 link. RCSP and authentication belong to Jieli's official SDK.
@MainActor final class FirmwareUpdater: NSObject, ObservableObject {
  @Published private(set) var busy = false
  @Published private(set) var progress: Float = 0
  @Published private(set) var detail = "请选择耳机和对应型号的 .ufw 固件"
  @Published private(set) var canCancel = false
  @Published var pairReservation: String?
  @Published private(set) var nearby: [OTACandidate] = []
  @Published private(set) var toolScanning = false
  private var toolTimer: Timer?
  private var completed = false
  private let ble: BLEManager
  private let sdk = JL_OTAManager.getOTAManager()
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
  private var firmware = Data()
  private var watchdog: Timer?
  private var deadline: TimeInterval = 0
  private var scanAt: TimeInterval = 0
  func isUpdating(_ mac: String) -> Bool { busy && targetMAC == mac }
  init(ble: BLEManager) {
    self.ble = ble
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
  func start(device: SavedDevice, file: URL, pair: Bool = false) throws {
    guard pair || pairReservation == nil else { throw V3Error.invalidState("正在升级整副耳机，请稍后再试") }
    stopToolScan(); completed = false;
    guard !busy else { throw V3Error.invalidState("已有设备正在升级") }
    guard file.pathExtension.lowercased() == "ufw" else { throw V3Error.invalidState("请选择 .ufw 固件") }
    let bytes = try Data(contentsOf: file, options: .mappedIfSafe)
    guard !bytes.isEmpty, bytes.count <= 32 * 1024 * 1024 else { throw V3Error.invalidState("固件大小须为 1 B～32 MB") }
    guard let uuid = UUID(uuidString: device.peripheralID) else { throw V3Error.invalidState("请先连接一次耳机，读取系统蓝牙身份") }
    firmware = bytes; targetID = uuid; targetMAC = device.mac
    progress = 0; busy = true; canCancel = false; detail = "正在连接升级服务…"
    reconnecting = false; reconnectMAC = nil; authed = false; subscribed = false
    ble.suspendForOTA(device.mac)
    sdk.resetOTAManager(); sdk.delegate = self; auth.delegate = self
    deadline = ProcessInfo.processInfo.systemUptime + 60
    watchdog = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
      Task { @MainActor in
        guard let self = self, self.busy else { return }
        if ProcessInfo.processInfo.systemUptime > self.deadline { self.finish("升级连接或数据传输超时") }
        else if self.reconnecting, self.peripheral == nil, ProcessInfo.processInfo.systemUptime - self.scanAt > 3 {
          self.scan()
        }
      }
    }
    central = CBCentralManager(delegate: self, queue: .main)
  }
  func upgrade(device: SavedDevice, file: URL, pair: Bool, report: (Float,String) -> Void) async throws {
    try start(device:device,file:file,pair:pair)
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
  private func finish(_ text: String) {
    guard busy else { return }
    busy = false; canCancel = false; detail = text
    watchdog?.invalidate(); watchdog = nil
    auth.stopAuthPair(); sdk.resetOTAManager()
    central?.stopScan()
    if let peripheral = peripheral { central?.cancelPeripheralConnection(peripheral) }
    peripheral = nil; outgoing = []; writeCharacteristic = nil; firmware = Data(); writing = false
    ble.resumeAfterOTA(targetMAC)
  }
  private func scan() {
    guard busy, central.state == .poweredOn else { return }
    scanAt = ProcessInfo.processInfo.systemUptime
    central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
  }
  private func connect(_ device: CBPeripheral) {
    guard busy, peripheral == nil else { return }
    peripheral = device; authed = false; subscribed = false; writeCharacteristic = nil; outgoing = []; writing = false
    central.stopScan(); device.delegate = self; central.connect(device, options: nil)
  }
  private func queue(_ data: Data) {
    guard busy, let peripheral = peripheral, let c = writeCharacteristic else { return }
    let limit = min(512, peripheral.maximumWriteValueLength(for: c.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse))
    guard outgoing.count < 4096 else { finish("升级发送队列拥塞"); return }
    var offset = 0
    while offset < data.count { let end = min(data.count, offset + limit); outgoing.append(data.subdata(in: offset..<end)); offset = end }
    pump()
  }
  private func pump() {
    guard busy, !writing, let peripheral = peripheral, let c = writeCharacteristic else { return }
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
    guard busy else { return }
    guard central.state == .poweredOn else {
      if central.state != .unknown && central.state != .resetting { finish("蓝牙不可用，请开启蓝牙并允许权限") }
      return
    }
    // Let the normal FF00 connection finish disconnecting before acquiring AE00.
    Task { [weak self, weak central] in
      try? await Task.sleep(nanoseconds:500_000_000)
      guard let self = self, let central = central, self.central === central, self.busy, self.peripheral == nil else { return }
      if let id = self.targetID, let p = central.retrievePeripherals(withIdentifiers:[id]).first { self.connect(p) }
      else { self.scan() }
    }
  }
  func centralManager(_ central: CBCentralManager, didDiscover device: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
    if toolScanning {
      guard let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? device.name, !name.isEmpty else { return }
      let item = OTACandidate(id:device.identifier.uuidString,name:name,rssi:RSSI.intValue)
      if let index = nearby.firstIndex(where: { $0.id == item.id }) { nearby[index] = item } else { nearby.append(item) }
      return
    }
    guard busy, peripheral == nil else { return }
    if let mac = reconnectMAC {
      if let data = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
        JLAdvParse.otaBleMacAddress(mac, isEqualToCBAdvDataManufacturerData: data) { connect(device) }
    } else if device.identifier == targetID { connect(device) }
  }
  func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
    guard busy, self.peripheral === peripheral else { central.cancelPeripheralConnection(peripheral); return }
    deadline = ProcessInfo.processInfo.systemUptime + 60
    peripheral.discoverServices([CBUUID(string: "AE00")])
  }
  func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
    guard busy, self.peripheral === peripheral else { return }
    self.peripheral = nil
    if reconnecting { scan() } else { finish(error?.userMessage ?? "无法连接耳机升级服务") }
  }
  func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
    guard busy, self.peripheral === peripheral else { return }
    self.peripheral = nil; writeCharacteristic = nil; authed = false; outgoing = []; writing = false
    sdk.noteEntityDisconnected()
    if reconnecting { scan() }
    else {
      // RCSP may deliver the reconnect result just after CoreBluetooth's disconnect callback.
      DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
        guard let self = self, self.busy, self.peripheral == nil else { return }
        if self.reconnecting { self.scan() } else { self.finish("升级连接已断开，请重新连接耳机后重试") }
      }
    }
  }
}
extension FirmwareUpdater: @preconcurrency CBPeripheralDelegate {
  func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
    guard busy, self.peripheral === peripheral else { return }
    guard let service = peripheral.services?.first(where: { $0.uuid == CBUUID(string: "AE00") }), error == nil else { finish("设备没有 AE00 升级服务"); return }
    peripheral.discoverCharacteristics([CBUUID(string: "AE01"), CBUUID(string: "AE02")], for: service)
  }
  func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
    guard busy, self.peripheral === peripheral else { return }
    guard error == nil else { finish(error!.userMessage); return }
    writeCharacteristic = service.characteristics?.first { $0.uuid == CBUUID(string: "AE01") }
    guard let tx = writeCharacteristic, tx.properties.contains(.writeWithoutResponse) || tx.properties.contains(.write),
      let rx = service.characteristics?.first(where: { $0.uuid == CBUUID(string: "AE02") }), rx.properties.contains(.notify) else {
      finish("设备升级特征不完整"); return
    }
    peripheral.setNotifyValue(true, for: rx)
  }
  func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
    guard busy, self.peripheral === peripheral else { return }
    guard busy, !subscribed, error == nil, characteristic.isNotifying else {
      if let error = error { finish(error.userMessage) }; return
    }
    subscribed = true
    sdk.mBLE_UUID = peripheral.identifier.uuidString; sdk.mBLE_NAME = peripheral.name ?? ""
    sdk.noteEntityConnected(); detail = "正在认证耳机…"
    auth.hashResetPair()
    auth.bluetoothPairingKey(nil) { [weak self] ok in
      Task { @MainActor in
        guard let self = self, self.busy, self.peripheral === peripheral else { return }
        if ok { self.authed = true; self.detail = "正在读取升级信息…"; self.sdk.cmdTargetFeature() }
        else { self.finish("耳机升级认证失败") }
      }
    }
  }
  func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
    guard busy, self.peripheral === peripheral, error == nil, characteristic.uuid == CBUUID(string: "AE02"), let data = characteristic.value else { return }
    deadline = ProcessInfo.processInfo.systemUptime + 60
    if authed { sdk.cmdOtaDataReceive(data) } else { auth.inputPairData(data) }
  }
  func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) { pump() }
  func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
    writing = false
    if let error = error { finish(error.userMessage) } else { pump() }
  }
}
extension FirmwareUpdater: @preconcurrency JLHashHandlerDelegate, @preconcurrency JL_OTAManagerDelegate {
  func hash(onPairOutputData data: Data) { queue(data) }
  func otaDataSend(_ data: Data) { queue(data) }
  func otaFeatureResult(_ manager: JL_OTAManager) {
    guard busy else { return }
    reconnecting = false; canCancel = manager.otaPartition == .double
    detail = "正在开始固件升级…"
    sdk.cmdOTAData(firmware)
  }
  func otaCancel() { finish("已取消升级") }
  func otaUpgradeResult(_ result: JL_OTAResult, progress: Float) {
    guard busy else { return }
    deadline = ProcessInfo.processInfo.systemUptime + 90
    switch result {
    case .success: completed = true; self.progress = 100; finish("升级成功，耳机正在重新启动")
    case .upgrading: self.progress = max(self.progress, min(99, max(0, progress))); detail = "正在传输升级数据…"
    case .preparing, .prepared: detail = "正在准备升级…"
    case .reboot: detail = "耳机正在重启…"; canCancel = false
    case .reconnect, .reconnectUpdateSource, .reconnectWithMacAddr:
      reconnecting = true; canCancel = false; detail = "耳机正在进入升级模式，等待重新连接…"
      reconnectMAC = result == .reconnectWithMacAddr ? sdk.bleAddr : nil
      if let id = UUID(uuidString: sdk.mBLE_UUID) { targetID = id }
      if let peripheral = peripheral { central.cancelPeripheralConnection(peripheral) } else { scan() }
    case .cancel: finish("已取消升级")
    default:
      let messages: [UInt16: String] = [6: "耳机电量不足", 0xF3: "固件密钥不匹配", 0xF4: "固件文件无效",
        0xF5: "固件与耳机型号不匹配", 0xF9: "设备已是相同版本", 0xFA: "请连接双耳后重试", 0xFB: "请将耳机放回充电仓"]
      finish(messages[result.rawValue] ?? String(format: "升级失败（0x%02X）", result.rawValue))
    }
  }
}

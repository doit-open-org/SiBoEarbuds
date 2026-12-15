import CoreBluetooth
import Foundation
import Security
import OSLog

@MainActor final class BLEManager: NSObject, ObservableObject {
  @Published var nearby: [NearbyDevice] = []
  @Published var status = "正在初始化蓝牙"
  @Published var scanning = false
  let store: DeviceRepository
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
  var onReady: ((String) -> Void)?
  var onClosed: ((String) -> Void)?
  init(store: DeviceRepository) {
    self.store = store
    super.init()
    central = CBCentralManager(delegate: self, queue: .main,
      options: [CBCentralManagerOptionRestoreIdentifierKey: "com.sibo.earbuds.central"])
    reconnectTimer = Timer.scheduledTimer(withTimeInterval: 6, repeats: true) { [weak self] _ in
      Task { @MainActor in self?.autoScan() }
    }
  }
  func startScan() {
    guard !accountDeletionInProgress else { return }
    guard suspended.isEmpty, !otaToolScanning else { status = "设备正在升级或扫描升级设备"; return }
    manualScan = true
    nearby = []
    if store.isDemo, ProcessInfo.processInfo.arguments.contains("--ui-nearby") {
      nearby = [NearbyDevice(advertisement: Advertisement(version: 0x30, pid: "EARP02",
        mac: "11:22:33:44:55:66", status: 0, battery: 84), peripheralID: UUID(), name: "演示耳机", rssi: -45)]
    }
    scan()
  }
  private func scan() {
    guard !store.isDemo else {
      status = "演示模式不连接真实设备"
      return
    }
    guard central.state == .poweredOn else {
      status = central.state == .unauthorized ? "请在系统设置中允许蓝牙权限" : "请开启蓝牙"
      return
    }
    scanning = true
    status = "正在搜索附近设备…"
    central.scanForPeripherals(
      withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    scanTimer?.invalidate()
    scanTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: false) { [weak self] _ in
      Task { @MainActor in self?.stopScan() }
    }
  }
  func stopScan() {
    central.stopScan()
    scanning = false
    manualScan = false
    status = "扫描结束"
  }
  private func autoScan() {
    guard !accountDeletionInProgress, !store.isDemo, visible, !scanning, !otaToolScanning, suspended.isEmpty,
      store.devices.contains(where: { !suspended.contains($0.mac) && !(store.snapshot($0.mac).online) && links[$0.mac] == nil })
    else { return }
    scan()
  }
  func setForeground(_ active: Bool) {
    visible = active
    if active {
      autoScan()
      for link in links.values { link.refreshSoon() }
    } else {
      stopScan()
    }
  }
  func setOTAToolScanning(_ value: Bool) { otaToolScanning = value; if value { stopScan() } else { autoScan() } }
  func setAccountDeletionInProgress(_ value: Bool) {
    accountDeletionInProgress = value
    if value { stopScan() } else { autoScan() }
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
    central.stopScan()
    scanning = false
    scanTimer?.invalidate()
    let link = DeviceLink(
      manager: self, peripheral: peripheral, advertisement: item.advertisement, pair: pair)
    links[item.id] = link
    store.updateSnapshot(item.id) {
      $0.resetConnection(status: "正在连接", clearReportedState: true)
    }
    central.connect(peripheral, options: nil)
  }
  func disconnect(_ mac: String) {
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
    store.remove(mac)
  }
  func suspendForOTA(_ mac: String) { suspended.insert(mac); disconnect(mac); stopScan() }
  func resumeAfterOTA(_ mac: String) { suspended.remove(mac); autoScan() }
  func cancel(_ link: DeviceLink, error: Error) {
    guard links[link.mac] === link else { return }
    central.cancelPeripheralConnection(link.peripheral)
    links.removeValue(forKey: link.mac)
    link.close(error)
    onClosed?(link.mac)
    store.updateSnapshot(link.mac) {
      $0.resetConnection(status: "连接失败", error: error.userMessage)
    }
    status = error.userMessage
  }
  func ready(_ link: DeviceLink) {
    guard links[link.mac] === link else { return }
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
extension BLEManager: @preconcurrency CBCentralManagerDelegate {
  func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
    for peripheral in dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? [] {
      peripherals[peripheral.identifier] = peripheral
      // Authenticate again before accepting any restored peripheral's data.
      if peripheral.state != .disconnected { central.cancelPeripheralConnection(peripheral) }
    }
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
      let message = central.state == .unauthorized ? "蓝牙权限未开启，请在系统设置中允许蓝牙访问" : "蓝牙不可用，请开启蓝牙后重新连接"
      for link in Array(links.values) { cancel(link, error: V3Error.invalidState(message)) }
    }
  }
  func centralManager(
    _ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
    advertisementData: [String: Any], rssi RSSI: NSNumber
  ) {
    guard let svc = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data],
      let raw = svc.first(where: { $0.key == CBUUID(string: V3.service) })?.value,
      let ad = V3.advertisement(raw), ad.compatible
    else { return }
    guard ProductCatalog.shared.products[ad.pid] != nil || store.device(ad.mac) != nil else {
      return
    }
    peripherals[peripheral.identifier] = peripheral
    let name =
      advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name ?? "智能设备"
    let item = NearbyDevice(
      advertisement: ad, peripheralID: peripheral.identifier, name: name, rssi: RSSI.intValue)
    if let i = nearby.firstIndex(where: { $0.id == item.id }) {
      nearby[i] = item
    } else {
      nearby.append(item)
    }
    if !manualScan, !suspended.contains(ad.mac), store.device(ad.mac) != nil, links[ad.mac] == nil { connect(item, pair: false) }
  }
  func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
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
    }
  }
  func centralManager(
    _ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?
  ) {
    if let link = links.values.first(where: { $0.peripheral.identifier == peripheral.identifier }) {
      cancel(link, error: error ?? V3Error.disconnected)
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
  private var subscribed: Set<String> = []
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
      self.manager.store.apply(self.mac, values: values)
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
    guard !closed else { return }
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
    peripheral.setNotifyValue(true, for: rx)
    peripheral.setNotifyValue(true, for: drx)
  }
  func peripheral(
    _ peripheral: CBPeripheral, didUpdateNotificationStateFor c: CBCharacteristic, error: Error?
  ) {
    guard !closed else { return }
    guard error == nil, c.isNotifying else {
      manager.cancel(self, error: error ?? V3Error.invalidState("通知订阅失败"))
      return
    }
    if c.uuid == CBUUID(string: V3.controlRX) { subscribed.insert(V3.controlRX) }
    if c.uuid == CBUUID(string: V3.dataRX) { subscribed.insert(V3.dataRX) }
    if subscribed.contains(V3.controlRX) && subscribed.contains(V3.dataRX) {
      subscribed.removeAll()
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.handshake() }
    }
  }
  func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor c: CBCharacteristic, error: Error?)
  {
    guard !closed, error == nil, let data = c.value else { return }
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
        stateSync.reported(units)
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
    guard let values = try? V3.parseDP(data), [64,65,66,67,68].contains(where: { values[UInt8($0)] != nil }) else { return }
    let fields = [64,65,66,67,68].map { id in
      "DP\(id)=\(values[UInt8(id)]?.number.map(String.init) ?? "未包含")"
    }.joined(separator: " ")
    Self.statusLog.debug("\(source, privacy: .public) \(self.mac, privacy: .public) \(fields, privacy: .public)")
  }
  func markReady() {
    ready = true
    connectTimer?.invalidate()
    connectTimer = nil
  }
  func close(_ error: Error) {
    guard !closed else { return }
    closed = true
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
        if let data = value(5), let size = V3.read16(data), size >= 3 {
          rx.maxSize = min(1024, Int(size))
        }
        let info = try await request(.deviceInfo)
        let detail = try V3.parseTLV(info)
        func field(_ tag: UInt8) -> Data? { detail.first { $0.0 == tag }?.1 }
        guard let pidData = field(1), String(data: pidData, encoding: .ascii) == advertisement.pid,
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
        if let key = manager.store.key(mac) {
          do { _ = try await request(.auth, V3.tlv(1, key)) } catch V3Error.device(5) {
            let tag = try randomTag()
            let bind = try await request(.bind, V3.tlv(1, tag))
            let newKey = try keyFromBind(bind)
            try manager.store.setKey(newKey, for: mac)
            record.userTag = tag.hex
            record.pendingBind = true
          } catch V3Error.device(4) {
            _ = SecureStore.set("dead-bind-" + mac, key)
            manager.store.remove(mac)
            throw V3Error.invalidState("耳机密钥不匹配，可能已被其他手机重新绑定")
          }
        } else {
          guard pair, !isBound else { throw V3Error.invalidState("设备已绑定且本机没有密钥，请在原账号恢复或先在设备端解绑") }
          let tag = try randomTag()
          let bind = try await request(.bind, V3.tlv(1, tag))
          let key = try keyFromBind(bind)
          try manager.store.setKey(key, for: mac)
          record.userTag = tag.hex
          record.pendingBind = true
        }
        manager.store.upsert(record)
        let now = UInt32(clamping: Int(Date().timeIntervalSince1970))
        let tz = Int16(clamping: -TimeZone.current.secondsFromGMT() / 60)
        _ = try? await request(
          .timeSync, V3.tlv(1, V3.u32(now)) + V3.tlv(2, V3.u16(UInt16(bitPattern: tz))))
        try await refresh()
        manager.ready(self)
        stateSync.connected()
        startPolling()
      } catch { manager.cancel(self, error: error) }
    }
  }
  private func startPolling() {
    poll?.invalidate()
    poll = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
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
  func refresh() async throws {
    try await stateSync.refresh()
  }
  func refreshSoon() {
    guard !closed, ready, manager.foreground else { return }
    Task { try? await refresh() }
  }
  func setDP(_ payload: Data) async throws {
    _ = try await request(.dpSet, payload)
    try await refresh()
  }
  func unbind() async throws { _ = try await request(.unbind) }
  func factoryReset() async throws { _ = try await request(.factoryReset, V3.tlv(1, Data([2]))) }
}

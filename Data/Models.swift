import Combine
import Foundation
import Security

struct SavedDevice: Codable, Identifiable, Equatable {
  var mac: String
  var pid: String
  var knownDps: Set<UInt8>?
  var nickname = ""
  var skin = ""
  var peripheralID = ""
  var serial = ""
  var firmware = ""
  var hardware = ""
  var userTag = ""
  var pendingBind = true
  var pendingMeta = false
  var aiDeviceID = ""
  var jdUser: String? = nil
  var syncedUserID: String? = nil
  var metaSynced: Bool? = false
  var id: String { mac }
  var displayName: String { nickname.isEmpty ? (pid == "EARP03" ? "智能耳机 Lite" : pid == "EARP02" ? "智能耳机 Pro" : "智能耳机") : nickname }
  var actualSkin: String { pid == "EARP02" ? "black" : (skin == "black" ? "black" : "white") }
  func image(_ part: String) -> String { "\(pid == "EARP03" ? "earp01" : pid.lowercased())-\(part)-\(actualSkin)" }
}
struct NearbyDevice: Identifiable {
  let advertisement: Advertisement
  let peripheralID: UUID
  let name: String
  var rssi: Int
  var id: String { advertisement.mac }
}
enum EarBattery: Equatable {
  case unknown
  case offline
  case level(Int)

  init(_ value: DPValue?) {
    switch value {
    case .int(-1): self = .offline
    case .int(let percent) where (0...100).contains(percent): self = .level(Int(percent))
    default: self = .unknown
    }
  }
  var percent: Int? { if case .level(let value) = self { return value }; return nil }
  var text: String {
    switch self {
    // Keep the protocol distinction internally; the product uses the same neutral copy
    // whenever it cannot show a current battery percentage.
    case .unknown, .offline: return "待上报"
    case .level(let value): return "\(value)%"
    }
  }
}
struct DeviceSnapshot {
  var recordingSince: [UInt8: TimeInterval] = [:]
  var status = "未连接"
  var online = false
  var values: [UInt8: DPValue] = [:]
  var capability: UInt32 = 0
  var protocolVersion: UInt16 = 0
  var linkLimit = 20
  var error: String?
  func earBattery(_ id: UInt8) -> EarBattery { EarBattery(values[id]) }
  func displayBattery(_ id: UInt8) -> EarBattery { online ? earBattery(id) : .unknown }
  func reportedBattery(_ id: UInt8) -> Int? { earBattery(id).percent }
  func flag(_ id: UInt8) -> Bool? {
    guard let value = values[id]?.number, value == 0 || value == 1 else { return nil }
    return value == 1
  }
  func indicatorActive(_ id: UInt8) -> Bool { online && flag(id) == true }
  func connectionLabel(_ id: UInt8) -> String {
    let labels: (yes: String, no: String, pending: String, disconnected: String)
    switch id {
    case 66: labels = ("双耳已连接", "双耳未连接", "双耳待确认", "双耳未连接")
    case 67: labels = ("手机已连接", "手机未连接", "手机待确认", "手机未连接")
    case 68: labels = ("已联网", "未联网", "网络待确认", "网络未连接")
    default: return "待确认"
    }
    guard online else { return labels.disconnected }
    guard let value = flag(id) else { return labels.pending }
    return value ? labels.yes : labels.no
  }
  mutating func resetConnection(status: String, error: String? = nil, clearReportedState: Bool = false) {
    recordingSince.removeAll()
    self.status = status; self.error = error; online = false
    // BLE loss does not assert TWS, BR/EDR or PAN loss. Retain their last reported values,
    // with inactive indicators, until a new connection begins collecting fresh data.
    let ids: [UInt8] = clearReportedState ? [1,2,5,64,65,66,67,68,70,71,72,74,80,81,82,83,84,85,86,87,88,90,91,92,93,95,96,97,98,102] : [5,70,71,72,74,80,91,92,93,95,96]
    for id in ids { values.removeValue(forKey: id) }
  }
}

final class SecureStore {
  static func get(_ key: String) -> Data? {
    let q: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Bundle.main.bundleIdentifier ?? "org.example.SiBoEarbuds",
      kSecAttrAccount as String: key, kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var value: CFTypeRef?
    guard SecItemCopyMatching(q as CFDictionary, &value) == errSecSuccess else { return nil }
    return value as? Data
  }
  @discardableResult static func set(_ key: String, _ data: Data, background: Bool = false) -> Bool {
    let q: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Bundle.main.bundleIdentifier ?? "org.example.SiBoEarbuds",
      kSecAttrAccount as String: key,
    ]
    let attr: [String: Any] = [
      kSecValueData as String: data,
      kSecAttrAccessible as String: background ? kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly : kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
    ]
    let result = SecItemUpdate(q as CFDictionary, attr as CFDictionary)
    if result == errSecItemNotFound {
      return SecItemAdd(q.merging(attr) { _, new in new } as CFDictionary, nil) == errSecSuccess
    }
    return result == errSecSuccess
  }
  static func setBindingAccess(_ mac: String, background: Bool) -> Bool {
    let q: [String:Any] = [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Bundle.main.bundleIdentifier ?? "org.example.SiBoEarbuds",
      kSecAttrAccount as String: "bind-" + mac,
    ]
    let protection = background ? kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly : kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    let result = SecItemUpdate(q as CFDictionary, [kSecAttrAccessible as String:protection] as CFDictionary)
    return result == errSecSuccess || result == errSecItemNotFound
  }
  static func remove(_ key: String) {
    let q: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Bundle.main.bundleIdentifier ?? "org.example.SiBoEarbuds",
      kSecAttrAccount as String: key,
    ]
    SecItemDelete(q as CFDictionary)
  }
}
@MainActor final class DeviceRepository: ObservableObject {
  let isDemo: Bool
  @Published private(set) var backgroundConnection = true
  // 仅耳机鉴权密钥需在锁屏后可读。登录凭证始终保持原有的解锁保护。
  func configureBackground(_ enabled: Bool) {
    backgroundConnection = enabled
    guard !isDemo else { return }
    UserDefaults.standard.set(enabled, forKey:"ble-background")
    updateBindingAccess()
  }
  func updateBindingAccess() {
    guard !isDemo, UserDefaults.standard.object(forKey:"ble-key-access") as? Bool != backgroundConnection else { return }
    // 首次启动可能由锁屏蓝牙恢复触发。仅修改保护级别，未能访问时留到下一次解锁。
    for d in devices {
      guard SecureStore.setBindingAccess(d.mac,background:backgroundConnection) else {
        UserDefaults.standard.removeObject(forKey:"ble-key-access")
        notice = "部分耳机密钥保护设置未更新，解锁后回到 App 将再次尝试"
        return
      }
    }
    UserDefaults.standard.set(backgroundConnection,forKey:"ble-key-access")
  }
  @Published private var selectedMAC: String?
  var activeDevice: SavedDevice? { selectedMAC.flatMap(device) ?? devices.first }
  func select(_ mac: String) {
    guard device(mac) != nil else { return }
    selectedMAC = mac
    if !isDemo { UserDefaults.standard.set(mac, forKey: "active-device-v3") }
  }
  @Published var devices: [SavedDevice] = []
  @Published var snapshots: [String: DeviceSnapshot] = [:]
  @Published var notice = ""
  @Published var deviceRemovalNotice: String?
  init(demo: Bool? = nil) {
    isDemo = demo ?? (ProcessInfo.processInfo.arguments.contains("--ui-demo") || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil)
    if isDemo {
      let mac = "11:22:33:44:55:66"
      var record = SavedDevice(mac: mac, pid: "EARP02")
      record.nickname = "智能耳机 Pro（演示）"
      record.firmware = "DEMO"
      record.hardware = "DEMO"
      devices = [record]
      var snap = DeviceSnapshot()
      snap.status = "演示数据 · 已连接"
      snap.online = true
      snap.capability = 1 << 11
      snap.protocolVersion = 0x0302
      snap.values = [
        1: .int(84), 2: .bool(false), 13: .int(300), 64: .int(84), 65: .int(76),
        66: .enumeration(1), 67: .enumeration(1), 68: .enumeration(1),
        69: .int(Int32(bitPattern: 0x1C0A_0002)), 70: .enumeration(2), 71: .bool(true),
        72: .bool(false), 73: .bool(false), 74: .enumeration(0), 76: .enumeration(1), 77: .enumeration(6),
        78: .enumeration(3), 79: .enumeration(1), 80: .enumeration(2),
      ]
      snapshots[mac] = snap
      if ProcessInfo.processInfo.arguments.contains("--ui-modern-firmware") {
        snapshots[mac]?.values.merge([81:.enumeration(0),82:.bool(true),83:.bool(true),84:.enumeration(0),85:.enumeration(3),86:.enumeration(0),87:.int(0x010000),88:.int(-2),
          90:.bool(true),92:.bool(false),94:.enumeration(0),95:.enumeration(1),96:.enumeration(2),
          97:.raw(EarbudEQ().encoded),98:.bool(true),99:.enumeration(0),100:.bool(false),101:.bool(false),102:.bool(false)],uniquingKeysWith: { _,new in new })
      }
      devices[0].knownDps = snapshots[mac].map { Set($0.values.keys) }
      if ProcessInfo.processInfo.arguments.contains("--ui-battery-missing-left") {
        snapshots[mac]?.values.removeValue(forKey: 64); snapshots[mac]?.values[65] = .int(91)
      }
      if ProcessInfo.processInfo.arguments.contains("--ui-battery-offline-left") {
        snapshots[mac]?.values[64] = .int(-1); snapshots[mac]?.values[65] = .int(91)
      }
      notice = "演示模式：界面与数据为本机模拟，不连接耳机或服务器。"
      if ProcessInfo.processInfo.arguments.contains("--ui-two-devices") {
        var other = SavedDevice(mac: "22:33:44:55:66:77", pid: "EARP01")
        other.nickname = "智能耳机（演示）"
        devices.append(other); snapshots[other.mac] = snap
      }
      if ProcessInfo.processInfo.arguments.contains("--ui-offline") {
        for id in snapshots.keys {
          snapshots[id]?.online = false; snapshots[id]?.status = "演示数据 · 未连接"
        }
      }
      if ProcessInfo.processInfo.arguments.contains("--ui-connection-timeout") {
        snapshots[mac]?.values[73] = .bool(true)
        let error = NSError(domain: "CBErrorDomain", code: 6,
          userInfo: [NSLocalizedDescriptionKey: "The connection has timed out unexpectedly."])
        snapshots[mac]?.resetConnection(status: "连接失败", error: error.userMessage)
      }
      if ProcessInfo.processInfo.arguments.contains("--ui-empty") { devices = []; snapshots = [:] }
      return
    }
    backgroundConnection = UserDefaults.standard.object(forKey:"ble-background") as? Bool ?? true
    selectedMAC = UserDefaults.standard.string(forKey: "active-device-v3")
    if let data = UserDefaults.standard.data(forKey: "devices-v3"),
      let values = try? JSONDecoder().decode([SavedDevice].self, from: data)
    {
      devices = values
    }
  }
  func device(_ mac: String) -> SavedDevice? { devices.first { $0.mac == mac } }
  func snapshot(_ mac: String) -> DeviceSnapshot { snapshots[mac] ?? DeviceSnapshot() }
  func updateSnapshot(_ mac: String, _ mutate: (inout DeviceSnapshot) -> Void) {
    var s = snapshot(mac)
    mutate(&s)
    snapshots[mac] = s
  }
  func upsert(_ value: SavedDevice) {
    if let i = devices.firstIndex(where: { $0.mac == value.mac }) {
      devices[i] = value
    } else {
      devices.append(value)
    }
    persist()
  }
  func modify(_ mac: String, _ body: (inout SavedDevice) -> Void) {
    guard let i = devices.firstIndex(where: { $0.mac == mac }) else { return }
    body(&devices[i])
    persist()
  }
  func remove(_ mac: String) {
    devices.removeAll { $0.mac == mac }
    if selectedMAC == mac {
      selectedMAC = devices.first?.mac
      if !isDemo { UserDefaults.standard.set(selectedMAC, forKey: "active-device-v3") }
    }
    snapshots.removeValue(forKey: mac)
    if !isDemo { SecureStore.remove("bind-" + mac) }
    persist()
  }
  func persist() {
    guard !isDemo else { return }
    if let data = try? JSONEncoder().encode(devices) {
      UserDefaults.standard.set(data, forKey: "devices-v3")
    }
  }
  func setKey(_ key: Data, for mac: String) throws {
    guard key.count == 16, SecureStore.set("bind-" + mac, key, background:backgroundConnection) else {
      throw V3Error.invalidState("无法安全保存绑定密钥")
    }
  }
  func key(_ mac: String) -> Data? { SecureStore.get("bind-" + mac) }
  func apply(_ mac: String, values: [UInt8: DPValue]) {
    // DP6 为只读设备名称，全量读取携带。固件换版后以这次能力表为准。
    let full = values[6] != nil
    var valid = values
    if let raw = values[97], EarbudEQ(raw) == nil { valid.removeValue(forKey: 97) }
    updateSnapshot(mac) { state in
      if full {
        for id: UInt8 in [87,88,90,92,95,96,97,98,102] where values[id] == nil { state.values.removeValue(forKey:id) }
      }
      state.values.merge(valid) { _, new in new }
      state.syncRecordingTime(valid, now: ProcessInfo.processInfo.systemUptime)
    }
    guard let device = device(mac) else { return }
    let known = (full ? Set<UInt8>() : device.knownDps ?? []).union(values.keys)
    let identity = values[75]?.stringValue?.uppercased() ?? ""
    let changed = AiService.valid(identity,mac:mac) && identity != device.aiDeviceID.uppercased()
    if device.knownDps != known || changed {
      modify(mac) {
        $0.knownDps = known
        // TWS 重新配对可能改变 MAC，DP75 只校验格式，变化时随绑定记录补报。
        if changed { $0.aiDeviceID = identity; $0.pendingBind = true; $0.jdUser = nil }
      }
    }
  }
}
extension Data {
  var hex: String { map { String(format: "%02X", $0) }.joined() }
  init?(hex: String) {
    let s = hex.filter { !$0.isWhitespace && $0 != ":" }
    guard s.count % 2 == 0 else { return nil }
    var b: [UInt8] = []
    var i = s.startIndex
    while i < s.endIndex {
      let next = s.index(i, offsetBy: 2)
      guard let byte = UInt8(s[i..<next], radix: 16) else { return nil }
      b.append(byte)
      i = next
    }
    self.init(b)
  }
}

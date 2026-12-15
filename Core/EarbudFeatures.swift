import Foundation

enum EarbudFeature: String, CaseIterable, Identifiable {
  case ai = "AI 对话", call = "通话录音", intercom = "好友对讲", memo = "会议录音"
  var id: String { rawValue }
  var icon: String {
    switch self {
    case .ai: return "bubble.left.and.bubble.right.fill"
    case .call: return "phone.fill"
    case .intercom: return "person.2.fill"
    case .memo: return "waveform"
    }
  }
  func visible(_ ids: Set<UInt8>) -> Bool {
    guard !ids.isEmpty else { return self != .memo }
    switch self {
    case .ai: return ids.contains(95) || ids.contains(72)
    case .call: return ids.contains(73)
    case .intercom: return ids.contains(70) || ids.contains(83)
    case .memo: return ids.contains(92)
    }
  }
  func active(_ s: DeviceSnapshot) -> Bool {
    guard s.online else { return false }
    switch self {
    case .ai: return s.aiPhase >= 2
    case .call: return s.flag(74) == true
    case .intercom: return s.flag(83) != false && s.icState >= 3
    case .memo: return s.flag(92) == true
    }
  }
  func status(_ s: DeviceSnapshot, phoneActive: Bool = false) -> String {
    if self == .intercom, s.flag(83) == false { return "未开启" }
    guard s.online else { return "离线" }
    switch self {
    case .ai:
      if s.values[95] == nil { return s.flag(72) == true ? "对话中" : "空闲" }
      return [0:"不可用", 1:"空闲", 2:"连接中", 3:"在听", 4:"在说"][s.aiPhase] ?? "未知"
    case .call:
      if active(s) { return "正在录 " + s.clockText(74) }
      if s.awaitingCallAudio(phoneActive:phoneActive) { return "通话未接入耳机" }
      return s.flag(73) == true ? "自动录音已开启" : "未开启"
    case .intercom:
      if s.flag(83) != nil && s.values[69]?.number == 0 { return "未配对" }
      let state = [0:"离线",1:"注册中",2:"在线",3:"呼叫中",4:"来电",5:"对讲中"][s.icState] ?? "未知"
      return state + (s.flag(71) == true ? " · 好友在线" : " · 好友离线")
    case .memo: return active(s) ? "正在录 " + s.clockText(92) : "点击开始录音"
    }
  }
}

extension DeviceSnapshot {
  // DP67 是经典蓝牙连接状态，只有 DP96 才能说明本通电话的音频是否已接入耳机。
  func awaitingCallAudio(phoneActive: Bool) -> Bool {
    guard online, phoneActive, flag(74) != true, let phase = values[96]?.number else { return false }
    return phase == 0 || phase == 1
  }
  func callStatus(phoneActive: Bool) -> String {
    if flag(74) == true { return "通话中" }
    if values[96]?.number == 2 { return "通话中，当前未录音" }
    if phoneActive {
      if flag(67) == false { return "手机通话中，耳机的通话蓝牙未连接" }
      if values[96] == nil { return "手机通话中，耳机未上报通话状态" }
      return "手机已接通，请在通话界面点「音频」选择这副耳机。若只有「免提」，请在 iPhone 的「设置」→「蓝牙」中重新连接耳机。"
    }
    switch values[96]?.number {
    case 0: return "未在通话"
    case 1: return "等待接通"
    default: return "接通电话后可自动录音"
    }
  }
  var aiPhase: Int { values[95]?.number ?? (flag(72) == true ? 2 : 1) }
  var icState: Int { values[70]?.number ?? 0 }
  // DP91、93 只读不上报。记录校准后的起点，避免每秒占用 BLE 控制通道。
  mutating func syncRecordingTime(_ update: [UInt8:DPValue], now: TimeInterval) {
    for kind in RecordingKind.allCases {
      let id = kind.stateDP, seconds = kind.durationDP
      if flag(id) != true { recordingSince[id] = nil; values[seconds] = nil }
      else if let count = update[seconds]?.number, count >= 0 { recordingSince[id] = now - Double(count) }
      else if recordingSince[id] == nil { recordingSince[id] = now }
    }
  }
  func clockText(_ id: UInt8, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> String {
    let seconds = max(0,Int(now - (recordingSince[id] ?? now)))
    return seconds < 3600 ? String(format:"%02d:%02d",seconds/60,seconds%60)
      : String(format:"%02d:%02d:%02d",seconds/3600,seconds/60%60,seconds%60)
  }
}

struct EarbudEQ: Equatable {
  static let bands = ["31","62","125","250","500","1k","2k","4k","8k","16k"]
  static let names = ["自定义","普通","重低音","流行","摇滚","古典","爵士","人声","电子","轻柔"]
  static let presets = [
    [0,0,0,0,0,0,0,0,0,0], [12,10,8,4,0,0,0,0,0,0], [-2,0,4,6,8,6,2,0,-2,-2],
    [10,8,4,-2,-4,-2,2,6,8,8], [6,4,2,0,0,0,0,2,4,6], [6,4,2,4,-2,-2,0,2,4,6],
    [-4,-4,-2,0,4,8,8,6,2,0], [10,8,2,0,-4,2,0,2,8,10], [4,4,2,0,0,-2,-4,-4,-6,-8]
  ]
  var enabled = false
  private(set) var preset: UInt8 = 1
  private(set) var gains = presets[0]
  var name: String { Self.names.indices.contains(Int(preset)) ? Self.names[Int(preset)] : "其他" }
  init() {}
  // DP97 版本 1，10 个有符号字节，每格 0.5 dB。
  init?(_ value: DPValue?) {
    guard case .raw(let data) = value else { return nil }
    let bytes = [UInt8](data)
    guard bytes.count >= 14, bytes[0] == 1, bytes[3] == 10 else { return nil }
    enabled = bytes[1] != 0; preset = bytes[2]
    gains = bytes[4..<14].map { min(24,max(-24,Int(Int8(bitPattern:$0)))) }
  }
  var encoded: Data { Data([1,enabled ? 1 : 0,preset,10] + gains.map { UInt8(truncatingIfNeeded:$0) }) }
  mutating func select(_ id: Int) {
    guard (1...Self.presets.count).contains(id) else { return }
    preset = UInt8(id); gains = Self.presets[id-1]
  }
  mutating func adjust(_ index: Int, halfDB: Int) {
    guard gains.indices.contains(index) else { return }
    preset = 0; gains[index] = min(24,max(-24,halfDB))
  }
}

struct EarbudConnectionPolicy {
  var foreground: Bool
  var backgroundEnabled: Bool
  var maintainConnection: Bool { foreground || backgroundEnabled }
  var pollInterval: TimeInterval { foreground ? 15 : 60 }
  static func backoff(failures: Int, released: Bool) -> TimeInterval {
    let index = max(1,failures)
    return released ? Double(75 << (min(index,3)-1)) : Double(min(index,6)*5)
  }
}

extension V3 {
  static var bindingDefaults: Data { dpEnum(79,1) + dpBool(90,true) }
  static func bindBody(tag: Data, code: String?) throws -> Data {
    var body = tlv(1,tag)
    if let code {
      guard code.utf8.count == 6, code.utf8.allSatisfy({ (48...57).contains($0) }) else {
        throw V3Error.invalidState("请输入耳机播报的 6 位配对码")
      }
      body += tlv(2,Data(code.utf8))
    }
    return body
  }
  static func peerMAC(_ mac: String) -> String? {
    guard var address = Data(hex:mac), address.count == 6 else { return nil }
    address[0] ^= 0x80
    return canonicalMAC(address.hex)
  }
  static func loaderMAC(_ data: Data) -> String? {
    guard data.count >= 14, data.starts(with:[0xD6,0x05,0x41,0x54,0x4F,0x4C,0x4A]) else { return nil }
    return canonicalMAC(Data(data.dropFirst(8).prefix(6).reversed()).hex)
  }
}

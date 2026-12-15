import Foundation

public enum V3Error: LocalizedError, Equatable {
  case malformed(String)
  case device(UInt8)
  case timeout, disconnected, unsupported
  case invalidState(String)
  public var errorDescription: String? {
    switch self {
    case .malformed(let s), .invalidState(let s): return s
    case .device(let code):
      let messages: [UInt8: String] = [
        1: "设备不支持此命令", 2: "设备协议版本不兼容", 3: "设备尚未鉴权，请重新连接",
        4: "设备绑定密钥不匹配，请恢复原账号或重新绑定", 5: "设备尚未绑定", 6: "设备已被绑定",
        7: "设备正忙，请稍后重试", 8: "设备参数无效", 9: "设备响应数据过长，请分批读取",
        10: "设备不支持此功能", 11: "部分设备设置未能完成",
        0x20: "设备存储空间不足", 0x21: "设备文件不存在", 0x22: "设备不支持此文件格式",
        0x23: "设备文件读写失败", 0x24: "文件超过设备大小限制", 0x25: "设备文件正在使用",
        0x30: "文件传输会话已结束", 0x31: "已有文件正在传输", 0x32: "文件传输位置错误",
        0x33: "文件校验失败", 0x34: "文件传输重试失败", 0x35: "续传文件不匹配", 0x36: "数据分包重组失败",
        0x40: "设备不支持此状态项", 0x41: "此设备设置只读", 0x42: "设备设置类型不匹配", 0x43: "设备设置超出范围",
        0x50: "耳机电量不足，无法升级", 0x51: "设备不允许此固件版本", 0x52: "设备升级失败",
      ]
      return messages[code] ?? ("设备操作失败（错误码 0x" + String(format: "%02X", code) + "）")
    case .timeout: return "设备响应超时，请重试"
    case .disconnected: return "蓝牙连接已断开"
    case .unsupported: return "设备当前不支持此功能"
    }
  }
}

public enum V3 {
  public static let service = "FF00", controlTX = "FF01", controlRX = "FF02", dataTX = "FF03",
    dataRX = "FF04"
  public static let maxPDU = 1024
  public enum Command: UInt8 {
    case deviceInfo = 0x01, capability = 0x02, timeSync = 0x03, factoryReset = 0x04, bind = 0x10,
      auth = 0x11, unbind = 0x12, pairCode = 0x13, dpSet = 0x20, dpGet = 0x21, dpReport = 0x22, fileList = 0x30,
      fileInfo = 0x31, fileDelete = 0x32, fileDownStart = 0x38, fileDownEnd = 0x39, fileUpStart =
      0x3A, fileUpEnd = 0x3B, filePRN = 0x3D, fileAbort = 0x3E, voiceHello = 0x40, voiceState =
      0x41, voiceEvent = 0x42, mediaCredit = 0x43, mediaStat = 0x44, aiControl = 0x45,
      intercomControl = 0x46, event = 0x60
  }
  public static func u16(_ x: UInt16) -> Data { Data([UInt8(x >> 8), UInt8(x & 255)]) }
  public static func u32(_ x: UInt32) -> Data {
    Data([UInt8(x >> 24), UInt8((x >> 16) & 255), UInt8((x >> 8) & 255), UInt8(x & 255)])
  }
  public static func read16(_ data: Data, _ offset: Int = 0) -> UInt16? {
    let b = [UInt8](data)
    guard offset >= 0, offset <= b.count - 2 else { return nil }
    return UInt16(b[offset]) << 8 | UInt16(b[offset + 1])
  }
  public static func read32(_ data: Data, _ offset: Int = 0) -> UInt32? {
    let b = [UInt8](data)
    guard offset >= 0, offset <= b.count - 4 else { return nil }
    return UInt32(b[offset]) << 24 | UInt32(b[offset + 1]) << 16 | UInt32(b[offset + 2]) << 8
      | UInt32(b[offset + 3])
  }
  public static func tlv(_ tag: UInt8, _ value: Data) -> Data {
    precondition(value.count <= 65535)
    return Data([tag]) + u16(UInt16(value.count)) + value
  }
  public static func dp(_ id: UInt8, _ type: UInt8, _ value: Data) -> Data {
    Data([id, type]) + u16(UInt16(value.count)) + value
  }
  public static func dpInt(_ id: UInt8, _ value: UInt32) -> Data { dp(id, 2, u32(value)) }
  public static func dpEnum(_ id: UInt8, _ value: UInt8) -> Data { dp(id, 3, Data([value])) }
  public static func dpBool(_ id: UInt8, _ value: Bool) -> Data { dp(id, 1, Data([value ? 1 : 0])) }
  public static func packet(type: UInt8, command: UInt8, sequence: UInt8, body: Data) -> Data {
    Data([0x30 | (type & 0x0F), command, sequence]) + body
  }
  public static func fragments(_ bytes: Data, packetID: UInt8, writeLimit: Int) throws -> [Data] {
    guard bytes.count <= maxPDU, writeLimit >= 3 else { throw V3Error.malformed("控制包过长或写入长度无效") }
    let payload = min(writeLimit - 2, maxPDU)
    let count = max(1, (bytes.count + payload - 1) / payload)
    guard count <= 256 else { throw V3Error.malformed("分片数量超出协议限制") }
    let b = [UInt8](bytes)
    return (0..<count).map { i in
      let flag: UInt8 = count == 1 ? 3 : i == 0 ? 1 : i == count - 1 ? 2 : 0
      let start = min(i * payload, b.count)
      let end = min(start + payload, b.count)
      return Data([flag << 6 | (packetID & 0x3f), UInt8(i)]) + Data(b[start..<end])
    }
  }
  public static func parseTLV(_ data: Data) throws -> [(UInt8, Data)] {
    let b = [UInt8](data)
    var at = 0
    var result: [(UInt8, Data)] = []
    while at < b.count {
      guard at + 3 <= b.count else { throw V3Error.malformed("TLV 头不完整") }
      let tag = b[at]
      let n = Int(b[at + 1]) * 256 + Int(b[at + 2])
      at += 3
      guard at + n <= b.count else { throw V3Error.malformed("TLV 长度不完整") }
      result.append((tag, Data(b[at..<at + n])))
      at += n
    }
    return result
  }
  public static func parseDP(_ data: Data) throws -> [UInt8: DPValue] {
    let b = [UInt8](data)
    var at = 0
    var out: [UInt8: DPValue] = [:]
    while at < b.count {
      guard at + 4 <= b.count else { throw V3Error.malformed("DP 头不完整") }
      let id = b[at]
      let type = b[at + 1]
      let n = Int(b[at + 2]) * 256 + Int(b[at + 3])
      at += 4
      guard at + n <= b.count else { throw V3Error.malformed("DP 内容不完整") }
      let value = Data(b[at..<at + n])
      at += n
      switch type {
      case 1:
        guard n == 1 else { throw V3Error.malformed("BOOL 长度错误") }
        out[id] = .bool(value.first != 0)
      case 2:
        guard n == 4, let raw = read32(value) else { throw V3Error.malformed("INT 长度错误") }
        out[id] = .int(Int32(bitPattern: raw))
      case 3:
        guard n == 1, let raw = value.first else { throw V3Error.malformed("ENUM 长度错误") }
        out[id] = .enumeration(raw)
      case 4:
        guard let text = String(data: value, encoding: .utf8) else {
          throw V3Error.malformed("UTF-8 格式无效")
        }
        out[id] = .string(text)
      default: out[id] = .raw(value)
      }
    }
    return out
  }
  public static func canonicalMAC(_ value: String) -> String? {
    let s = value.uppercased().filter { $0 != ":" && $0 != "-" }
    guard s.count == 12, s.allSatisfy({ $0.isHexDigit }) else { return nil }
    let a = Array(s)
    return stride(from: 0, to: 12, by: 2).map { String(a[$0..<$0 + 2]) }.joined(separator: ":")
  }
  public static func advertisement(_ raw: Data) -> Advertisement? {
    let b = [UInt8](raw)
    guard b.count >= 15 else { return nil }
    let pid = Array(b[1..<7])
    guard
      pid.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }
      ), let name = String(bytes: pid, encoding: .ascii)
    else { return nil }
    return Advertisement(
      version: b[0], pid: name.uppercased(),
      mac: b[7..<13].map { String(format: "%02X", $0) }.joined(separator: ":"), status: b[13],
      battery: b[14] <= 100 ? Int(b[14]) : nil)
  }
}

public enum DPValue: Equatable {
  case bool(Bool)
  case int(Int32)
  case enumeration(UInt8)
  case string(String)
  case raw(Data)
  public var number: Int? {
    switch self {
    case .int(let n): return Int(n)
    case .enumeration(let n): return Int(n)
    case .bool(let b): return b ? 1 : 0
    default: return nil
    }
  }
  public var boolValue: Bool? {
    if case .bool(let b) = self { return b }
    return nil
  }
  public var stringValue: String? {
    if case .string(let s) = self { return s }
    return nil
  }
}
public struct Advertisement: Equatable {
  public let version: UInt8
  public let pid, mac: String
  public let status: UInt8
  public let battery: Int?
  public var bound: Bool { status & 1 != 0 }
  public var supportsPairCode: Bool { status & 0x80 != 0 }
  public var otaPeer: Bool { status & 0x40 != 0 }
  public var otaBusy: Bool { status & 0x10 != 0 }
  public var compatible: Bool { version >> 4 == 3 }
}
public struct V3Packet {
  public let type: UInt8
  public let command: UInt8
  public let sequence: UInt8
  public let body: Data
  public init(_ data: Data) throws {
    let b = [UInt8](data)
    guard b.count >= 3, b[0] >> 4 == 3 else { throw V3Error.malformed("非 V3 逻辑包") }
    type = b[0] & 15
    command = b[1]
    sequence = b[2]
    body = Data(b.dropFirst(3))
  }
  public func result() throws -> Data {
    let b = [UInt8](body)
    guard b.count >= 4, b[0] == 0, b[1] == 0, b[2] == 1 else {
      throw V3Error.malformed("响应缺少 RESULT")
    }
    if b[3] != 0 {
      // FAILED_DP 是可重复的 TLV，不能把长度高字节误认成错误码 0。
      if command == V3.Command.dpSet.rawValue,
        let fields = try? V3.parseTLV(Data(b.dropFirst(4))),
        let failure = fields.first(where: { $0.0 == 1 && $0.1.count == 2 && $0.1.last != 0 }),
        let code = failure.1.last { throw V3Error.device(code) }
      throw V3Error.device(b[3])
    }
    return Data(b.dropFirst(4))
  }
}
public struct V3Reassembler {
  public init() {}
  private var id: UInt8?
  private var expected = 0
  private var bytes = Data()
  private var start = Date.distantPast
  public var maxSize = 1024
  public private(set) var failures = 0
  public mutating func reset() {
    id = nil
    expected = 0
    bytes.removeAll()
  }
  public mutating func feed(_ frame: Data, now: Date = Date()) -> Data? {
    let b = [UInt8](frame)
    guard b.count >= 2 else {
      failures += 1
      return nil
    }
    if id != nil && now.timeIntervalSince(start) > 5 {
      failures += 1
      reset()
    }
    let flag = b[0] >> 6
    let packet = b[0] & 63
    let sequence = Int(b[1])
    let payload = Data(b.dropFirst(2))
    if flag == 3 {
      if id != nil { failures += 1 }
      reset()
      guard sequence == 0, payload.count <= maxSize else {
        failures += 1
        return nil
      }
      return payload
    }
    if flag == 1 {
      if id != nil { failures += 1 }
      reset()
      guard sequence == 0, payload.count <= maxSize else {
        failures += 1
        return nil
      }
      id = packet
      expected = 1
      bytes = payload
      start = now
      return nil
    }
    guard let active = id, active == packet, sequence == expected,
      bytes.count + payload.count <= maxSize
    else {
      failures += 1
      reset()
      return nil
    }
    bytes.append(payload)
    expected += 1
    if flag == 2 {
      let result = bytes
      reset()
      return result
    }
    return nil
  }
}

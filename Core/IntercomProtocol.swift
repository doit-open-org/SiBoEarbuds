import Foundation

struct IntercomCodec: Equatable {
  var id: UInt8
  var bitrate: UInt16
  var frameDms: UInt16
  var packetFrames = 1
  var maxFrame = 0
  var bytes: Data { Data([id]) + V3.u16(bitrate) + V3.u16(frameDms) }
  func matches(_ other: IntercomCodec) -> Bool {
    id == other.id && bitrate == other.bitrate && frameDms == other.frameDms
  }
  static func parse(_ data: Data, at: Int = 0) throws -> Self {
    let b = [UInt8](data)
    guard at >= 0, at + 5 <= b.count else { throw V3Error.malformed("编解码参数不完整") }
    return Self(id: b[at], bitrate: V3.read16(data, at + 1)!, frameDms: V3.read16(data, at + 3)!)
  }
}
struct SequencedAudio: Equatable {
  var sequence: UInt16
  var data: Data
}
enum IntercomProtocol {
  enum Kind: UInt8 {
    case register = 1, registered = 2, unregister = 3, keepalive = 4, alive = 5, echo = 6
    case signal = 0x10, media = 0x20, recordingStart = 0x30, recordingData = 0x31, recordingEnd = 0x32
  }
  struct Header {
    var pair: UInt32
    var kind: Kind
    var call: UInt16
  }
  struct Signal {
    var kind: UInt8
    var sequence: UInt8
    var codecs: [IntercomCodec] = []
    var reason: UInt8 = 0
  }
  static func header(_ pair: UInt32, _ kind: Kind, _ call: UInt16 = 0) -> Data {
    V3.u32(pair) + Data([kind.rawValue, 0x80]) + V3.u16(call)
  }
  static func parseHeader(_ data: Data) throws -> Header {
    let b = [UInt8](data)
    guard b.count >= 8, b[5] >> 6 == 2, let kind = Kind(rawValue: b[4]) else {
      throw V3Error.malformed("中继包头无效")
    }
    return Header(pair: V3.read32(data)!, kind: kind, call: V3.read16(data, 6)!)
  }
  static func device(_ pair: UInt32, _ kind: Kind, _ id: Data) -> Data {
    header(pair, kind) + id
  }
  static func signal(_ pair: UInt32, _ call: UInt16, _ signal: Signal) -> Data {
    var body = Data([signal.kind, signal.sequence])
    switch signal.kind {
    case 1:
      body.append(UInt8(clamping: signal.codecs.count))
      signal.codecs.prefix(255).forEach { body.append($0.bytes) }
    case 3: if let codec = signal.codecs.first { body.append(codec.bytes) }
    case 4, 6: body.append(signal.reason)
    default: break
    }
    return header(pair, .signal, call) + body
  }
  static func parseSignal(_ data: Data) throws -> Signal {
    let b = [UInt8](data)
    guard b.count >= 10 else { throw V3Error.malformed("信令不完整") }
    var s = Signal(kind: b[8], sequence: b[9])
    switch s.kind {
    case 1:
      guard b.count >= 11, b.count == 11 + Int(b[10]) * 5 else {
        throw V3Error.malformed("编解码列表不完整")
      }
      s.codecs = try (0..<Int(b[10])).map { try IntercomCodec.parse(data, at: 11 + $0 * 5) }
    case 3: s.codecs = [try IntercomCodec.parse(data, at: 10)]
    case 4, 6:
      guard b.count >= 11 else { throw V3Error.malformed("信令缺少原因") }
      s.reason = b[10]
    default: break
    }
    return s
  }
  static func media(_ pair: UInt32, _ call: UInt16, _ codec: UInt8, _ frames: [SequencedAudio]) throws -> Data {
    guard !frames.isEmpty, frames.count <= 255, frames.allSatisfy({ $0.data.count <= 255 }) else {
      throw V3Error.malformed("中继音频长度无效")
    }
    var data = header(pair, .media, call) + Data([codec, UInt8(frames.count)])
    for f in frames { data += V3.u16(f.sequence) + Data([UInt8(f.data.count)]) + f.data }
    return data
  }
  static func parseMedia(_ data: Data) throws -> (UInt8, [SequencedAudio]) {
    let b = [UInt8](data)
    guard b.count >= 10, b[9] > 0 else { throw V3Error.malformed("中继音频不完整") }
    var at = 10
    var frames: [SequencedAudio] = []
    for _ in 0..<b[9] {
      guard at + 3 <= b.count else { throw V3Error.malformed("中继帧头不完整") }
      let seq = V3.read16(data, at)!, n = Int(b[at + 2])
      at += 3
      guard at + n <= b.count else { throw V3Error.malformed("中继帧内容不完整") }
      frames.append(SequencedAudio(sequence: seq, data: Data(b[at..<at + n])))
      at += n
    }
    guard at == b.count else { throw V3Error.malformed("中继包尾多余数据") }
    return (b[8], frames)
  }
  static func recordingStart(_ pair: UInt32, id: UInt32, codec: UInt8, frameUs: UInt16, length: UInt8) -> Data {
    header(pair, .recordingStart) + V3.u32(id) + Data([codec]) + V3.u16(frameUs) + Data([length])
  }
  static func recordingData(_ pair: UInt32, id: UInt32, direction: UInt8, codec: UInt8, length: UInt8,
                            sequence: UInt32, start: UInt32, frames: [Data]) throws -> Data {
    guard !frames.isEmpty, frames.count <= 255,
      frames.allSatisfy({ length == 0 ? !$0.isEmpty && $0.count <= 255 : $0.count == Int(length) }) else {
      throw V3Error.malformed("录音帧长度无效")
    }
    var data = header(pair, .recordingData) + V3.u32(id) + Data([direction, codec, length, UInt8(frames.count)])
    data += V3.u32(sequence) + V3.u32(start)
    for f in frames {
      if length == 0 { data.append(UInt8(f.count)) }
      data.append(f)
    }
    return data
  }
  static func recordingEnd(_ pair: UInt32, id: UInt32, reason: UInt8, counts: Data) -> Data {
    header(pair, .recordingEnd) + V3.u32(id) + Data([reason]) + counts
  }
}

struct VoiceHello {
  var fields: [UInt8: Data]
  var codecs: [IntercomCodec]
  init(_ data: Data) throws {
    let list = try V3.parseTLV(data)
    fields = Dictionary(list, uniquingKeysWith: { _, b in b })
    codecs = try list.filter { $0.0 == 7 && $0.1.count >= 7 }.map {
      var c = try IntercomCodec.parse($0.1)
      c.packetFrames = max(1, Int([UInt8]($0.1)[5]))
      c.maxFrame = Int([UInt8]($0.1)[6])
      return c
    }
    guard fields[1]?.count == 1, fields[2]?.count == 6 else {
      throw V3Error.malformed("语音主机身份不完整")
    }
  }
  func string(_ tag: UInt8) -> String { String(data: fields[tag] ?? Data(), encoding: .utf8) ?? "" }
  var features: UInt8 { fields[1]?.first ?? 0 }
  var mac: String { (fields[2] ?? Data()).map { String(format: "%02X", $0) }.joined(separator: ":") }
  var aiMac: String { relayID.map { String(format:"%02X",$0) }.joined(separator:":") }
  var relayID: Data { Data((fields[2] ?? Data()).reversed()) }
  var pair: UInt32 { fields[8].flatMap { V3.read32($0) } ?? 0 }
  var mediaLimit: Int { fields[9].flatMap { V3.read16($0) }.map(Int.init) ?? 244 }
  var route: Int { Int(fields[0x12]?.first ?? 2) }
}

/// Credit windows use frame sequence numbers, not packet counts. IC takes priority over TTS.
struct VoiceDownlink {
  struct Item { var sequence: UInt16; var data: Data; var at: TimeInterval }
  enum Take { case packet(Data), hold(TimeInterval), idle }
  private(set) var ai: [Item] = []
  private var ic: [Item] = []
  private var nextAI: UInt16 = 0
  private var window: UInt16?
  private var gap = false
  private(set) var dropped = 0
  var pendingAI: Int { ai.count }
  mutating func pushAI(_ data: Data) { ai.append(Item(sequence: nextAI, data: data, at: 0)); nextAI &+= 1 }
  mutating func pushIC(_ frames: [SequencedAudio], now: TimeInterval) {
    ic += frames.map { Item(sequence: $0.sequence, data: $0.data, at: now) }
    if ic.count > 512 { dropped += ic.count - 512; ic.removeFirst(ic.count - 512); gap = true }
  }
  mutating func credit(_ end: UInt16) {
    if window == nil || VoiceFrames.sequenceDifference(end, window!) > 0 { window = end }
  }
  mutating func resetWindow() { window = nil }
  mutating func rewindWindow() { window = ai.first?.sequence ?? nextAI }
  mutating func clearAI() { if let first = ai.first { nextAI = first.sequence }; ai.removeAll() }
  mutating func clear() { clearAI(); ic.removeAll(); gap = false }
  mutating func take(now: TimeInterval, room: Int) throws -> Take {
    while let first = ic.first, now - first.at > 0.4 { ic.removeFirst(); dropped += 1; gap = true }
    let isIC = !ic.isEmpty
    let q = isIC ? ic : ai
    guard let first = q.first else { return .idle }
    let limit: Int
    if isIC {
      limit = 255
      let full = q.reduce(5) { $0 + 1 + $1.data.count } > room
      let wait = 0.16 - (now - first.at)
      if !full && wait > 0 { return .hold(wait) }
    } else {
      guard let window = window else { return .idle }
      limit = VoiceFrames.sequenceDifference(window, first.sequence)
      guard limit > 0 else { return .idle }
    }
    guard first.data.count + 6 <= room, first.data.count <= 255 else {
      if isIC { ic.removeFirst(); gap = true; dropped += 1 } else {
        throw V3Error.malformed("AI 音频帧超出 BLE 单包上限")
      }
      return try take(now: now, room: room)
    }
    var size = 5, frames: [Data] = []
    for item in q.prefix(min(255, limit)) {
      guard item.sequence == first.sequence &+ UInt16(frames.count), item.data.count <= 255,
        size + 1 + item.data.count <= room else { break }
      frames.append(item.data); size += 1 + item.data.count
    }
    let bytes = try VoiceFrames.encode(.init(sid: isIC ? 0xC4 : 0xC2, sequence: first.sequence,
      gap: isIC && gap, timestamp: nil, frames: frames))
    if isIC { ic.removeFirst(frames.count); gap = false } else { ai.removeFirst(frames.count) }
    return .packet(bytes)
  }
}

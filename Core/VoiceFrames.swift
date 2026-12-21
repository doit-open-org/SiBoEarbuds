import Foundation

/// Protocol V3.1 DATA frame codec. Audio transport is separated from the control channel.
public enum VoiceFrames {
  public struct Packet: Equatable {
    public let sid: UInt8
    public let sequence: UInt16
    public let gap: Bool
    public let timestamp: UInt32?
    public let frames: [Data]

    public init(sid: UInt8, sequence: UInt16, gap: Bool = false, timestamp: UInt32? = nil, frames: [Data]) {
      self.sid = sid
      self.sequence = sequence
      self.gap = gap
      self.timestamp = timestamp
      self.frames = frames
    }
  }
  public static func sequenceDifference(_ a: UInt16, _ b: UInt16) -> Int { Int(Int16(bitPattern: a &- b)) }
  public static func parse(_ data: Data) throws -> Packet {
    let b = [UInt8](data)
    guard b.count >= 5, let seq = V3.read16(data, 1), b[4] > 0 else {
      throw V3Error.malformed("音频帧头不完整")
    }
    let flags = b[3]
    let count = Int(b[4])
    var offset = 5
    var timestamp: UInt32?
    if flags & 4 != 0 {
      guard let ts = V3.read32(data, offset) else { throw V3Error.malformed("音频时间戳不完整") }
      timestamp = ts
      offset += 4
    }
    var frames: [Data] = []
    for _ in 0..<count {
      guard offset < b.count else { throw V3Error.malformed("音频帧长度缺失") }
      let n = Int(b[offset])
      offset += 1
      guard offset + n <= b.count else { throw V3Error.malformed("音频帧被截断") }
      frames.append(Data(b[offset..<offset + n]))
      offset += n
    }
    // 对讲上行和 Android Frames.parseMediaPacket 一致，只转发 NF 声明的完整帧。
    // 固定长度通知的尾部填充不属于音频，其他语音流仍严格校验总长。
    guard b[0] == 0xC3 || offset == b.count else { throw V3Error.malformed("音频帧包含多余数据") }
    return Packet(
      sid: b[0], sequence: seq, gap: flags & 1 != 0, timestamp: timestamp, frames: frames)
  }
  public static func encode(_ packet: Packet) throws -> Data {
    guard !packet.frames.isEmpty, packet.frames.count <= 255,
      packet.frames.allSatisfy({ $0.count <= 255 })
    else { throw V3Error.malformed("音频帧数量或长度无效") }
    let flags: UInt8 = (packet.gap ? 1 : 0) | (packet.timestamp == nil ? 0 : 4)
    var data =
      Data([packet.sid]) + V3.u16(packet.sequence) + Data([flags, UInt8(packet.frames.count)])
    if let timestamp = packet.timestamp { data.append(V3.u32(timestamp)) }
    for frame in packet.frames {
      data.append(UInt8(frame.count))
      data.append(frame)
    }
    return data
  }
  public static func hello(features: UInt8, net: Bool) -> Data {
    V3.tlv(1, Data([features])) + V3.tlv(2, Data([net ? 1 : 0]))
  }
}

import Foundation

public enum FileCRC32 {
  private static let table: [UInt32] = (0..<256).map { n in
    var c = UInt32(n)
    for _ in 0..<8 { c = c & 1 == 0 ? c >> 1 : (c >> 1) ^ 0xEDB88320 }
    return c
  }
  public static func accumulate(_ data: Data, from initial: UInt32 = 0xFFFFFFFF) -> UInt32 {
    data.reduce(initial) { ($0 >> 8) ^ table[Int(($0 ^ UInt32($1)) & 255)] }
  }
  public static func checksum(_ data: Data) -> UInt32 { accumulate(data) ^ 0xFFFFFFFF }
}
public struct DeviceFile: Identifiable, Equatable {
  public var fileID: UInt32
  public var type: UInt8
  public var size: UInt32
  public var modified: UInt32
  public var duration: UInt16
  public var name: String
  public var id: String { "\(type)-\(fileID)" }
  public init(_ data: Data) throws {
    let b = [UInt8](data)
    guard b.count >= 16, b.count == 16 + Int(b[15]),
      let name = String(bytes: b.dropFirst(16), encoding: .utf8) else {
      throw V3Error.malformed("文件条目无效")
    }
    fileID = V3.read32(data)!; type = b[4]; size = V3.read32(data, 5)!
    modified = V3.read32(data, 9)!; duration = V3.read16(data, 13)!; self.name = name
  }
}
extension V3 {
  public static func fields(_ data: Data) throws -> [UInt8: Data] {
    Dictionary(try parseTLV(data), uniquingKeysWith: { _, b in b })
  }
}

import Foundation

@MainActor protocol FileTransferLink: AnyObject {
  var capability: UInt32 { get }
  var dataLimit: Int { get }
  func request(_ cmd: V3.Command, _ body: Data, timeout: TimeInterval) async throws -> Data
  func notify(_ cmd: V3.Command, _ body: Data) async throws
  func writeData(_ data: Data) async throws
}
extension FileTransferLink {
  func request(_ cmd: V3.Command, _ body: Data) async throws -> Data { try await request(cmd, body, timeout: 7) }
}
extension DeviceLink: FileTransferLink {}

@MainActor final class BLEFileTransfer {
  private unowned let link: FileTransferLink
  private var active: UInt8?
  private var starting = false
  private var disconnectedFlag = false
  private var receipts: [Data] = []
  private var early: [Data] = []
  private var received = 0
  private var total = 0
  private var crc: UInt32 = 0xFFFFFFFF
  private var stream: FileHandle?
  private var failure: Error?
  private var chunks = 0
  private var prnN = 1
  private var lastAck: TimeInterval = 0
  private var lastData: TimeInterval = 0
  private var progress: ((Double) -> Void)?
  init(link: FileTransferLink) { self.link = link }
  func disconnected() { disconnectedFlag = true; failure = V3Error.disconnected }
  func feedPRN(_ data: Data) {
    guard active != nil else { return }
    receipts.append(data)
    if receipts.count > 128 { receipts.removeFirst(receipts.count - 128) }
  }
  private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
  private func check() throws {
    try Task.checkCancellation()
    if disconnectedFlag { throw V3Error.disconnected }
    if let failure = failure { throw failure }
  }
  private func begin() throws {
    guard active == nil, !starting else { throw V3Error.invalidState("已有文件正在传输") }
    try check(); starting = true; early = []; receipts = []; failure = nil
  }
  private func session(_ fields: [UInt8: Data]) throws -> UInt8 {
    guard let sid = fields[1]?.first, sid != 0, !(0xC0...0xDF).contains(sid) else {
      throw V3Error.malformed("文件会话 ID 无效")
    }
    return sid
  }
  private func cleanup() {
    try? stream?.close(); stream = nil; active = nil; starting = false
    progress = nil; early = []; receipts = []; failure = nil
  }
  func list(type: UInt8 = 0) async throws -> [DeviceFile] {
    guard link.capability & 3 != 0 else { throw V3Error.unsupported }
    var cursor: UInt16 = 0, seen = Set<UInt16>(), files: [DeviceFile] = []
    repeat {
      guard seen.insert(cursor).inserted else { throw V3Error.malformed("文件游标重复") }
      let data = try await link.request(.fileList,
        V3.tlv(1, Data([type])) + V3.tlv(2, V3.u16(cursor)) + V3.tlv(3, Data([20])))
      let tlvs = try V3.parseTLV(data)
      guard let next = tlvs.first(where: { $0.0 == 1 }).flatMap({ V3.read16($0.1) }) else {
        throw V3Error.malformed("文件列表缺少游标")
      }
      files += try tlvs.filter { $0.0 == 3 }.map { try DeviceFile($0.1) }
      cursor = next
    } while cursor != 0xFFFF
    return files
  }
  func delete(_ file: DeviceFile) async throws {
    _ = try await link.request(.fileDelete, V3.tlv(1, V3.u32(file.fileID)) + V3.tlv(2, Data([file.type])))
  }
  /// Saves to a .part file; its fingerprint includes metadata, so an unrelated file cannot be resumed.
  func receive(_ file: DeviceFile, destination: URL, progress: @escaping (Double) -> Void) async throws -> URL {
    guard link.capability & 2 != 0 else { throw V3Error.unsupported }
    try begin()
    defer { cleanup() }
    let part = destination.appendingPathExtension("\(file.size)-\(file.modified).part")
    try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
    if !FileManager.default.fileExists(atPath: part.path) { FileManager.default.createFile(atPath: part.path, contents: nil) }
    let handle = try FileHandle(forUpdating: part)
    stream = handle
    received = Int(try handle.seekToEnd())
    if received > Int(file.size) { try handle.truncate(atOffset: 0); received = 0 }
    let request = V3.tlv(1, V3.u32(file.fileID)) + V3.tlv(2, V3.u32(UInt32(received)))
      + V3.tlv(3, V3.u16(8192)) + V3.tlv(4, Data([file.type]))
    do {
      let f = try V3.fields(try await link.request(.fileUpStart, request, timeout: 10))
      active = try session(f); starting = false
      total = Int(f[5].flatMap { V3.read32($0) } ?? file.size)
      guard total == Int(file.size), received <= total else { throw V3Error.malformed("文件长度变化，请重新读取列表") }
      prnN = max(1, Int(f[4]?.first ?? 1)); chunks = 0; crc = 0xFFFFFFFF
      self.progress = progress; lastData = now; lastAck = now
      let cached = early; early = []; cached.forEach { feed($0) }
      while received < total {
        try check()
        guard now - lastData < 30 else { throw V3Error.timeout }
        if now - lastAck >= 0.15 { try await acknowledge(fast: false) }
        try await Task.sleep(nanoseconds: 20_000_000)
      }
      try await acknowledge(fast: false)
      try handle.synchronize()
      _ = try await link.request(.fileUpEnd, V3.tlv(1, Data([active!])), timeout: 10)
      let expectedCRC = f[6].flatMap { V3.read32($0) } ?? 0
      if expectedCRC != 0 {
        let full = try Data(contentsOf: part, options: .mappedIfSafe)
        let actualCRC = await Task.detached(priority: .utility) { FileCRC32.checksum(full) }.value
        guard actualCRC == expectedCRC else {
          try handle.truncate(atOffset: 0)
          throw V3Error.malformed("整文件 CRC32 校验失败，请重新下载")
        }
      }
      try handle.close(); stream = nil
      if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
      try FileManager.default.moveItem(at: part, to: destination)
      progress(1)
      return destination
    } catch {
      if !disconnectedFlag { await abort(keepPartial: true) }
      throw error
    }
  }
  func feed(_ data: Data) {
    if starting { if early.count < 64 { early.append(data) }; return }
    let b = [UInt8](data)
    guard stream != nil, b.count >= 5, b[0] == active, let offset = V3.read32(data, 1) else { return }
    guard Int(offset) == received else {
      if now - lastAck > 0.05 { Task { try? await acknowledge(fast: true) } }
      return
    }
    let chunk = Data(b.dropFirst(5))
    guard !chunk.isEmpty, received + chunk.count <= total else { failure = V3Error.malformed("文件块越界"); return }
    do {
      try stream?.write(contentsOf: chunk)
      crc = FileCRC32.accumulate(chunk, from: crc)
      received += chunk.count; chunks += 1; lastData = now
      progress?(total == 0 ? 1 : Double(received) / Double(total))
      if chunks % prnN == 0 || received == total { Task { try? await acknowledge(fast: false) } }
    } catch { failure = error }
  }
  private func acknowledge(fast: Bool) async throws {
    guard let sid = active, stream != nil else { return }
    lastAck = now
    try await link.notify(.filePRN, V3.tlv(1, Data([sid])) + V3.tlv(2, V3.u32(UInt32(received)))
      + V3.tlv(3, V3.u32(crc)) + V3.tlv(6, Data([fast ? 1 : 0])))
  }
  func send(type: UInt8, name: String, data: Data, overwrite: UInt32? = nil,
            progress: @escaping (Double) -> Void) async throws -> UInt32 {
    guard link.capability & 1 != 0 else { throw V3Error.unsupported }
    guard data.count <= Int(UInt32.max), name.utf8.count <= 64 else { throw V3Error.malformed("文件长度或名称超出限制") }
    try begin(); defer { cleanup() }
    let checksum = await Task.detached(priority: .utility) { FileCRC32.checksum(data) }.value
    try check()
    var body = V3.tlv(1, Data([type])) + V3.tlv(2, Data(name.utf8)) + V3.tlv(3, V3.u32(UInt32(data.count)))
      + V3.tlv(4, V3.u32(checksum)) + V3.tlv(5, V3.u32(UInt32(clamping: Int(Date().timeIntervalSince1970))))
    if let overwrite = overwrite { body += V3.tlv(6, V3.u32(overwrite)) }
    do {
      let f = try V3.fields(try await link.request(.fileDownStart, body, timeout: 10))
      active = try session(f); starting = false
      let resume = Int(f[5].flatMap { V3.read32($0) } ?? 0)
      guard resume <= data.count else { throw V3Error.malformed("续传起点越界") }
      var ack = resume, sent = resume, retries = 0
      var crcOffset = resume
      var crcState: UInt32 = 0xFFFFFFFF
      var window = Int(f[3].flatMap { V3.read16($0) } ?? 4096)
      var chunk = min(Int(f[2].flatMap { V3.read16($0) } ?? 242), link.dataLimit - 5)
      var deadline = now + 0.5
      while ack < data.count {
        try check()
        guard window > 0, chunk > 0 else { throw V3Error.malformed("传输窗口无效") }
        while sent < data.count, sent - ack < window {
          let end = min(data.count, sent + min(chunk, window - (sent - ack)))
          let frame = Data([active!]) + V3.u32(UInt32(sent)) + data.subdata(in: sent..<end)
          sent = end
          try await link.writeData(frame)
        }
        if !receipts.isEmpty {
          let fields = try V3.fields(receipts.removeFirst())
          guard fields[1]?.first == active, let n = fields[2].flatMap({ V3.read32($0) }) else { continue }
          let offset = Int(n)
          guard offset <= sent, offset >= resume else { throw V3Error.malformed("PRN 水位越界") }
          if let w = fields[4].flatMap({ V3.read16($0) }) { window = Int(w) }
          if let c = fields[5].flatMap({ V3.read16($0) }) { chunk = min(Int(c), link.dataLimit - 5) }
          let computed: UInt32
          if offset >= crcOffset { computed = FileCRC32.accumulate(data.subdata(in: crcOffset..<offset), from: crcState) }
          else { computed = FileCRC32.accumulate(data.subdata(in: resume..<offset)) }
          if let checksum = fields[3].flatMap({ V3.read32($0) }), checksum != 0, checksum != computed {
            retries += 1; ack = resume; sent = resume; crcOffset = resume; crcState = 0xFFFFFFFF
          } else if offset > ack {
            crcOffset = offset; crcState = computed
            ack = offset; retries = 0; progress(data.isEmpty ? 1 : Double(ack) / Double(data.count))
          } else if (fields[6]?.first ?? 0) & 1 != 0 { ack = offset; sent = offset }
          deadline = now + 0.5
        } else if now >= deadline {
          retries += 1; sent = ack; deadline = now + 0.5
        } else { try await Task.sleep(nanoseconds: 10_000_000) }
        guard retries <= 5 else { throw V3Error.timeout }
      }
      let end = try V3.fields(try await link.request(.fileDownEnd, V3.tlv(1, Data([active!])), timeout: 15))
      guard let id = end[1].flatMap({ V3.read32($0) }) else { throw V3Error.malformed("设备未返回文件 ID") }
      progress(1); return id
    } catch {
      if !disconnectedFlag { await abort(keepPartial: true) }
      throw error
    }
  }
  func abort(keepPartial: Bool) async {
    guard let sid = active else { return }
    let link = link
    await Task { @MainActor in
      _ = try? await link.request(.fileAbort, V3.tlv(1, Data([sid])) + V3.tlv(2, Data([keepPartial ? 1 : 0])))
    }.value
  }
}

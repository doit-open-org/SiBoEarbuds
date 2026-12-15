import XCTest
@testable import SiBoEarbuds

final class VoiceAndTransferTests: XCTestCase {
  let codec = IntercomCodec(id: 1, bitrate: 16000, frameDms: 200)
  func testRelayMatchesOriginalMiniProgram() throws {
    struct Codec: Decodable { let codecId: UInt8; let bitRate, frameDms: UInt16 }
    struct Frame: Decodable { let seq: UInt16; let data: [UInt8] }
    struct Vector: Decodable {
      let pair: UInt32; let call: UInt16; let codec: Codec; let frames: [Frame]
      let seq, sig, reason: UInt8; let dev: [UInt8]; let recId: UInt32
      let frameUs: UInt16; let recSeq, start: UInt32
      let reg, signal, media, recStart, recData, recEnd: [UInt8]
    }
    let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "relay-vectors", withExtension: "json"))
    let vectors = try JSONDecoder().decode([Vector].self, from: Data(contentsOf: url))
    XCTAssertEqual(vectors.count, 250)
    for v in vectors {
      let c = IntercomCodec(id: v.codec.codecId, bitrate: v.codec.bitRate, frameDms: v.codec.frameDms)
      let frames = v.frames.map { SequencedAudio(sequence: $0.seq, data: Data($0.data)) }
      XCTAssertEqual(IntercomProtocol.device(v.pair, .register, Data(v.dev)), Data(v.reg))
      XCTAssertEqual(IntercomProtocol.signal(v.pair, v.call, .init(kind: v.sig, sequence: v.seq, codecs: [c], reason: v.reason)), Data(v.signal))
      XCTAssertEqual(try IntercomProtocol.parseSignal(Data(v.signal)).kind, v.sig)
      XCTAssertEqual(try IntercomProtocol.media(v.pair, v.call, c.id, frames), Data(v.media))
      XCTAssertEqual(try IntercomProtocol.parseMedia(Data(v.media)).1, frames)
      XCTAssertEqual(IntercomProtocol.recordingStart(v.pair, id: v.recId, codec: c.id, frameUs: v.frameUs, length: 0), Data(v.recStart))
      XCTAssertEqual(try IntercomProtocol.recordingData(v.pair, id: v.recId, direction: 2, codec: c.id, length: 0,
        sequence: v.recSeq, start: v.start, frames: frames.map(\.data)), Data(v.recData))
      XCTAssertEqual(IntercomProtocol.recordingEnd(v.pair, id: v.recId, reason: v.reason,
        counts: V3.u32(12) + V3.u32(34) + V3.u32(56)), Data(v.recEnd))
    }
  }
  func testMalformedRelayPacketsAreRejected() throws {
    XCTAssertThrowsError(try IntercomProtocol.parseHeader(Data(repeating: 0, count: 8)))
    XCTAssertThrowsError(try IntercomProtocol.parseSignal(Data(repeating: 1, count: 9)))
    let packet = try IntercomProtocol.media(1, 2, 1, [.init(sequence: 1, data: Data([1,2,3]))])
    XCTAssertThrowsError(try IntercomProtocol.parseMedia(Data(packet.dropLast())))
    XCTAssertThrowsError(try IntercomProtocol.recordingData(1, id: 2, direction: 0, codec: 1, length: 4, sequence: 0, start: 0, frames: [Data([1])]))
  }
  func testOutgoingCallRetriesAndMediaTimeout() {
    var call = IntercomCall(); call.offers = [codec]
    let first = call.dial(now: 0, callID: 42)
    XCTAssertEqual(call.state, 1); XCTAssertEqual(first.count, 2)
    XCTAssertEqual(call.poll(now: 0.49).count, 0)
    XCTAssertEqual(call.poll(now: 0.5).count, 1)
    _ = call.receive(callID: 42, signal: .init(kind: 2, sequence: 1), now: 1)
    XCTAssertEqual(call.state, 2)
    _ = call.receive(callID: 42, signal: .init(kind: 3, sequence: 2, codecs: [codec]), now: 2)
    XCTAssertEqual(call.state, 5)
    _ = call.mediaReceived(callID: 999, now: 20)
    let ended = call.poll(now: 12.1)
    XCTAssertEqual(call.state, 0)
    XCTAssertTrue(ended.contains { if case .ended(10) = $0 { return true }; return false })
  }
  func testIncomingRingNeedsDeviceApprovalAndCancelInvalidatesApproval() {
    var call = IntercomCall(); call.offers = [codec]
    let invite = IntercomProtocol.Signal(kind: 1, sequence: 3, codecs: [codec])
    let ask = call.receive(callID: 12, signal: invite, now: 0)
    XCTAssertEqual(ask.count, 1); XCTAssertEqual(call.state, 0)
    _ = call.receive(callID: 12, signal: .init(kind: 5, sequence: 4), now: 0.1)
    XCTAssertTrue(call.ringResult(callID: 12, ok: true, now: 0.2).isEmpty)
    _ = call.receive(callID: 13, signal: invite, now: 1)
    _ = call.ringResult(callID: 13, ok: true, now: 1.1)
    XCTAssertEqual(call.state, 3)
    _ = call.answer(now: 2); XCTAssertEqual(call.state, 4)
    _ = call.mediaReceived(callID: 13, now: 2.1); XCTAssertEqual(call.state, 5)
  }
  func testSimultaneousCallsChooseLowerID() {
    var call = IntercomCall(); call.offers = [codec]
    _ = call.dial(now: 0, callID: 50)
    _ = call.receive(callID: 20, signal: .init(kind: 1, sequence: 2, codecs: [codec]), now: 0.2)
    XCTAssertEqual(call.id, 20); XCTAssertEqual(call.state, 4)
  }
  func testCreditWindowAndIntercomExpiration() throws {
    var queue = VoiceDownlink()
    queue.pushAI(Data([1,2,3])); queue.pushAI(Data([4,5,6]))
    if case .idle = try queue.take(now: 0, room: 244) {} else { XCTFail("No AI data before credit") }
    queue.credit(1)
    if case .packet(let data) = try queue.take(now: 0, room: 244) {
      XCTAssertEqual(try VoiceFrames.parse(data).frames, [Data([1,2,3])])
    } else { XCTFail() }
    queue.credit(0)
    if case .idle = try queue.take(now: 0, room: 244) {} else { XCTFail("Stale credit must not release data") }
    queue.pushIC([.init(sequence: 65535, data: Data([7]))], now: 0)
    if case .hold = try queue.take(now: 0.05, room: 244) {} else { XCTFail() }
    if case .packet(let data) = try queue.take(now: 0.2, room: 244) { XCTAssertEqual(try VoiceFrames.parse(data).sid, 0xC4) } else { XCTFail() }
    queue.pushIC([.init(sequence: 0, data: Data([9]))], now: 0)
    _ = try queue.take(now: 0.5, room: 244)
    XCTAssertEqual(queue.dropped, 1)
    queue.credit(2)
    if case .packet = try queue.take(now: 0.5, room: 244) {} else { XCTFail() }
  }
  func testCRC32KnownVectorAndIncrementalState() {
    XCTAssertEqual(FileCRC32.checksum(Data("123456789".utf8)), 0xCBF43926)
    let a = FileCRC32.accumulate(Data("1234".utf8))
    XCTAssertEqual(FileCRC32.accumulate(Data("56789".utf8), from: a) ^ 0xFFFFFFFF, 0xCBF43926)
  }
  @MainActor func testHelloRouteEventWinsOverStaleResponseAndYield() async throws {
    let link = FakeVoiceLink(), relay = FakeRelay()
    let host = VoiceHost(link: link, relayFactory: { relay })
    link.routeEventDuringHello = true
    host.start(net: true, hosting: true)
    for _ in 0..<30 { await Task.yield() }
    XCTAssertTrue(host.snapshot.hello); XCTAssertTrue(host.snapshot.active); XCTAssertEqual(host.snapshot.route, 2)
    let reg = try XCTUnwrap(relay.sent.first(where: { $0.count >= 8 && [UInt8]($0)[4] == 1 }))
    XCTAssertEqual(Data(reg.suffix(6)), Data([6,5,4,3,2,1]))
    host.setHosting(false)
    for _ in 0..<30 { await Task.yield() }
    XCTAssertFalse(host.snapshot.active)
    let hello = try XCTUnwrap(link.requests.last(where: { $0.0 == .voiceHello }))
    XCTAssertEqual(try V3.fields(hello.1)[1]?.first, 0)
    host.stop()
    XCTAssertNil(link.mediaSink)
  }
  @MainActor func testIntercomRelayAudioRecordingWrapAndOwnerPreemption() throws {
    let data = V3.tlv(1, Data([7])) + V3.tlv(2, Data([1,2,3,4,5,6]))
      + V3.tlv(7, codec.bytes + Data([2, 80])) + V3.tlv(8, V3.u32(1))
    let info = try VoiceHello(data), relay = FakeRelay()
    let session = IntercomSession(info: info, pair: 1, relay: relay)
    var down: [SequencedAudio] = []
    session.control = { _, _, _, _, done in done(true) }
    session.downlink = { down += $0 }
    session.start(); defer { session.close() }
    relay.onMessage?(IntercomProtocol.header(1, .registered) + Data([0,1,0,0,0,0,0,0]))
    XCTAssertTrue(session.registered)
    session.deviceEvent([1: Data([0x20])])
    relay.onMessage?(IntercomProtocol.header(1, .alive) + Data([0,1,0,0,0,0,0,0]))
    let invite = try XCTUnwrap(relay.sent.last(where: { $0.count > 9 && [UInt8]($0)[4] == 0x10 }))
    let callID = try IntercomProtocol.parseHeader(invite).call
    relay.onMessage?(IntercomProtocol.signal(1, callID, .init(kind: 3, sequence: 1, codecs: [codec])))
    XCTAssertEqual(session.state, 5)
    session.media(.init(sid: 0xC3, sequence: 1, gap: false, timestamp: nil, frames: [Data([1]), Data([2])]))
    let uplink = try XCTUnwrap(relay.sent.last(where: { $0.count > 9 && [UInt8]($0)[4] == 0x20 }))
    XCTAssertEqual(try IntercomProtocol.parseMedia(uplink).1.count, 2)
    let expected = [SequencedAudio(sequence: 32, data: Data([9]))]
    relay.onMessage?(try IntercomProtocol.media(1, callID, 1, expected))
    XCTAssertEqual(down, expected)
    session.deviceEvent([1: Data([0x30]), 3: V3.u32(123), 4: Data([1]), 5: V3.u16(20000), 6: Data([0])])
    session.media(.init(sid: 0xC7, sequence: 65535, gap: false, timestamp: 1000, frames: [Data([7])]))
    session.media(.init(sid: 0xC7, sequence: 0, gap: false, timestamp: 1020, frames: [Data([8])]))
    let rec = try XCTUnwrap(relay.sent.last(where: { $0.count >= 24 && [UInt8]($0)[4] == 0x31 }))
    XCTAssertEqual(V3.read32(rec, 16), 65536)
    XCTAssertEqual([UInt8](rec)[12], 2)
    session.setOwner(1)
    XCTAssertFalse(session.registered)
    XCTAssertTrue(relay.sent.contains { $0.count >= 8 && [UInt8]($0)[4] == 3 })
  }
  @MainActor func testFileDownloadResumesAndChecksWholeFileCRC() async throws {
    let link = FakeFileLink()
    let receiver = BLEFileTransfer(link: link); link.transfer = receiver
    let file = try DeviceFile(V3.u32(9) + Data([3]) + V3.u32(UInt32(link.file.count)) + V3.u32(7) + V3.u16(1) + Data([5]) + Data("a.mp3".utf8))
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let target = folder.appendingPathComponent("a.mp3")
    let part = target.appendingPathExtension("\(file.size)-7.part")
    try link.file.prefix(17).write(to: part)
    let result = try await receiver.receive(file, destination: target) { _ in }
    XCTAssertEqual(try Data(contentsOf: result), link.file)
    XCTAssertEqual(link.resume, 17)
    XCTAssertFalse(link.notifications.isEmpty)
    let last = try V3.fields(try XCTUnwrap(link.notifications.last))
    XCTAssertEqual(last[2].flatMap { V3.read32($0) }, UInt32(link.file.count))
  }
  @MainActor func testFileSendSlidingWindowAndResume() async throws {
    let link = FakeFileLink(); let transfer = BLEFileTransfer(link: link); link.transfer = transfer
    let fileID = try await transfer.send(type: 3, name: "a.mp3", data: link.file) { _ in }
    XCTAssertEqual(fileID, 999)
    XCTAssertEqual(link.written, link.file)
    XCTAssertGreaterThan(link.writes, 1)
  }
  @MainActor func testBadWholeFileCRCDiscardsPartial() async throws {
    let link = FakeFileLink(); link.badCRC = true
    let transfer = BLEFileTransfer(link: link); link.transfer = transfer
    let file = try DeviceFile(V3.u32(9) + Data([3]) + V3.u32(UInt32(link.file.count)) + V3.u32(7) + V3.u16(1) + Data([5]) + Data("a.mp3".utf8))
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let target = folder.appendingPathComponent("a.mp3")
    do { _ = try await transfer.receive(file, destination: target) { _ in }; XCTFail("CRC must fail") }
    catch { XCTAssertFalse(FileManager.default.fileExists(atPath: target.path)) }
    let part = target.appendingPathExtension("\(file.size)-7.part")
    XCTAssertEqual(try Data(contentsOf: part).count, 0)
    XCTAssertTrue(link.commands.contains(.fileAbort))
  }
  @MainActor func testFileCancellationSendsAbortOutsideCancelledTask() async throws {
    let link = FakeFileLink(); link.withholdData = true
    let transfer = BLEFileTransfer(link: link); link.transfer = transfer
    let file = try DeviceFile(V3.u32(9) + Data([3]) + V3.u32(UInt32(link.file.count)) + V3.u32(7) + V3.u16(1) + Data([5]) + Data("a.mp3".utf8))
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let task = Task { try await transfer.receive(file, destination: folder.appendingPathComponent("a.mp3")) { _ in } }
    for _ in 0..<10 { await Task.yield() }
    task.cancel()
    do { _ = try await task.value; XCTFail() } catch is CancellationError {} catch { XCTFail("\(error)") }
    XCTAssertTrue(link.commands.contains(.fileAbort))
  }
}

@MainActor private final class FakeRelay: RelayPort {
  var onMessage: ((Data) -> Void)?
  var sent: [Data] = []
  func send(_ data: Data) { sent.append(data) }
  func close() { onMessage = nil }
}
@MainActor private final class FakeVoiceLink: VoiceLink {
  var dataLimit = 244
  var notificationHandlers: [UInt8: (Data) -> Void] = [:]
  var mediaSink: ((Data) -> Bool)?
  var requests: [(V3.Command, Data)] = []
  var routeEventDuringHello = false
  func request(_ cmd: V3.Command, _ body: Data, timeout: TimeInterval) async throws -> Data {
    requests.append((cmd, body))
    if cmd == .voiceHello {
      if routeEventDuringHello { notificationHandlers[0x42]?(V3.tlv(1, Data([3])) + V3.tlv(11, Data([2]))) }
      return V3.tlv(1, Data([7])) + V3.tlv(2, Data([1,2,3,4,5,6])) + V3.tlv(8, V3.u32(1)) + V3.tlv(0x12, Data([1]))
    }
    return Data()
  }
  func writeData(_ data: Data) async throws {}
}
@MainActor private final class FakeFileLink: FileTransferLink {
  var capability: UInt32 = 3
  var dataLimit = 30
  var file = Data(0..<200)
  var written = Data(0..<5)
  var writes = 0
  var resume = 0
  weak var transfer: BLEFileTransfer?
  var notifications: [Data] = []
  var commands: [V3.Command] = []
  var badCRC = false
  var withholdData = false
  func request(_ cmd: V3.Command, _ body: Data, timeout: TimeInterval) async throws -> Data {
    try Task.checkCancellation()
    commands.append(cmd)
    switch cmd {
    case .fileUpStart:
      resume = Int(try V3.fields(body)[2].flatMap { V3.read32($0) } ?? 0)
      for offset in stride(from: resume, to: file.count, by: 11) {
        // Deliberately send before returning START to verify the early DATA buffer.
        if !withholdData { transfer?.feed(Data([1]) + V3.u32(UInt32(offset)) + file.subdata(in: offset..<min(offset + 11, file.count))) }
      }
      return V3.tlv(1, Data([1])) + V3.tlv(2, V3.u16(11)) + V3.tlv(4, Data([2]))
        + V3.tlv(5, V3.u32(UInt32(file.count))) + V3.tlv(6, V3.u32(FileCRC32.checksum(file) ^ (badCRC ? 1 : 0)))
    case .fileDownStart:
      return V3.tlv(1, Data([1])) + V3.tlv(2, V3.u16(4)) + V3.tlv(3, V3.u16(8)) + V3.tlv(5, V3.u32(5))
    case .fileDownEnd: return V3.tlv(1, V3.u32(999))
    default: return Data()
    }
  }
  func notify(_ cmd: V3.Command, _ body: Data) async throws { notifications.append(body) }
  func writeData(_ data: Data) async throws {
    let offset = Int(V3.read32(data, 1)!)
    XCTAssertEqual(offset, written.count)
    written.append(contentsOf: data.dropFirst(5)); writes += 1
    transfer?.feedPRN(V3.tlv(1, Data([1])) + V3.tlv(2, V3.u32(UInt32(written.count)))
      + V3.tlv(3, V3.u32(FileCRC32.accumulate(Data(written.dropFirst(5))))))
  }
}

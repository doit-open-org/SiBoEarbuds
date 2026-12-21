import XCTest
import Network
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
  func testIntercomPaddingDoesNotHideTruncationOrChangeOtherStreams() throws {
    let audio = VoiceFrames.Packet(sid: 0xC3, sequence: 65535, gap: false, timestamp: 42, frames: [Data([1,2]), Data([3])])
    let bytes = try VoiceFrames.encode(audio)
    XCTAssertEqual(try VoiceFrames.parse(bytes + Data([0,0])), audio)
    XCTAssertThrowsError(try VoiceFrames.parse(Data(bytes.dropLast())))
    for sid: UInt8 in [0xC1,0xC7] {
      XCTAssertThrowsError(try VoiceFrames.parse(Data([sid]) + bytes.dropFirst() + Data([0,0])))
    }
    let frames = [SequencedAudio(sequence: 42, data: Data([1,2]))]
    let packet = try IntercomProtocol.media(1, 7, 4, frames)
    XCTAssertEqual(try IntercomProtocol.parseMedia(packet + Data([0,0])).1, frames)
  }
  func testIntercomAnswerWithoutMediaStillTimesOut() {
    var call = IntercomCall(); call.offers = [codec]
    _ = call.receive(callID: 1, signal: .init(kind: 1, sequence: 1, codecs: [codec]), now: 0)
    _ = call.ringResult(callID: 1, ok: true, now: 0)
    _ = call.answer(now: 1)
    _ = call.poll(now: 5.99)
    XCTAssertEqual(call.state, 4)
    let end = call.poll(now: 6)
    XCTAssertTrue(end.contains { if case .ended(9) = $0 { return true }; return false })
    XCTAssertEqual(call.state, 0)
  }
  @MainActor func testOnlyStandaloneIntercomActionsSkipReadback() {
    for action: UInt8 in [1,2,3] {
      XCTAssertEqual(DeviceLink.intercomAction(V3.dpEnum(99, action)), action)
    }
    XCTAssertNil(DeviceLink.intercomAction(V3.dpEnum(99, 0)))
    XCTAssertNil(DeviceLink.intercomAction(V3.dpBool(99, true)))
    XCTAssertNil(DeviceLink.intercomAction(V3.dpEnum(94, 1)))
    XCTAssertNil(DeviceLink.intercomAction(V3.dpBool(83, true) + V3.dpEnum(99, 2)))
  }
  @MainActor func testIntercomStatsDistinguishZeroFromMissingFrames() {
    let link = FakeVoiceLink()
    let host = VoiceHost(link: link, relayFactory: { FakeRelay() })
    host.start(net: true, hosting: true)
    defer { host.stop() }
    let stat = link.notificationHandlers[V3.Command.mediaStat.rawValue]
    let stream = V3.tlv(1, Data([0xC3]))
    stat?(stream + V3.tlv(2, V3.u32(0)) + V3.tlv(3, V3.u32(0)) + V3.tlv(4, V3.u32(0)))
    XCTAssertEqual(host.snapshot.streams[0xC3], "0 帧 · 丢失 0 · 丢弃 0")
    stat?(stream + V3.tlv(2, V3.u16(0)))
    XCTAssertEqual(host.snapshot.streams[0xC3], "— 帧 · 丢失 — · 丢弃 —")
    stat?(stream + V3.tlv(2, V3.u32(100)) + V3.tlv(4, V3.u32(3)))
    XCTAssertEqual(host.snapshot.streams[0xC3], "100 帧 · 丢失 — · 丢弃 3")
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
  @MainActor func testCallRecordingEventsOnlyRefreshCalls() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    let link = FakeVoiceLink(), relay = FakeRelay()
    link.routeEventDuringHello = true
    let host = VoiceHost(link:link,relayFactory:{relay})
    let recorder = LocalCallRecorder(folder:folder) { _ in }
    host.makeRecorder = { recorder }
    var changes = [Bool]()
    host.onCallRecordingChanged = { changes.append(recorder.recordingCall) }
    host.start(net:true,hosting:true)
    defer { host.stop() }
    for _ in 0..<30 { await Task.yield() }
    XCTAssertTrue(host.active)
    for kind: UInt8 in [1,0] {
      let id = V3.tlv(3,V3.u32(UInt32(kind) + 1))
      let start = V3.tlv(1,Data([0x30])) + V3.tlv(2,Data([1])) + V3.tlv(4,Data([1]))
      link.notificationHandlers[0x42]?(start + id + V3.tlv(0x10,Data([kind])))
      link.notificationHandlers[0x42]?(V3.tlv(1,Data([0x31])) + id)
      if kind == 1 { XCTAssertTrue(changes.isEmpty) }
    }
    XCTAssertEqual(changes,[true,false])
    XCTAssertFalse(link.requests.contains { $0.0 == .dpSet })
  }
  @MainActor func testHelloRouteEventWinsOverStaleResponseAndYield() async throws {
    let link = FakeVoiceLink(), relay = FakeRelay()
    let host = VoiceHost(link: link, relayFactory: { relay })
    link.routeEventDuringHello = true
    host.start(net: true, hosting: true)
    for _ in 0..<30 { await Task.yield() }
    XCTAssertTrue(host.snapshot.hello); XCTAssertTrue(host.snapshot.active); XCTAssertEqual(host.snapshot.route, 2)
    let request = try XCTUnwrap(link.requests.first(where:{ $0.0 == .voiceHello }))
    XCTAssertEqual(try V3.fields(request.1)[1]?.first,0x0F)
    for role: UInt8 in [0,1] {
      let caption = V3.tlv(1,Data([0x15])) + V3.tlv(0x11,Data([role])) + V3.tlv(0x12,Data("你好".utf8))
      link.notificationHandlers[0x42]?(caption)
    }
    XCTAssertEqual(host.snapshot.subtitles.map(\.user),[true,false])
    XCTAssertEqual(host.snapshot.subtitles.last?.text,"你好")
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
  @MainActor func testIntercomIncomingAnswerNeedsMatchingAudioFromCaller() async throws {
    try await checkIntercomAnswer(codecID: 1, params: "013E8000C8", frameSize: 40)
    try await checkIntercomAnswer(codecID: 4, params: "04FA00004B", frameSize: 60)
  }
  @MainActor private func checkIntercomAnswer(codecID: UInt8, params: String, frameSize: Int) async throws {
    let codec = codecID == 1 ? self.codec : IntercomCodec(id: 4, bitrate: 64000, frameDms: 75)
    let hello = V3.tlv(1, Data([2])) + V3.tlv(7, codec.bytes + Data([2,80])) + V3.tlv(8, V3.u32(1))
    let a = FakeVoiceLink(), b = FakeVoiceLink(), out = FakeRelay(), incoming = FakeRelay()
    a.hello = hello + V3.tlv(2, Data([1,2,3,4,5,6]))
    b.hello = hello + V3.tlv(2, Data([1,2,3,4,5,7]))
    let writtenA = expectation(description: "主叫收到耳机下行数据")
    let writtenB = expectation(description: "被叫收到耳机下行数据")
    var audioA = Data(), audioB = Data()
    a.onWrite = { audioA = $0; writtenA.fulfill() }
    b.onWrite = { audioB = $0; writtenB.fulfill() }
    let caller = VoiceHost(link: a, relayFactory: { out })
    let callee = VoiceHost(link: b, relayFactory: { incoming })
    caller.start(net: true, hosting: true); callee.start(net: true, hosting: true)
    defer { caller.stop(); callee.stop() }
    for _ in 0..<30 { await Task.yield() }
    let ack = Data([0,1,0,0,0,0,0,0])
    for relay in [out, incoming] { relay.onMessage?(IntercomProtocol.header(1,.registered) + ack) }
    a.notificationHandlers[0x42]?(V3.tlv(1,Data([0x20])))
    out.onMessage?(IntercomProtocol.header(1,.alive) + ack)
    let invite = try XCTUnwrap(out.sent.last)
    let call = try IntercomProtocol.parseHeader(invite).call
    incoming.onMessage?(invite)
    for _ in 0..<30 { await Task.yield() }
    XCTAssertEqual(callee.snapshot.call, 3)
    out.onMessage?(try XCTUnwrap(incoming.sent.last))
    XCTAssertEqual(caller.snapshot.call, 2)
    b.notificationHandlers[0x42]?(V3.tlv(1,Data([0x21])))
    out.onMessage?(try XCTUnwrap(incoming.sent.last))
    XCTAssertEqual(caller.snapshot.call, 5)
    XCTAssertEqual(callee.snapshot.call, 4)
    let frames = [Data(repeating: 7, count: frameSize), Data(repeating: 8, count: frameSize)]
    let up = try VoiceFrames.encode(.init(sid: 0xC3, sequence: 65535, gap: false, timestamp: nil, frames: frames))
    XCTAssertEqual(a.mediaSink?(up + Data([0,0])), true)
    let media = try XCTUnwrap(out.sent.last(where: { $0[4] == 0x20 }))
    let parsed = try IntercomProtocol.parseMedia(media)
    XCTAssertEqual(parsed.1.map(\.sequence), [65535,0])
    XCTAssertEqual(parsed.1.map(\.data), frames)
    // 其他通话、错码、截断和空包不能触发接通。
    incoming.onMessage?(try IntercomProtocol.media(1, call &+ 1, codecID, parsed.1))
    incoming.onMessage?(try IntercomProtocol.media(1, call, codecID == 1 ? 4 : 1, parsed.1))
    incoming.onMessage?(Data(media.dropLast()))
    incoming.onMessage?(IntercomProtocol.header(1,.media,call) + Data([codecID,0]))
    XCTAssertEqual(callee.snapshot.call, 4)
    incoming.onMessage?(media + Data([0,0]))
    for _ in 0..<30 { await Task.yield() }
    XCTAssertEqual(callee.snapshot.call, 5)
    // 对照 Android Frames.buildIcCtrl，只有每次随机生成的呼叫编号需要替换。
    let id = String(format: "%04X", call)
    let active = "0100010502000100040002\(id)030005\(params)"
    XCTAssertEqual(a.requests.filter { $0.0 == .intercomControl }.map { $0.1.hex },
      ["0100010102000100040002\(id)", "0100010202000100040002\(id)", active])
    XCTAssertEqual(b.requests.filter { $0.0 == .intercomControl }.map { $0.1.hex },
      ["0100010302000100040002\(id)030005\(params)", "0100010402000100040002\(id)030005\(params)", active])
    XCTAssertEqual(b.mediaSink?(up), true)
    out.onMessage?(try XCTUnwrap(incoming.sent.last(where: { $0[4] == 0x20 })))
    await fulfillment(of: [writtenA, writtenB], timeout: 2)
    for bytes in [audioA,audioB] {
      let down = try VoiceFrames.parse(bytes)
      XCTAssertEqual(down.sid, 0xC4)
      XCTAssertEqual(down.sequence, 65535)
      XCTAssertEqual(down.frames, frames)
    }
    b.notificationHandlers[0x42]?(V3.tlv(1,Data([0x23])))
    out.onMessage?(try XCTUnwrap(incoming.sent.last))
    for host in [caller,callee] {
      XCTAssertEqual(host.snapshot.call, 0)
      XCTAssertEqual(host.snapshot.rx, 2)
      XCTAssertEqual(host.snapshot.tx, 2)
    }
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
    session.setOwner(3)
    XCTAssertFalse(session.registered)
    session.setOwner(0)
    relay.onMessage?(IntercomProtocol.header(1,.registered) + Data([0,1,0,0,0,0,0,0]))
    XCTAssertTrue(session.registered)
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
  var hello: Data?
  var onWrite: ((Data) -> Void)?
  func request(_ cmd: V3.Command, _ body: Data, timeout: TimeInterval) async throws -> Data {
    requests.append((cmd, body))
    if cmd == .voiceHello {
      if let hello { return hello }
      if routeEventDuringHello { notificationHandlers[0x42]?(V3.tlv(1, Data([3])) + V3.tlv(11, Data([2]))) }
      return V3.tlv(1, Data([7])) + V3.tlv(2, Data([1,2,3,4,5,6])) + V3.tlv(8, V3.u32(1)) + V3.tlv(0x12, Data([1]))
    }
    return Data()
  }
  func writeData(_ data: Data) async throws { onWrite?(data) }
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

// 只响应测试会话，禁止请求落到真实 AI 接口。
private final class AIServiceFixture: URLProtocol {
  static var reply: ((URLRequest) -> [String:Any])?
  override class func canInit(with request:URLRequest) -> Bool { true }
  override class func canonicalRequest(for request:URLRequest) -> URLRequest { request }
  override func startLoading() {
    guard let response = Self.reply?(request), let url = request.url,
      let http = HTTPURLResponse(url:url,statusCode:200,httpVersion:nil,headerFields:nil),
      let json = try? JSONSerialization.data(withJSONObject:response)
    else { client?.urlProtocol(self,didFailWithError:URLError(.badServerResponse)); return }
    client?.urlProtocol(self,didReceive:http,cacheStoragePolicy:.notAllowed)
    client?.urlProtocol(self,didLoad:json)
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}

final class AiHistoryTests: XCTestCase {
  @MainActor func testHistoryAcceptsAndroidPageFormats() throws {
    let row = ["ask": "提问", "answer": "回答"]
    for key in ["items", "records", "list", "chat_history", "histories", "data"] {
      let result = try AiService.historyPage(["data": [key: [row], "total": 21]], page: 1)
      XCTAssertEqual(result.records.first?.answer, "回答", key)
      XCTAssertTrue(result.hasMore, key)
    }
    XCTAssertEqual(try AiService.historyPage([row], page: 1).records.count, 1)
    XCTAssertFalse(try AiService.historyPage(["data": [row], "total": 21], page: 2).hasMore)
    XCTAssertTrue(try AiService.historyPage(["items": [row], "has_more": true], page: 1).hasMore)
    XCTAssertFalse(try AiService.historyPage(["items": [row], "total_page": 1, "has_more": true], page: 1).hasMore)
  }

  @MainActor func testHistoryOrdersAndDeduplicatesWithoutCollapsingNullIDs() throws {
    let raw = Data(#"""
    [
      {"id":null,"ask":"第三问","answer":null,"create_time":"2026-10-16 15:23:00"},
      {"id":10,"ask":"第二问","answer":"初稿","create_time":1792135320000},
      {"id":2,"ask":"第一问","answer":"一","create_time":"2026-10-16 15:22:00"},
      {"id":10,"ask":"第二问","answer":"更新","create_time":1792135320},
      {"id":null,"ask":"更早","answer":"零","create_time":1792135200},
      {"ask":"更早","answer":"零","create_time":1792135200}
    ]
    """#.utf8)
    let records = try AiService.historyPage(JSONSerialization.jsonObject(with: raw), page: 1).records
    XCTAssertEqual(records.map(\.ask), ["更早", "第一问", "第二问", "第三问"])
    XCTAssertEqual(records.map(\.answer), ["零", "一", "更新", ""])
  }

  @MainActor private func service(_ handler: @escaping (URLRequest) -> [String: Any]) -> AiService {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [AIServiceFixture.self]
    AIServiceFixture.reply = handler
    let store = DeviceRepository(demo: false)
    let device = SavedDevice(mac: "11:22:33:44:55:66", pid: "EARP02", aiDeviceID: "ab123456789012345678")
    store.devices = [device]
    return AiService(mac: device.mac, store: store, ble: nil, session: URLSession(configuration: config), aiBase: "https://voice.example.org")
  }

  override func tearDown() {
    AIServiceFixture.reply = nil
    super.tearDown()
  }

  @MainActor func testHistoryReadsDP75DirectlyAndKeepsPageOnError() async {
    var pages = [String]()
    let ai = service { request in
      XCTAssertEqual(request.httpMethod, "GET")
      XCTAssertEqual(request.url?.path, "/api/v1/chat_history/page/AB123456789012345678")
      XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
      pages.append(request.url?.query ?? "")
      switch pages.count {
      case 1: return ["data": ["histories": [["id": 2, "ask": "新", "answer": "二"]], "total": 21]]
      case 2: return ["data": ["unexpected": []]]
      default: return ["data": [["id": 1, "ask": "旧", "answer": "一"], ["id": 2, "ask": "新", "answer": "二"]], "total": 21]
      }
    }
    await ai.loadHistory(reset: true)
    XCTAssertEqual(ai.history.map(\.ask), ["新"])
    XCTAssertTrue(ai.hasMore)
    await ai.loadHistory()
    XCTAssertFalse(ai.error.isEmpty)
    XCTAssertEqual(ai.history.map(\.ask), ["新"])
    await ai.loadHistory()
    XCTAssertEqual(ai.history.map(\.ask), ["旧", "新"])
    XCTAssertFalse(ai.hasMore)
    XCTAssertTrue(ai.error.isEmpty)
    XCTAssertEqual(pages, ["page=1&page_size=20", "page=2&page_size=20", "page=2&page_size=20"])
  }

  @MainActor func testHistoryDistinguishesInvalidUnregisteredAndEmptyResults() async {
    var responses: [[String: Any]] = [
      ["data": ["unknown": []]], ["data": ["histories": [["ask": "缺字段"]]]],
      ["code": 404], ["data": ["histories": []]]
    ]
    let ai = service { _ in responses.removeFirst() }
    for expected in ["error", "error", "unregistered", "ready"] {
      await ai.loadHistory(reset: true)
      XCTAssertEqual(ai.state, expected)
      XCTAssertEqual(ai.error.isEmpty, expected == "ready")
      XCTAssertTrue(ai.history.isEmpty)
    }
  }
}

final class JoyInsideTests: XCTestCase {
  private let mac = "11:22:33:44:55:66"
  private func hello() throws -> VoiceHello {
    var data = V3.tlv(1,Data([1])) + V3.tlv(2,Data([0x11,0x22,0x33,0x44,0x55,0x66]))
    data += V3.tlv(4,Data("B0011122334455667788".utf8))
    data += V3.tlv(6,Data([1,0x3E,0x80,40]))
    data += V3.tlv(10,Data("test-product".utf8))
    return try VoiceHello(data)
  }
  func testVoiceGrantRequiresBothFields() throws {
    XCTAssertThrowsError(try JoyInsideSession.Grant([:]))
    XCTAssertThrowsError(try JoyInsideSession.Grant(["botId":"example"]))
    XCTAssertThrowsError(try JoyInsideSession.Grant(["accessToken":"example"]))
    XCTAssertThrowsError(try JoyInsideSession.Grant(["botId":"example","accessToken":"bad\nvalue"]))
    let grant = try JoyInsideSession.Grant(["botId":"demo","accessToken":"fixture"])
    XCTAssertEqual(grant.bot, "demo")
    XCTAssertEqual(grant.token, "fixture")
  }
  @MainActor func testJoyWireFormatPreservesOpusAndSeparatesProviders() throws {
    let info = try hello()
    XCTAssertNil(XiaozhiSession.otaHeaders(info)["Product-Id"])
    XCTAssertNil(XiaozhiSession.otaHeaders(info)["Role-Id"])
    let config = JoyInsideSession.audioConfiguration(info,mp3:false)
    let input = try XCTUnwrap(config["input"] as? [String:Any])
    let output = try XCTUnwrap(config["output"] as? [String:Any])
    XCTAssertNil(config["binary"])
    XCTAssertEqual(input["binary"] as? Bool,true)
    XCTAssertEqual(output["binary"] as? Bool,false)
    XCTAssertEqual(output["frameSizeMs"] as? String,"40")
    let mp3 = JoyInsideSession.audioConfiguration(info,mp3:true)["output"] as? [String:Any]
    XCTAssertEqual(mp3?["codec"] as? String,"mp3")
    XCTAssertNil(mp3?["frameSizeMs"])
  }
  @MainActor func testAudioIsNotDecodedAsUTF8AndInterruptedRoundIsIgnored() throws {
    let chat = JoyInsideSession(info:try hello())
    var frames = [Data](), controls = [UInt8]()
    chat.downlink = { frames.append($0) }
    chat.control = { code,_ in controls.append(code) }
    let bytes = Data([0xff,0xfe,0,0x80])
    func packet(_ round:String) -> URLSessionWebSocketTask.Message {
      .string(#"{"contentType":"TTS","content":{"roundId":"\#(round)","audioBase64":"\#(bytes.base64EncodedString())"}}"#)
    }
    chat.receive(packet("first"))
    chat.abort()
    chat.receive(packet("first"))
    chat.receive(packet("second"))
    chat.receive(.string(#"{"contentType":"EVENT","content":{"roundId":"first","eventType":"TTS_COMPLETE"}}"#))
    XCTAssertEqual(controls,[2,2])
    chat.receive(.data(bytes))
    chat.receive(.string(#"{"contentType":"TTS","content":{"roundId":"second","finish":true}}"#))
    XCTAssertEqual(controls,[2,2,3])
    XCTAssertEqual(frames,[bytes,bytes,bytes])
    chat.receive(.string(#"{"contentType":"TTS","content":{"audioBase64":"!"}}"#))
    XCTAssertEqual(controls.last,5)
    XCTAssertTrue(chat.error.contains("编码"))
  }
  @MainActor func testJoyAudioThroughSystemWebSocket() async throws {
    // 只监听模拟器回环地址，走 URLSession 真正的分帧及 UTF-8 校验，不使用线上授权。
    let options = NWParameters.tcp
    options.requiredLocalEndpoint = .hostPort(host:.ipv4(.loopback),port:.any)
    options.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(),at:0)
    let listener = try NWListener(using:options)
    let ready = expectation(description:"启动本机语音服务")
    listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
    let bytes = Data([0xff,0x81,0x80,0xfe])
    let text = #"{"contentType":"TTS","content":{"roundId":"语音","audioBase64":"\#(bytes.base64EncodedString())"}}"#
    listener.newConnectionHandler = { connection in
      connection.start(queue:.main)
      connection.receiveMessage { _,_,_,_ in connection.cancel() }
      for (opcode,data) in [(NWProtocolWebSocket.Opcode.text,Data(text.utf8)),(.binary,bytes)] {
        let context = NWConnection.ContentContext(identifier:"测试",metadata:[NWProtocolWebSocket.Metadata(opcode:opcode)])
        connection.send(content:data,contentContext:context,isComplete:true,completion:.idempotent)
      }
    }
    listener.start(queue:.main)
    defer { listener.cancel() }
    await fulfillment(of:[ready],timeout:5)
    let port = try XCTUnwrap(listener.port)
    let url = try XCTUnwrap(URL(string:"ws://127.0.0.1:\(port.rawValue)/"))
    let socket = URLSession.shared.webSocketTask(with:url)
    socket.resume()
    let deadline = Task {
      try await Task.sleep(nanoseconds:5_000_000_000)
      socket.cancel()
    }
    defer { deadline.cancel(); socket.cancel(with:.normalClosure,reason:nil) }
    let chat = JoyInsideSession(info:try hello())
    var received = [Data]()
    chat.downlink = { received.append($0) }
    for _ in 0..<2 { chat.receive(try await socket.receive()) }
    XCTAssertEqual(received,[bytes,bytes])
  }

  @MainActor func testMp3TextDownlinkSplitsAtBLELimitAndDrainsBeforeStop() throws {
    let chat = JoyInsideSession(info:try hello())
    chat.downFrameMax = 3
    var frames = [Data](), controls = [UInt8]()
    var drained: (() -> Void)?
    chat.control = { code,_ in controls.append(code) }
    chat.downlink = { frames.append($0) }
    chat.whenDrained = { drained = $0 }
    chat.open(mcp:true,downCodec:0x10)
    defer { chat.close() }
    let data = Data([0xff,0xFB,0x88,0x20,0x18,0x79,0x80])
    chat.receive(.string(#"{"contentType":"TTS","content":{"audioBase64":"\#(data.base64EncodedString())","finish":true}}"#))
    XCTAssertEqual(frames.map(\.count),[3,3,1])
    XCTAssertEqual(frames.reduce(Data(),+),data)
    XCTAssertEqual(controls,[2])
    drained?()
    XCTAssertEqual(controls,[2,3])
  }
}

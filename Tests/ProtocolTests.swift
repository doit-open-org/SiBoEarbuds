import XCTest

#if SWIFT_PACKAGE
import SiBoProtocol
#else
@testable import SiBoEarbuds
#endif

final class ProtocolTests: XCTestCase {
  func testAdvertisement() {
    let input = Data(
      [0x30] + Array("EARP02".utf8) + [0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x01, 83])
    let ad = V3.advertisement(input)
    XCTAssertEqual(ad?.pid, "EARP02")
    XCTAssertEqual(ad?.mac, "11:22:33:44:55:66")
    XCTAssertEqual(ad?.battery, 83)
    XCTAssertTrue(ad?.bound ?? false)
    XCTAssertNil(V3.advertisement(Data(input.prefix(14))))
  }
  func testTLVAndDP() throws {
    let data = V3.tlv(1, Data([3])) + V3.tlv(2, Data([0xaa, 0xbb]))
    let tlvs = try V3.parseTLV(data)
    XCTAssertEqual(tlvs.count, 2)
    XCTAssertEqual(tlvs[1].1, Data([0xaa, 0xbb]))
    XCTAssertThrowsError(try V3.parseTLV(Data([1, 0, 3, 4])))
    let values = try V3.parseDP(V3.dpInt(69, 0xF123_4567) + V3.dpBool(73, true))
    XCTAssertEqual(values[69]?.number, Int(Int32(bitPattern: 0xF123_4567)))
    XCTAssertEqual(values[73]?.boolValue, true)
  }
  func testFragmentAndReassembly() throws {
    let packet = V3.packet(type: 0, command: 0x20, sequence: 9, body: Data(0..<100))
    let fragments = try V3.fragments(packet, packetID: 42, writeLimit: 20)
    XCTAssertEqual(fragments.first?.first, 0x6a)
    XCTAssertEqual(fragments.last?.first, 0xaa)
    var rx = V3Reassembler()
    var result: Data?
    for f in fragments { result = rx.feed(f) ?? result }
    XCTAssertEqual(result, packet)
    var broken = V3Reassembler()
    XCTAssertNil(broken.feed(fragments[0]))
    XCTAssertNil(broken.feed(fragments[2]))
    XCTAssertNil(broken.feed(fragments.last!))
    XCTAssertGreaterThan(broken.failures, 0)
  }
  func testResultValidation() throws {
    let p = try V3Packet(Data([0x31, 0x21, 0x10, 0, 0, 1, 0, 0x40, 1]))
    XCTAssertEqual(try p.result(), Data([0x40, 1]))
    XCTAssertThrowsError(try V3Packet(Data([0x31, 0x21, 1, 0, 0, 1, 4])).result())
  }
  func testVoiceFrames() throws {
    let input = VoiceFrames.Packet(
      sid: 0xc1, sequence: 65535, gap: true, timestamp: 1234,
      frames: [Data([1, 2, 3]), Data([4, 5])])
    let bytes = try VoiceFrames.encode(input)
    XCTAssertEqual(try VoiceFrames.parse(bytes), input)
    XCTAssertEqual(VoiceFrames.sequenceDifference(0, 65535), 1)
    XCTAssertThrowsError(try VoiceFrames.parse(Data(bytes.dropLast())))
  }
  #if !SWIFT_PACKAGE
  @MainActor func testAccountAndIdentity() {
    XCTAssertEqual(
      Cloud.normalizeKey("bk_0000-0000-0000-0000-0000-0000-0000"),
      "bk_0000-0000-0000-0000-0000-0000-0000")
    XCTAssertTrue(AiService.valid("12345678665544332211", mac: "11:22:33:44:55:66"))
    XCTAssertTrue(AiService.valid("12345678112233445566", mac: "11:22:33:44:55:66"))
    XCTAssertFalse(AiService.valid("invalid", mac: "11:22:33:44:55:66"))
  }
  #endif
  func testBatteryExchange() throws {
    let request = V3.packet(type: 0, command: V3.Command.dpGet.rawValue, sequence: 1,
      body: V3.tlv(1, Data([64, 65])))
    XCTAssertEqual(try V3.fragments(request, packetID: 1, writeLimit: 20),
      [Data([0xc1, 0, 0x30, 0x21, 1, 1, 0, 2, 0x40, 0x41])])
    var rx = V3Reassembler()
    XCTAssertNil(rx.feed(Data([0x42, 0, 0x31, 0x21, 1, 0, 0, 1, 0, 64, 2, 0, 4, 0, 0, 0, 84, 65, 2, 0])))
    let bytes = try XCTUnwrap(rx.feed(Data([0x82, 1, 4, 255, 255, 255, 255])))
    let response = try V3Packet(bytes)
    XCTAssertEqual(response.sequence, 1)
    XCTAssertEqual(try V3.parseDP(response.result()), [64: .int(84), 65: .int(-1)])
  }
  func testOriginalSourceFixtures() throws {
    struct Vectors: Decodable {
      let control: [Control]
      let voice: [Voice]
    }
    struct Control: Decodable {
      let cmd: UInt8, seq: UInt8, limit: Int, pktid: UInt8
      let body: [UInt8], packet: [UInt8], fragments: [[UInt8]]
    }
    struct Voice: Decodable {
      let sid: UInt8, seq: UInt16
      let gap: Bool
      let ts: UInt32?
      let frames: [[UInt8]], packet: [UInt8]
    }
    #if SWIFT_PACKAGE
    let fixtures = Bundle.module
    #else
    let fixtures = Bundle(for: ProtocolTests.self)
    #endif
    let url = try XCTUnwrap(
      fixtures.url(forResource: "vectors", withExtension: "json"))
    let v = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: url))
    XCTAssertEqual(v.control.count, 800)
    XCTAssertEqual(v.voice.count, 200)
    for item in v.control {
      let packet = V3.packet(type: 0, command: item.cmd, sequence: item.seq, body: Data(item.body))
      XCTAssertEqual(packet, Data(item.packet))
      let parts = try V3.fragments(packet, packetID: item.pktid, writeLimit: item.limit)
      XCTAssertEqual(parts, item.fragments.map { Data($0) })
      var rx = V3Reassembler()
      var result: Data?
      for part in parts { if let complete = rx.feed(part) { result = complete } }
      XCTAssertEqual(result, packet)
    }
    for item in v.voice {
      let p = VoiceFrames.Packet(
        sid: item.sid, sequence: item.seq, gap: item.gap, timestamp: item.ts,
        frames: item.frames.map { Data($0) })
      let encoded = try VoiceFrames.encode(p)
      XCTAssertEqual(encoded, Data(item.packet))
      XCTAssertEqual(try VoiceFrames.parse(encoded), p)
    }
  }
}

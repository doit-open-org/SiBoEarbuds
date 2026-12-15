import Foundation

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
let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
let vectors = try JSONDecoder().decode(Vectors.self, from: data)
var checks = 0
func require(_ condition: @autoclosure () -> Bool, _ name: String) {
  checks += 1
  if !condition() {
    fputs("FAIL: \(name)\n", stderr)
    exit(1)
  }
}
for v in vectors.control {
  let packet = V3.packet(type: 0, command: v.cmd, sequence: v.seq, body: Data(v.body))
  require(packet == Data(v.packet), "L2")
  let fragments = try V3.fragments(packet, packetID: v.pktid, writeLimit: v.limit)
  require(fragments == v.fragments.map { Data($0) }, "L1")
  var rx = V3Reassembler()
  var result: Data?
  for f in fragments { if let completed = rx.feed(f) { result = completed } }
  require(result == packet, "reassembly")
  let p = try V3Packet(packet)
  require(
    p.type == 0 && p.command == v.cmd && p.sequence == v.seq && p.body == Data(v.body), "L2 decode")
}
for v in vectors.voice {
  let p = VoiceFrames.Packet(
    sid: v.sid, sequence: v.seq, gap: v.gap, timestamp: v.ts, frames: v.frames.map { Data($0) })
  let encoded = try VoiceFrames.encode(p)
  require(encoded == Data(v.packet), "voice encode")
  let decoded = try VoiceFrames.parse(encoded)
  require(decoded == p, "voice decode")
}
let ad = Data([0x30] + Array("EARP02".utf8) + [0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 1, 83])
require(V3.advertisement(ad)?.mac == "11:22:33:44:55:66", "advertisement")
require(V3.advertisement(Data(ad.prefix(14))) == nil, "truncated advertisement")
var bad = V3Reassembler()
require(bad.feed(Data([0x40, 0, 1, 2])) == nil, "start")
require(bad.feed(Data([0x80, 2, 3])) == nil, "sequence gap")
require(bad.failures > 0, "failure count")
let p = try V3Packet(Data([0x31, 0x21, 9, 0, 0, 1, 0, 1, 2]))
let result = try p.result()
require(result == Data([1, 2]), "response result")
do {
  _ = try V3.parseTLV(Data([1, 0, 2, 5]))
  require(false, "bad TLV accepted")
} catch { require(true, "bad TLV rejected") }
do {
  _ = try V3.parseDP(Data([64, 2, 0, 4, 0]))
  require(false, "bad DP accepted")
} catch { require(true, "bad DP rejected") }
require(VoiceFrames.sequenceDifference(0, 65535) == 1, "wrapped sequence")
print(
  "PASS: \(vectors.control.count) original mini-program CTRL vectors, \(vectors.voice.count) voice DATA vectors; \(checks) Swift assertions"
)

import Foundation
#if DEBUG
import OSLog
#endif

@MainActor final class IntercomSession {
  let info: VoiceHello
  private(set) var pair: UInt32
  private let relay: RelayPort
  private var call = IntercomCall()
  private var timer: Timer?
  private var closed = false
  private var net = true
  private var owner: UInt8 = 0
  private var presenceRunning = false
  private(set) var registered = false
  private(set) var peerOnline = false
  private var registrationNext: TimeInterval = 0
  private var backoff: TimeInterval = 2
  private var kaPending = false
  private var misses = 0
  private var dialDeadline: TimeInterval?
  private var dialWas = false
  private var up: [SequencedAudio] = []
  private var upAt: TimeInterval = 0
  private var bursts: [(Data, Int, TimeInterval)] = []
  private struct RecordingSession {
    var id: UInt32; var codec: UInt8; var frameUs: UInt16; var length: UInt8
    var directions: [UInt8: (next: Int64, start: UInt32)] = [:]
  }
  private var recordingSession: RecordingSession?
  private(set) var txFrames = 0
  private(set) var rxFrames = 0
  private(set) var recordingPackets = 0
  var recording: Bool { recordingSession != nil }
  var state: Int { call.state }
  var onChange: (() -> Void)?
  var pushNetwork: (() -> Void)?
  var downlink: (([SequencedAudio]) -> Void)?
  var control: ((Int, UInt8, IntercomCodec?, UInt16, @escaping (Bool) -> Void) -> Void)?
  private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
  #if DEBUG
  private static let log = Logger(subsystem: "org.example.SiBoEarbuds", category: "Intercom")
  private var traced = Set<String>()
  private var initialFrames = (tx: 0, rx: 0)
  #endif
  // 两端按临时通话编号对照。媒体路径每类只记一次，不记录对讲码、设备身份或音频。
  func trace(_ message: @autoclosure () -> String, once key: String? = nil, id: UInt16? = nil) {
    #if DEBUG
    if let key, !traced.insert(key).inserted { return }
    let line = "INTERCOM id=\(id ?? call.id) state=\(state) \(message())"
    Self.log.debug("\(line, privacy: .public)")
    #endif
  }
  init(info: VoiceHello, pair: UInt32, relay: RelayPort) {
    self.info = info; self.pair = pair; self.relay = relay
    call.offers = info.codecs
    relay.onMessage = { [weak self] data in self?.receive(data) }
  }
  func start() {
    guard !closed else { return }
    if net, owner != 1, owner != 3, !presenceRunning {
      presenceRunning = true; registered = false; peerOnline = false
      backoff = 2; registrationNext = now; misses = 0; kaPending = false
      pushNetwork?(); onChange?()
    }
    if timer == nil {
      timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
        Task { @MainActor in self?.tick() }
      }
    }
    tick()
  }
  private func sendDevice(_ type: IntercomProtocol.Kind) {
    relay.send(IntercomProtocol.device(pair, type, info.relayID))
  }
  private func stopPresence(unregister: Bool) {
    if unregister, registered { sendDevice(.unregister) }
    presenceRunning = false; registered = false; peerOnline = false; kaPending = false
    pushNetwork?(); onChange?()
  }
  func setNetwork(_ value: Bool) {
    net = value
    if value { start(); query() }
    else { actions(call.abort()); dialDeadline = nil; stopPresence(unregister: false) }
  }
  func setOwner(_ value: UInt8) {
    owner = value
    if value == 1 || value == 3 { stopPresence(unregister: true) }
    else if value == 0 { start() }
  }
  func setPair(_ value: UInt32) {
    guard pair != value else { return }
    actions(call.hangup(now: now)); stopPresence(unregister: true)
    // Finish old call's signaling using its original pair before re-registering.
    for b in bursts { relay.send(b.0) }; bursts = []
    pair = value; start()
  }
  func query() { if presenceRunning { sendDevice(.keepalive) } }
  func close() {
    guard !closed else { return }
    actions(call.hangup(now: now)); stopPresence(unregister: true)
    closed = true; timer?.invalidate(); timer = nil
    relay.close(); recordingSession = nil; bursts = []; up = []
  }
  private func push(_ state: Int, reason: UInt8 = 0, codec: IntercomCodec? = nil,
                    callID: UInt16? = nil, done: @escaping (Bool) -> Void = { _ in }) {
    control?(state, reason, codec, callID ?? call.id, done)
  }
  private func actions(_ list: [IntercomCall.Action]) {
    guard !closed else { return }
    for action in list {
      switch action {
      case .send(let id, let signal):
        trace("SIG_TX kind=\(signal.kind) reason=\(signal.reason)", id: id)
        relay.send(IntercomProtocol.signal(pair, id, signal))
      case .state(let state, let codec, let id):
        #if DEBUG
        if state == 1 || state == 3 {
          traced.removeAll()
          initialFrames = (txFrames,rxFrames)
        }
        #endif
        trace("STATE codec=\(codec?.id ?? 0) bitrate=\(codec?.bitrate ?? 0) dms=\(codec?.frameDms ?? 0) pktFrames=\(codec?.packetFrames ?? 0)", id: id)
        if state != 1 { dialDeadline = nil }
        if state >= 4 { up = [] }
        if state != 3 { push(state, codec: codec, callID: id) }
        if state == 3, dialWas { dialWas = false; actions(call.answer(now: now)) }
        onChange?()
      case .ended(let reason):
        #if DEBUG
        trace("END reason=\(reason) tx=\(txFrames - initialFrames.tx) rx=\(rxFrames - initialFrames.rx)")
        #endif
        up = []; push(0, reason: reason); onChange?()
      case .askRing(let id, let codec):
        dialWas = dialDeadline != nil; dialDeadline = nil
        push(3, codec: codec, callID: id) { [weak self] ok in
          guard let self = self, !self.closed else { return }
          self.actions(self.call.ringResult(callID: id, ok: ok, now: self.now))
        }
      }
    }
  }
  func deviceEvent(_ fields: [UInt8: Data]) {
    guard !closed else { return }
    if let event = fields[1]?.first, (0x20...0x23).contains(event) {
      trace("BLE_EVENT type=\(event) reason=\(fields[2]?.first ?? 0)")
    }
    switch fields[1]?.first ?? 0 {
    case 0x20:
      guard call.state == 0 else { return }
      if !registered { push(0, reason: 15) }
      else { dialDeadline = now + 1.5; query() }
    case 0x21: actions(call.answer(now: now))
    case 0x22: actions(call.reject(now: now))
    case 0x23:
      if dialDeadline != nil { dialDeadline = nil; push(0) }
      let reason = fields[2]?.first ?? 0
      actions(call.hangup(now: now, reason: reason == 1 ? 1 : 0,
        endReason: reason == 1 ? 13 : reason == 2 ? 12 : 0))
    case 0x30:
      guard let id = fields[3].flatMap({ V3.read32($0) }), let codec = fields[4]?.first,
        let frameUs = fields[5].flatMap({ V3.read16($0) }), frameUs > 0, let length = fields[6]?.first else { return }
      recordingSession = .init(id: id, codec: codec, frameUs: frameUs, length: length)
      repeatRecording(IntercomProtocol.recordingStart(pair, id: id, codec: codec, frameUs: frameUs, length: length))
    case 0x31:
      guard let id = fields[3].flatMap({ V3.read32($0) }), recordingSession?.id == id else { return }
      let counts = fields[7]?.count == 12 ? fields[7]! : Data(repeating: 0, count: 12)
      repeatRecording(IntercomProtocol.recordingEnd(pair, id: id, reason: fields[2]?.first ?? 0, counts: counts))
      recordingSession = nil
    default: break
    }
    onChange?()
  }
  private func repeatRecording(_ packet: Data) { relay.send(packet); bursts.append((packet, 2, now + 0.4)) }
  func media(_ packet: VoiceFrames.Packet) {
    if packet.sid == 0xC3, call.state == 5, let codec = call.codec {
      for (i, data) in packet.frames.enumerated() {
        let seq = packet.sequence &+ UInt16(i)
        if let first = up.first, seq != first.sequence &+ UInt16(up.count) { flushUp() }
        if up.isEmpty { upAt = now }
        up.append(.init(sequence: seq, data: data))
        if up.count >= codec.packetFrames { flushUp() }
      }
    } else if (0xC5...0xC7).contains(packet.sid), var rec = recordingSession {
      let direction = packet.sid - 0xC5
      var d = rec.directions[direction] ?? (Int64(packet.sequence), UInt32(clamping:
        max(0, Int64(packet.timestamp ?? 0) - Int64(packet.sequence) * Int64(rec.frameUs) / 1000)))
      let seq = d.next + Int64(VoiceFrames.sequenceDifference(packet.sequence, UInt16(truncatingIfNeeded: d.next)))
      guard seq >= d.next else { return }
      if let data = try? IntercomProtocol.recordingData(pair, id: rec.id, direction: direction, codec: rec.codec,
        length: rec.length, sequence: UInt32(truncatingIfNeeded: seq), start: d.start, frames: packet.frames) {
        relay.send(data); recordingPackets += 1
        d.next = seq + Int64(packet.frames.count); rec.directions[direction] = d; recordingSession = rec
      }
    }
  }
  private func flushUp() {
    guard !up.isEmpty, let codec = call.codec else { return }
    if let data = try? IntercomProtocol.media(pair, call.id, codec.id, up) {
      trace("MEDIA_TX frames=\(up.count) codec=\(codec.id)", once: "tx")
      relay.send(data); txFrames += up.count
    }
    up = []
  }
  private func receive(_ data: Data) {
    guard !closed else { return }
    guard let header = try? IntercomProtocol.parseHeader(data), header.pair == pair else {
      trace("UDP_DROP header/pair bytes=\(data.count)", once: "header")
      return
    }
    let b = [UInt8](data)
    switch header.kind {
    case .registered, .alive:
      guard presenceRunning, b.count >= 16, b[8] == 0 else { return }
      let changed = !registered || peerOnline != (b[9] != 0)
      registered = true; peerOnline = b[9] != 0; backoff = 2
      registrationNext = now + 25; misses = 0; kaPending = false
      if changed { pushNetwork?(); onChange?() }
      if dialDeadline != nil {
        dialDeadline = nil
        if peerOnline { actions(call.dial(now: now, callID: UInt16.random(in: 1...65535))) }
        else { push(0, reason: 14) }
      }
    case .signal:
      guard owner != 1, owner != 3, presenceRunning, let signal = try? IntercomProtocol.parseSignal(data) else { return }
      trace("SIG_RX kind=\(signal.kind) reason=\(signal.reason)", id: header.call)
      actions(call.receive(callID: header.call, signal: signal, now: now))
    case .media:
      guard header.call == call.id, call.state >= 4 else {
        trace("MEDIA_DROP call/state", once: "call"); return
      }
      guard let (codec, frames) = try? IntercomProtocol.parseMedia(data) else {
        trace("MEDIA_DROP malformed bytes=\(data.count)", once: "malformed"); return
      }
      guard codec == call.codec?.id else {
        trace("MEDIA_DROP codec=\(codec) expected=\(call.codec?.id ?? 0)", once: "codec"); return
      }
      trace("MEDIA_RX frames=\(frames.count) codec=\(codec)", once: "rx")
      actions(call.mediaReceived(callID: header.call, now: now))
      rxFrames += frames.count; downlink?(frames)
    default: break
    }
  }
  private func tick() {
    guard !closed else { return }
    let time = now
    if presenceRunning, time >= registrationNext {
      if !registered {
        sendDevice(.register); registrationNext = time + backoff; backoff = min(30, backoff * 2)
      } else {
        if kaPending { misses += 1 }
        if misses >= 3 {
          registered = false; peerOnline = false; kaPending = false; misses = 0
          registrationNext = time; pushNetwork?(); onChange?()
        } else { sendDevice(.keepalive); kaPending = true; registrationNext = time + 25 }
      }
    }
    actions(call.poll(now: time))
    if let deadline = dialDeadline, time >= deadline { dialDeadline = nil; push(0, reason: 5) }
    if !up.isEmpty, time - upAt >= 0.16 { flushUp() }
    for i in bursts.indices where time >= bursts[i].2 {
      relay.send(bursts[i].0); bursts[i].1 -= 1; bursts[i].2 = time + 0.4
    }
    bursts.removeAll { $0.1 <= 0 }
  }
}

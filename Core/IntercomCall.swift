import Foundation

/// Deterministic V2 relay call machine. All deadlines use the caller's monotonic clock.
struct IntercomCall {
  enum Action {
    case send(UInt16, IntercomProtocol.Signal)
    case state(Int, IntercomCodec?, UInt16)
    case ended(UInt8)
    case askRing(UInt16, IntercomCodec)
  }
  private(set) var state = 0
  private(set) var id: UInt16 = 0
  private(set) var codec: IntercomCodec?
  var offers: [IntercomCodec] = []
  private var sequence: UInt8 = 0
  private var deadline: TimeInterval = 0
  private var lastMedia: TimeInterval = 0
  private var retx: (IntercomProtocol.Signal, TimeInterval)?
  private var burst: (UInt16, IntercomProtocol.Signal, Int, TimeInterval)?
  private var ringAsk: (UInt16, IntercomCodec, UInt8)?
  private mutating func signal(_ kind: UInt8, reason: UInt8 = 0) -> IntercomProtocol.Signal {
    sequence &+= 1
    return .init(kind: kind, sequence: sequence,
      codecs: kind == 1 ? offers : kind == 3 ? codec.map { [$0] } ?? [] : [], reason: reason)
  }
  private mutating func transition(_ value: Int, seconds: TimeInterval, now: TimeInterval) -> [Action] {
    state = value; deadline = now + seconds
    return [.state(value, value >= 4 ? codec : nil, id)]
  }
  private mutating func end(_ reason: UInt8) -> [Action] {
    guard state != 0 else { return [] }
    state = 0; retx = nil; ringAsk = nil
    return [.ended(reason)]
  }
  mutating func dial(now: TimeInterval, callID: UInt16) -> [Action] {
    guard state == 0, !offers.isEmpty else { return [] }
    id = callID == 0 ? 1 : callID; codec = nil; ringAsk = nil
    let actions = transition(1, seconds: 5, now: now)
    retx = (signal(1), now)
    return actions + poll(now: now)
  }
  mutating func answer(now: TimeInterval) -> [Action] {
    guard state == 3 else { return [] }
    let actions = transition(4, seconds: 5, now: now)
    retx = (signal(3), now)
    return actions + poll(now: now)
  }
  private mutating func repeatSignal(_ kind: UInt8, reason: UInt8 = 0, now: TimeInterval) -> [Action] {
    let s = signal(kind, reason: reason)
    burst = (id, s, 2, now + 0.3)
    return [.send(id, s)]
  }
  mutating func reject(now: TimeInterval) -> [Action] {
    guard state == 3 else { return [] }
    return repeatSignal(4, now: now) + end(8)
  }
  mutating func hangup(now: TimeInterval, reason: UInt8 = 0, endReason: UInt8 = 0) -> [Action] {
    guard state != 0 else { ringAsk = nil; return [] }
    return repeatSignal(state <= 2 ? 5 : 6, reason: reason, now: now) + end(endReason)
  }
  mutating func abort(reason: UInt8 = 13) -> [Action] { burst = nil; ringAsk = nil; return end(reason) }
  private func pick(_ candidates: [IntercomCodec]) -> IntercomCodec? {
    for candidate in candidates {
      if let local = offers.first(where: { $0.matches(candidate) }) { return local }
    }
    return nil
  }
  mutating func ringResult(callID: UInt16, ok: Bool, now: TimeInterval) -> [Action] {
    guard let ask = ringAsk, ask.0 == callID else { return [] }
    ringAsk = nil
    guard ok, state == 0 else { return [] }
    id = ask.0; codec = ask.1
    return [.send(id, .init(kind: 2, sequence: ask.2))] + transition(3, seconds: 30, now: now)
  }
  mutating func receive(callID: UInt16, signal s: IntercomProtocol.Signal, now: TimeInterval) -> [Action] {
    if let ask = ringAsk, ask.0 == callID, s.kind == 5 || s.kind == 6 { ringAsk = nil; return [] }
    if s.kind == 1 {
      if state == 0 {
        guard ringAsk == nil else { return [] }
        guard let c = pick(s.codecs) else {
          return [.send(callID, .init(kind: 4, sequence: s.sequence, reason: 2))]
        }
        ringAsk = (callID, c, s.sequence)
        return [.askRing(callID, c)]
      }
      if state <= 2 {
        guard callID <= id else { return [] }
        guard let c = pick(s.codecs) else { return hangup(now: now, endReason: 11) }
        id = callID; codec = c; retx = nil; state = 3
        return answer(now: now)
      }
      if callID == id {
        return [.send(id, .init(kind: state == 3 ? 2 : 3, sequence: s.sequence,
          codecs: state == 3 ? [] : codec.map { [$0] } ?? []))]
      }
      return [.send(callID, .init(kind: 4, sequence: s.sequence, reason: 1))]
    }
    guard callID == id, state != 0 else { return [] }
    switch s.kind {
    case 2 where state == 1:
      retx = nil; return transition(2, seconds: 30, now: now)
    case 3 where state == 1 || state == 2 || state == 4:
      guard let c = pick(s.codecs) else { return hangup(now: now, endReason: 11) }
      codec = c; retx = nil; lastMedia = now
      return transition(5, seconds: 10, now: now)
    case 4 where state <= 2: return end(s.reason == 1 ? 4 : s.reason == 2 ? 11 : 3)
    case 5 where state == 3 || state == 4: return end(2)
    case 6: return end(1)
    default: return []
    }
  }
  mutating func mediaReceived(callID: UInt16, now: TimeInterval) -> [Action] {
    guard callID == id, state == 4 || state == 5 else { return [] }
    lastMedia = now
    if state == 4 { retx = nil; return transition(5, seconds: 10, now: now) }
    return []
  }
  mutating func poll(now: TimeInterval) -> [Action] {
    var actions: [Action] = []
    if let b = burst, now >= b.3 {
      actions.append(.send(b.0, b.1))
      burst = b.2 <= 1 ? nil : (b.0, b.1, b.2 - 1, now + 0.3)
    }
    guard state != 0 else { return actions }
    if state == 5 { deadline = lastMedia + 10 }
    if now >= deadline {
      let reason: UInt8 = [0, 5, 6, 7, 9, 10][state]
      if state != 3 { actions += repeatSignal(state <= 2 ? 5 : 6, reason: state >= 4 ? 2 : 0, now: now) }
      return actions + end(reason)
    }
    if let r = retx, now >= r.1 { actions.append(.send(id, r.0)); retx = (r.0, now + 0.5) }
    return actions
  }
}

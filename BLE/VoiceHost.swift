import Combine
import Foundation
import Network
import OSLog
import UIKit

@MainActor protocol VoiceLink: AnyObject {
  var dataLimit: Int { get }
  var notificationHandlers: [UInt8: (Data) -> Void] { get set }
  var mediaSink: ((Data) -> Bool)? { get set }
  func request(_ cmd: V3.Command, _ body: Data, timeout: TimeInterval) async throws -> Data
  func writeData(_ data: Data) async throws
}
extension DeviceLink: VoiceLink {}

struct VoiceSnapshot {
  var hello = false
  var hosting = true
  var active = false
  var route = 0
  var features: UInt8 = 0
  var net = true
  var owner: UInt8 = 0
  var ai = "空闲"
  var aiText = ""
  var subtitles: [VoiceLine] = []
  var registered = false
  var peer = false
  var call = 0
  var recording = false
  var tx = 0
  var rx = 0
  var recordingPackets = 0
  var aiFrames = 0
  var aiPending = 0
  var dropped = 0
  var mediaLimit = 0
  var link = "—"
  var streams: [UInt8: String] = [:]
  var error = ""
}

@MainActor final class VoiceHost {
  let link: VoiceLink
  private let relayFactory: () -> RelayPort
  private let conversationFactory: ((VoiceHello,UInt8) -> AIConversation)?
  private var info: VoiceHello?
  private var ai: AIConversation?
  private var backend: UInt8 = 0
  private var mcp = Data()
  var resolveJoy: ((VoiceHello) async throws -> JoyInsideSession.Grant)?
  var makeRecorder: (() -> LocalCallRecorder)?
  var onCallRecordingChanged: (() -> Void)?
  #if DEBUG
  private static let recordingLog = Logger(subsystem: "org.example.SiBoEarbuds", category: "EarbudStatus")
  private var lastOtherUplink: UInt8?
  #endif
  private var recorder: LocalCallRecorder?
  private var ic: IntercomSession?
  private var down = VoiceDownlink()
  private var drainWaiters: [() -> Void] = []
  private var pumpTask: Task<Void, Never>?
  private var pumpGeneration = 0
  private var writing = false
  private var helloInFlight = false
  private var helloTask: Task<Void, Never>?
  private var routeEpoch = 0
  private var closed = false
  var realtime: () -> Bool = { false }
  private let enabledFeatures: UInt8
  private var wantFeatures: UInt8 = 0
  private var pairID: UInt32 = 0
  private(set) var snapshot = VoiceSnapshot()
  var onChange: ((VoiceSnapshot) -> Void)?
  var active: Bool { !closed && snapshot.features != 0 && snapshot.route == 2 }
  init(link: VoiceLink, features: UInt8 = 15, relayFactory: @escaping @MainActor () -> RelayPort = { UDPRelay() }, conversationFactory: ((VoiceHello,UInt8) -> AIConversation)? = nil) {
    self.enabledFeatures = features
    self.link = link; self.relayFactory = relayFactory; self.conversationFactory = conversationFactory
  }
  func start(net: Bool, hosting: Bool) {
    snapshot.net = net; wantFeatures = hosting ? enabledFeatures : 0; snapshot.hosting = hosting
    link.notificationHandlers[V3.Command.voiceEvent.rawValue] = { [weak self] body in self?.event(body) }
    link.notificationHandlers[V3.Command.mediaCredit.rawValue] = { [weak self] body in self?.credit(body) }
    link.notificationHandlers[V3.Command.mediaStat.rawValue] = { [weak self] body in self?.stats(body) }
    link.notificationHandlers[V3.Command.dpReport.rawValue] = { [weak self] body in
      if let value = try? V3.parseDP(body)[69]?.number { self?.setPair(UInt32(truncatingIfNeeded: value)) }
    }
    link.mediaSink = { [weak self] data in
      guard let sid = data.first, (0xC0...0xDF).contains(sid) else { return false }
      self?.media(data); return true
    }
    hello(retries: 1)
  }
  func setHosting(_ enabled: Bool) {
    guard !closed, snapshot.hosting != enabled else { return }
    snapshot.hosting = enabled; wantFeatures = enabled ? enabledFeatures : 0
    if !enabled { deactivate() }
    hello(retries: 1); changed()
  }
  private func hello(retries: Int) {
    guard !closed, !helloInFlight else { return }
    helloInFlight = true
    let features = wantFeatures, epoch = routeEpoch
    helloTask = Task { [weak self] in
      guard let self = self else { return }
      do {
        let body = try await self.link.request(.voiceHello, VoiceFrames.hello(features: features, net: self.snapshot.net), timeout: 7)
        guard !self.closed else { return }
        let info = try VoiceHello(body)
        let was = self.active
        self.info = info; self.snapshot.hello = true; self.snapshot.features = features & info.features
        self.pairID = info.pair; self.snapshot.error = ""
        self.helloInFlight = false
        self.applyRoute(self.routeEpoch == epoch ? info.route : self.snapshot.route, was: was)
        if features != self.wantFeatures { self.hello(retries: retries) }
      } catch {
        guard !self.closed else { return }
        self.helloInFlight = false; self.snapshot.error = "语音握手失败：" + error.userMessage; self.changed()
        if case V3Error.device = error { return }
        if retries > 0 {
          try? await Task.sleep(nanoseconds: 2_000_000_000)
          if !Task.isCancelled { self.hello(retries: retries - 1) }
        }
      }
    }
  }
  private func applyRoute(_ route: Int, was: Bool? = nil) {
    let old = was ?? active
    snapshot.route = route
    if active, (!old || ic == nil && ai == nil), wantFeatures != 0 { activate() }
    else if !active || wantFeatures == 0 { deactivate() }
    changed()
  }
  private func activate() {
    guard let info = info, wantFeatures != 0 else { return }
    if snapshot.features & 1 != 0, ai == nil {
      let session = makeAI(info)
      if let chat = session as? XiaozhiSession { chat.realtime = realtime; chat.subtitle = subtitleSink }
      if let chat = session as? JoyInsideSession { chat.realtime = realtime; chat.subtitle = subtitleSink }
      session.control = { [weak self] event, text in self?.aiControl(event, text) }
      session.downlink = { [weak self] data in
        guard let self = self, self.active else { return }
        guard self.down.pendingAI < 4096 else { self.ai?.fail("AI 音频积压过多"); return }
        self.down.pushAI(data); self.snapshot.aiFrames += 1; self.pump()
      }
      session.clear = { [weak self] in self?.down.clearAI(); self?.resolveDrain() }
      session.whenDrained = { [weak self] done in
        guard let self = self else { return }
        if self.down.pendingAI == 0, !self.writing { done() } else { self.drainWaiters.append(done) }
      }
      session.onChange = { [weak self] in self?.changed() }
      ai = session
    }
    if snapshot.features & 12 != 0, recorder == nil { recorder = makeRecorder?() }
    if snapshot.features & 2 != 0, ic == nil {
      let relay = relayFactory()
      let session = IntercomSession(info: info, pair: pairID, relay: relay)
      #if DEBUG
      (relay as? UDPRelay)?.onError = { [weak session] error in
        session?.trace("UDP_ERROR \(error)", once: "udp")
      }
      #endif
      session.control = { [weak self] state, reason, codec, callID, done in
        guard let self = self, !self.closed else { done(false); return }
        #if DEBUG
        if state == 4 || state == 5 {
          let other = self.lastOtherUplink.map { String(format: "%02X", $0) } ?? "none"
          self.ic?.trace("AUDIO owner=\(self.snapshot.owner) route=\(self.snapshot.route) priorUplink=\(other) mediaMax=\(info.mediaLimit) link=\(self.snapshot.link)", once: "audio")
        }
        #endif
        var body = V3.tlv(1, Data([UInt8(state)])) + V3.tlv(2, Data([reason])) + V3.tlv(4, V3.u16(callID))
        if let codec = codec { body += V3.tlv(3, codec.bytes) }
        Task { [weak self] in
          guard let self = self, !self.closed else { done(false); return }
          do {
            _ = try await self.link.request(.intercomControl, body, timeout: 7)
            self.ic?.trace("IC_CTRL target=\(state) ok", id: callID)
            done(true)
          } catch {
            self.ic?.trace("IC_CTRL target=\(state) failed=\(error.userMessage)", id: callID)
            done(false)
          }
        }
      }
      session.downlink = { [weak self] frames in
        guard let self = self, self.active else { return }
        self.down.pushIC(frames, now: ProcessInfo.processInfo.systemUptime); self.pump()
      }
      session.pushNetwork = { [weak self] in self?.sendState() }
      session.onChange = { [weak self] in self?.changed() }
      ic = session
      session.setOwner(snapshot.owner); session.setNetwork(snapshot.net); session.start()
    }
    sendState()
  }
  private var subtitleSink: (Bool,String) -> Void {
    { [weak self] user, text in
      guard let self, !text.isEmpty else { return }
      self.snapshot.subtitles.append(VoiceLine(user:user,text:text))
      if self.snapshot.subtitles.count > 100 { self.snapshot.subtitles.removeFirst() }
      self.changed()
    }
  }
  private func makeAI(_ info: VoiceHello) -> AIConversation {
    if let factory = conversationFactory { return factory(info,backend) }
    if backend == 1 {
      let value = JoyInsideSession(info:info)
      if let resolveJoy { value.resolveDevice = { try await resolveJoy(info) } }
      value.downFrameMax = max(1,min(255,min(link.dataLimit,info.mediaLimit) - 6))
      return value
    }
    return XiaozhiSession(info:info)
  }
  private func selectBackend(_ value: UInt8) {
    guard value != backend else { return }
    ai?.close(); ai = nil; backend = value
    activate()
  }
  private func deactivate() {
    let oldAI = ai, oldIC = ic; ai = nil; ic = nil
    oldAI?.close(); oldIC?.close(); recorder?.close(); recorder = nil; mcp = Data()
    pumpGeneration += 1; pumpTask?.cancel(); pumpTask = nil; writing = false
    down.clear(); resolveDrain()
  }
  func stop() {
    guard !closed else { return }
    closed = true; helloTask?.cancel(); deactivate()
    for command in [V3.Command.voiceEvent, .mediaCredit, .mediaStat, .dpReport] {
      link.notificationHandlers.removeValue(forKey: command.rawValue)
    }
    link.mediaSink = nil; changed()
  }
  func setNetwork(_ net: Bool) {
    let changedNetwork = snapshot.net != net; snapshot.net = net
    if active {
      ic?.setNetwork(net)
      if changedNetwork, !net { ai?.close(); aiControl(4, nil) }
      sendState()
    }
    changed()
  }
  func setPair(_ pair: UInt32) { guard pairID != pair else { return }; pairID = pair; ic?.setPair(pair) }
  private func sendState() {
    guard active, wantFeatures != 0 else { return }
    let body = V3.tlv(1, Data([snapshot.net ? 1 : 0])) + V3.tlv(2, Data([ic?.registered == true ? 1 : 0]))
      + V3.tlv(3, Data([ic?.peerOnline == true ? 1 : 0]))
    Task { [weak self] in
      guard let self = self, self.active else { return }
      _ = try? await self.link.request(.voiceState, body, timeout: 7)
    }
  }
  private func aiControl(_ event: UInt8, _ text: String?) {
    guard !closed else { return }
    var body = V3.tlv(1, Data([event]))
    if let text = text, !text.isEmpty { body += V3.tlv(2, Data((event == 7 || event == 8 ? text : String(text.prefix(80))).utf8)) }
    guard body.count <= 500 else { snapshot.error = "AI 控制消息超过耳机接收上限"; changed(); return }
    if event == 2 { down.rewindWindow() }
    Task { [weak self] in
      guard let self = self, !self.closed else { return }
      do { _ = try await self.link.request(.aiControl, body, timeout: 7) }
      catch V3Error.device(7) { if event != 4 && event != 5 { self.ai?.close() } }
      catch { self.snapshot.error = error.userMessage; self.changed() }
    }
  }
  private func event(_ body: Data) {
    guard !closed, let fields = try? V3.fields(body), let event = fields[1]?.first else { return }
    switch event {
    case 1: snapshot.owner = fields[8]?.first ?? 0; ic?.setOwner(snapshot.owner)
    case 2:
      if let data = fields[9], data.count >= 9 {
        snapshot.link = "\(Double(V3.read16(data) ?? 0) * 1.25) ms · PHY \([UInt8](data)[8])"
      }
    case 3: routeEpoch += 1; applyRoute(Int(fields[11]?.first ?? 0))
    case 0x10:
      guard active, wantFeatures != 0, ai != nil else { aiControl(5, "手机不是当前语音通道"); return }
      snapshot.error = ""
      selectBackend(fields[12]?.first == 1 ? 1 : 0)
      down.resetWindow(); mcp = Data(); ai?.open(mcp:fields[12] != nil, downCodec:fields[13]?.first)
    case 0x14:
      guard active, let part = fields[14], mcp.count + part.count <= 64 * 1024 else { mcp = Data(); return }
      mcp.append(part)
      if fields[15]?.first != 1 { if let text = String(data:mcp,encoding:.utf8) { ai?.sendMCP(text) }; mcp = Data() }
    case 0x15:
      if let text = fields[0x12].flatMap({ String(data:$0,encoding:.utf8) }) { subtitleSink(fields[0x11]?.first == 0,text) }
    case 0x11: ai?.listen()
    case 0x12: ai?.abort()
    case 0x13: ai?.close()
    case 0x30, 0x31:
      let wasRecording = recorder?.recordingCall == true
      if active { recorder?.event(fields) }
      let recording = recorder?.recordingCall == true
      #if DEBUG
      let name = event == 0x30 ? "REC_START" : "REC_END"
      let registered = ic?.registered == true
      let route = snapshot.route
      Self.recordingLog.debug("CALL_REC \(name, privacy: .public) route=\(route) registered=\(registered) capturing=\(recording)")
      #endif
      if wasRecording != recording { onCallRecordingChanged?() }
    default: if active, wantFeatures != 0 { ic?.deviceEvent(fields) }
    }
    changed()
  }
  private func credit(_ body: Data) {
    guard let fields = try? V3.fields(body), fields[1]?.first == 0xC2,
      let window = fields[2].flatMap({ V3.read16($0) }) else { return }
    down.credit(window); pump()
  }
  private func stats(_ body: Data) {
    guard let f = try? V3.fields(body), let sid = f[1]?.first else { return }
    // 统计字段缺失或长度不符时不能当作耳机明确上报了零帧。
    func count(_ tag: UInt8) -> String {
      guard let value = f[tag], value.count == 4, let n = V3.read32(value) else { return "—" }
      return String(n)
    }
    snapshot.streams[sid] = "\(count(2)) 帧 · 丢失 \(count(3)) · 丢弃 \(count(4))"
    if sid == 0xC3 || sid == 0xC4 {
      ic?.trace("MEDIA_STAT sid=\(String(format: "%02X",sid)) \(snapshot.streams[sid] ?? "")")
    }
    changed()
  }
  private func media(_ data: Data) {
    guard active, wantFeatures != 0 else { return }
    guard let packet = try? VoiceFrames.parse(data) else {
      if data.first == 0xC3 { ic?.trace("IC_UP malformed bytes=\(data.count)", once: "badUp") }
      return
    }
    #if DEBUG
    // AI 和录音也经 FF04 上行，只记录这条连接上最近收到的其他语音流类型。
    if packet.sid == 0xC1 || packet.sid == 0xC7 { lastOtherUplink = packet.sid }
    if packet.sid == 0xC3, let ic {
      ic.trace("IC_UP frames=\(packet.frames.count) bytes=\(data.count)", once: ic.state == 5 ? "up" : "earlyUp")
      let size = packet.frames.reduce(packet.timestamp == nil ? 5 : 9) { $0 + 1 + $1.count }
      if size < data.count { ic.trace("IC_UP padding=\(data.count - size)", once: "padding") }
    }
    #endif
    if packet.sid == 0xC1 { for frame in packet.frames { ai?.sendAudio(frame) } }
    else if packet.sid == 0xC7 { recorder?.media(packet) }
    else { ic?.media(packet) }
  }
  private func resolveDrain() {
    let waiters = drainWaiters; drainWaiters = []; waiters.forEach { $0() }
  }
  private func pump() {
    guard pumpTask == nil, active, wantFeatures != 0 else { return }
    let gen = pumpGeneration
    pumpTask = Task { [weak self] in
      guard let self = self else { return }
      defer { if gen == self.pumpGeneration { self.pumpTask = nil; self.writing = false; self.changed() } }
      do {
        while self.active, self.wantFeatures != 0, !Task.isCancelled, gen == self.pumpGeneration {
          switch try self.down.take(now: ProcessInfo.processInfo.systemUptime, room: min(self.link.dataLimit, self.info?.mediaLimit ?? 244)) {
          case .packet(let data):
            self.writing = true
            if data.first == 0xC4 {
              // 对讲和 AI 共用下行队列，单个对讲包写入失败不应结束 AI 会话。
              do {
                try await self.link.writeData(data)
                self.ic?.trace("IC_DOWN bytes=\(data.count)", once: "down")
              } catch {
                self.ic?.trace("IC_DOWN failed=\(error.userMessage)", once: "downError")
              }
            } else {
              try await self.link.writeData(data)
            }
            guard gen == self.pumpGeneration else { return }
            self.writing = false
            if self.down.pendingAI == 0 { self.resolveDrain() }
          case .hold(let wait): try await Task.sleep(nanoseconds: UInt64(max(0.001, wait) * 1e9))
          case .idle:
            if self.down.pendingAI == 0 { self.resolveDrain() }
            return
          }
        }
      } catch {
        if !Task.isCancelled, !self.closed { self.ai?.fail(error.userMessage) }
      }
    }
  }
  private func changed() {
    snapshot.active = active && wantFeatures != 0
    snapshot.ai = ai?.state ?? "空闲"; snapshot.aiText = ai?.text ?? ""
    snapshot.registered = ic?.registered ?? false; snapshot.peer = ic?.peerOnline ?? false
    snapshot.call = ic?.state ?? 0; snapshot.recording = recorder?.recording ?? false
    snapshot.tx = ic?.txFrames ?? 0; snapshot.rx = ic?.rxFrames ?? 0
    snapshot.recordingPackets = recorder?.packets ?? 0
    snapshot.aiPending = down.pendingAI; snapshot.dropped = down.dropped
    snapshot.mediaLimit = min(link.dataLimit, info?.mediaLimit ?? 244)
    if let error = ai?.error, !error.isEmpty { snapshot.error = error }
    onChange?(snapshot)
  }
}

@MainActor final class VoiceHub: ObservableObject {
  @Published var snapshots: [String: VoiceSnapshot] = [:]
  @Published var networkAvailable = true
  private var hosts: [String: VoiceHost] = [:]
  weak var joy: JoyAccount?
  var makeRecorder: ((String) -> LocalCallRecorder)?
  private var hosting = true
  private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
  private var backgroundEnd: Task<Void, Never>?
  private let monitor = NWPathMonitor()
  init() {
    monitor.pathUpdateHandler = { [weak self] path in
      Task { @MainActor in
        guard let self = self else { return }
        self.networkAvailable = path.status == .satisfied
        for host in self.hosts.values { host.setNetwork(self.networkAvailable) }
      }
    }
    monitor.start(queue: DispatchQueue(label: "com.sibo.network"))
  }
  func attach(_ link: DeviceLink) {
    detach(link.mac)
    guard link.capability & (1 << 11) != 0 else { return }
    let features = ServiceConfiguration.voiceFeatures
    guard features != 0 else { return }
    let host = VoiceHost(link: link, features: features), mac = link.mac
    host.realtime = { [weak link] in link?.manager.store.snapshot(mac).flag(102) == true }
    hosts[mac] = host
    if let factory = makeRecorder { host.makeRecorder = { factory(mac) } }
    host.onCallRecordingChanged = { [weak link] in
      Task { await link?.refreshCallState() }
    }
    host.resolveJoy = { [weak joy] info in
      guard let joy else { throw V3Error.disconnected }
      return try await joy.resolve(deviceID:info.string(4))
    }
    host.onChange = { [weak self, weak host] state in
      guard let self = self, let host = host, self.hosts[mac] === host else { return }
      self.snapshots[mac] = state
    }
    host.start(net: networkAvailable, hosting: hosting)
  }
  func reattach(_ links: [DeviceLink]) { for mac in Array(hosts.keys) { detach(mac) }; for link in links { attach(link) } }
  func detach(_ mac: String) { let host = hosts.removeValue(forKey: mac); host?.stop(); snapshots.removeValue(forKey: mac) }
  func setHosting(_ enabled: Bool) {
    if enabled {
      endBackgroundTask()
      applyHosting(true)
      return
    }
    guard hosting, backgroundEnd == nil else { return }
    guard !hosts.isEmpty else { applyHosting(false); return }
    // 跳转系统设置后快速返回时不切换语音通道。iOS 若提前收回执行时间，立即让出。
    backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "让出语音通道") { [weak self] in
      Task { @MainActor in
        guard let self, self.backgroundTask != .invalid else { return }
        self.applyHosting(false)
        self.endBackgroundTask()
      }
    }
    guard backgroundTask != .invalid else { applyHosting(false); return }
    backgroundEnd = Task { [weak self] in
      do { try await Task.sleep(nanoseconds:15_000_000_000) } catch { return }
      self?.applyHosting(false)
      // 留出发送 VOICE_HELLO 和处理设备应答的时间。
      do { try await Task.sleep(nanoseconds:5_000_000_000) } catch { return }
      self?.endBackgroundTask()
    }
  }
  private func applyHosting(_ enabled: Bool) {
    hosting = enabled
    for host in hosts.values { host.setHosting(enabled) }
  }
  private func endBackgroundTask() {
    backgroundEnd?.cancel(); backgroundEnd = nil
    if backgroundTask != .invalid { UIApplication.shared.endBackgroundTask(backgroundTask); backgroundTask = .invalid }
  }
}

struct VoiceLine: Identifiable, Equatable {
  let id = UUID()
  let user: Bool
  let text: String
}

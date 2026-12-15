import Foundation
import Network

@MainActor protocol RelayPort: AnyObject {
  var onMessage: ((Data) -> Void)? { get set }
  func send(_ data: Data)
  func close()
}
@MainActor final class UDPRelay: RelayPort {
  var onMessage: ((Data) -> Void)?
  var onError: ((String) -> Void)?
  private let connection: NWConnection
  private var closed = false
  init(host: String = ServiceConfiguration.relay, port: UInt16 = ServiceConfiguration.relayPort) {
    connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .udp)
    connection.stateUpdateHandler = { [weak self] state in
      Task { @MainActor in
        guard let self = self, !self.closed else { return }
        if case .failed(let error) = state { self.onError?(error.userMessage) }
      }
    }
    connection.start(queue: DispatchQueue(label: "com.sibo.relay"))
    receive()
  }
  private func receive() {
    connection.receiveMessage { [weak self] data, _, _, error in
      Task { @MainActor in
        guard let self = self, !self.closed else { return }
        if let data = data { self.onMessage?(data) }
        if let error = error { self.onError?(error.userMessage) }
        else { self.receive() }
      }
    }
  }
  func send(_ data: Data) {
    guard !closed else { return }
    connection.send(content: data, completion: .contentProcessed { [weak self] error in
      if let error = error { Task { @MainActor in self?.onError?(error.userMessage) } }
    })
  }
  func close() { closed = true; onMessage = nil; connection.cancel() }
}

@MainActor final class XiaozhiSession: AIConversation {
  private let info: VoiceHello
  private let session: URLSession
  private var socket: URLSessionWebSocketTask?
  private var receiveTask: Task<Void, Never>?
  private var keepalive: Task<Void, Never>?
  private var handshakeTimeout: Task<Void, Never>?
  private var generation = 0
  private var sessionID = ""
  private var mcpEnabled = false
  private var stoppingTTS = false
  private var sendQueue: [URLSessionWebSocketTask.Message] = []
  private var sending = false
  private var drainGeneration = 0
  private(set) var state = "空闲"
  var realtime: () -> Bool = { false }
  var subtitle: ((Bool,String) -> Void)?
  private(set) var text = ""
  private(set) var error = ""
  var control: ((UInt8, String?) -> Void)?
  var downlink: ((Data) -> Void)?
  var clear: (() -> Void)?
  var onChange: (() -> Void)?
  var whenDrained: ((@escaping () -> Void) -> Void)?
  private struct Cached { var url: URL; var token: String; var activation: String; var at: TimeInterval }
  private static var cache: [String: Cached] = [:]
  static func clearCache() { cache.removeAll() }
  init(info: VoiceHello, session: URLSession = .shared) { self.info = info; self.session = session }
  static func otaBody(_ info: VoiceHello) -> [String: Any] {
    ["version": 2, "language": info.string(15).isEmpty ? "zh-CN" : info.string(15),
     "flash_size": info.fields[17].flatMap { V3.read32($0) } ?? 0, "mac_address": info.aiMac,
     "uuid": info.string(3), "chip_model_name": info.string(14),
     "board": ["type": info.string(11), "name": info.string(12), "mac": info.aiMac],
     "application": ["name": "xiaozhi", "elf_sha256": info.string(14), "version": info.string(13), "compile_time": ""],
     "web_config": ["assistant_name": info.string(16)]]
  }
  static func otaHeaders(_ info: VoiceHello) -> [String:String] {
    ["Activation-Version": "1", "Device-Id": info.aiMac, "Client-Id": info.string(3),
      "CL-Product-Id": info.string(10), "CL-Device-Id": info.string(4), "CL-Device-Key": info.string(5),
      "User-Agent": info.string(12) + "/" + info.string(13), "Accept-Language": info.string(15),
      "Content-Type": "application/json"]
  }
  private func ota() async throws -> Cached {
    if let cached = Self.cache[info.string(4)], ProcessInfo.processInfo.systemUptime - cached.at < 1800 { return cached }
    guard !Cloud.aiBase.isEmpty, let endpoint = URL(string: Cloud.aiBase + "/api/user/ota/") else {
      throw CloudError(message: "请配置 AI 服务")
    }
    var request = URLRequest(url: endpoint)
    request.httpMethod = "POST"; request.timeoutInterval = 15
    let headers = Self.otaHeaders(info)
    for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
    request.httpBody = try JSONSerialization.data(withJSONObject: Self.otaBody(info))
    let (data, response) = try await session.data(for: request)
    guard (response as? HTTPURLResponse)?.statusCode == 200,
      let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
      let ws = json["websocket"] as? [String: Any], let address = ws["url"] as? String,
      let token = ws["token"] as? String, !token.isEmpty,
      let url = URL(string: address), url.scheme == "wss", url.host != nil else {
      throw CloudError(message: "AI 服务未返回有效 WSS 会话地址")
    }
    let cached = Cached(url: url, token: token, activation: (json["activation"] as? [String: Any])?["code"] as? String ?? "",
      at: ProcessInfo.processInfo.systemUptime)
    Self.cache[info.string(4)] = cached
    return cached
  }
  func open(mcp: Bool = false, downCodec: UInt8? = nil) {
    close(); mcpEnabled = mcp; state = "正在连接"; error = ""; text = ""; onChange?()
    let gen = generation
    receiveTask = Task { [weak self] in
      guard let self = self else { return }
      do {
        let result = try await self.ota()
        guard self.generation == gen, !Task.isCancelled else { return }
        if !result.activation.isEmpty { self.control?(6, "激活码 " + result.activation) }
        var request = URLRequest(url: result.url); request.timeoutInterval = 15
        let headers = ["Authorization": "Bearer " + result.token, "Protocol-Version": "1",
          "Device-Id": self.info.aiMac, "Client-Id": self.info.string(3), "CL-Device-Id": self.info.string(4),
          "CL-Device-Key": self.info.string(5), "pre_buf_len": "40"]
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        let socket = self.session.webSocketTask(with: request); self.socket = socket; socket.resume()
        let fmt = self.info.fields[6] ?? Data([1, 0x3E, 0x80, 20])
        var hello: [String:Any] = ["type": "hello", "version": 1, "transport": "websocket",
          "audio_params": ["format": "opus", "sample_rate": Int(V3.read16(fmt, 1) ?? 16000),
            "channels": 1, "frame_duration": Int(fmt.last ?? 20)]]
        if self.mcpEnabled { hello["features"] = ["mcp":true] }
        self.sendJSON(hello)
        self.handshakeTimeout = Task { [weak self] in
          try? await Task.sleep(nanoseconds: 15_000_000_000)
          guard let self = self, !Task.isCancelled, self.generation == gen, self.state == "正在连接" else { return }
          self.fail("AI 握手超时")
        }
        while !Task.isCancelled, self.generation == gen {
          let message = try await socket.receive()
          guard self.generation == gen else { return }
          switch message {
          case .data(let data): self.downlink?(data)
          case .string(let text): self.receive(text)
          @unknown default: break
          }
        }
      } catch {
        guard self.generation == gen, !Task.isCancelled else { return }
        if self.state == "正在连接" { Self.cache.removeValue(forKey: self.info.string(4)); self.fail(error.userMessage) }
        else { self.close(); self.control?(4, nil); self.onChange?() }
      }
    }
  }
  private func receive(_ text: String) {
    guard let data = text.data(using: .utf8), let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
    switch msg["type"] as? String {
    case "hello":
      sessionID = msg["session_id"] as? String ?? ""; state = "对话中"; handshakeTimeout?.cancel()
      control?(1, nil); startKeepalive()
    case "tts":
      switch msg["state"] as? String {
      case "start": stoppingTTS = false; drainGeneration += 1; control?(2, nil)
      case "stop":
        stoppingTTS = true
        let gen = generation, drain = drainGeneration
        whenDrained? { [weak self] in
          guard let self = self, self.generation == gen, self.drainGeneration == drain, self.stoppingTTS else { return }
          self.stoppingTTS = false; self.control?(3, nil)
        }
      case "sentence_start": show(msg)
      default: break
      }
    case "stt": show(msg)
    case "mcp":
      if mcpEnabled, let payload = msg["payload"] as? [String:Any], let data = try? JSONSerialization.data(withJSONObject:payload), let value = String(data:data,encoding:.utf8) { control?(7,value) }
    case "goodbye": close(); control?(4, nil)
    default: break
    }
    onChange?()
  }
  private func show(_ message: [String: Any]) {
    if let value = message["text"] as? String, !value.isEmpty { text = value; subtitle?(message["type"] as? String == "stt", value); control?(6, value) }
  }
  func listen() {
    drainGeneration += 1; stoppingTTS = false; clear?()
    sendJSON(["session_id": sessionID, "type": "listen", "state": "start", "mode": realtime() ? "realtime" : "auto"])
  }
  func abort() {
    drainGeneration += 1; stoppingTTS = false; clear?()
    sendJSON(["session_id": sessionID, "type": "abort"])
  }
  func sendMCP(_ text: String) {
    guard state != "空闲", let data = text.data(using:.utf8), let payload = try? JSONSerialization.jsonObject(with:data) else { return }
    sendJSON(["session_id":sessionID,"type":"mcp","payload":payload])
  }
  func sendAudio(_ data: Data) { if state == "对话中" { enqueue(.data(data)) } }
  private func sendJSON(_ json: [String: Any]) {
    if let data = try? JSONSerialization.data(withJSONObject: json), let text = String(data: data, encoding: .utf8) { enqueue(.string(text)) }
  }
  private func enqueue(_ message: URLSessionWebSocketTask.Message) {
    guard socket != nil else { return }
    guard sendQueue.count < 512 else { fail("AI 网络发送拥塞"); return }
    sendQueue.append(message); pumpSend()
  }
  private func pumpSend() {
    guard !sending, let socket = socket, !sendQueue.isEmpty else { return }
    sending = true
    let message = sendQueue.removeFirst(), gen = generation
    Task { [weak self] in
      do { try await socket.send(message) }
      catch { if self?.generation == gen { self?.fail(error.userMessage) } }
      guard let self = self, self.generation == gen else { return }
      self.sending = false; self.pumpSend()
    }
  }
  private func startKeepalive() {
    keepalive?.cancel()
    keepalive = Task { [weak self] in
      while !Task.isCancelled {
        do { try await Task.sleep(nanoseconds: 10_000_000_000) } catch { return }
        guard let self = self, self.socket != nil else { return }
        self.control?(6, nil)
        self.socket?.sendPing { _ in }
      }
    }
  }
  func fail(_ message: String) { error = message; close(); control?(5, String(message.prefix(80))); onChange?() }
  func close() {
    generation += 1; drainGeneration += 1; stoppingTTS = false
    receiveTask?.cancel(); receiveTask = nil; keepalive?.cancel(); keepalive = nil
    handshakeTimeout?.cancel(); handshakeTimeout = nil
    socket?.cancel(with: .normalClosure, reason: nil); socket = nil
    state = "空闲"; sessionID = ""; sendQueue = []; sending = false; clear?()
    onChange?()
  }
}

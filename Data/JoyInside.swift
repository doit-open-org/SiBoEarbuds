import Foundation

@MainActor protocol AIConversation: AnyObject {
  var state: String { get }
  var text: String { get }
  var error: String { get }
  var control: ((UInt8, String?) -> Void)? { get set }
  var downlink: ((Data) -> Void)? { get set }
  var clear: (() -> Void)? { get set }
  var onChange: (() -> Void)? { get set }
  var whenDrained: ((@escaping () -> Void) -> Void)? { get set }
  func open(mcp: Bool, downCodec: UInt8?)
  func close()
  func listen()
  func abort()
  func sendAudio(_ data: Data)
  func sendMCP(_ text: String)
  func fail(_ message: String)
}

@MainActor final class JoyInsideSession: AIConversation {
  private let info: VoiceHello
  private let session: URLSession
  private var socket: URLSessionWebSocketTask?
  private var work: Task<Void, Never>?
  private var timer: Task<Void, Never>?
  private var generation = 0
  private var uid = ""
  private var mp3 = false
  private var tts = false
  private var muted = false
  private var round = ""
  private var cutRound = ""
  private var outgoing: [URLSessionWebSocketTask.Message] = []
  private var sending = false
  private var sendGeneration = 0
  private(set) var state = "空闲"
  private(set) var text = ""
  private(set) var error = ""
  var control: ((UInt8, String?) -> Void)?
  var downlink: ((Data) -> Void)?
  var clear: (() -> Void)?
  var onChange: (() -> Void)?
  var whenDrained: ((@escaping () -> Void) -> Void)?
  static var authorize: ((String) async throws -> [String: Any])?
  init(info: VoiceHello, session: URLSession = .shared) { self.info = info; self.session = session }
  func open(mcp: Bool, downCodec: UInt8?) {
    close(); state = "正在连接"; error = ""; text = ""; mp3 = downCodec == 0x10
    tts = false; muted = false; round = ""; cutRound = ""; clear?(); onChange?()
    let gen = generation
    work = Task { [weak self] in
      guard let self = self else { return }
      do {
        guard let authorize = Self.authorize, !info.string(4).isEmpty else {
          throw CloudError(message: "请配置语音授权服务")
        }
        let grant = try await authorize(info.string(4))
        guard let bot = grant["botId"] as? String, !bot.isEmpty,
          let token = grant["accessToken"] as? String, !token.isEmpty else {
          throw CloudError(message: "京东语音授权失败")
        }
        guard generation == gen, !Task.isCancelled else { return }
        uid = "JIuser_" + bot
        var url = URLComponents(string: JoySettings.socket)!
        url.queryItems = [URLQueryItem(name:"botId",value:bot), URLQueryItem(name:"sessionId",value:bot + "_" + Self.day(Date())), URLQueryItem(name:"requestId",value:UUID().uuidString.replacingOccurrences(of:"-",with:""))]
        var req = URLRequest(url:url.url!); req.setValue("Bearer " + token,forHTTPHeaderField:"Authorization")
        let socket = session.webSocketTask(with:req); self.socket = socket; socket.resume()
        var output: [String:Any] = ["codec":mp3 ? "mp3" : "opus","sampleRate":"16000"]
        if !mp3 { output["enableOpusCbr"] = true; output["frameSizeMs"] = "20" }
        var data: [String:Any] = ["audio":["binary":true,"input":["codec":"opus","sampleRate":"16000"],"output":output,"timbre":["voiceSpeed":1,"voiceVolume":1]],"features":["mcp":["deviceMcp":true]]]
        if !JoySettings.role.isEmpty { data["chat"] = ["roleCode":JoySettings.role] }
        sendEvent("CLIENT_VOICE_CHAT_UPDATE", extra:["eventData":data])
        timer = Task { [weak self] in
          try? await Task.sleep(nanoseconds:15_000_000_000)
          guard let self = self, self.generation == gen, !Task.isCancelled else { return }
          if self.state == "正在连接" { self.fail("京东语音握手超时") }
        }
        while generation == gen, !Task.isCancelled {
          switch try await socket.receive() {
          case .string(let value): receive(value)
          case .data(let value):
            guard !muted else { continue }
            startTTS()
            if mp3 {
              for offset in stride(from:0,to:value.count,by:max(1,downFrameMax)) { downlink?(value.subdata(in:offset..<min(value.count,offset + max(1,downFrameMax)))) }
            } else { downlink?(value) }
          @unknown default: break
          }
        }
      } catch {
        guard generation == gen, !Task.isCancelled else { return }
        if state == "对话中" { close(); control?(4,nil); onChange?() }
        else { fail(error.userMessage) }
      }
    }
  }
  var downFrameMax = 238
  static func day(_ date: Date) -> String {
    let f = DateFormatter(); f.locale = Locale(identifier:"en_US_POSIX"); f.timeZone = TimeZone(secondsFromGMT:8*3600); f.dateFormat = "yyyyMMdd"; return f.string(from:date)
  }
  private func send(_ type: String, content: Any) {
    guard let data = try? JSONSerialization.data(withJSONObject:["mid":UUID().uuidString.replacingOccurrences(of:"-",with:""),"contentType":type,"uid":uid,"content":content]), let value = String(data:data,encoding:.utf8) else { return }
    enqueue(.string(value))
  }
  private func enqueue(_ message: URLSessionWebSocketTask.Message) {
    guard outgoing.count < 4096 else { fail("京东语音发送队列拥塞"); return }
    outgoing.append(message)
    guard !sending else { return }; sending = true
    let gen = sendGeneration
    Task { [weak self] in
      guard let self = self else { return }
      defer { if gen == self.sendGeneration { self.sending = false } }
      while let socket = self.socket, !self.outgoing.isEmpty, gen == self.sendGeneration {
        let value = self.outgoing.removeFirst()
        do { try await socket.send(value) } catch { if gen == self.sendGeneration { self.fail(error.userMessage) }; return }
      }
    }
  }
  private func sendEvent(_ event: String, extra: [String:Any] = [:]) { var content = extra; content["eventType"] = event; send("EVENT",content:content) }
  func sendAudio(_ data: Data) { if state == "对话中" { enqueue(.data(data)) } }
  func sendMCP(_ text: String) { if let data = text.data(using:.utf8), let json = try? JSONSerialization.jsonObject(with:data) { send("MCP",content:json) } }
  func listen() { clear?() }
  func abort() { cutRound = round; muted = true; tts = false; clear?(); sendEvent("CLIENT_INTERRUPT") }
  private func startTTS() { if !tts { tts = true; control?(2,nil) } }
  private func stopTTS() {
    guard tts else { return }; tts = false; let gen = generation
    let done = { [weak self] in guard let self = self, self.generation == gen, !self.tts else { return }; self.control?(3,nil) }
    if let whenDrained = whenDrained { whenDrained(done) } else { done() }
  }
  private func receive(_ text: String) {
    guard let data = text.data(using:.utf8), let json = try? JSONSerialization.jsonObject(with:data) as? [String:Any] else { return }
    let type = json["contentType"] as? String ?? "", content = json["content"] as? [String:Any] ?? [:]
    let event = content["eventType"] as? String ?? ""
    let code = json["code"].map { String(describing:$0) } ?? "200"
    guard code == "0" || code == "200" else { if state == "正在连接" { fail("京东语音配置被拒绝") }; return }
    if event == "SERVER_VOICE_CHAT_UPDATED", state == "正在连接" {
      state = "对话中"; control?(1,nil); timer?.cancel(); let gen = generation
      timer = Task { [weak self] in
        var ticks = 0
        while !Task.isCancelled {
          try? await Task.sleep(nanoseconds:5_000_000_000)
          guard let self = self, self.generation == gen, !Task.isCancelled else { return }
          ticks += 1; if ticks % 2 == 0 { self.control?(6,nil) }; if ticks % 3 == 0 { self.send("PING",content:[:]) }
        }
      }
    } else if type == "MCP" {
      if let data = try? JSONSerialization.data(withJSONObject:content), let value = String(data:data,encoding:.utf8) { control?(7,value) }
    } else if type == "ASR", content["textType"] as? String == "IS_FINAL" { self.text = content["text"] as? String ?? ""; control?(6,self.text) }
    else if type == "EVENT" || type == "AGENT" {
      let value = content["roundId"] as? String ?? ""
      let cut = !value.isEmpty && value == cutRound
      if !value.isEmpty && !cut { round = value; muted = false }
      if event == "TTS_COMPLETE" || event == "CALL_AGENT_INTERRUPTED" { if event == "CALL_AGENT_INTERRUPTED" { cutRound = value }; stopTTS() }
      else if !cut && event == "TTS_SENTENCE_START" { startTTS(); self.text = (content["eventData"] as? [String:Any])?["text"] as? String ?? ""; control?(6,self.text) }
      else if !cut && event == "CALL_SKILL_EVENT", let list = ((content["eventData"] as? [String:Any])?["data"] as? [String:Any])?["instructions"] as? [Any], !list.isEmpty,
        let data = try? JSONSerialization.data(withJSONObject:list), let value = String(data:data,encoding:.utf8) { control?(8,value) }
    }
    onChange?()
  }
  func close() { generation += 1; work?.cancel(); timer?.cancel(); socket?.cancel(with:.goingAway,reason:nil); socket = nil; state = "空闲"; outgoing = []; sendGeneration += 1; sending = false; clear?(); onChange?() }
  func fail(_ message: String) { error = message; close(); control?(5,message); onChange?() }
}

private enum JoySettings {
  static let socket = "wss://ws.joyinside.com/soulmate/voiceChat/v1"
  static let role = ""
}

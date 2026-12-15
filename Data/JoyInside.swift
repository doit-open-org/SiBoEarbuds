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
  var realtime: () -> Bool = { false }
  var subtitle: ((Bool,String) -> Void)?
  private(set) var text = ""
  private(set) var error = ""
  var control: ((UInt8, String?) -> Void)?
  var downlink: ((Data) -> Void)?
  var clear: (() -> Void)?
  var onChange: (() -> Void)?
  var whenDrained: ((@escaping () -> Void) -> Void)?
  // 由自有后端校验设备归属、完成激活并签发短期授权。客户端不保存服务商密钥。
  struct Grant {
    let bot: String
    let token: String
    init(_ json: [String:Any]) throws {
      guard let id = json["botId"] as? String, !id.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
        let value = json["accessToken"] as? String, !value.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
        value.rangeOfCharacter(from:.newlines) == nil
      else { throw CloudError(message:"京东语音授权失败") }
      bot = id
      token = value
    }
  }
  var resolveDevice: (() async throws -> Grant)?
  init(info: VoiceHello, session: URLSession = .shared) { self.info = info; self.session = session }
  func open(mcp: Bool, downCodec: UInt8?) {
    close(); state = "正在连接"; error = ""; text = ""; mp3 = downCodec == 0x10
    tts = false; muted = false; round = ""; cutRound = ""; clear?(); onChange?()
    let gen = generation
    work = Task { [weak self] in
      guard let self = self else { return }
      do {
        guard let resolveDevice else { throw CloudError(message:"京东设备尚未就绪") }
        let grant = try await resolveDevice()
        guard generation == gen, !Task.isCancelled else { return }
        uid = "JIuser_" + grant.bot
        var url = URLComponents(string: JoySettings.socket)!
        url.queryItems = [URLQueryItem(name:"botId",value:grant.bot), URLQueryItem(name:"sessionId",value:grant.bot + "_" + Self.day(Date())), URLQueryItem(name:"requestId",value:UUID().uuidString.replacingOccurrences(of:"-",with:""))]
        var req = URLRequest(url:url.url!); req.setValue("Bearer " + grant.token,forHTTPHeaderField:"Authorization")
        let socket = session.webSocketTask(with:req); self.socket = socket; socket.resume()
        var data: [String:Any] = ["audio":Self.audioConfiguration(info,mp3:mp3),"features":["mcp":["deviceMcp":true]]]
        if !JoySettings.role.isEmpty { data["chat"] = ["roleCode":JoySettings.role] }
        sendEvent("CLIENT_VOICE_CHAT_UPDATE", extra:["eventData":data])
        timer = Task { [weak self] in
          try? await Task.sleep(nanoseconds:15_000_000_000)
          guard let self = self, self.generation == gen, !Task.isCancelled else { return }
          if self.state == "正在连接" { self.fail("京东语音握手超时") }
        }
        while generation == gen, !Task.isCancelled {
          let message = try await socket.receive()
          guard generation == gen, !Task.isCancelled else { return }
          receive(message)
        }
      } catch {
        guard generation == gen, !Task.isCancelled else { return }
        handleFailure(error)
      }
    }
  }
  static func audioConfiguration(_ info:VoiceHello,mp3:Bool) -> [String:Any] {
    // JoyInside 协议 B.4.2 允许分开协商。上行仍发 Opus 包，下行使用 JSON TTS，
    // 避免 iOS 将对端的非 UTF-8 音频当成文本时在 receive 返回前断开。
    var output: [String:Any] = ["binary":false,"codec":mp3 ? "mp3" : "opus","sampleRate":"16000"]
    if !mp3 {
      let frame = info.fields[6]?.dropFirst(3).first ?? 20
      output["enableOpusCbr"] = true
      output["frameSizeMs"] = String([10,20,40,60].contains(Int(frame)) ? frame : 20)
    }
    return ["input":["binary":true,"codec":"opus","sampleRate":"16000"] as [String:Any],
      "output":output,"timbre":["voiceSpeed":1,"voiceVolume":1]]
  }
  private func handleFailure(_ error: Error) {
    guard socket != nil else { fail(error.userMessage); return }
    if state == "对话中", socket?.closeCode == .normalClosure || socket?.closeCode == .goingAway {
      close(); control?(4,nil); return
    }
    // 协议错误需要反馈到对话页和耳机，不能丢成普通的会话结束。
    let ns = error as NSError
    if (ns.domain == NSPOSIXErrorDomain && ns.code == Int(EPROTO)) || socket?.closeCode == .invalidFramePayloadData {
      fail("京东语音数据格式异常，连接已断开")
    } else {
      fail(state == "正在连接" ? "京东语音连接失败，请检查网络" : "京东语音连接中断，请检查网络")
    }
  }
  func receive(_ message: URLSessionWebSocketTask.Message) {
    switch message {
    case .string(let text): receiveText(text)
    case .data(let bytes): receiveAudio(bytes)
    @unknown default: break
    }
  }
  private func receiveAudio(_ bytes: Data) {
    guard !muted, !bytes.isEmpty else { return }
    let limit = max(1,downFrameMax)
    guard mp3 || bytes.count <= limit else { fail("京东语音帧超过耳机接收上限"); return }
    startTTS()
    guard mp3 else { downlink?(bytes); return }
    let gen = generation
    for offset in stride(from:0,to:bytes.count,by:limit) {
      guard gen == generation else { return }
      downlink?(bytes.subdata(in:offset..<min(bytes.count,offset + limit)))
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
        do { try await socket.send(value) } catch { if gen == self.sendGeneration { self.handleFailure(error) }; return }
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
  private func receiveText(_ text: String) {
    guard let data = text.data(using:.utf8), let json = try? JSONSerialization.jsonObject(with:data) as? [String:Any] else { return }
    let type = json["contentType"] as? String ?? "", content = json["content"] as? [String:Any] ?? [:]
    let event = content["eventType"] as? String ?? ""
    let code = json["code"].map { String(describing:$0) } ?? "200"
    guard code == "0" || code == "200" else {
      if state == "正在连接" {
        fail("京东语音配置被拒绝")
      } else if type != "PONG" { fail("京东语音请求失败") }
      return
    }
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
    } else if type == "ASR", content["textType"] as? String == "IS_FINAL" { self.text = content["text"] as? String ?? ""; subtitle?(true,self.text); control?(6,self.text) }
    else if type == "EVENT" || type == "AGENT" || type == "TTS" {
      let value = content["roundId"] as? String ?? ""
      // 被打断的旧轮次可能晚于新一轮到达，连同结束事件一起忽略。
      if !value.isEmpty && value == cutRound { return }
      if realtime(), tts, !round.isEmpty, !value.isEmpty, value != round {
        cutRound = round; tts = false; clear?(); control?(9,nil)
      }
      if !value.isEmpty { round = value; muted = false }
      if type == "TTS" {
        let finished = content["finish"] as? Bool == true
        if let encoded = content["audioBase64"] as? String, !encoded.isEmpty {
          guard let bytes = Data(base64Encoded:encoded) else { fail("京东语音音频编码错误"); return }
          receiveAudio(bytes)
        } else if !finished { fail("京东语音缺少音频内容"); return }
        if finished { stopTTS() }
      } else if event == "TTS_COMPLETE" || event == "CALL_AGENT_INTERRUPTED" {
        if event == "CALL_AGENT_INTERRUPTED" { cutRound = value; muted = true }
        stopTTS()
      }
      else if event == "TTS_SENTENCE_START" { startTTS(); self.text = (content["eventData"] as? [String:Any])?["text"] as? String ?? ""; subtitle?(false,self.text); control?(6,self.text) }
      else if event == "CALL_SKILL_EVENT", let list = ((content["eventData"] as? [String:Any])?["data"] as? [String:Any])?["instructions"] as? [Any], !list.isEmpty,
        let data = try? JSONSerialization.data(withJSONObject:list), let value = String(data:data,encoding:.utf8) { control?(8,value) }
    }
    onChange?()
  }
  func close() { generation += 1; work?.cancel(); timer?.cancel(); socket?.cancel(with:.goingAway,reason:nil); socket = nil; state = "空闲"; outgoing = []; sendGeneration += 1; sending = false; clear?(); onChange?() }
  func fail(_ message: String) { error = message; close(); control?(5,message); onChange?() }
}

/// 公开版只调用开发者自己的鉴权网关。服务端必须从登录状态确认用户、设备和角色归属。
@MainActor final class JoyAccount {
  private let cloud: Cloud
  private let base = "/api/v1/voice/joyinside"
  init(cloud: Cloud) { self.cloud = cloud }

  func resolve(deviceID: String) async throws -> JoyInsideSession.Grant {
    guard !deviceID.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else {
      throw CloudError(message:"京东设备尚未就绪")
    }
    let response = try await cloud.authorized(base + "/session",method:"POST",body:["deviceId":deviceID])
    return try JoyInsideSession.Grant(response)
  }

  func roleAccount() async throws -> (uid:String,id:Int64) {
    let response = try await cloud.authorized(base + "/account")
    guard let raw = response["id"], let id = Int64(String(describing:raw)), !cloud.userID.isEmpty
    else { throw CloudError(message:"无法取得角色账号信息") }
    return (cloud.userID,id)
  }

  func roleBot(_ mac:String) async -> String? {
    guard let result = try? await cloud.authorized(base + "/bot",method:"POST",body:["mac":mac])
    else { return nil }
    return result["botId"] as? String
  }

  func roles(_ uid:String, _ method:String, _ path:String = "", body:[String:Any]? = nil,
             query:[String:String] = [:]) async throws -> Any? {
    guard !uid.isEmpty, uid == cloud.userID else { throw CloudError(message:"账号已切换") }
    var url = URLComponents()
    url.path = base + "/roles" + path
    if !query.isEmpty { url.queryItems = query.map { URLQueryItem(name:$0.key,value:$0.value) } }
    guard let endpoint = url.string else { throw CloudError(message:"角色请求无效") }
    return try await cloud.authorized(endpoint,method:method,body:body)["data"]
  }

  func uploadAvatar(_ image:Data,uid:String) async throws -> String {
    let result = try await roles(uid,"POST","/upload",body:["jpeg":image.base64EncodedString()])
    guard let path = result as? String, let url = URLComponents(string:path), url.scheme == "https",
      url.host != nil, url.user == nil, url.password == nil else { throw CloudError(message:"未取得有效头像地址") }
    return path
  }
}

private enum JoySettings {
  static let socket = "wss://ws.joyinside.com/soulmate/voiceChat/v1"
  static let role = ""
}

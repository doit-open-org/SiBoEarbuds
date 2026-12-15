import Combine
import Foundation

@MainActor final class AiService: ObservableObject {
  @Published var state = "idle"
  @Published var error = ""
  @Published var identity = ""
  @Published var draft: [String: String] = [:]
  @Published var models: [Choice] = []
  @Published var voices: [Choice] = []
  @Published var history: [Chat] = []
  @Published var hasMore = false
  @Published var page = 1
  @Published var saving = false
  @Published var historyLoading = false
  private var original: [String: String] = [:]
  var dirty: Bool { draft != original }
  let mac: String
  let store: DeviceRepository
  weak var ble: BLEManager?
  struct Choice: Identifiable {
    var id: String
    var title: String
    var subtitle: String
  }
  struct Chat: Identifiable {
    var id: String
    var ask: String
    var answer: String
    var time: String
    var timestamp: Double
  }
  private let fields = [
    "llm_model", "voice_id", "character_name", "character_description", "assistant_name",
    "opening_message",
  ]
  private let bodyFields = [
    "name", "character", "character_name", "character_description", "assistant_name", "memory",
    "llm_model", "voice_id", "opening_message",
  ]
  init(mac: String, store: DeviceRepository, ble: BLEManager) {
    self.mac = mac
    self.store = store
    self.ble = ble
  }
  static func valid(_ id: String, mac: String) -> Bool {
    id.range(of: "^[0-9a-fA-F]{20}$", options: .regularExpression) != nil
  }

  private func request(_ path: String, method: String = "GET", body: [String: Any]? = nil)
    async throws -> Any
  {
    guard let u = URL(string: Cloud.aiBase + path), u.scheme == "https" else {
      throw CloudError(message: "AI 地址错误")
    }
    var req = URLRequest(url: u)
    req.httpMethod = method
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    if let body = body { req.httpBody = try JSONSerialization.data(withJSONObject: body) }
    let (data, response) = try await URLSession.shared.data(for: req)
    guard let http = response as? HTTPURLResponse else { throw CloudError(message: "AI 响应无效") }
    if http.statusCode == 404 {
      throw CloudError(message: "耳机尚未完成首次 AI 联网", code: "AI_NOT_REGISTERED")
    }
    guard (200..<300).contains(http.statusCode) else { throw CloudError(message: "AI 服务暂时不可用") }
    let object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    if let obj = object as? [String: Any] {
      if (obj["success"] as? Bool) == false { throw CloudError(message: "AI 服务暂时不可用") }
      if let code = obj["code"] as? Int, code == 404 {
        throw CloudError(message: "耳机尚未完成首次 AI 联网", code: "AI_NOT_REGISTERED")
      }
      if let code = obj["code"] as? Int, code != 0 && !(200..<300).contains(code) {
        throw CloudError(message: "AI 服务未能完成操作")
      }
      return obj["data"] ?? obj
    }
    return object
  }
  func resolveIdentity() async throws -> String {
    guard let d = store.device(mac) else { throw CloudError(message: "设备已解绑") }
    var id = d.aiDeviceID
    if let link = ble?.link(mac), store.snapshot(mac).online {
      let data = try await link.request(.dpGet, V3.tlv(1, Data([75])))
      let units = try V3.parseDP(data)
      guard let value = units[75]?.stringValue, AiService.valid(value, mac: mac) else {
        store.modify(mac) { $0.aiDeviceID = "" }
        throw CloudError(message: "设备固件没有返回有效 AI 身份")
      }
      id = value
      store.modify(mac) { $0.aiDeviceID = value }
    }
    guard AiService.valid(id, mac: mac) else { throw CloudError(message: "请先连接设备读取 AI 身份") }
    return id.uppercased()
  }
  func load() async {
    if store.isDemo {
      identity = "12345678665544332211"
      models = [.init(id: "qwen", title: "通义千问", subtitle: "通用对话"), .init(id: "deepseek", title: "DeepSeek", subtitle: "推理模型")]
      voices = [.init(id: "warm", title: "温柔女声", subtitle: "中文"), .init(id: "clear", title: "清澈男声", subtitle: "中文 · English")]
      draft = ["llm_model": "qwen", "voice_id": "warm", "character_name": "温柔老师", "assistant_name": "小智", "character_description": "你是一位耐心的老师，回答简洁，喜欢用生活中的例子解释问题。", "opening_message": "今天有什么想和我聊的？"]
      original = draft; state = "ready"; error = ""; return
    }
    state = "loading"
    error = ""
    do {
      identity = try await resolveIdentity()
      guard let exists = try await request("/api/user/device/exists/\(identity)") as? Bool else {
        throw CloudError(message: "AI 注册状态无效")
      }
      guard exists else {
        state = "unregistered"
        return
      }
      guard let raw = try await request("/api/user/device/\(identity)") as? [String: Any] else {
        throw CloudError(message: "AI 配置无效")
      }
      let config = try configBody(raw)
      draft = Dictionary(uniqueKeysWithValues: fields.map { ($0, config[$0] as? String ?? "") })
      original = draft
      let product = raw["product_id"] as? String
      if let list = (try? await request("/api/user/model/llm")) as? [[String: Any]] {
        models = list.compactMap { row in
          guard !(row["is_deleted"] as? Bool ?? false), row["is_active"] as? Bool ?? true,
            let name = row["name"] as? String, !name.isEmpty
          else { return nil }
          if let p = row["product_id"] as? String, !p.isEmpty, p != product { return nil }
          return Choice(id: name, title: name, subtitle: row["model_name"] as? String ?? "")
        }
      }
      if let data = (try? await request("/api/v1/voices/\(identity)")) as? [String: Any] {
        let list =
          (data["general"] as? [[String: Any]] ?? []) + (data["user"] as? [[String: Any]] ?? [])
        voices = list.compactMap { row in
          guard !(row["is_deleted"] as? Bool ?? false), row["is_active"] as? Bool ?? true,
            let id = row["voice_id"] as? String, !id.isEmpty
          else { return nil }
          return Choice(
            id: id, title: row["voice_name"] as? String ?? id,
            subtitle: (row["supported_languages"] as? [String])?.joined(separator: " · ") ?? "")
        }
      }
      state = "ready"
    } catch {
      let e = error as? CloudError
      state = e?.code == "AI_NOT_REGISTERED" ? "unregistered" : "error"
      self.error = error.userMessage
    }
  }
  private func configBody(_ raw: [String: Any]) throws -> [String: Any] {
    guard (raw["device_id"] as? String)?.uppercased() == identity else {
      throw CloudError(message: "AI 设备身份不匹配")
    }
    var body: [String: Any] = ["device_id": identity]
    for field in bodyFields {
      let value = field == "character" ? raw[field] ?? raw["current_character_id_str"] : raw[field]
      guard let value = value else { throw CloudError(message: "AI 配置字段不完整") }
      if value is NSNull {
        body[field] = ""
      } else if let s = value as? String {
        body[field] = s
      } else if field == "character", let n = value as? NSNumber {
        body[field] = n.stringValue
      } else {
        throw CloudError(message: "AI 配置字段格式不正确")
      }
    }
    return body
  }
  func save() async throws {
    if store.isDemo { original = draft; return }
    saving = true
    defer { saving = false }
    let changes = fields.filter { draft[$0] != original[$0] }
    guard !changes.isEmpty else { return }
    guard let current = try await request("/api/user/device/\(identity)") as? [String: Any] else {
      throw CloudError(message: "读取云端配置失败")
    }
    var body = try configBody(current)
    for key in changes {
      guard (body[key] as? String ?? "") == original[key] else {
        throw CloudError(message: "云端设置已变化，请刷新后重新编辑")
      }
      body[key] = draft[key] ?? ""
    }
    _ = try await request("/api/user/device", method: "POST", body: body)
    guard let verified = try await request("/api/user/device/\(identity)") as? [String: Any] else {
      throw CloudError(message: "保存后回读失败")
    }
    let result = try configBody(verified)
    for key in fields {
      guard (result[key] as? String ?? "") == (body[key] as? String ?? "") else {
        throw CloudError(message: "保存结果未能确认，请重新刷新")
      }
    }
    original = draft
  }
  static func timestamp(_ value: Any?) -> Double {
    if let number = value as? NSNumber {
      let v = number.doubleValue
      return abs(v) >= 1e11 ? v / 1000 : v
    }
    guard var text = value as? String else { return 0 }
    if let n = Double(text) { return abs(n) >= 1e11 ? n / 1000 : n }
    text = text.replacingOccurrences(of: " ", with: "T")
    let hasZone =
      text.hasSuffix("Z")
      || text.range(of: "[+-][0-9]{2}:?[0-9]{2}$", options: .regularExpression) != nil
    if !hasZone { text += "+08:00" }
    let fmt = ISO8601DateFormatter()
    fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = fmt.date(from: text) { return date.timeIntervalSince1970 }
    fmt.formatOptions = [.withInternetDateTime]
    return fmt.date(from: text)?.timeIntervalSince1970 ?? 0
  }
  func loadHistory(reset: Bool = false) async {
    guard !historyLoading else { return }
    historyLoading = true
    defer { historyLoading = false }
    if store.isDemo {
      state = "ready"
      history = [.init(id: "demo-1", ask: "今天有什么学习建议？", answer: "每天留出一点时间，选一个感兴趣的问题，动手试一试。", time: "演示对话", timestamp: 0)]
      hasMore = false; return
    }
    if identity.isEmpty { await load() }
    guard state == "ready" else { return }
    let target = reset ? 1 : page
    do {
      let value = try await request(
        "/api/v1/chat_history/page/\(identity)?page=\(target)&page_size=20")
      let obj = value as? [String: Any]
      let rows =
        (value as? [[String: Any]]) ?? (obj?["items"] as? [[String: Any]])
        ?? (obj?["records"] as? [[String: Any]]) ?? (obj?["list"] as? [[String: Any]])
        ?? (obj?["chat_history"] as? [[String: Any]]) ?? []
      let items = rows.enumerated().compactMap { idx, row -> Chat? in
        guard let ask = row["ask"] as? String, let answer = row["answer"] as? String else {
          return nil
        }
        return Chat(
          id: String(describing: row["id"] ?? "\(target)-\(idx)-\(ask)"), ask: ask, answer: answer,
          time: String(describing: row["create_time"] ?? ""),
          timestamp: AiService.timestamp(row["create_time"]))
      }
      let combined = (reset ? [] : history) + items
      var ids = Set<String>()
      history = combined.filter { ids.insert($0.id).inserted }.sorted {
        ($0.timestamp, $0.id) < ($1.timestamp, $1.id)
      }
      let totalPages = obj?["total_page"] as? Int
      hasMore = totalPages.map { target < $0 } ?? (obj?["has_more"] as? Bool) ?? (rows.count >= 20)
      page = target + 1
      error = ""
    } catch { self.error = error.userMessage }
  }
}

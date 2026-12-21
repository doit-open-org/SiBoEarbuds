import Combine
import Foundation

enum QulianServer: String {
  case production = "prod", test
  static let selectionKey = "qulian-server"
  static let current = selected(in:.standard)
  static func selected(in defaults: UserDefaults) -> QulianServer {
    QulianServer(rawValue:defaults.string(forKey:selectionKey) ?? "") ?? .production
  }
  var name: String { self == .production ? "正式服务器" : "测试服务器" }
  var host: String { URLComponents(string:base)?.host ?? "" }
  var base: String { self == .production ? ServiceConfiguration.api : ServiceConfiguration.testAPI }
  func key(_ name:String) -> String { self == .production ? name : "test-" + name }

  // 进程内服务器固定。新进程先退出旧账号并重建绑定上报队列，避免旧请求带着令牌切到新域名。
  @MainActor func prepare(store:DeviceRepository,defaults:UserDefaults,removeCredential:(String) -> Void) {
    let last = QulianServer(rawValue:defaults.string(forKey:"last-server") ?? "") ?? .production
    guard last != self else { return }
    removeCredential(last.key("account-access"))
    removeCredential(key("account-access"))
    for name in ["last-account-id","account-profile-v2","account-key-invalid","products-v1",PanelRepository.serverKey] {
      defaults.removeObject(forKey:name)
    }
    for name in defaults.dictionaryRepresentation().keys where name.hasPrefix("panel-current-") {
      defaults.removeObject(forKey:name)
    }
    for device in store.devices {
      store.modify(device.mac) {
        $0.pendingBind = true; $0.syncedUserID = nil; $0.metaSynced = false; $0.jdUser = nil
      }
    }
    // 锁屏启动时 Keychain 删除可能失败，必须等用户在新环境重新登录。
    defaults.set(true,forKey:"server-login-required")
    defaults.set(rawValue,forKey:"last-server")
  }
}

struct CloudError: LocalizedError {
  var message: String
  var code: String = ""
  var status: Int = 0
  var errorDescription: String? { message }
}
@MainActor final class ProductCatalog: ObservableObject {
  static let shared = ProductCatalog()
  @Published var products: [String: Product] = [:]
  @Published var online = false
  struct Product: Codable {
    var category: String
    var name: String
    var defaultSkin: String
    var skins: [String: Skin]
    var panels: [PanelReference]? = nil
  }
  struct Skin: Codable {
    var label: String
    var swatch: String
    var thumb: String? = nil
    var parts: [String: String]? = nil
  }
  init() {
    let white = Skin(label: "珍珠白", swatch: "#f1f2f5")
    let black = Skin(label: "曜石黑", swatch: "#1d1e22")
    products = [
      "EARP01": Product(
        category: "earbuds", name: "智能耳机", defaultSkin: "white",
        skins: ["white": white, "black": black]),
      "EARP03": Product(category: "earbuds", name: "智能耳机 Lite", defaultSkin: "white", skins: ["white": white, "black": black]),
      "EARP02": Product(
        category: "earbuds", name: "智能耳机 Pro", defaultSkin: "black", skins: ["black": black]),
    ]
    if let d = UserDefaults.standard.data(forKey: "products-v1"),
      let p = try? JSONDecoder().decode([String: Product].self, from: d), !p.isEmpty
    {
      products.merge(p) { _, new in new }
    }
  }
  func load() async {
    do {
      let result = try await Cloud.request(base: Cloud.base, path: "/api/v1/products", auth: nil)
      guard let raw = result["products"] as? [String: Any] else {
        throw CloudError(message: "产品资料格式无效")
      }
      let data = try JSONSerialization.data(withJSONObject: raw)
      let decoded = try JSONDecoder().decode([String: Product].self, from: data)
      guard !decoded.isEmpty, decoded.values.allSatisfy({ $0.skins[$0.defaultSkin] != nil }) else {
        throw CloudError(message: "产品资料不完整")
      }
      products = decoded
      UserDefaults.standard.set(data, forKey: "products-v1")
      online = true
    } catch { online = false }
  }
}
struct AccountCredentials {
  var read: () -> String
  var write: (String) -> Bool
  var remove: () -> Void
  static var keychain: AccountCredentials {
    let key = QulianServer.current.key("account-access")
    return AccountCredentials(read: { SecureStore.get(key).flatMap { String(data:$0,encoding:.utf8) } ?? "" },
      write: { SecureStore.set(key,Data($0.utf8)) }, remove: { SecureStore.remove(key) })
  }
}

struct AccountUser: Codable, Equatable {
  var id: String
  var uid: String
  var account: String
  var accountChanged: Bool
  var hasPassword: Bool
  var nickname: String
  init(_ value: [String: Any]) throws {
    guard let raw = value["id"], !(raw is NSNull), !String(describing: raw).isEmpty else {
      throw CloudError(message: "账号数据不完整")
    }
    id = String(describing: raw); uid = value["uid"].flatMap { $0 is NSNull ? nil : String(describing:$0) } ?? ""
    account = value["account"] as? String ?? ""
    accountChanged = value["accountChanged"] as? Bool ?? false
    hasPassword = value["hasPassword"] as? Bool ?? false
    nickname = value["nickname"] as? String ?? ""
  }
  static func validAccount(_ value: String) -> Bool {
    value.range(of: "^[A-Za-z0-9_]{6,20}$", options: .regularExpression) != nil
  }
  static func validPassword(_ value: String) -> Bool { (8...64).contains(value.utf16.count) }
}

@MainActor final class Cloud: ObservableObject {
  static let base = QulianServer.current.base, aiBase = ServiceConfiguration.ai
  @Published var userID = ""
  @Published var nickname = ""
  @Published var error = ""
  @Published var accessKeyInvalid = false
  @Published private(set) var user: AccountUser?
  @Published private(set) var needLogin = false
  @Published private(set) var deletingAccount = false
  @Published var accountDeletionMessage = ""
  var loggedIn: Bool { store.isDemo ? user != nil && !needLogin : !tokenValue.isEmpty }
  var displayName: String { user?.account.isEmpty == false ? user!.account : (nickname.isEmpty ? "设备用户" : nickname) }
  var onAccountChanged: (() -> Void)?
  var onAccountDeleted: ((String) async -> String)?
  typealias AccountRequest = (String, String, [String: Any]?, String?) async throws -> [String: Any]
  private let accountRequest: AccountRequest
  private let hasAccountService: Bool
  private let credentials: AccountCredentials
  private let defaults: UserDefaults
  private var lastSync: Date?
  struct Peer {
    var mac: String
    var name: String
    var online: Bool
    var mine: Bool

    // 跨账号时服务端只给脱敏地址，好友关系以 ic.peer 为准。只有自己的耳机能用地址查本机设备。
    var localMAC: String? { mine ? V3.canonicalMAC(mac) : nil }
    static func parse(_ row: [String: Any]) -> Peer? {
      guard let ic = row["ic"] as? [String: Any], let peer = ic["peer"] as? [String: Any] else { return nil }
      let raw = peer["mac"] as? String ?? ""
      let nick = (peer["ownerNick"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      return Peer(mac: V3.canonicalMAC(raw) ?? raw, name: nick.isEmpty ? "好友" : nick,
        online: peer["online"] as? Bool ?? false, mine: peer["mine"] as? Bool ?? false)
    }
  }
  @Published var peers: [String: Peer] = [:]
  @Published private(set) var changingPairing = false
  private var pairingRevision = 0
  var tokenValue = ""
  private var loginTask: Task<Bool, Never>?
  private var loginEpoch = 0
  private var bindingRevision = 0
  private var syncing = false
  private var forceAfterSync = false
  let store: DeviceRepository
  weak var ble: BLEManager?
  init(store: DeviceRepository, credentials: AccountCredentials = .keychain, defaults: UserDefaults = .standard, accountRequest: AccountRequest? = nil) {
    self.credentials = credentials; self.defaults = defaults
    self.store = store
    // 测试注入的请求实现不依赖服务器地址，默认传输仍需配置 HTTPS 服务。
    self.hasAccountService = accountRequest != nil || !Self.base.isEmpty
    self.accountRequest = accountRequest ?? { path, method, body, token in
      try await Cloud.request(base: Cloud.base, path: path, method: method, body: body, auth: token)
    }
    userID = defaults.string(forKey: "last-account-id") ?? ""
    if let data = defaults.data(forKey: "account-profile-v2") {
      user = try? JSONDecoder().decode(AccountUser.self, from: data)
      nickname = user?.nickname ?? ""
    }
    needLogin = !Self.base.isEmpty && !store.isDemo && accessKey.isEmpty
    if !store.isDemo, !userID.isEmpty {
      for device in store.devices where !device.pendingBind && device.syncedUserID == nil {
        store.modify(device.mac) { $0.syncedUserID = userID }
      }
    }
    if store.isDemo { user = try? AccountUser(["id":"demo", "uid":"demo", "account":"qulian_demo", "hasPassword":!ProcessInfo.processInfo.arguments.contains("--ui-no-password")]); userID = "demo" }
    #if DEBUG
    if store.isDemo, ProcessInfo.processInfo.arguments.contains("--ui-paired-friend"), let mac = store.activeDevice?.mac {
      let peer: [String: Any] = ["mine": false, "mac": "**:**:**:**:12:34", "ownerNick": "小明", "online": false]
      applyPairing([["mac": mac, "ic": ["peer": peer]]])
    }
    #endif
  }
  var accessKey: String {
    defaults.bool(forKey:"server-login-required") ? "" : credentials.read()
  }
  static func normalizeKey(_ input: String) -> String? {
    var raw = input.uppercased().filter { !$0.isWhitespace && $0 != "-" }
    if raw.hasPrefix("BK_") { raw = String(raw.dropFirst(3)) }
    raw = raw.map { $0 == "O" ? "0" : ($0 == "I" || $0 == "L" ? "1" : $0) }.map(String.init)
      .joined()
    let allowed = Set("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
    guard raw.count == 28, raw.allSatisfy({ allowed.contains($0) }) else { return nil }
    let a = Array(raw)
    return "bk_"
      + stride(from: 0, to: 28, by: 4).map { String(a[$0..<$0 + 4]) }.joined(separator: "-")
  }
  static func request(
    base: String, path: String, method: String = "GET", body: [String: Any]? = nil, auth: String?
  ) async throws -> [String: Any] {
    guard !base.isEmpty else { throw CloudError(message: "本地模式未配置云服务") }
    guard var components = URLComponents(string: base + path), components.scheme == "https",
      components.host != nil
    else { throw CloudError(message: "无效的 HTTPS 服务地址") }
    components.fragment = nil
    guard let url = components.url else { throw CloudError(message: "无效的服务地址") }
    var req = URLRequest(url: url)
    req.httpMethod = method
    req.timeoutInterval = 20
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    if let auth = auth, !auth.isEmpty {
      req.setValue("Bearer " + auth, forHTTPHeaderField: "Authorization")
    }
    if let body = body { req.httpBody = try JSONSerialization.data(withJSONObject: body) }
    let (data, response) = try await URLSession.shared.data(for: req)
    guard let http = response as? HTTPURLResponse else { throw CloudError(message: "服务没有返回有效响应") }
    let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    guard (200..<300).contains(http.statusCode) else {
      throw CloudError(
        message: json["message"] as? String ?? "服务返回 HTTP \(http.statusCode)",
        code: json["code"] as? String ?? "", status: http.statusCode)
    }
    return json
  }
  private func saveUser(_ value: [String: Any]) throws {
    let next = try AccountUser(value)
    user = next; userID = next.id; nickname = next.nickname
    defaults.set(next.id, forKey: "last-account-id")
    defaults.set(try JSONEncoder().encode(next), forKey: "account-profile-v2")
  }
  private func saveLogin(_ result: [String: Any], requireKey: Bool) throws {
    guard let token = result["token"] as? String, !token.isEmpty,
      let raw = result["user"] as? [String: Any] else { throw CloudError(message: "登录返回数据不完整") }
    _ = try AccountUser(raw)
    let newKey = (result["loginKey"] as? String) ?? (result["accessKey"] as? String)
    guard !requireKey || newKey?.isEmpty == false else { throw CloudError(message: "服务未返回登录密钥") }
    if let key = newKey, !key.isEmpty, !credentials.write(key) {
      throw CloudError(message: "无法安全保存登录信息")
    }
    if newKey?.isEmpty == false { defaults.removeObject(forKey:"server-login-required") }
    try saveUser(raw); tokenValue = token; needLogin = false; accessKeyInvalid = false; error = ""
    defaults.removeObject(forKey: "account-key-invalid")
  }
  func ensureLogin() async -> Bool {
    guard hasAccountService else { return false }
    guard !deletingAccount else { return false }
    guard !store.isDemo else { return false }
    if !tokenValue.isEmpty && !userID.isEmpty { return true }
    let key = accessKey
    guard !key.isEmpty else { needLogin = true; error = "请先登录账号"; return false }
    if let pending = loginTask { return await pending.value }
    let epoch = loginEpoch
    let pending = Task { @MainActor in
      do {
        let result = try await self.accountRequest("/api/v1/auth/app-login", "POST", ["loginKey":key], nil)
        guard epoch == self.loginEpoch else { return false }
        try self.saveLogin(result, requireKey: false)
        return true
      } catch {
        guard epoch == self.loginEpoch else { return false }
        if let e = error as? CloudError, e.status == 401 || e.code == "INVALID_ACCESS_KEY" {
          self.clearLogin(); self.error = "登录已失效，请重新登录"
        } else { self.error = error.userMessage }
        return false
      }
    }
    loginTask = pending
    let ok = await pending.value
    if epoch == loginEpoch { loginTask = nil }
    return ok
  }
  func authorized(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> [String: Any] {
    guard !deletingAccount else { throw CloudError(message: "正在注销账号，请稍候") }
    guard hasAccountService else { throw CloudError(message: "本地模式未配置云服务") }
    guard await ensureLogin() else { throw CloudError(message: error.isEmpty ? "请先登录账号" : error) }
    let epoch = loginEpoch, account = userID
    do {
      let result = try await accountRequest(path, method, body, tokenValue)
      guard epoch == loginEpoch, account == userID else { throw CloudError(message: "账号已切换，请重试") }
      return result
    } catch let e as CloudError where e.status == 401 {
      guard epoch == loginEpoch else { throw CloudError(message: "账号已切换，请重试") }
      tokenValue = ""
      guard await ensureLogin(), epoch == loginEpoch, account == userID else { throw e }
      let result = try await accountRequest(path, method, body, tokenValue)
      guard epoch == loginEpoch, account == userID else { throw CloudError(message: "账号已切换，请重试") }
      return result
    }
  }
  private func performLogin(path: String, body: [String: Any], merging: Bool) async throws {
    guard !deletingAccount else { throw CloudError(message: "正在注销账号，请稍候") }
    accountDeletionMessage = ""
    if store.isDemo {
      store.deviceRemovalNotice = nil
      user = try AccountUser(["id":"demo","uid":"demo","account":body["account"] as? String ?? "qulian_demo","hasPassword":true])
      userID = "demo"; needLogin = false; error = ""; onAccountChanged?(); return
    }
    loginEpoch += 1; let epoch = loginEpoch
    loginTask?.cancel(); loginTask = nil
    let result = try await accountRequest(path, "POST", body, merging && !tokenValue.isEmpty ? tokenValue : nil)
    guard epoch == loginEpoch else { throw CloudError(message: "登录操作已取消") }
    try saveLogin(result, requireKey: true)
    store.deviceRemovalNotice = nil
    peers = [:]; lastSync = nil; onAccountChanged?()
    await synchronize(force: true)
  }
  func directUse() async throws { try await performLogin(path: "/api/v1/auth/app-login", body: [:], merging: false) }
  func accountLogin(account: String, password: String) async throws {
    let value = account.trimmingCharacters(in: .whitespacesAndNewlines)
    guard AccountUser.validAccount(value), !password.isEmpty else { throw CloudError(message: "请输入正确的账号和密码") }
    try await performLogin(path: "/api/v1/auth/account-login", body: ["account":value,"password":password], merging: true)
  }
  private func clearLogin() {
    store.deviceRemovalNotice = nil
    credentials.remove(); tokenValue = ""; userID = ""; user = nil; nickname = ""
    peers = [:]; needLogin = true; lastSync = nil
    defaults.removeObject(forKey: "last-account-id")
    defaults.removeObject(forKey: "account-profile-v2")
  }
  func logout() {
    guard !deletingAccount else { return }
    store.deviceRemovalNotice = nil
    if store.isDemo { user = nil; userID = ""; needLogin = true; onAccountChanged?(); return }
    loginEpoch += 1; loginTask?.cancel(); loginTask = nil
    clearLogin(); onAccountChanged?()
  }
  func deleteAccount(password: String) async throws {
    guard !deletingAccount else { throw CloudError(message: "正在注销账号，请勿重复提交") }
    guard user?.hasPassword == true else { throw CloudError(message: "请先设置密码，再注销账号") }
    guard !password.isEmpty else { throw CloudError(message: "请输入当前账号密码") }
    let owner = userID
    guard !owner.isEmpty else { throw CloudError(message: "请先登录账号") }
    if !store.isDemo, !(await ensureLogin()) { throw CloudError(message: "请先登录账号") }
    guard !deletingAccount else { throw CloudError(message: "正在注销账号，请勿重复提交") }
    guard owner == userID else { throw CloudError(message: "账号已切换，请重试") }
    deletingAccount = true
    ble?.setAccountDeletionInProgress(true)
    defer { deletingAccount = false; ble?.setAccountDeletionInProgress(false) }
    // Invalidate in-flight syncs before submitting. Do not replay this destructive POST on a 401.
    loginEpoch += 1
    loginTask?.cancel(); loginTask = nil; forceAfterSync = false
    if !store.isDemo {
      let result = try await accountRequest("/api/v1/me/delete", "POST", ["password": password], tokenValue)
      if result["ok"] as? Bool == false || result["success"] as? Bool == false {
        throw CloudError(message: result["message"] as? String ?? "注销未完成，请稍后重试")
      }
    }
    let detail = await onAccountDeleted?(owner) ?? ""
    if store.isDemo {
      user = nil; userID = ""; nickname = ""; tokenValue = ""; peers = [:]; needLogin = true
    } else {
      defaults.removeObject(forKey: QulianServer.current.key("pending-unbind-" + owner))
      clearLogin()
    }
    error = ""; accessKeyInvalid = false
    accountDeletionMessage = detail.isEmpty ? "账号已注销" : "账号已注销。" + detail
    onAccountChanged?()
  }
  func refreshUser() async throws {
    let result = try await authorized("/api/v1/me")
    try saveUser(result["user"] as? [String: Any] ?? result)
  }
  func stableUID() async throws -> String {
    if user?.uid.isEmpty != false { try await refreshUser() }
    guard let uid = user?.uid, !uid.isEmpty else { throw CloudError(message: "账号身份尚未取得") }
    return uid
  }
  func changeAccount(_ value: String) async throws {
    guard AccountUser.validAccount(value) else { throw CloudError(message: "账号须为 6～20 位字母、数字或下划线") }
    guard user?.accountChanged != true else { throw CloudError(message: "账号只能修改一次") }
    if store.isDemo { user?.account = value; user?.accountChanged = true; return }
    let result = try await authorized("/api/v1/me/account", method: "PUT", body: ["account":value])
    try saveUser(result["user"] as? [String: Any] ?? result)
  }
  func setPassword(_ password: String, oldPassword: String?) async throws {
    guard AccountUser.validPassword(password) else { throw CloudError(message: "密码须为 8～64 位") }
    if user?.hasPassword == true, oldPassword?.isEmpty != false { throw CloudError(message:"请输入原密码") }
    if store.isDemo { user?.hasPassword = true; return }
    var body = ["password":password]
    if let old = oldPassword { body["oldPassword"] = old }
    let result = try await authorized("/api/v1/me/password", method: "PUT", body: body)
    try saveUser(result["user"] as? [String: Any] ?? result)
  }
  func reportBind(_ mac: String) async {
    guard !deletingAccount else { return }
    let epoch = loginEpoch
    guard let d = store.device(mac), d.pendingBind, let key = store.key(mac) else { return }
    do {
      var body: [String: Any] = ["mac": d.mac, "pid": d.pid, "sn": d.serial, "fwVer": d.firmware,
        "hwVer": d.hardware, "bindKey": key.hex, "userTag": d.userTag]
      if AiService.valid(d.aiDeviceID,mac:mac) { body["aiDeviceId"] = d.aiDeviceID }
      if !d.nickname.isEmpty { body["nickname"] = d.nickname }
      if !d.skin.isEmpty { body["skin"] = d.skin }
      _ = try await authorized(
        "/api/v1/devices/bind", method: "POST",
        body: body)
      guard epoch == loginEpoch, store.key(mac) == key else { return }
      bindingRevision += 1
      store.modify(mac) {
        $0.pendingBind = $0.aiDeviceID != d.aiDeviceID
        $0.syncedUserID = userID
      }
    } catch { if epoch == loginEpoch { self.error = "绑定已保存在本机，服务器同步待重试：" + error.userMessage } }
  }
  func reportMetadata(_ mac: String) async {
    guard !deletingAccount else { return }
    let epoch = loginEpoch
    guard let before = store.device(mac), !before.pendingBind else { return }
    do {
      _ = try await authorized(
        "/api/v1/devices/\(mac.replacingOccurrences(of:":",with:""))", method: "PATCH",
        body: ["nickname": before.nickname, "skin": before.skin])
      store.modify(mac) {
        if $0.nickname == before.nickname && $0.skin == before.skin { $0.pendingMeta = false; $0.metaSynced = true }
      }
    } catch let e as CloudError where e.code == "NOT_YOUR_DEVICE" {
      if epoch == loginEpoch { store.modify(mac) { $0.pendingMeta = false } }
    } catch { if epoch == loginEpoch { self.error = "设备资料待同步：" + error.userMessage } }
  }
  static func unboundElsewhere(server: Set<String>, local: [SavedDevice], owner: String) -> [String] {
    local.filter { !$0.pendingBind && $0.syncedUserID == owner && !server.contains($0.mac) }.map(\.mac)
  }
  static func transfers(_ response:[String:Any], devices:Set<String>) -> Set<String> {
    Set((response["transferred"] as? [String] ?? []).compactMap(V3.canonicalMAC)).subtracting(devices)
  }
  func removeDevicesUnboundElsewhere(_ macs: [String], transferred:Set<String> = []) {
    var messages: [String] = []
    for mac in macs {
      guard let device = store.device(mac) else { continue }
      let name = device.nickname.isEmpty ? device.mac : device.nickname
      if let ble = ble { ble.forget(mac) } else { store.remove(mac) }
      messages.append("耳机「\(name)」" + (transferred.contains(mac) ? "已被重新绑定" : "已在其他端移除"))
    }
    // Like Android's NoticesDialog, this notification is consumed on dismissal.
    if !messages.isEmpty { store.deviceRemovalNotice = messages.joined(separator: "\n") }
  }
  private func pairingRows(_ response: [String: Any]) throws -> [[String: Any]] {
    guard let rows = response["devices"] as? [[String: Any]],
      rows.allSatisfy({ ($0["mac"] as? String).flatMap(V3.canonicalMAC) != nil }) else {
      throw CloudError(message: "配对资料格式无效，请重新刷新")
    }
    return rows
  }
  private func applyPairing(_ rows: [[String: Any]]) {
    var updated: [String: Peer] = [:]
    for row in rows {
      guard let mac = (row["mac"] as? String).flatMap(V3.canonicalMAC) else { continue }
      updated[mac] = Peer.parse(row)
    }
    // Publish the confirmed server relationship before waiting for any BLE writes.
    peers = updated
  }
  private func syncPairingCodes(_ rows: [[String: Any]], epoch: Int, revision: Int) async throws -> Bool {
    var complete = true
    for row in rows {
      guard epoch == loginEpoch, revision == pairingRevision, !deletingAccount else {
        throw CloudError(message: "配对状态已变更，请刷新后查看")
      }
      guard let mac = (row["mac"] as? String).flatMap(V3.canonicalMAC), store.snapshot(mac).online else { continue }
      let ic = row["ic"] as? [String: Any]
      let code = (ic?["code"] as? NSNumber)?.uint32Value ?? 0
      guard store.snapshot(mac).values[69]?.number != Int(Int32(bitPattern: code)) else { continue }
      do {
        if let link = ble?.link(mac) { try await link.setDP(V3.dpInt(69, code)) }
        else { complete = false }
      } catch { complete = false }
    }
    guard epoch == loginEpoch, revision == pairingRevision else { throw CloudError(message: "账号或配对已变更，请刷新") }
    return complete
  }
  /// User-initiated pairing refresh never uses the 30-second background-sync throttle.
  func refreshPairing() async throws {
    guard !changingPairing else { throw CloudError(message: "正在处理对讲配对，请稍候") }
    if store.isDemo { return }
    pairingRevision += 1
    _ = try await loadPairing(epoch: loginEpoch, revision: pairingRevision)
  }
  func syncIntercomCode() async throws {
    guard !store.isDemo, !changingPairing, !deletingAccount, await ensureLogin() else { return }
    _ = try await loadPairing(epoch:loginEpoch,revision:pairingRevision)
  }
  private func loadPairing(epoch: Int, revision: Int) async throws -> Bool {
    let result = try await authorized("/api/v1/devices")
    try Task.checkCancellation()
    guard epoch == loginEpoch, revision == pairingRevision else { throw CloudError(message: "账号或配对已变更，请刷新") }
    let rows = try pairingRows(result)
    applyPairing(rows)
    return try await syncPairingCodes(rows, epoch: epoch, revision: revision)
  }
  func changePairing(mac: String, peer: String? = nil, token: String? = nil) async throws -> String {
    guard !changingPairing, !deletingAccount else { throw CloudError(message: "正在处理账号或配对，请稍候") }
    let removing = peer == nil && token == nil
    changingPairing = true; pairingRevision += 1
    let epoch = loginEpoch, revision = pairingRevision
    defer { changingPairing = false }
    let success = removing ? "已解除配对" : "配对成功"
    if store.isDemo {
      try await Task.sleep(nanoseconds: 350_000_000)
      if removing {
        let other = peers[mac]?.localMAC
        peers.removeValue(forKey: mac)
        if let other = other, peers[other]?.mac == mac { peers.removeValue(forKey: other) }
      } else if let other = peer {
        peers[mac] = Peer(mac: other, name: "我的耳机", online: true, mine: true)
        peers[other] = Peer(mac: mac, name: "我的耳机", online: true, mine: true)
      }
      return success
    }
    let path = removing ? "/api/v1/pairs/\(mac.replacingOccurrences(of: ":", with: ""))"
      : token.map { "/api/v1/pair-tokens/\($0)/accept" } ?? "/api/v1/pairs"
    var body: [String: Any] = ["mac": mac]
    if let peer = peer { body["peerMac"] = peer }
    let response = try await authorized(path, method: removing ? "DELETE" : "POST", body: removing ? nil : body)
    guard epoch == loginEpoch else { throw CloudError(message: "账号已切换，请刷新") }
    lastSync = nil
    // Keep the confirmed result even if the follow-up read fails.
    var confirmedRows = try? pairingRows(response)
    if let rows = confirmedRows { applyPairing(rows) }
    else if removing {
      let other = peers[mac]?.localMAC
      peers.removeValue(forKey: mac)
      if let other = other, peers[other]?.mac == mac { peers.removeValue(forKey: other) }
      // 解除只让选中的耳机退出，另一副耳机可能继续持有原码。
      confirmedRows = [["mac": mac, "ic": ["code": 0]]]
    }
    do {
      let synced = try await loadPairing(epoch: epoch, revision: revision)
      return synced ? success : success + "，耳机设置待重连后同步"
    } catch {
      guard epoch == loginEpoch else { throw error }
      if let rows = confirmedRows { _ = try? await syncPairingCodes(rows, epoch: epoch, revision: revision) }
      return success + "，最新资料暂未获取，请稍后重新进入"
    }
  }
  // 只采纳当前账号下这副耳机的最新密钥。挂起中的本机绑定、网络错误或缺失记录均不改本地数据。
  func checkOwnership(_ mac: String) async -> Bool {
    guard !store.isDemo, !deletingAccount, let old = store.key(mac), await ensureLogin() else { return false }
    let epoch = loginEpoch
    do {
      let response = try await authorized("/api/v1/devices")
      guard epoch == loginEpoch, !deletingAccount, store.key(mac) == old,
        let device = store.device(mac), !device.pendingBind, device.syncedUserID == userID else { return false }
      let rows = try pairingRows(response)
      guard let row = rows.first(where:{ V3.canonicalMAC($0["mac"] as? String ?? "") == mac }) else {
        if Self.transfers(response,devices:[]).contains(mac) { removeDevicesUnboundElsewhere([mac],transferred:[mac]) }
        return false
      }
      guard
        let text = row["bindKey"] as? String, let key = Data(hex:text), key.count == 16, key != old
      else { return false }
      try store.setKey(key,for:mac)
      store.modify(mac) { $0.userTag = row["userTag"] as? String ?? $0.userTag }
      return true
    } catch { return false }
  }
  func synchronize(force: Bool = false) async {
    guard !deletingAccount, !changingPairing else { return }
    guard !syncing else { if force { forceAfterSync = true }; return }
    if !force, let last = lastSync, Date().timeIntervalSince(last) < 30 { return }
    syncing = true
    defer { syncing = false; if forceAfterSync { forceAfterSync = false; Task { await self.synchronize(force:true) } } }
    guard await ensureLogin() else { return }
    let epoch = loginEpoch, owner = userID
    try? await refreshUser()
    guard epoch == loginEpoch else { return }
    await flushUnbind()
    guard epoch == loginEpoch else { return }
    for d in store.devices {
      if d.pendingBind { await reportBind(d.mac) }
      if d.pendingMeta { await reportMetadata(d.mac) }
      guard epoch == loginEpoch else { return }
    }
    do {
      let revision = bindingRevision
      let pairRevision = pairingRevision
      let r = try await authorized("/api/v1/devices")
      guard epoch == loginEpoch, pairRevision == pairingRevision, !changingPairing else { return }
      guard let list = r["devices"] as? [[String:Any]], list.allSatisfy({ ($0["mac"] as? String).flatMap(V3.canonicalMAC) != nil }) else { throw CloudError(message:"设备列表格式无效") }
      let serverMACs = Set(list.compactMap { ($0["mac"] as? String).flatMap(V3.canonicalMAC) })
      // 拉取期间有绑定上报成功时，旧列表不能覆盖或移除新绑定。
      guard revision == bindingRevision else { forceAfterSync = true; return }
      let transfers = Self.transfers(r,devices:serverMACs)
      removeDevicesUnboundElsewhere(Self.unboundElsewhere(server:serverMACs,local:store.devices,owner:owner),transferred:transfers)
      let pending = Set(pendingUnbinds)
      var restored = 0
      var nextPeers: [String: Peer] = [:]
      for row in list {
        guard epoch == loginEpoch, pairRevision == pairingRevision, !changingPairing else { return }
        guard let rawMac = row["mac"] as? String, let mac = V3.canonicalMAC(rawMac),
          let pid = row["pid"] as? String, !pending.contains(mac)
        else { continue }
        // 本机刚换绑但还未上报成功时，服务端仍可能返回旧 userTag 和对讲码。
        guard store.device(mac)?.pendingBind != true else { continue }
        var d = store.device(mac) ?? SavedDevice(mac: mac, pid: pid.uppercased())
        if let h = row["bindKey"] as? String, let key = Data(hex: h), key.count == 16,
          store.key(mac) == nil
        {
          if let dead = SecureStore.get("dead-bind-" + mac), dead == key { continue }
          SecureStore.remove("dead-bind-" + mac)
          try? store.setKey(key, for: mac)
        }
        if !d.pendingMeta {
          if let n = row["nickname"] as? String { d.nickname = n }
          else if d.metaSynced == true { d.nickname = "" }
          else if !d.nickname.isEmpty { d.pendingMeta = true }
          if let skin = row["skin"] as? String { d.skin = skin }
          else if d.metaSynced == true { d.skin = "" }
          else if !d.skin.isEmpty { d.pendingMeta = true }
          d.metaSynced = !d.pendingMeta
        }
        d.serial = row["sn"] as? String ?? d.serial
        if !store.snapshot(mac).online { d.firmware = row["fwVer"] as? String ?? d.firmware }
        d.hardware = row["hwVer"] as? String ?? d.hardware
        if d.aiDeviceID.isEmpty, let id = row["aiDeviceId"] as? String, AiService.valid(id,mac:mac) {
          d.aiDeviceID = id.uppercased()
        }
        d.userTag = row["userTag"] as? String ?? d.userTag
        nextPeers[mac] = Peer.parse(row)
        if store.key(mac) != nil {
          if store.device(mac) == nil { restored += 1 }
          d.pendingBind = false; d.syncedUserID = owner
          store.upsert(d)
        }
        if let link = ble?.link(mac), store.snapshot(mac).online {
          let ic = row["ic"] as? [String: Any]
          let u = (ic?["code"] as? NSNumber)?.uint32Value ?? 0
          if store.snapshot(mac).values[69]?.number != Int(Int32(bitPattern: u)) {
            try? await link.setDP(V3.dpInt(69, u))
          }
        }
      }
      guard epoch == loginEpoch, pairRevision == pairingRevision, !changingPairing else { return }
      if restored > 0 {
        store.notice = "已从账号恢复 \(restored) 台耳机"
        ble?.requestReconnect()
      }
      peers = nextPeers; lastSync = Date()
    } catch { if epoch == loginEpoch { self.error = error.userMessage } }
  }
  private var pendingKey: String { QulianServer.current.key("pending-unbind-" + userID) }
  var pendingUnbinds: [String] { defaults.stringArray(forKey: pendingKey) ?? [] }
  func queueUnbind(_ mac: String) {
    var list = pendingUnbinds
    if !list.contains(mac) {
      list.append(mac)
      defaults.set(list, forKey: pendingKey)
    }
  }
  func flushUnbind() async {
    let owner = userID, key = pendingKey
    for mac in defaults.stringArray(forKey:key) ?? [] {
      guard userID == owner else { return }
      do {
        _ = try await authorized("/api/v1/devices/\(mac.replacingOccurrences(of:":",with:""))/unbind",method:"POST",body:[:])
        guard userID == owner else { return }
        defaults.set((defaults.stringArray(forKey:key) ?? []).filter { $0 != mac },forKey:key)
      } catch let e as CloudError where e.code == "NOT_YOUR_DEVICE" {
        guard userID == owner else { return }
        defaults.set((defaults.stringArray(forKey:key) ?? []).filter { $0 != mac },forKey:key)
      } catch {}
    }
  }


}

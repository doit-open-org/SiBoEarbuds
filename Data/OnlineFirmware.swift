import Foundation
import Combine
import CryptoKit

enum FirmwareVersion {
  static func parse(_ text: String) -> Int? {
    let parts = text.trimmingCharacters(in:.whitespacesAndNewlines).split(separator:".",omittingEmptySubsequences:false)
    guard (2...3).contains(parts.count) else { return nil }
    let nums = parts.compactMap { part -> Int? in guard !part.isEmpty, part.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(part), (0...255).contains(n) else { return nil }; return n }
    guard nums.count == parts.count else { return nil }
    return nums[0] << 16 | nums[1] << 8 | (nums.count == 3 ? nums[2] : 0)
  }
  static func text(_ code: Int?) -> String {
    guard let code = code else { return "—" }
    if code == -2 { return "旧版本" }; if code < 0 { return "未连接" }
    return "\(code >> 16).\((code >> 8) & 255).\(code & 255)"
  }
  static func pair(own: String, left: Int?, right: Int?) -> String {
    if let left = left, let right = right { return "左耳 \(text(left)) · 右耳 \(text(right))" }
    return parse(own).map { text($0) } ?? "旧版本"
  }
  static func needsUpdate(target: Int, own: String, left: Int?, right: Int?) -> Bool {
    if let left = left, let right = right { return [left,right].contains { $0 == -2 || (0..<target).contains($0) } }
    return (parse(own) ?? 0) < target
  }
  static func bothNeedUpdate(_ snapshot: DeviceSnapshot, target: Int) -> Bool {
    guard let left = snapshot.values[87]?.number, let right = snapshot.values[88]?.number else { return false }
    return [left, right].allSatisfy { $0 == -2 || (0..<target).contains($0) }
  }
  static func preflight(_ snapshot: DeviceSnapshot) throws {
    guard snapshot.online else { throw CloudError(message:"请先连接耳机") }
    guard let left = snapshot.reportedBattery(64), let right = snapshot.reportedBattery(65) else { throw CloudError(message:"请把两只耳机都从充电盒取出，等电量上报后重试") }
    guard min(left,right) >= 30 else { throw CloudError(message:"耳机电量低于 30%，请充电后再升级") }
    // DP70 0/1/2 are offline/registering/online-idle. Only 3/4/5 mean a call is in progress.
    guard snapshot.aiPhase < 2, snapshot.flag(92) != true, (snapshot.values[96]?.number ?? 0) == 0, snapshot.values[72]?.number != 1, (snapshot.values[70]?.number ?? 0) < 3, snapshot.values[74]?.number != 1 else {
      throw CloudError(message:"请先结束 AI 对话、对讲、通话或会议录音")
    }
  }
}
struct RemoteFirmware: Equatable {
  var id: Int
  var pid: String
  var version: String
  var code: Int
  var notes: String
  var size: Int
  var sha256: String
  var url: String
  func verified(_ bytes: Data) -> Bool {
    bytes.count == size && Data(SHA256.hash(data:bytes)).hex.lowercased() == sha256
  }
  init(_ value: [String:Any]) throws {
    guard let id = (value["id"] as? NSNumber)?.intValue, id > 0,
      let pid = value["pid"] as? String, !pid.isEmpty,
      let version = value["version"] as? String,
      let code = (value["versionCode"] as? NSNumber)?.intValue ?? FirmwareVersion.parse(version), (0...0xFFFFFF).contains(code),
      let size = (value["size"] as? NSNumber)?.intValue, (1...32*1024*1024).contains(size),
      let hash = value["sha256"] as? String, hash.range(of:"^[0-9a-fA-F]{64}$",options:.regularExpression) != nil,
      let url = value["url"] as? String, !url.isEmpty else { throw CloudError(message:"服务器固件资料不完整") }
    self.id = id; self.pid = pid.uppercased(); self.version = version; self.code = code; self.size = size
    self.sha256 = hash.lowercased(); self.url = url; notes = value["notes"] as? String ?? ""
  }
}

@MainActor final class OnlineFirmware: ObservableObject {
  @Published private(set) var latest: [String:RemoteFirmware] = [:]
  @Published private(set) var checked: Set<String> = []
  @Published private(set) var errors: [String:String] = [:]
  @Published private(set) var busy = false
  @Published private(set) var mac = ""
  @Published private(set) var progress: Float = 0
  @Published private(set) var detail = ""
  private let cloud: Cloud
  private let ble: BLEManager
  private let store: DeviceRepository
  private let updater: FirmwareUpdater
  private var checkedAt: [String:Date] = [:]
  private var checks: [String:Task<Void,Never>] = [:]
  private var operation: Task<Void,Never>?
  init(cloud: Cloud, ble: BLEManager, store: DeviceRepository, updater: FirmwareUpdater) { self.cloud = cloud; self.ble = ble; self.store = store; self.updater = updater }
  func isUpdating(_ value: String) -> Bool { busy && mac == value }
  func check(pid: String, force: Bool = false) async {
    let key = pid.uppercased()
    guard !store.isDemo, !key.isEmpty else { return }
    if !force, let at = checkedAt[key], Date().timeIntervalSince(at) < 1800 { return }
    if let task = checks[key] { await task.value; return }
    let task = Task { @MainActor [weak self] in
      guard let self = self else { return }
      do {
        var components = URLComponents(); components.queryItems = [URLQueryItem(name:"pid",value:key)]
        let result = try await self.cloud.authorized("/api/v1/firmware/latest?" + (components.percentEncodedQuery ?? ""))
        if let raw = result["firmware"] as? [String:Any] {
          let fw = try RemoteFirmware(raw)
          guard fw.pid == key else { throw CloudError(message:"固件型号与当前耳机不一致") }
          self.latest[key] = fw
        } else if result["firmware"] is NSNull || result["firmware"] == nil { self.latest.removeValue(forKey:key) }
        self.checked.insert(key); self.checkedAt[key] = Date(); self.errors[key] = nil
      } catch { self.errors[key] = error.userMessage }
    }
    checks[key] = task; await task.value; checks[key] = nil
  }
  func pending(device: SavedDevice, snapshot: DeviceSnapshot) -> RemoteFirmware? {
    latest[device.pid.uppercased()].flatMap { FirmwareVersion.needsUpdate(target:$0.code,own:device.firmware,left:snapshot.values[87]?.number,right:snapshot.values[88]?.number) ? $0 : nil }
  }
  func start(mac: String, firmware: RemoteFirmware, resume: Bool = false, parallel: Bool = false) throws {
    guard !busy, !updater.busy, updater.pairReservation == nil else { throw CloudError(message:"已有升级任务正在进行") }
    guard store.device(mac)?.pid.uppercased() == firmware.pid else { throw CloudError(message:"设备型号与固件不一致") }
    let loaders = resume ? ble.loaders(mac) : []
    guard !resume || !loaders.isEmpty else { throw CloudError(message:"未发现待恢复的耳机，请靠近手机再试") }
    let origins = ble.loaderIDs[mac] ?? [:]
    self.mac = mac; busy = true; progress = 0; detail = "下载中"
    updater.pairReservation = mac
    operation = Task { [weak self] in
      guard let self = self else { return }
      defer { self.busy = false; self.updater.pairReservation = nil }
      do {
        let local = try await self.download(firmware); self.progress = 5
        if resume {
          guard let device = self.store.device(mac), device.pid.uppercased() == firmware.pid,
            Set(loaders).count == loaders.count, Set(self.ble.loaders(mac)) == Set(loaders),
            self.ble.loaderIDs[mac] == origins else { throw CloudError(message:"待恢复的设备已变更，请重新确认") }
          if parallel, loaders.count == 2, let peerMAC = V3.peerMAC(mac),
            let main = origins[mac], let peer = origins[peerMAC],
            try await self.runParallel(mac:mac,main:main,peer:peer,file:local,recovering:true) {
            self.progress = 100; self.detail = "已恢复 2 只耳机，回连后请检查双耳版本"
            return
          }
          for (index,id) in loaders.enumerated() {
            guard var device = self.store.device(mac), device.pid.uppercased() == firmware.pid,
              let old = origins.first(where: { $0.value == id })?.key else { throw CloudError(message:"待恢复的设备已变更") }
            device.peripheralID = id.uuidString
            try await self.updater.upgrade(device:device,file:local,pair:true,origin:old) { value,label in
              self.progress = 5 + 94 * (Float(index) + value/100) / Float(loaders.count)
              self.detail = label
            }
          }
          // 恢复只处理用户确认时发现的 loader，不能继续给其他耳机刷写。
          self.progress = 100; self.detail = "已恢复 \(loaders.count) 只耳机，回连后请检查双耳版本"
          return
        }
        try await self.upgradePair(mac:mac,file:local,target:firmware.code,parallel:parallel)
        self.progress = 100; self.detail = "双耳升级完成"
      } catch { self.detail = error.userMessage }
    }
  }
  private func download(_ firmware: RemoteFirmware) async throws -> URL {
    guard let url = URL(string:firmware.url,relativeTo:URL(string:Cloud.base))?.absoluteURL, url.scheme == "https" else { throw CloudError(message:"固件下载地址无效") }
    guard await cloud.ensureLogin() else { throw CloudError(message:"请先登录后升级") }
    let account = cloud.userID
    // 中断后可以复用下载，缓存命中时也必须校验完整内容。
    let folder = FileManager.default.urls(for:.cachesDirectory,in:.userDomainMask)[0].appendingPathComponent("OnlineFirmware",isDirectory:true)
    let file = folder.appendingPathComponent(firmware.sha256 + ".ufw")
    if let bytes = try? Data(contentsOf:file,options:.mappedIfSafe), firmware.verified(bytes) { return file }
    var req = URLRequest(url:url); req.timeoutInterval = 60
    if url.host == URL(string:Cloud.base)?.host { req.setValue("Bearer " + cloud.tokenValue,forHTTPHeaderField:"Authorization") }
    let (temp,response) = try await URLSession.shared.download(for:req)
    defer { try? FileManager.default.removeItem(at:temp) }
    guard account == cloud.userID else { throw CloudError(message:"账号已切换，请重新检查更新") }
    guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { throw CloudError(message:"固件下载失败") }
    detail = "校验中"
    let bytes = try Data(contentsOf:temp,options:.mappedIfSafe)
    guard firmware.verified(bytes) else { throw CloudError(message:"固件长度或 SHA-256 校验失败") }
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
    try bytes.write(to:file,options:.atomic)
    return file
  }
  private func waitReady(_ mac: String, timeout: TimeInterval) async throws -> DeviceLink {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      try Task.checkCancellation()
      if store.snapshot(mac).online, let link = ble.link(mac) { return link }
      ble.requestReconnect()
      try await Task.sleep(nanoseconds:1_000_000_000)
    }
    throw CloudError(message:"连不上耳机，请将两只耳机取出并放在手机旁边后重试")
  }
  private func ears(_ mac: String, link: DeviceLink) -> (own: Int,sibling: Int?) {
    let snap = store.snapshot(mac), own = FirmwareVersion.parse(link.liveFirmware) ?? 0
    guard let left = snap.values[87]?.number, let right = snap.values[88]?.number else { return (own,nil) }
    if left == own { return (own,right) }; if right == own { return (own,left) }; return (own,min(left,right))
  }
  private func runParallel(mac: String, main: UUID, peer: UUID, file: URL, recovering: Bool) async throws -> Bool {
    guard let manager = FirmwareUpdater.independentManager() else { return false }
    return try await updater.upgradeTogether(mac:mac,primary:main,peer:peer,file:file,recovering:recovering,
      peerManager:manager) { [weak self] value, label in
      // 保留最后 1% 给两路清理和整副版本核验。
      self?.progress = 5 + value * 0.94
      self?.detail = label
    }
  }
  private func upgradePair(mac: String, file: URL, target: Int, parallel: Bool) async throws {
    var link = try await waitReady(mac,timeout:20), done = 0, planned = 2, yields = 0
    for round in 0..<6 {
      detail = "正在检查双耳状态"; try await link.refresh()
      var pair = ears(mac,link:link)
      let deadline = Date().addingTimeInterval(round == 0 ? 6 : 90)
      while Date() < deadline, pair.sibling == -1 || store.snapshot(mac).reportedBattery(64) == nil || store.snapshot(mac).reportedBattery(65) == nil {
        try await Task.sleep(nanoseconds:1_000_000_000)
        _ = try await link.request(.dpGet,V3.tlv(1,Data([87,88,64,65])))
        pair = ears(mac,link:link)
      }
      try FirmwareVersion.preflight(store.snapshot(mac))
      let siblingOld = pair.sibling == nil || pair.sibling! < target
      if round == 0 { planned = max(1,(pair.own < target ? 1 : 0) + (siblingOld ? 1 : 0)) }
      if pair.own < target {
        guard var device = store.device(mac) else { throw CloudError(message:"设备已解绑") }
        var origin = mac
        // 只在首轮尝试双路。找不到副耳或不能隔离 SDK 时沿用逐耳升级。
        if round == 0, siblingOld, device.knownDps?.contains(100) == true {
          detail = "正在查找副耳"
          do {
            _ = try await link.request(.dpSet,V3.dpBool(100,true))
            let found = await ble.findOTAPeer(mac)
            guard ble.link(mac) === link else { throw V3Error.disconnected }
            let main = link.peripheral.identifier
            if let peer = found, peer != main, let address = V3.peerMAC(mac) {
              let snapshot = store.snapshot(mac)
              do { try FirmwareVersion.preflight(snapshot) }
              catch { _ = try? await link.request(.dpSet,V3.dpBool(100,false)); throw error }
              if parallel, FirmwareVersion.bothNeedUpdate(snapshot,target:target),
                try await runParallel(mac:mac,main:main,peer:peer,file:file,recovering:false) {
                // 和 Android 一样，回到普通连接核对两耳版本，未进入 loader 的旧耳仍可逐只补升。
                detail = "正在回连并核对双耳版本"
                link = try await waitReady(mac,timeout:180)
                continue
              }
              device.peripheralID = peer.uuidString; origin = address
            } else { _ = try? await link.request(.dpSet,V3.dpBool(100,false)) }
          } catch V3Error.device(0x40) { /* 当前主耳为旧固件，继续按 DP89 流程升级 */ }
          guard ble.link(mac) === link else { throw V3Error.disconnected }
        }
        let total = max(planned,done+1), base = 5 + Float(done)*95/Float(total), share = 95/Float(total)
        try await updater.upgrade(device:device,file:file,pair:true,origin:origin) { [weak self] value,label in
          self?.progress = max(self?.progress ?? 0,min(99,base + value * share / 100))
          self?.detail = label + (total > 1 ? " \(done+1)/\(total)" : "")
        }
        done += 1; detail = "回连中"
        link = try await waitReady(mac,timeout:180)
      } else if !siblingOld { return }
      else {
        guard yields < 2 else { throw CloudError(message:"切换不到另一只耳机，请将双耳放回充电盒再取出后重试") }
        yields += 1; detail = "回连中"
        _ = try await link.request(.dpSet,V3.dpBool(89,true))
        let deadline = Date().addingTimeInterval(15)
        while ble.link(mac) === link, store.snapshot(mac).online, Date() < deadline { try await Task.sleep(nanoseconds:300_000_000) }
        guard ble.link(mac) !== link || !store.snapshot(mac).online else { throw CloudError(message:"耳机没有完成主从切换，请重试") }
        link = try await waitReady(mac,timeout:120)
      }
    }
    throw CloudError(message:"双耳升级尚未完成，请重试")
  }
}

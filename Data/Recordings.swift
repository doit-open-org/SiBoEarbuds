import AVFoundation
import Combine
import CryptoKit
import Foundation

struct Recording: Identifiable {
  let id: Int
  var mac: String
  var available: Bool
  var filename: String
  var bytes: Int
  var sha1: String
  var durationMs: Int
  var expiresAt: String
  var localURL: URL?
  var pending: Bool
  var startedAt: Double = 0
  var kind: RecordingKind = .call
}
struct SavedRecording: Codable {
  var id: Int
  var path: String
  var bytes: Int
  var sha1: String
  var pending: Bool
  var mac: String
  var name: String
  var durationMs: Int
  var startedAt: Double? = nil
  var hidden: Bool? = nil
  var report: LocalRecordingReport? = nil
  var serverID: Int? = nil
  var kind: RecordingKind? = nil
}
@MainActor final class RecordingStore: ObservableObject {
  @Published var items: [Recording] = []
  @Published var error = ""
  @Published var busy = false
  @Published var retention = 24
  @Published var retentionLoaded = false
  @Published var playing = false
  @Published var elapsed: Double = 0
  @Published var duration: Double = 0
  @Published var downloadProgress: Double = 0
  @Published var nextCursor: Int?
  private let cloud: Cloud
  private let mac: String?
  private let kind: RecordingKind?
  private var player: AVAudioPlayer?
  private var playingID: Int?
  private var progressTimer: Timer?
  private var catalog: [Int: SavedRecording] = [:]
  private var savedObserver: AnyCancellable?
  init(cloud: Cloud, mac: String? = nil, kind: RecordingKind? = nil) {
    self.kind = kind
    self.cloud = cloud; self.mac = mac
    savedObserver = NotificationCenter.default.publisher(for:.localRecordingSaved).sink { [weak self] _ in Task { await self?.refresh() } }
  }
  private var listPath: String { "/api/v1/recordings?limit=50" + (mac.map { "&mac=" + $0 } ?? "") + (kind.map { "&kind=" + $0.rawValue } ?? "") }
  static func directory(userID: String) -> URL {
    let digest = SHA256.hash(data:Data((Cloud.base + "/" + userID).utf8)).map { String(format:"%02x",$0) }.joined()
    return FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0].appendingPathComponent("Recordings/" + digest,isDirectory:true)
  }
  private var folder: URL { Self.directory(userID:cloud.userID) }
  static func readIndex(folder: URL) -> [Int:SavedRecording] {
    guard let data = try? Data(contentsOf:folder.appendingPathComponent("index.json")), let list = try? JSONDecoder().decode([SavedRecording].self,from:data) else { return [:] }
    return Dictionary(list.map { ($0.id,$0) },uniquingKeysWith: { _,last in last })
  }
  static func writeIndex(_ values: [Int:SavedRecording], folder: URL) throws {
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
    try JSONEncoder().encode(Array(values.values)).write(to:folder.appendingPathComponent("index.json"),options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
  }
  private func loadIndex() { catalog = Self.readIndex(folder:folder) }
  private func saveIndex() throws { try Self.writeIndex(catalog,folder:folder) }
  static func sameRecording(_ local: SavedRecording, started: Double, filename: String) -> Bool {
    if let previous = local.startedAt, previous > 0, started > 0 { return abs(previous - started) < 1 }
    return !filename.isEmpty && local.name == filename
  }
  private func reconcile(_ rows: [[String:Any]]) throws {
    let before = catalog
    var copies: [(URL,URL)] = []
    do {
    for row in rows {
      guard let id = (row["id"] as? NSNumber)?.intValue, id > 0, let local = catalog[id],
        !Self.sameRecording(local,started:AiService.timestamp(row["startedAt"]),filename:row["fileName"] as? String ?? "") else { continue }
      let source = folder.appendingPathComponent(local.path)
      if local.hidden != true, FileManager.default.fileExists(atPath:source.path) {
        var newID = -(2_000_000_000 + id)
        while catalog[newID] != nil { newID -= 1 }
        var old = local
        let relative = "\(newID)/" + source.lastPathComponent, dest = folder.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at:dest.deletingLastPathComponent(),withIntermediateDirectories:true)
        try FileManager.default.copyItem(at:source,to:dest)
        copies.append((source,dest))
        old.id = newID; old.path = relative; old.pending = false
        if old.startedAt == nil { old.startedAt = (try? dest.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate?.timeIntervalSince1970) ?? 0 }
        catalog[newID] = old
      }
      catalog.removeValue(forKey:id)
    }
    try saveIndex()
    for (source,_) in copies { try? FileManager.default.removeItem(at:source) }
    } catch {
      catalog = before
      for (_,dest) in copies { try? FileManager.default.removeItem(at:dest) }
      throw error
    }
  }
  static func flushReports(cloud: Cloud, folder: URL) async throws {
    guard folder == directory(userID:cloud.userID) else { return }
    let entries = readIndex(folder:folder).values.filter { $0.report != nil }
    for entry in entries {
      guard let report = entry.report, folder == directory(userID:cloud.userID) else { return }
      let result = try await cloud.authorized("/api/v1/recordings/report",method:"POST",body:report.body)
      var latest = readIndex(folder:folder)
      guard var saved = latest[entry.id] else { continue }
      saved.report = nil; saved.serverID = (result["id"] as? NSNumber)?.intValue
      if saved.hidden == true { latest.removeValue(forKey:entry.id) } else { latest[entry.id] = saved }
      try writeIndex(latest,folder:folder)
    }
  }
  func refresh() async {
    guard !busy else { return }
    if cloud.store.isDemo {
      retentionLoaded = true
      items = [.init(id: 1, mac: "11:22:33:44:55:66", available: false, filename: "通话录音（演示）.mp3", bytes: 248320,
        sha1: "", durationMs: 60000, expiresAt: "", localURL: nil, pending: false)]
      return
    }
    busy = true
    defer { busy = false }
    loadIndex()
    showLocal()
    guard await cloud.ensureLogin() else {
      error = cloud.error
      return
    }
    loadIndex()
    showLocal()
    await flush(); try? await Self.flushReports(cloud:cloud,folder:folder)
    loadIndex()
    do {
      let json = try await cloud.authorized(listPath)
      nextCursor = (json["nextCursor"] as? NSNumber)?.intValue
      let rows =
        (json["recordings"] as? [[String: Any]]) ?? (json["items"] as? [[String: Any]]) ?? []
      try reconcile(rows)
      var remote: [Int: Recording] = [:]
      for row in rows {
        guard let id = (row["id"] as? NSNumber)?.intValue else { continue }
        let local = catalog[id]
        if local?.hidden == true || (local == nil && row["available"] as? Bool != true) { continue }
        let url = local.map { folder.appendingPathComponent($0.path) }
        remote[id] = Recording(
          id: id, mac: (row["mac"] as? String).flatMap { V3.canonicalMAC($0) } ?? "", available: row["available"] as? Bool ?? false,
          filename: row["fileName"] as? String ?? local?.name ?? "通话录音",
          bytes: (row["bytes"] as? NSNumber)?.intValue ?? local?.bytes ?? 0,
          sha1: row["sha1"] as? String ?? local?.sha1 ?? "",
          durationMs: (row["durationMs"] as? NSNumber)?.intValue ?? local?.durationMs ?? 0,
          expiresAt: row["expiresAt"] as? String ?? "",
          localURL: url.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil },
          pending: local?.pending ?? false, startedAt:AiService.timestamp(row["startedAt"]),
          kind: local?.kind ?? RecordingKind(rawValue:row["kind"] as? String ?? "") ?? .call)
      }
      let reportedIDs = Set(rows.compactMap { ($0["id"] as? NSNumber)?.intValue })
      for (id, local) in catalog where remote[id] == nil && local.hidden != true && !reportedIDs.contains(id) {
        let u = folder.appendingPathComponent(local.path)
        if FileManager.default.fileExists(atPath: u.path) {
          remote[id] = Recording(
            id: id, mac: local.mac, available: false, filename: local.name, bytes: local.bytes,
            sha1: local.sha1, durationMs: local.durationMs, expiresAt: "", localURL: u,
            pending: local.pending, startedAt:local.startedAt ?? 0, kind:local.kind ?? .call)
        }
      }
      items = remote.values.sorted { $0.startedAt == $1.startedAt ? $0.id > $1.id : $0.startedAt > $1.startedAt }
      if let settings = try? await cloud.authorized("/api/v1/recordings/settings"),
        let n = settings["retentionHours"] as? Int
      {
        retention = n
        retentionLoaded = true
      }
      error = ""
    } catch { self.error = error.userMessage }
  }
  func loadMore() async {
    guard !busy, let cursor = nextCursor else { return }
    busy = true; defer { busy = false }
    do {
      let json = try await cloud.authorized(listPath + "&before=\(cursor)")
      let rows = json["recordings"] as? [[String: Any]] ?? []
      loadIndex(); try reconcile(rows)
      var merged = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { _, b in b })
      for row in rows {
        guard let id = (row["id"] as? NSNumber)?.intValue else { continue }
        let local = catalog[id]
        if local?.hidden == true || (local == nil && row["available"] as? Bool != true) { continue }
        let url = local.map { folder.appendingPathComponent($0.path) }
        merged[id] = Recording(id: id, mac: (row["mac"] as? String).flatMap { V3.canonicalMAC($0) } ?? "",
          available: row["available"] as? Bool ?? false, filename: row["fileName"] as? String ?? local?.name ?? "通话录音",
          bytes: (row["bytes"] as? NSNumber)?.intValue ?? local?.bytes ?? 0, sha1: row["sha1"] as? String ?? local?.sha1 ?? "",
          durationMs: (row["durationMs"] as? NSNumber)?.intValue ?? local?.durationMs ?? 0, expiresAt: row["expiresAt"] as? String ?? "",
          localURL: url.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }, pending: local?.pending ?? false, startedAt:AiService.timestamp(row["startedAt"]),
          kind: local?.kind ?? RecordingKind(rawValue:row["kind"] as? String ?? "") ?? .call)
      }
      items = merged.values.sorted { $0.startedAt == $1.startedAt ? $0.id > $1.id : $0.startedAt > $1.startedAt }
      let next = (json["nextCursor"] as? NSNumber)?.intValue
      guard next == nil || next != cursor else { throw CloudError(message: "录音分页游标重复，请刷新列表") }
      nextCursor = next; error = ""
    } catch { self.error = error.userMessage }
  }
  func download(_ item: Recording) async throws {
    let account = cloud.userID
    let targetFolder = folder
    downloadProgress = 0
    let metadata = try await cloud.authorized("/api/v1/recordings/\(item.id)")
    guard metadata["available"] as? Bool == true else { throw CloudError(message: "服务器录音已过期或删除") }
    let expected = (metadata["bytes"] as? NSNumber)?.intValue ?? 0
    let hash = (metadata["sha1"] as? String ?? "").lowercased()
    guard hash.count == 40, expected > 0 else {
      throw CloudError(message: "服务器未提供有效长度和 SHA-1，不能安全下载")
    }
    let token = try await cloud.downloadToken()
    guard let url = URL(string: Cloud.base + "/api/v1/recordings/\(item.id)/audio") else {
      throw CloudError(message: "下载地址无效")
    }
    var req = URLRequest(url: url)
    req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
    let observer = RecordingDownloadObserver { [weak self] value in self?.downloadProgress = value }
    let session = URLSession(configuration: .default, delegate: observer, delegateQueue: nil)
    defer { session.finishTasksAndInvalidate() }
    let (temp, response) = try await session.download(for: req)
    guard cloud.userID == account, !cloud.deletingAccount else { throw CloudError(message: "账号已切换或正在注销，请返回列表") }
    guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
      throw CloudError(message: "下载失败")
    }
    let data = try Data(contentsOf: temp, options: .mappedIfSafe)
    guard data.count == expected,
      Insecure.SHA1.hash(data: data).map({ String(format: "%02x", $0) }).joined() == hash
    else { throw CloudError(message: "录音长度或 SHA-1 校验失败，云端文件未删除") }
    let name = "\(item.id)/\(item.id).mp3"
    let dest = targetFolder.appendingPathComponent(name)
    try FileManager.default.createDirectory(
      at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(
      to: dest, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    loadIndex()
    catalog[item.id] = SavedRecording(
      id: item.id, path: name, bytes: data.count, sha1: hash, pending: true, mac: item.mac,
      name: item.filename, durationMs: item.durationMs, startedAt:AiService.timestamp(metadata["startedAt"]),kind:item.kind)
    do { try saveIndex() } catch {
      catalog.removeValue(forKey: item.id)
      try? FileManager.default.removeItem(at: dest)
      throw error
    }
    try? await mark(item.id)
    downloadProgress = 1
    await refresh()
  }
  private func showLocal() {
    items = catalog.values.compactMap { local in
      guard local.hidden != true else { return nil }
      let url = folder.appendingPathComponent(local.path)
      guard FileManager.default.fileExists(atPath: url.path) else { return nil }
      return Recording(
        id: local.id, mac: local.mac, available: false, filename: local.name, bytes: local.bytes,
        sha1: local.sha1, durationMs: local.durationMs, expiresAt: "", localURL: url,
        pending: local.pending, startedAt:local.startedAt ?? 0, kind:local.kind ?? .call)
    }.sorted { $0.startedAt == $1.startedAt ? $0.id > $1.id : $0.startedAt > $1.startedAt }
  }
  private func mark(_ id: Int) async throws {
    loadIndex()
    guard let entry = catalog[id], entry.pending else { return }
    _ = try await cloud.authorized(
      "/api/v1/recordings/\(id)/downloaded", method: "POST",
      body: ["bytes": entry.bytes, "sha1": entry.sha1])
    loadIndex()
    guard var fresh = catalog[id] else { return }
    fresh.pending = false
    catalog[id] = fresh
    try saveIndex()
  }
  private func flush() async {
    for entry in catalog.values.filter({ $0.pending }) { try? await mark(entry.id) }
  }
  func delete(_ item: Recording) throws {
    loadIndex()
    guard var entry = catalog[item.id] else { throw CloudError(message:"本地录音不存在") }
    entry.hidden = true
    if item.id < 0 && entry.report == nil { catalog.removeValue(forKey:item.id) }
    else { catalog[item.id] = entry }
    try saveIndex()
    try? FileManager.default.removeItem(at:folder.appendingPathComponent(entry.path))
    items.removeAll { $0.id == item.id }
  }
  func play(_ item: Recording) throws {
    guard let url = item.localURL else { throw CloudError(message: "请先下载录音") }
    try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
    try AVAudioSession.sharedInstance().setActive(true)
    if playing && playingID == item.id {
      player?.pause()
      playing = false
      return
    }
    if playingID != item.id || player == nil {
      player = try AVAudioPlayer(contentsOf: url)
      playingID = item.id
    }
    guard player?.play() == true else { throw CloudError(message: "录音无法播放") }
    duration = player?.duration ?? 0
    playing = true
    startProgress()
  }
  func prepare(_ item: Recording) throws {
    guard let url = item.localURL, playingID != item.id || player == nil else { return }
    stop()
    player = try AVAudioPlayer(contentsOf: url); playingID = item.id
    duration = player?.duration ?? Double(item.durationMs) / 1000; elapsed = 0
  }
  private func startProgress() {
    progressTimer?.invalidate()
    progressTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
      Task { @MainActor in
        guard let self = self else { return }
        self.elapsed = self.player?.currentTime ?? 0
        if self.playing && self.player?.isPlaying != true {
          self.playing = false
          self.progressTimer?.invalidate()
        }
      }
    }
  }
  func seek(_ time: Double) {
    player?.currentTime = max(0, min(time, player?.duration ?? 0))
    elapsed = player?.currentTime ?? 0
  }
  func stop() {
    player?.stop()
    player = nil
    playing = false
    playingID = nil
    progressTimer?.invalidate()
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }
  func retryCleanup() async { await flush(); await refresh() }
  func updateRetention(_ hours: Int) async throws {
    guard (1...168).contains(hours) else { throw CloudError(message: "请输入 1–168 小时") }
    if cloud.store.isDemo { retention = hours; return }
    let result = try await cloud.authorized(
      "/api/v1/recordings/settings", method: "PATCH", body: ["retentionHours": hours])
    retention = (result["retentionHours"] as? Int) ?? hours
    retentionLoaded = true
  }
}
private final class RecordingDownloadObserver: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
  let update: @MainActor (Double) -> Void
  init(update: @escaping @MainActor (Double) -> Void) { self.update = update }
  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                  totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
    guard totalBytesExpectedToWrite > 0 else { return }
    let value = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
    Task { @MainActor in self.update(value) }
  }
}
extension Cloud {
  func downloadToken() async throws -> String {
    guard await ensureLogin() else { throw CloudError(message: "账号未登录") }
    return tokenForDownload
  }
  private var tokenForDownload: String { tokenValue }
}

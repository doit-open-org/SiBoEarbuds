import Combine
import CryptoKit
import Darwin
import Foundation
import Network

struct FirmwareFile: Identifiable, Codable {
  var id: String
  var name: String
  var size: Int
  var sha256: String
}
@MainActor final class FirmwareStore: ObservableObject {
  @MainActor private final class HTTPInput { var bytes = Data() }
  @Published private(set) var files: [FirmwareFile] = []
  @Published private(set) var receiving = false
  @Published private(set) var addresses: [String] = []
  @Published var error = ""
  private var listener: NWListener?
  private var clients: [UUID: NWConnection] = [:]
  var canModify: () -> Bool = { true }
  private let queue = DispatchQueue(label: "com.sibo.firmware.http")
  let port: UInt16 = 8080
  private var folder: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Firmware") }
  init() { refresh() }
  func url(_ file: FirmwareFile) -> URL { folder.appendingPathComponent(file.id + ".ufw") }
  func refresh() {
    guard let data = try? Data(contentsOf: folder.appendingPathComponent("index.json")),
      let list = try? JSONDecoder().decode([FirmwareFile].self, from: data) else { return }
    files = list.filter { FileManager.default.fileExists(atPath: url($0).path) }
  }
  private func persist() throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try JSONEncoder().encode(files).write(to: folder.appendingPathComponent("index.json"), options: .atomic)
  }
  @discardableResult func importFile(_ url: URL) throws -> FirmwareFile {
    let access = url.startAccessingSecurityScopedResource()
    defer { if access { url.stopAccessingSecurityScopedResource() } }
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    guard let size = attributes[.size] as? NSNumber, size.intValue > 0, size.intValue <= 32 * 1024 * 1024 else {
      throw V3Error.invalidState("固件大小须为 1 B～32 MB")
    }
    return try importData(Data(contentsOf: url, options: .mappedIfSafe), name: url.lastPathComponent)
  }
  @discardableResult func importData(_ data: Data, name: String) throws -> FirmwareFile {
    guard canModify() else { throw V3Error.invalidState("请等待当前升级完成后再管理固件") }
    let name = URL(fileURLWithPath: name).lastPathComponent
    guard name.lowercased().hasSuffix(".ufw"), name.utf8.count <= 180, !data.isEmpty, data.count <= 32 * 1024 * 1024 else {
      throw V3Error.invalidState("请选择大小为 1 B～32 MB 的 .ufw 固件")
    }
    let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    if let existing = files.first(where: { $0.sha256 == hash }) { return existing }
    let file = FirmwareFile(id: UUID().uuidString, name: name, size: data.count, sha256: hash)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try data.write(to: url(file), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    files.insert(file, at: 0)
    do { try persist() } catch { files.removeAll { $0.id == file.id }; try? FileManager.default.removeItem(at: url(file)); throw error }
    return file
  }
  func delete(_ file: FirmwareFile) throws {
    guard canModify() else { throw V3Error.invalidState("正在升级，暂不能删除固件") }
    let before = files
    files.removeAll { $0.id == file.id }
    do { try persist() } catch { files = before; throw error }
    try? FileManager.default.removeItem(at: url(file))
  }
  func startReceiving() throws {
    guard listener == nil else { return }
    error = ""
    let listener = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: port)!)
    self.listener = listener
    listener.stateUpdateHandler = { [weak self, weak listener] state in
      Task { @MainActor in
        guard let self = self, let listener = listener, self.listener === listener else { return }
        switch state {
        case .ready: self.receiving = true; self.updateAddresses()
        case .failed(let e): self.stopReceiving(); self.error = e.userMessage
        default: break
        }
      }
    }
    listener.newConnectionHandler = { [weak self, weak listener] connection in
      Task { @MainActor in
        guard let self = self, let listener = listener, self.listener === listener, self.clients.count < 4 else { connection.cancel(); return }
        let id = UUID(); self.clients[id] = connection; connection.start(queue: self.queue)
        self.read(connection, id: id, input: HTTPInput())
        Task { [weak self, weak connection] in
          try? await Task.sleep(nanoseconds: 60_000_000_000)
          guard let self = self, let connection = connection, self.clients[id] === connection else { return }
          connection.cancel(); self.clients.removeValue(forKey: id)
        }
      }
    }
    listener.start(queue: queue)
  }
  func stopReceiving() {
    listener?.cancel(); listener = nil; receiving = false; addresses = []
    clients.values.forEach { $0.cancel() }; clients = [:]
  }
  func updateAddresses() {
    var pointer: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&pointer) == 0, let first = pointer else { return }
    defer { freeifaddrs(pointer) }
    var current: UnsafeMutablePointer<ifaddrs>? = first
    var ips: [String] = []
    while let item = current {
      defer { current = item.pointee.ifa_next }
      guard let address = item.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
        item.pointee.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
        item.pointee.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
      let name = String(cString: item.pointee.ifa_name)
      guard name.hasPrefix("en") || name.hasPrefix("bridge") else { continue }
      var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
      if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
        ips.append("http://\(String(cString: host)):\(port)/")
      }
    }
    addresses = Array(Set(ips)).sorted()
  }
  private func read(_ connection: NWConnection, id: UUID, input: HTTPInput) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] chunk, _, complete, error in
      Task { @MainActor in
        guard let self = self, self.clients[id] === connection else { return }
        if let chunk = chunk { input.bytes.append(chunk) }
        let bytes = input.bytes
        guard bytes.count <= 32 * 1024 * 1024 + 16384 else {
          self.reply(connection, id: id, status: "413 Payload Too Large", body: Data()); return
        }
        if let range = bytes.range(of: Data([13, 10, 13, 10])) {
          guard range.lowerBound <= 16384, let header = String(data: bytes.prefix(range.lowerBound), encoding: .utf8) else {
            self.reply(connection, id: id, status: "400 Bad Request", body: Data()); return
          }
          let lines = header.components(separatedBy: "\r\n")
          let requestLine = lines[0].split(separator: " ")
          guard requestLine.count == 3 else { self.reply(connection, id: id, status: "400 Bad Request", body: Data()); return }
          var headers: [String: String] = [:]
          for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
              headers[String(line[..<colon]).lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
          }
          let length = Int(headers["content-length"] ?? "0") ?? -1
          guard length >= 0, length <= 32 * 1024 * 1024, headers["transfer-encoding"] == nil else {
            self.reply(connection, id: id, status: "400 Bad Request", body: Data()); return
          }
          let start = range.upperBound
          if bytes.count >= start + length {
            self.route(connection, id: id, method: String(requestLine[0]), path: String(requestLine[1]), headers: headers,
              body: bytes.subdata(in: start..<start + length)); return
          }
        } else if bytes.count > 16384 { self.reply(connection, id: id, status: "431 Request Header Fields Too Large", body: Data()); return }
        if complete || error != nil { connection.cancel(); self.clients.removeValue(forKey: id) }
        else { self.read(connection, id: id, input: input) }
      }
    }
  }
  private func route(_ connection: NWConnection, id: UUID, method: String, path: String, headers: [String: String], body: Data) {
    if method == "GET", path == "/" {
      reply(connection, id: id, status: "200 OK", body: Data(Self.html.utf8), type: "text/html; charset=utf-8"); return
    }
    do {
      let object: [String: Any]
      if method == "GET", path == "/api/status" { object = ["files": try JSONSerialization.jsonObject(with: JSONEncoder().encode(files))] }
      else if method == "POST", path == "/api/firmware" {
        let file = try importData(body, name: headers["x-filename"]?.removingPercentEncoding ?? "firmware.ufw")
        object = ["name": file.name, "sha256": file.sha256, "id": file.id]
      } else if method == "DELETE", path.hasPrefix("/api/firmware/"),
        let file = files.first(where: { $0.id == String(path.dropFirst("/api/firmware/".count)) }) {
        try delete(file); object = ["ok": true]
      } else { reply(connection, id: id, status: "404 Not Found", body: Data()); return }
      reply(connection, id: id, status: "200 OK", body: try JSONSerialization.data(withJSONObject: object))
    } catch {
      let data = (try? JSONSerialization.data(withJSONObject: ["message": error.userMessage])) ?? Data()
      reply(connection, id: id, status: "400 Bad Request", body: data)
    }
  }
  private func reply(_ connection: NWConnection, id: UUID, status: String, body: Data, type: String = "application/json") {
    let header = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n"
    connection.send(content: Data(header.utf8) + body, completion: .contentProcessed { [weak self] _ in
      connection.cancel(); Task { @MainActor in self?.clients.removeValue(forKey: id) }
    })
  }
  private static let html = """
  <!doctype html><html lang="zh-CN"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
  <title>传送耳机固件</title><style>body{background:#f5f6fa;color:#14162b;font:16px -apple-system,system-ui;margin:0;padding:40px 20px}main{max-width:520px;margin:auto;background:white;padding:32px;border-radius:20px}p{color:#6b6f84;line-height:1.7}button{background:#5661f0;color:white;border:0;border-radius:28px;padding:14px 24px;font-size:16px;cursor:pointer}input{margin:24px 0;display:block}progress{width:100%;margin-top:20px}#status{overflow-wrap:anywhere}</style>
  <main><h1>传送耳机固件</h1><p>选择对应型号的 .ufw 固件。上传后，请在手机上选择耳机并开始升级。传送期间保持手机 App 在前台。</p><input type="file" id="file" accept=".ufw"><button id="send">上传到手机</button><progress id="progress" value="0" max="100"></progress><p id="status"></p></main>
  <script>const f=document.querySelector('#file'),s=document.querySelector('#status'),b=document.querySelector('#send'),p=document.querySelector('#progress');b.onclick=()=>{const file=f.files[0];if(!file){s.textContent='请选择固件文件';return}b.disabled=true;const r=new XMLHttpRequest();r.open('POST','/api/firmware');r.setRequestHeader('X-Filename',encodeURIComponent(file.name));r.upload.onprogress=e=>{if(e.lengthComputable)p.value=e.loaded/e.total*100};r.onload=()=>{b.disabled=false;try{const d=JSON.parse(r.responseText);s.textContent=r.status===200?'已保存 '+d.name+'，请在手机上开始升级。SHA-256：'+d.sha256:d.message}catch{s.textContent='上传失败，请重试'}};r.onerror=()=>{b.disabled=false;s.textContent='连接中断，请确认手机 App 保持前台'};r.send(file)};</script></html>
  """
}

import SwiftUI
import UniformTypeIdentifiers

@MainActor struct DeviceFilesView: View {
  let app: AppModel
  let mac: String
  @ObservedObject private var store: DeviceRepository
  @State private var files: [DeviceFile] = []
  @State private var error = ""
  @State private var busy = false
  @State private var progress = 0.0
  @State private var operation: Task<Void, Never>?
  @State private var shareURL: URL?
  @State private var sharing = false
  @State private var importing = false
  @State private var selectedType = 1
  @State private var deleting: DeviceFile?
  init(app: AppModel, mac: String) {
    self.app = app; self.mac = mac
    _store = ObservedObject(wrappedValue: app.store)
  }
  var body: some View {
    Screen {
      Header(title: "设备文件", subtitle: "经蓝牙传输，断开后可继续下载")
      ErrorBanner(text: error)
      if busy {
        Card {
          VStack(spacing: 12) {
            ProgressView(value: progress)
            Text("正在传输 \(Int(progress * 100))%")
            Button("暂停传输") { operation?.cancel() }.foregroundColor(Design.primary)
          }
        }
      }
      if store.snapshot(mac).capability & 1 != 0 {
        Card {
          VStack(spacing: 12) {
            OptionRow(title: "文件类型", options: ["图片", "动画", "录音", "配置", "视频"],
              selection: Binding(get: { selectedType - 1 }, set: { selectedType = $0 + 1 }), enabled: !busy)
            Button("发送文件到设备") { importing = true }.buttonStyle(OutlineButton()).disabled(busy || !store.snapshot(mac).online)
          }
        }
      }
      if files.isEmpty, !busy { Card { Text("设备中暂无文件").foregroundColor(Design.sub) } }
      ForEach(files) { file in
        Card {
          VStack(alignment: .leading, spacing: 10) {
            Row(title: file.name, subtitle: ByteCountFormatter.string(fromByteCount: Int64(file.size), countStyle: .file)) { EmptyView() }
            HStack {
              Button("下载 / 导出") { download(file) }.buttonStyle(OutlineButton()).disabled(busy || !store.snapshot(mac).online || store.snapshot(mac).capability & 2 == 0)
              Button("删除") { deleting = file }.foregroundColor(Design.red).disabled(busy)
            }
          }
        }
      }
    }.navigationTitle("设备文件").navigationBarTitleDisplayMode(.inline)
      .task { await load() }.refreshable { await load() }
      .toolbar { Button("刷新") { Task { await load() } }.disabled(busy) }
      .onDisappear { operation?.cancel() }
      .sheet(isPresented: $sharing) { if let url = shareURL { ShareSheet(items: [url]) } }
      .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
        switch result {
        case .success(let url): upload(url)
        case .failure(let e): error = e.userMessage
        }
      }
      .alert("删除设备文件？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
        Button("取消", role: .cancel) { deleting = nil }
        Button("删除", role: .destructive) {
          guard let file = deleting else { return }; deleting = nil
          Task { do { try await link().transfer.delete(file); await load() } catch { self.error = error.userMessage } }
        }
      }
  }
  func link() throws -> DeviceLink {
    guard let link = app.ble.link(mac), app.store.snapshot(mac).online else { throw V3Error.disconnected }
    return link
  }
  func load() async {
    guard !busy else { return }
    do { files = try await link().transfer.list(); error = "" } catch { self.error = error.userMessage }
  }
  func download(_ file: DeviceFile) {
    busy = true; progress = 0; error = ""
    operation = Task {
      defer { busy = false; operation = nil }
      do {
        let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
          .appendingPathComponent("DeviceFiles/\(mac.replacingOccurrences(of: ":", with: ""))/\(file.id)")
        let name = URL(fileURLWithPath: file.name).lastPathComponent
        let destination = folder.appendingPathComponent(name.isEmpty || name == "." || name == ".." ? "recording.bin" : name)
        shareURL = try await link().transfer.receive(file, destination: destination) { progress = $0 }
        sharing = true
      } catch is CancellationError { error = "已暂停，下次下载将继续传输" }
      catch { self.error = error.userMessage }
    }
  }
  func upload(_ url: URL) {
    busy = true; progress = 0; error = ""
    operation = Task {
      let access = url.startAccessingSecurityScopedResource()
      defer { if access { url.stopAccessingSecurityScopedResource() }; busy = false; operation = nil }
      do {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        _ = try await link().transfer.send(type: UInt8(selectedType), name: url.lastPathComponent, data: data) { progress = $0 }
        busy = false; await load()
      } catch is CancellationError { error = "已暂停，可重新选择同一文件续传" }
      catch { self.error = error.userMessage }
    }
  }
}

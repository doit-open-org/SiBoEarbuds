import SwiftUI
import UniformTypeIdentifiers

@MainActor struct FirmwareView: View {
  let app: AppModel
  @ObservedObject private var updater: FirmwareUpdater
  @ObservedObject private var files: FirmwareStore
  @ObservedObject private var store: DeviceRepository
  @State private var selectedMAC: String
  @State private var selectedFile = ""
  @State private var importing = false
  @State private var confirm = false
  @State private var error = ""
  @State private var showBound = false
  @State private var keyword = ""
  @State private var minimum: Int?
  private var hits: [OTACandidate] {
    updater.nearby.filter { candidate in
      candidate.matches(keyword,minimum:minimum) && !store.devices.contains(where: { $0.peripheralID == candidate.id })
    }
  }
  init(app: AppModel, mac: String = "") {
    self.app = app
    _updater = ObservedObject(wrappedValue: app.firmware)
    _files = ObservedObject(wrappedValue: app.firmwareFiles)
    _store = ObservedObject(wrappedValue: app.store)
    _selectedMAC = State(initialValue: mac.isEmpty ? app.store.activeDevice?.mac ?? "" : mac)
  }
  private var selectedDevice: SavedDevice? {
    if let known = store.device(selectedMAC) { return known }
    guard let nearby = updater.nearby.first(where: { $0.id == selectedMAC }) else { return nil }
    var device = SavedDevice(mac:nearby.mac ?? nearby.id,pid:"JL_OTA")
    device.nickname = nearby.name; device.peripheralID = nearby.id
    return device
  }
  var body: some View {
    Screen {
      ErrorBanner(text: error.isEmpty ? files.error : error)
      Card {
        VStack(alignment: .leading, spacing: 12) {
          Text("从电脑传送固件").font(.system(size: 16, weight: .semibold))
          Toggle(isOn: Binding(get: { files.receiving }, set: { value in
            do { if value { try files.startReceiving() } else { files.stopReceiving() } }
            catch { self.error = error.userMessage }
          })) {
            VStack(alignment: .leading, spacing: 4) {
              Text("接收电脑上传").font(.system(size: 14, weight: .medium))
              Text("电脑与手机连接同一 Wi-Fi，也可使用手机热点").font(.system(size: 12)).foregroundColor(Design.sub)
            }
          }
          if files.receiving {
            if files.addresses.isEmpty { Text("请连接 Wi-Fi 后刷新地址").foregroundColor(Design.sub) }
            ForEach(files.addresses, id: \.self) { address in
              Text(address).font(.system(size: 14, design: .monospaced)).foregroundColor(Design.primary).textSelection(.enabled)
              Button("复制访问地址") { UIPasteboard.general.string = address }.buttonStyle(OutlineButton())
            }
            Button("刷新地址") { files.updateAddresses() }.font(.system(size: 13)).foregroundColor(Design.primary)
            Text("电脑浏览器打开上方地址即可上传。接收期间请保持 App 在前台，上传只保存文件。").font(.system(size: 12)).foregroundColor(Design.sub)
          }
        }
      }
      SectionLabel(text:"升级设备")
      Card(flush:true) {
        Button { showBound = true } label: {
          Row(title:selectedDevice?.displayName ?? "选择设备",subtitle:selectedDevice.map { $0.mac }) {
            Text("我的设备").font(.footnote).foregroundColor(Design.primary)
            Image(systemName:"chevron.down")
          }
        }.buttonStyle(.plain).disabled(updater.busy || updater.pairReservation != nil)
      }.sheet(isPresented:$showBound) {
        Screen {
          Header(title:"我的设备")
          if store.devices.isEmpty { Text("没有已绑定设备，请扫描附近设备") }
          ForEach(store.devices) { device in
            Button { selectedMAC = device.mac; showBound = false } label: {
              Card(flush:true) {
                Row(title:device.displayName,subtitle:device.mac) {
                  Image(systemName:selectedMAC == device.mac ? "checkmark.circle.fill" : "circle").foregroundColor(Design.primary)
                }
              }
            }.buttonStyle(.plain)
          }
        }.padding(.top,20).presentationDetents([.medium,.large]).presentationDragIndicator(.visible)
      }
      HStack {
        SectionLabel(text:"附近设备")
        Spacer()
        Button(updater.toolScanning ? "停止扫描" : "扫描") {
          if updater.toolScanning { updater.stopToolScan() }
          else { do { try updater.startToolScan() } catch { self.error = error.userMessage } }
        }.disabled(updater.busy || updater.pairReservation != nil)
      }
      Card {
        VStack(spacing:12) {
          TextField("搜索名称、广播 MAC 或设备标识",text:$keyword).textFieldStyle(.roundedBorder).autocorrectionDisabled()
          Picker("信号过滤",selection:$minimum) {
            Text("不限").tag(Int?.none)
            ForEach([-90,-80,-70,-60],id:\.self) { n in Text("≥\(n)").tag(Optional(n)) }
          }.pickerStyle(.segmented)
          if hits.isEmpty {
            Text(updater.toolScanning ? "扫描中…" : updater.nearby.isEmpty ? "未发现设备" : "没有匹配的设备").font(.footnote).foregroundColor(Design.sub)
          } else {
            ScrollView {
              LazyVStack(spacing:0) {
                ForEach(hits) { candidate in
                  Button { selectedMAC = candidate.id } label: {
                    Row(title:candidate.name,subtitle:"\(candidate.mac ?? candidate.id) · \(candidate.rssi) dBm") {
                      Image(systemName:selectedMAC == candidate.id ? "checkmark.circle.fill" : "circle").foregroundColor(Design.primary)
                    }
                  }.buttonStyle(.plain).disabled(updater.busy || updater.pairReservation != nil)
                }
              }
            }.frame(height:min(300,CGFloat(hits.count)*87))
          }
        }
      }
      SectionLabel(text: "选择升级文件")
      Card {
        VStack(alignment: .leading, spacing: 12) {
          Button("从手机选择 .ufw 文件") { importing = true }.buttonStyle(OutlineButton()).disabled(updater.busy || updater.pairReservation != nil)
          if files.files.isEmpty { Text("也可以开启上方文件接收，从电脑浏览器上传。").font(.system(size: 12)).foregroundColor(Design.sub) }
          ForEach(files.files) { file in
            VStack(alignment: .leading, spacing: 8) {
              HStack {
                Button { selectedFile = file.id } label: {
                  HStack {
                    Image(systemName: selectedFile == file.id ? "largecircle.fill.circle" : "circle").foregroundColor(Design.primary)
                    Row(title: file.name, subtitle: ByteCountFormatter.string(fromByteCount: Int64(file.size), countStyle: .file)) { EmptyView() }
                  }
                }.buttonStyle(.plain).disabled(updater.busy || updater.pairReservation != nil)
                Button("删除") {
                  do { try files.delete(file) } catch { self.error = error.userMessage }
                }.font(.system(size: 12)).foregroundColor(Design.red).disabled(updater.busy || updater.pairReservation != nil)
              }
              if selectedFile == file.id {
                Text("SHA-256\n" + file.sha256).font(.system(size: 10, design: .monospaced)).foregroundColor(Design.sub).textSelection(.enabled)
              }
            }
          }
        }
      }
      Card {
        VStack(alignment: .leading, spacing: 14) {
          Text("升级状态").font(.system(size: 16, weight: .semibold))
          Text(updater.detail).font(.system(size: 13)).foregroundColor(Design.sub)
          if updater.busy || updater.progress > 0 {
            ProgressView(value: updater.progress, total: 100)
            Text(String(format: "%.1f%%", updater.progress)).foregroundColor(Design.primary)
          }
          Button("开始升级") { confirm = true }.buttonStyle(PrimaryButton())
            .disabled(updater.busy || updater.pairReservation != nil || selectedDevice == nil || !files.files.contains(where: { $0.id == selectedFile }) || store.isDemo)
          if updater.busy, updater.canCancel, updater.pairReservation == nil { Button("取消升级") { updater.cancel() }.buttonStyle(OutlineButton()) }
          Text(updater.pairReservation != nil || updater.busy && !updater.canCancel ? "本次升级暂不能取消，请保持耳机开机并靠近手机，保持 App 在前台。" : "请使用对应型号的固件。升级期间保持耳机电量充足，并靠近手机。").font(.system(size: 12)).foregroundColor(Design.sub)
        }
      }
    }.navigationTitle("杰理 OTA")
      .onDisappear { updater.stopToolScan() }.navigationBarTitleDisplayMode(.inline)
      .onAppear {
        files.refresh()
        if !files.files.contains(where: { $0.id == selectedFile }) { selectedFile = files.files.first?.id ?? "" }
        if selectedDevice == nil { selectedMAC = store.devices.first?.mac ?? "" }
      }
      .onChange(of: files.files.map(\.id)) { ids in if !ids.contains(selectedFile) { selectedFile = ids.first ?? "" } }
      .onChange(of: store.devices.map(\.mac)) { macs in
        if !macs.contains(selectedMAC) && !updater.nearby.contains(where: { $0.id == selectedMAC }) { selectedMAC = macs.first ?? "" }
      }
      .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
        do { selectedFile = try files.importFile(result.get()).id } catch { self.error = error.userMessage }
      }
      .alert("开始固件升级？", isPresented: $confirm) {
        Button("取消", role: .cancel) {}
        Button("开始升级") {
          do {
            guard let device = selectedDevice, let file = files.files.first(where: { $0.id == selectedFile }) else { return }
            try updater.start(device: device, file: files.url(file))
          } catch { self.error = error.userMessage }
        }
      } message: { Text("请确认固件适用于这副耳机。升级将暂时断开设备控制和语音连接。"); }
  }
}

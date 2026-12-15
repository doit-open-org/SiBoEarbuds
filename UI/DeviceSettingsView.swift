import SwiftUI

@MainActor struct DeviceSettingsView: View {
  let app: AppModel
  let mac: String
  @ObservedObject private var store: DeviceRepository
  @ObservedObject private var updater: FirmwareUpdater
  @ObservedObject private var updates: OnlineFirmware
  @EnvironmentObject private var navigation: NavigationModel
  @State private var name = ""
  @State private var editing = false
  @State private var confirmUnbind = false
  @State private var confirmReset = false
  @State private var error = ""
  @State private var busy = false
  private let idle = [60, 300, 900, 3600, 0]
  private let labels = ["1 分钟", "5 分钟", "15 分钟", "1 小时", "一直连着"]
  init(app: AppModel, mac: String) {
    self.app = app
    self.mac = mac
    _store = ObservedObject(wrappedValue: app.store)
    _updater = ObservedObject(wrappedValue: app.firmware)
    _updates = ObservedObject(wrappedValue: app.onlineFirmware)
  }
  var device: SavedDevice? { store.device(mac) }
  var snap: DeviceSnapshot { store.snapshot(mac) }
  var body: some View {
    Screen {
      if let d = device {
        ErrorBanner(text: error)
        Card(flush: true) {
          VStack(spacing: 0) {
            Button {
              name = d.nickname
              editing = true
            } label: {
              Row(title: "设备名称") {
                Text(d.displayName).foregroundColor(Design.sub)
                Image(systemName: "chevron.right").foregroundColor(Design.muted)
              }
            }.buttonStyle(.plain)
            if d.pid != "EARP02" {
              Divider()
              HStack {
                Text("外观颜色").font(.system(size: 15, weight: .semibold))
                Spacer()
                ForEach(["white", "black"], id: \.self) { skin in
                  Button {
                    store.modify(mac) {
                      $0.skin = skin
                      $0.pendingMeta = true
                    }
                    Task { await app.cloud.reportMetadata(mac) }
                  } label: {
                    HStack(spacing: 4) {
                      Circle().fill(skin == "white" ? Color(hex: 0xF1F2F5) : Color(hex: 0x1D1E22))
                        .frame(width: 18, height: 18).overlay(
                          Circle().stroke(
                            d.actualSkin == skin ? Design.primary : Design.border, lineWidth: 2))
                      Text(skin == "white" ? "珍珠白" : "曜石黑").font(.system(size: 11)).foregroundColor(
                        Design.sub)
                    }
                  }.buttonStyle(.plain)
                }
              }.frame(minHeight: 54)
            }
          }
        }
        SectionLabel(text: "设备信息")
        Card(flush: true) {
          VStack(spacing: 0) {
            info("产品", d.pid)
            Divider()
            info("固件版本", FirmwareVersion.pair(own:d.firmware,left:snap.values[87]?.number,right:snap.values[88]?.number))
            Divider()
            info("硬件版本", d.hardware)
            Divider()
            info("蓝牙地址", d.mac)
            Divider()
            info("序列号", d.serial)
          }
        }
        NavigationLink(value: AppRoute.deviceFirmware(mac)) {
          Card(flush: true) { Row(title: "固件升级", subtitle: updates.pending(device:d,snapshot:snap).map { "新版本 " + $0.version } ?? "检查并更新双耳固件") {
            Image(systemName: "chevron.right").foregroundColor(Design.muted)
          } }
        }.buttonStyle(.plain)
        Button("解绑设备") { confirmUnbind = true }.buttonStyle(OutlineButton()).disabled(busy || updater.isUpdating(mac) || updates.isUpdating(mac))
        Button("恢复出厂设置") { confirmReset = true }.foregroundColor(Design.red).frame(
          maxWidth: .infinity, minHeight: 46
        ).background(Design.red.opacity(0.1)).clipShape(Capsule()).disabled(busy || updater.isUpdating(mac) || updates.isUpdating(mac))
        Text("恢复出厂会清除设备上的绑定和配对信息").font(.system(size: 12)).foregroundColor(Design.sub)
      }
    }
    .task { if let pid = device?.pid { await updates.check(pid:pid) } }
    .navigationTitle("设备设置").navigationBarTitleDisplayMode(.inline)
    .disabled(busy)
    .overlay { if busy { ProgressView("正在处理设备…").padding(24).background(.regularMaterial).cornerRadius(16) } }
    .alert("设备名称", isPresented: $editing) {
      TextField("请输入名称", text: $name)
      Button("取消", role: .cancel) {}
      Button("保存") {
        store.modify(mac) {
          $0.nickname = String(name.prefix(32))
          $0.pendingMeta = true
        }
        Task { await app.cloud.reportMetadata(mac) }
      }
    }
    .alert("解绑设备？", isPresented: $confirmUnbind) {
      Button("取消", role: .cancel) {}
      Button("确认解绑", role: .destructive) { remove(reset: false) }
    } message: {
      Text(snap.online ? "解绑后需要重新扫描才能再次使用。" : "设备当前不在线，将清除本机和账号中的记录。设备本身的绑定需通过恢复出厂清除。")
    }
    .alert("恢复出厂设置？", isPresented: $confirmReset) {
      Button("取消", role: .cancel) {}
      Button("确认恢复", role: .destructive) { remove(reset: true) }
    } message: {
      Text("将清除设备的绑定和配对信息。")
    }
  }
  func info(_ key: String, _ value: String) -> some View {
    Row(title: key) {
      Text(value.isEmpty ? "—" : value).font(.system(size: 13)).foregroundColor(Design.sub)
    }
  }
  func remove(reset: Bool) {
    guard !busy else { return }
    busy = true
    Task {
      defer { busy = false }
      do {
        try await app.removeDevice(mac, reset: reset)
        navigation.returnToDevices()
      } catch { self.error = error.userMessage }
    }
  }
}

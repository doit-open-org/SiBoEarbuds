import SwiftUI

@MainActor struct RootView: View {
  @ObservedObject var app: AppModel
  @ObservedObject private var cloud: Cloud
  @State private var offline = false
  @ObservedObject private var store: DeviceRepository
  @StateObject private var navigation = NavigationModel()
  init(app: AppModel) {
    self.app = app
    _cloud = ObservedObject(wrappedValue: app.cloud)
    _store = ObservedObject(wrappedValue: app.store)
  }
  var body: some View {
    Group {
      if cloud.needLogin && !offline {
        LoginView(cloud:cloud,allowOffline:{ offline = true })
      } else {
        TabView(selection:$navigation.selectedTab) {
          NavigationStack(path:$navigation.devicePath) {
            DevicesView(app:app).navigationDestination(for:AppRoute.self) { route in destination(route) }
          }
          .toolbar(navigation.devicePath.isEmpty ? .visible : .hidden,for:.tabBar)
          .tabItem { Label("设备",systemImage:"square.grid.2x2") }.tag(0)
          NavigationStack(path:$navigation.minePath) {
            MineView(app:app).navigationDestination(for:AppRoute.self) { route in destination(route) }
          }
          .toolbar(navigation.minePath.isEmpty ? .visible : .hidden,for:.tabBar)
          .tabItem { Label("我的",systemImage:"person.crop.circle") }.tag(1)
        }
      }
    }
    .environmentObject(navigation)
    .tint(Design.primary)
    .preferredColorScheme(.light)
    .alert("提示", isPresented: Binding(
      get: { store.deviceRemovalNotice != nil },
      set: { if !$0 { store.deviceRemovalNotice = nil } }
    ), presenting: store.deviceRemovalNotice) { _ in
      Button("知道了", role: .cancel) { store.deviceRemovalNotice = nil }
    } message: { message in
      Text(message)
    }
    .onChange(of:store.devices.map(\.mac)) { macs in navigation.reconcileDevices(Set(macs)) }
    .onChange(of:navigation.selectedTab) { _ in navigation.switchedTab() }
    .onChange(of:cloud.userID) { _ in navigation.switchedTab(); navigation.selectedTab = 0 }
    .onChange(of:cloud.needLogin) { needed in
      if needed { offline = false; navigation.switchedTab(); navigation.selectedTab = 0 }
    }
  }
  @ViewBuilder func destination(_ route: AppRoute) -> some View {
    Group {
      switch route {
      case .scan: ScanView(app: app)
      case .about: AboutView()
      case .profile: ProfileView(app: app)
      case .device(let mac): DeviceView(app: app, mac: mac)
      case .deviceSettings(let mac): DeviceSettingsView(app: app, mac: mac)
      case .pairing(let mac): PairingView(app: app, mac: mac)
      case .voice(let mac): VoiceStatusView(app: app, mac: mac)
      case .aiSettings(let mac): AiSettingsView(app: app, mac: mac)
      case .aiHistory(let mac): AiHistoryView(app: app, mac: mac)
      case .recordings(let mac): RecordingsView(app: app, mac: mac)
      case .deviceFiles(let mac): DeviceFilesView(app: app, mac: mac)
      case .deviceFirmware(let mac): DeviceFirmwareView(app:app,mac:mac)
      case .firmware(let mac): FirmwareView(app: app, mac: mac ?? "")
      }
    }.toolbar(.visible, for: .navigationBar)
  }
}
@MainActor struct DevicesView: View {
  let app: AppModel
  @ObservedObject private var store: DeviceRepository
  @ObservedObject private var ble: BLEManager
  init(app: AppModel) {
    self.app = app
    _store = ObservedObject(wrappedValue: app.store)
    _ble = ObservedObject(wrappedValue: app.ble)
  }
  var body: some View {
    Screen {
      HStack {
        Header(
          title: "我的设备",
          subtitle: store.devices.isEmpty
            ? nil
            : "\(store.devices.count) 台设备 · \(store.devices.filter{store.snapshot($0.mac).online}.count) 台在线"
        )
        Spacer()
        NavigationLink(value: AppRoute.scan) {
          OriginalIcon(name: "plus", size: 19)
            .frame(width: 38, height: 38).background(Design.primary).clipShape(Circle())
        }
      }
      ErrorBanner(text: store.notice)
      if store.devices.isEmpty {
        Card {
          VStack(spacing: 12) {
            Image(systemName: "plus").font(.system(size: 30, weight: .light)).foregroundColor(
              Design.muted
            ).frame(width: 84, height: 84).overlay(
              Circle().strokeBorder(Design.border, style: StrokeStyle(lineWidth: 2, dash: [6])))
            Text("添加你的第一个设备").font(.system(size: 16, weight: .semibold))
            Text("打开设备电源并靠近手机，就能自动发现").font(.system(size: 12.5)).foregroundColor(Design.sub)
            NavigationLink("添加设备", value: AppRoute.scan).buttonStyle(PrimaryButton()).frame(
              width: 180
            ).padding(.top, 14)
          }.frame(maxWidth: .infinity).padding(.vertical, 28)
        }
      } else {
        ForEach(store.devices) { d in
          NavigationLink(value: AppRoute.device(d.mac)) {
            DeviceCard(device: d, snapshot: store.snapshot(d.mac))
          }.buttonStyle(.plain)
        }
        NavigationLink(value: AppRoute.scan) {
          Label("添加设备", systemImage: "plus").font(.system(size: 14)).foregroundColor(Design.sub)
            .frame(maxWidth: .infinity, minHeight: 60).overlay(
              RoundedRectangle(cornerRadius: 16).stroke(
                Design.muted.opacity(0.5), style: StrokeStyle(lineWidth: 1.5, dash: [6])))
        }
      }
    }.toolbar(.hidden, for: .navigationBar)
  }
}
struct DeviceCard: View {
  let device: SavedDevice
  let snapshot: DeviceSnapshot
  var body: some View {
    Card {
      HStack {
        VStack(alignment: .leading, spacing: 8) {
          Text(device.displayName).font(.system(size: 18, weight: .bold)).foregroundColor(
            Design.text)
          HStack(spacing: 7) {
            Dot(online: snapshot.online)
            Text(snapshot.status).font(.system(size: 13)).foregroundColor(Design.sub)
          }
          if let n = snapshot.values[1]?.number, n >= 0, n <= 100 {
            Text("电量 \(n)%").font(.system(size: 11.5)).foregroundColor(Design.sub).padding(
              .horizontal, 9
            ).padding(.vertical, 4).background(Design.fill).clipShape(Capsule())
          }
        }
        Spacer()
        ResourceImage(device: device, part: "case").frame(width: 120, height: 100)
      }.frame(minHeight: 94)
    }
  }
}
@MainActor struct ScanView: View {
  let app: AppModel
  @ObservedObject private var ble: BLEManager
  @ObservedObject private var store: DeviceRepository
  @State private var selected: String?
  @Environment(\.dismiss) private var dismiss
  var connecting: Bool { selected.map { ble.isConnecting($0) } ?? false }
  init(app: AppModel) {
    self.app = app
    _ble = ObservedObject(wrappedValue: app.ble)
    _store = ObservedObject(wrappedValue: app.store)
  }
  var body: some View {
    Screen {
      VStack(spacing: 12) {
        ZStack {
          Circle().fill(Design.primary.opacity(0.08)).frame(width: 116, height: 116)
          Circle().stroke(Design.primary.opacity(0.25), lineWidth: 1).frame(width: 92, height: 92)
          Image(systemName: "dot.radiowaves.left.and.right").font(.system(size: 30))
            .foregroundColor(Design.primary)
        }
        Text(ble.scanning ? "正在寻找附近的设备…" : ble.nearby.isEmpty ? "没找到设备" : "找到这些设备").font(
          .system(size: 21, weight: .bold))
        Text(ble.scanning ? "请打开设备电源，放在手机旁边" : "确认设备已开机，然后重新找一次").font(.system(size: 13))
          .foregroundColor(Design.sub)
        if !ble.scanning {
          Button("重新寻找") { selected = nil; ble.startScan() }.buttonStyle(OutlineButton()).frame(width: 120).disabled(connecting)
        }
      }.frame(maxWidth: .infinity).padding(.vertical, 30)
      if !ble.nearby.isEmpty {
        Card {
          ForEach(ble.nearby) { d in
            Button {
              selected = d.id
              ble.connect(d, pair: true)
            } label: {
              HStack {
                ResourceImage(
                  device: SavedDevice(mac: d.id, pid: d.advertisement.pid), part: "case"
                ).frame(width: 64, height: 64)
                VStack(alignment: .leading, spacing: 6) {
                  Text(ProductCatalog.shared.products[d.advertisement.pid]?.name ?? d.name).font(
                    .system(size: 16, weight: .semibold)
                  ).foregroundColor(Design.text)
                  Text(
                    d.advertisement.bound && store.device(d.id) == nil
                      ? "设备已绑定，请使用原账号" : "信号 \(d.rssi) dBm · \(d.id)"
                  ).font(.system(size: 11)).foregroundColor(Design.sub)
                }
                Spacer()
                Text(ble.isConnecting(d.id) ? "连接中…" : store.device(d.id) == nil ? "添加" : "连接")
                  .foregroundColor(Design.primary)
              }.padding(.vertical, 6)
            }.buttonStyle(.plain).disabled((d.advertisement.bound && store.device(d.id) == nil)
              || connecting)
          }
        }
      }
      ErrorBanner(text: ble.status == "扫描结束" ? "" : ble.status)
    }.navigationTitle("添加设备").navigationBarTitleDisplayMode(.inline).onAppear { ble.startScan() }
      .onDisappear {
        ble.stopScan()
        if let selected = selected, ble.isConnecting(selected) { ble.disconnect(selected) }
      }.onChange(
        of: selected.flatMap { store.snapshots[$0]?.online } ?? false
      ) { online in if online { dismiss() } }
  }
}

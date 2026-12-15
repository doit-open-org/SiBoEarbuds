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
        }.background(LoaderPrompt(ble:app.ble,updates:app.onlineFirmware,store:store))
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
      case .feature(let mac,let feature): FeatureView(app:app,mac:mac,feature:feature)
      case .sound(let mac): SoundView(app:app,mac:mac)
      case .gestures(let mac): GestureSettingsView(app:app,mac:mac)
      case .deviceInfo(let mac): DeviceInfoView(app:app,mac:mac)
      case .roleLibrary: JDRolesView(app:app,mac:nil)
      case .jdRoles(let mac): JDRolesView(app:app,mac:mac)
      case .memoFiles(let mac): RecordingsView(app:app,mac:mac,kind:.memo)
      case .scan: ScanView(app: app)
      case .about: AboutView()
      case .profile: ProfileView(app: app)
      case .device(let mac): DeviceView(app: app, mac: mac)
      case .deviceSettings(let mac): SettingsPanelHost(app: app, mac: mac)
      case .pairing(let mac): PairingView(app: app, mac: mac)
      case .voice(let mac): VoiceStatusView(app: app, mac: mac)
      case .aiSettings(let mac): AiSettingsView(app: app, mac: mac)
      case .aiHistory(let mac): AiHistoryView(app: app, mac: mac)
      case .recordings(let mac): RecordingsView(app: app, mac: mac, kind:.call)
      case .deviceFiles(let mac): DeviceFilesView(app: app, mac: mac)
      case .deviceFirmware(let mac): DeviceFirmwareView(app:app,mac:mac)
      case .firmware(let mac): FirmwareView(app: app, mac: mac ?? "")
      }
    }.toolbar(.visible, for: .navigationBar)
  }
}
@MainActor private struct LoaderPrompt: View {
  @ObservedObject var ble: BLEManager
  @ObservedObject var updates: OnlineFirmware
  @ObservedObject var store: DeviceRepository
  @EnvironmentObject private var navigation: NavigationModel
  @State private var prompted = Set<String>()
  @State private var target: SavedDevice?
  private var candidate: SavedDevice? {
    guard !updates.busy, ble.foreground, store.deviceRemovalNotice == nil, ble.pairPrompt == nil else { return nil }
    let path = navigation.selectedTab == 0 ? navigation.devicePath : navigation.minePath
    switch path.last {
    case .deviceFirmware, .firmware, .scan: return nil
    default: return store.devices.first { !prompted.contains($0.mac) && !ble.loaders($0.mac).isEmpty }
    }
  }
  var body: some View {
    Color.clear.frame(width:0,height:0)
      .task(id:candidate?.mac) { if target == nil { target = candidate } }
      .alert("发现待升级的耳机",isPresented:Binding(get:{ target != nil },set:{ if !$0 { target = nil } }),presenting:target) { device in
        Button("稍后",role:.cancel) { prompted.insert(device.mac) }
        Button("去升级") {
          prompted.insert(device.mac)
          guard store.device(device.mac) != nil else { return }
          if navigation.selectedTab == 0 { navigation.devicePath.append(.deviceFirmware(device.mac)) }
          else { navigation.minePath.append(.deviceFirmware(device.mac)) }
        }
      } message: { device in
        Text("「\(device.displayName)」上次升级没有完成，需要升级后才能正常使用。")
      }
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
  @State private var switching = false
  @EnvironmentObject private var navigation: NavigationModel
  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Button { switching = true } label: {
          HStack(spacing: 5) {
            Text(store.activeDevice?.displayName ?? "我的设备").font(.system(size:22,weight:.bold)).lineLimit(1)
            Image(systemName:"chevron.down").font(.subheadline).foregroundColor(Design.sub)
          }.foregroundColor(Design.text)
        }.accessibilityLabel(store.activeDevice?.displayName ?? "我的设备").accessibilityIdentifier("device-switcher")
        Spacer()
        if let mac = store.activeDevice?.mac {
          NavigationLink(value:AppRoute.deviceSettings(mac)) {
            OriginalIcon(name:"gear",size:23).frame(width:44,height:44)
          }.accessibilityLabel("设置").accessibilityIdentifier("device-settings")
        } else {
          NavigationLink(value:AppRoute.scan) { Image(systemName:"plus.circle.fill").font(.title) }.accessibilityLabel("扫描设备")
        }
      }.padding(.horizontal,18).padding(.vertical,6)
      if let device = store.activeDevice {
        DeviceView(app:app,mac:device.mac).id(device.mac)
      } else {
        Screen {
          ErrorBanner(text:store.notice)
          Card {
            VStack(spacing:12) {
              Image(systemName:"plus").font(.title).foregroundColor(Design.muted).frame(width:84,height:84)
                .overlay(Circle().strokeBorder(Design.border,lineWidth:2))
              Text("添加你的第一个设备").font(.headline)
              Text("打开设备电源并靠近手机，就能自动发现").font(.footnote).foregroundColor(Design.sub)
              NavigationLink("添加设备",value:AppRoute.scan).buttonStyle(PrimaryButton()).frame(width:180)
            }.frame(maxWidth:.infinity).padding(.vertical,24)
          }
        }
      }
    }.background(Design.bg.ignoresSafeArea()).toolbar(.hidden,for:.navigationBar)
      .task { if !store.isDemo { await app.cloud.synchronize(force:false) } }
      .sheet(isPresented:$switching) {
        Screen {
          Header(title:"切换设备")
          ForEach(store.devices) { device in
            Button {
              store.select(device.mac); switching = false
            } label: {
              HStack {
                DeviceCard(device:device,snapshot:store.snapshot(device.mac))
                if store.activeDevice?.mac == device.mac { Image(systemName:"checkmark.circle.fill").foregroundColor(Design.primary) }
              }
            }.buttonStyle(.plain)
          }
          Button("添加设备") { switching = false; navigation.devicePath.append(.scan) }.buttonStyle(PrimaryButton())
        }.padding(.top,20).presentationDetents([.medium,.large]).presentationDragIndicator(.visible)
      }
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
  @State private var code = ""
  @State private var guide: NearbyDevice?
  @State private var waitingFor: String?
  @State private var modelOnly = false
  private var candidates: [NearbyDevice] {
    ble.nearby.filter { d in
      if let target = waitingFor { return d.id == target && !d.advertisement.bound }
      if modelOnly { return d.advertisement.pid == "EARP02" && !d.advertisement.bound }
      return !(d.advertisement.bound && store.device(d.id) != nil)
    }.sorted { lhs,rhs in
      lhs.advertisement.bound == rhs.advertisement.bound ? lhs.rssi > rhs.rssi : !lhs.advertisement.bound
    }
  }
  private func connect(_ item: NearbyDevice) {
    waitingFor = nil; selected = item.id
    ble.connect(item,pair:true)
  }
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
        Text(ble.scanning ? "正在寻找附近的设备…" : candidates.isEmpty ? "没找到设备" : "找到这些设备").font(
          .system(size: 21, weight: .bold))
        Text(ble.scanning ? "请打开设备电源，放在手机旁边" : "确认设备已开机，然后重新找一次").font(.system(size: 13))
          .foregroundColor(Design.sub)
        if !ble.scanning {
          Button("重新寻找") { selected = nil; waitingFor = nil; modelOnly = false; ble.startScan() }.buttonStyle(OutlineButton()).frame(width: 120).disabled(connecting)
        }
      }.frame(maxWidth: .infinity).padding(.vertical, 30)
      if waitingFor != nil || modelOnly {
        Text(ble.scanning ? "取出并戴好双耳，在 1 秒内分别三击左右耳。等待耳机进入配对模式。" : "引导扫描已结束，未找到时请重新寻找。").font(.footnote)
        Button("结束引导") { waitingFor = nil; modelOnly = false; ble.startScan() }
      } else {
        Button("按型号配对 · CozyLife M3") { modelOnly = true; ble.startScan(duration:60) }.disabled(connecting)
      }
      if !candidates.isEmpty {
        Card {
          ForEach(candidates) { d in
            Button {
              if d.advertisement.bound { guide = d }
              else { connect(d) }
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
                      ? (d.advertisement.supportsPairCode ? "已绑定 · 可使用耳机播报的配对码换绑" : "请先让耳机进入配对模式") : "信号 \(d.rssi) dBm · \(d.id)"
                  ).font(.system(size: 11)).foregroundColor(Design.sub)
                }
                Spacer()
                Text(ble.isConnecting(d.id) ? "连接中…" : d.advertisement.bound ? "换绑" : store.device(d.id) == nil ? "添加" : "连接")
                  .foregroundColor(Design.primary)
              }.padding(.vertical, 6)
            }.buttonStyle(.plain).disabled(connecting || !d.advertisement.compatible)
          }
        }
      }
      ErrorBanner(text: ble.status == "扫描结束" ? "" : ble.status)
      if candidates.isEmpty && !ble.scanning {
        Text("请将两只耳机取出充电盒并靠近手机。触摸版耳机长按任意一只 5 秒可清除绑定并进入配对。").font(.footnote).foregroundColor(Design.sub)
      }
    }.alert("换绑设备",isPresented:Binding(get:{guide != nil},set:{if !$0 { guide = nil }}),presenting:guide) { d in
      Button("取消",role:.cancel) {}
      Button("已戴好，继续") {
        if d.advertisement.supportsPairCode { connect(d) }
        else { waitingFor = d.id; ble.startScan(duration:60) }
      }
    } message: { d in
      Text(d.advertisement.supportsPairCode ? "请戴好双耳，听取 6 位配对码。换绑后原账号将无法继续控制耳机。" : "请戴好双耳，按下一步指引清除原绑定。")
    }.onChange(of:candidates.first?.id) { id in
      if let id, id == waitingFor, let d = candidates.first { connect(d) }
    }.onChange(of:ble.pairPrompt) { if $0 == nil { code = "" } }
      .sheet(isPresented: Binding(get:{ ble.pairPrompt != nil },set:{ if !$0 && ble.pairPrompt != nil { ble.submitCode(nil) } })) {
      VStack(spacing:16) {
        Text("换绑设备").font(.title2.bold())
        Text(ble.status).font(.subheadline)
        Text("换绑后原账号将无法继续控制这副耳机。").font(.caption).foregroundColor(Design.sub)
        TextField("6 位配对码",text:$code).keyboardType(.numberPad).textContentType(.oneTimeCode)
          .multilineTextAlignment(.center).font(.title.monospacedDigit()).onChange(of:code) { value in
            code = String(value.filter { $0.isASCII && $0.isNumber }.prefix(6))
          }
        Button("确认换绑") { ble.submitCode(code); code = "" }.buttonStyle(PrimaryButton()).disabled(code.count != 6 || ble.needsReplay)
        HStack { Button("重新播报") { code = ""; ble.submitCode("") }; Spacer(); Button("取消") { code = ""; ble.submitCode(nil) } }
      }.padding(24).presentationDetents([.medium,.large]).interactiveDismissDisabled()
    }.navigationTitle("添加设备").navigationBarTitleDisplayMode(.inline).onAppear { ble.startScan() }
      .onDisappear {
        ble.stopScan()
        if let selected = selected, ble.isConnecting(selected) { ble.disconnect(selected) }
      }.onChange(
        of: selected.flatMap { store.snapshots[$0]?.online } ?? false
      ) { online in if online { if let selected { store.select(selected) }; dismiss() } }
  }
}

import SwiftUI

@MainActor struct DeviceView: View {
  let app: AppModel
  let mac: String
  @ObservedObject private var store: DeviceRepository
  @ObservedObject private var ble: BLEManager
  @State private var error = ""
  @State private var guide = false
  @State private var saving: Set<UInt8> = []
  @State private var confirmICOff = false
  @State private var confirmRecording = false
  init(app: AppModel, mac: String) {
    self.app = app
    self.mac = mac
    _store = ObservedObject(wrappedValue: app.store)
    _ble = ObservedObject(wrappedValue: app.ble)
  }
  var device: SavedDevice? { store.device(mac) }
  var snap: DeviceSnapshot { store.snapshot(mac) }
  func update(_ id: UInt8, _ value: UInt8) {
    Task {
      do {
        try await app.setDP(mac, V3.dpEnum(id, value))
      } catch { self.error = error.userMessage }
    }
  }
  var body: some View {
    Screen {
      if let d = device {
        HStack {
          HStack(spacing: 7) {
            Dot(online: snap.online)
            Text(snap.status).font(.system(size: 13)).foregroundColor(Design.sub)
          }.padding(.horizontal, 13).padding(.vertical, 7).background(.white).clipShape(Capsule())
          Spacer()
          NavigationLink(value: AppRoute.deviceSettings(mac)) {
            OriginalIcon(name: "gear", size: 19).frame(width: 38, height: 38)
              .background(Color.white).clipShape(Circle())
          }.accessibilityIdentifier("device-settings")
        }.padding(.vertical, 8)
        ErrorBanner(text: error.isEmpty ? (snap.error ?? "") : error)
        if !snap.online {
          Card {
            HStack {
              VStack(alignment: .leading, spacing: 5) {
                Text("设备还没连上").fontWeight(.semibold)
                Text("确认设备已开机并在身边").font(.system(size: 12)).foregroundColor(Design.sub)
              }
              Spacer()
              NavigationLink("连接", value: AppRoute.scan).buttonStyle(PrimaryButton()).frame(
                width: 80)
            }
          }
        }
        HStack(spacing: 12) {
          Bud(device: d, side: "left", battery: snap.displayBattery(64))
          Bud(device: d, side: "right", battery: snap.displayBattery(65))
        }.padding(18).background(
          LinearGradient(
            colors: [.white, Color(hex: 0xEEF0FA)], startPoint: .top, endPoint: .bottom)
        ).cornerRadius(16).opacity(snap.online ? 1 : 0.55)
        HStack(spacing: 8) {
          chip(snap.connectionLabel(66), on: snap.indicatorActive(66))
          chip(snap.connectionLabel(67), on: snap.indicatorActive(67))
          chip(snap.connectionLabel(68), on: snap.indicatorActive(68))
        }
        SectionLabel(text: "功能")
        HStack(spacing: 12) {
          Card {
            VStack(alignment: .leading, spacing: 12) {
              HStack {
                OriginalIcon(name: "talk", size: 28)
                Spacer()
                if snap.values[83] != nil {
                  Toggle("好友对讲", isOn: Binding(get: { snap.values[83]?.boolValue ?? false }, set: { value in
                    if value { writeBool(83, true) } else { confirmICOff = true }
                  })).labelsHidden().disabled(!snap.online || saving.contains(83))
                }
              }
              Spacer()
              NavigationLink(value: AppRoute.pairing(mac)) {
                VStack(alignment:.leading,spacing:4) {
                  Text("好友对讲").font(.system(size:15,weight:.semibold)).foregroundColor(Design.text)
                  Text(intercomText).font(.system(size:12)).foregroundColor(Design.sub)
                }.frame(maxWidth:.infinity,minHeight:44,alignment:.leading).contentShape(Rectangle())
              }.buttonStyle(.plain).disabled(snap.values[83]?.boolValue == false).accessibilityIdentifier("pairing-open")
            }.frame(height: 82)
          }
          Card {
            VStack(alignment: .leading, spacing: 12) {
              HStack {
                OriginalIcon(name: "rec", size: 28)
                Spacer()
                Toggle(
                  "",
                  isOn: Binding(
                    get: { snap.online && (snap.values[73]?.boolValue ?? false) },
                    set: { v in if v { confirmRecording = true } else { writeBool(73, false) } })
                ).labelsHidden().accessibilityLabel("通话录音").accessibilityIdentifier("call-recording-switch").disabled(!snap.online || saving.contains(73))
              }
              Spacer()
              Text("通话录音").font(.system(size: 15, weight: .semibold))
              Text(
                !snap.online ? "连接后确认设置" : snap.values[73]?.boolValue == true
                  ? (snap.values[74]?.number == 1 ? "正在录音" : "已开启") : "已关闭"
              ).font(.system(size: 12)).foregroundColor(Design.sub)
            }.frame(height: 82)
          }
        }
        if snap.values[77] != nil {
          SectionLabel(text: "敲击手势")
          Card(flush: true) {
            VStack(spacing: 0) { tapPicker("双击", id: 77); Divider(); tapPicker("三击", id: 78) }
          }
          Text("空闲和听歌时生效；单击不执行操作。").font(.system(size: 12)).foregroundColor(Design.sub)
        }
        if snap.values[84] != nil {
          SectionLabel(text: "通话时手势")
          Card(flush: true) {
            VStack(spacing: 0) { callTapPicker("单击", id: 84); Divider(); callTapPicker("双击", id: 85); Divider(); callTapPicker("三击", id: 86) }
          }
        }
        if snap.values[79] != nil {
          SectionLabel(text: "语音通道")
          Card(flush: true) {
            VStack(spacing: 0) {
              OptionRow(title: "通道模式", subtitle: "AI 对话、对讲和通话录音走哪条网络",
                options: ["PAN 优先", "BLE 优先", "仅 BLE", "仅 PAN"],
                selection: Binding(get: { snap.values[79]?.number ?? 1 }, set: { update(79, UInt8($0)) }), enabled: snap.online)
              Divider()
              NavigationLink(value: AppRoute.voice(mac)) {
                Row(title: "当前通道", subtitle: "AI 对话、对讲和通话录音共用") {
                  Text(routeText).foregroundColor(Design.sub)
                  Image(systemName: "chevron.right").foregroundColor(Design.muted)
                }
              }.buttonStyle(.plain)
            }
          }
          Text("经蓝牙联网时请保持 App 在前台；切到后台会交还给耳机，有手机网络共享时改走 PAN。对话或对讲进行中不切换。")
            .font(.system(size: 12)).foregroundColor(Design.sub)
        }
        SectionLabel(text: "AI 助手")
        Card(flush: true) {
          VStack(spacing: 0) {
            if snap.values[81] != nil {
              OptionRow(title: "对话服务器", options: ["小智", "京东 JoyInside"],
                selection: Binding(get: { snap.values[81]?.number ?? 0 }, set: { update(81, UInt8($0)) }), enabled: snap.online)
              Divider()
            }
            NavigationLink(value: AppRoute.aiSettings(mac)) {
              Row(title: "AI 设置", subtitle: aiIsJD ? "请在京东平台配置" : "大模型、角色与音色", icon: "ai") {
                Image(systemName: "chevron.right").foregroundColor(Design.muted)
              }
            }.buttonStyle(.plain).disabled(aiIsJD).accessibilityIdentifier("ai-settings-open")
            Divider()
            NavigationLink(value: AppRoute.aiHistory(mac)) {
              Row(title: "对话记录", subtitle: aiIsJD ? "京东服务器暂不支持" : "回顾与 AI 的交流", icon: "talk") {
                Image(systemName: "chevron.right").foregroundColor(Design.muted)
              }
            }.buttonStyle(.plain).disabled(aiIsJD)
          }
        }
        if snap.values[82] != nil {
          SectionLabel(text: "实验性功能")
          Card(flush: true) {
            Row(title: "通话降噪", subtitle: snap.values[73]?.boolValue == true ? "通话录音开启时不可用" : nil) {
              Toggle("通话降噪", isOn: Binding(get: { snap.values[82]?.boolValue ?? false }, set: { writeBool(82, $0) }))
                .labelsHidden().disabled(!snap.online || snap.values[73]?.boolValue == true || saving.contains(82))
            }
          }
        }
        if snap.capability & 3 != 0 {
          NavigationLink(value: AppRoute.deviceFiles(mac)) {
            Card(flush: true) { Row(title: "设备文件", subtitle: "下载、续传与管理耳机文件") {
              Image(systemName: "chevron.right").foregroundColor(Design.muted)
            } }
          }.buttonStyle(.plain)
        }
        Card(flush: true) {
          VStack(spacing: 0) {
            NavigationLink(value: AppRoute.recordings(mac)) {
              Row(title: "录音文件", subtitle: "查看这副耳机的通话录音", icon: "rec") {
                Image(systemName: "chevron.right").foregroundColor(Design.muted)
              }
            }.buttonStyle(.plain)
            Divider()
            Button {
              guide = true
            } label: {
              Row(title: "操作指南", subtitle: "对话、对讲和通话时的手势", icon: "help") {
                Image(systemName: "chevron.right").foregroundColor(Design.muted)
              }
            }.buttonStyle(.plain)
          }
        }
      } else {
        ProgressView("正在返回设备列表…").frame(maxWidth: .infinity).padding(.top, 32)
      }
    }.navigationTitle(device?.displayName ?? "设备").navigationBarTitleDisplayMode(.inline).sheet(
      isPresented: $guide
    ) { GuideSheet(hasTap: snap.values[77] != nil).presentationDetents([.medium, .large]) }
      .alert("关闭好友对讲？", isPresented: $confirmICOff) {
        Button("取消", role: .cancel) {}
        Button("关闭", role: .destructive) { writeBool(83, false) }
      } message: { Text("关闭后无法接收好友呼叫，设为对讲的敲击手势会改为无，重新开启后不会恢复。") }
      .alert("打开通话录音？", isPresented: $confirmRecording) {
        Button("取消", role: .cancel) {}
        Button("开启") { writeBool(73, true) }
      } message: { Text("请在取得必要同意后使用。BLE 通道录音保存在本机，PAN 通道录音由云端管理。开启录音会关闭通话降噪。") }
      .task { await refresh() }
      .refreshable { await refresh() }
      .onChange(of: snap.online) { _ in error = "" }
  }
  func refresh() async {
    guard !store.isDemo, snap.online, let link = ble.link(mac) else { return }
    do { try await link.refresh(); error = "" }
    catch is CancellationError {}
    catch { self.error = error.userMessage }
  }
  var routeText: String { ["无", "PAN", "BLE"][min(2, max(0, snap.values[80]?.number ?? 0))] }
  func chip(_ title: String, on: Bool) -> some View {
    HStack(spacing: 5) {
      Dot(online: on)
      Text(title).font(.system(size: 11))
    }.foregroundColor(Design.sub).padding(.horizontal, 10).padding(.vertical, 6).background(.white)
      .clipShape(Capsule()).accessibilityElement(children: .combine)
      .accessibilityLabel(title).accessibilityValue(on ? "当前状态" : "未确认当前状态")
  }
  func feature(_ title: String, subtitle: String, icon: String) -> some View {
    Card {
      VStack(alignment: .leading, spacing: 8) {
        OriginalIcon(name: icon, size: 28)
        Spacer()
        Text(title).font(.system(size: 15, weight: .semibold)).foregroundColor(Design.text)
        Text(subtitle).font(.system(size: 12)).foregroundColor(Design.sub)
      }.frame(height: 82)
    }
  }
  var aiIsJD: Bool { snap.values[81]?.number == 1 }
  var intercomText: String {
    if snap.values[83]?.boolValue == false { return "已关闭" }
    if !snap.online { return "连接后可用" }
    if snap.values[83] != nil, snap.values[69]?.number == 0 { return "未配对" }
    return snap.values[71]?.boolValue == true ? "对方在线" : "查看配对"
  }
  func writeBool(_ id: UInt8, _ value: Bool) {
    guard !saving.contains(id) else { return }
    saving.insert(id)
    Task {
      defer { saving.remove(id) }
      do { try await app.setDP(mac, V3.dpBool(id, value)) }
      catch { self.error = error.userMessage; if let link = ble.link(mac) { try? await link.refresh() } }
    }
  }
  func tapPicker(_ title: String, id: UInt8) -> some View {
    let actions = ["无", "播放 / 暂停", "上一曲", "下一曲", "音量 +", "音量 -", "AI 对话", "对讲", "手机语音助手"]
    let values = actions.indices.filter { snap.values[83]?.boolValue != false || $0 != 7 }
    return OptionRow(title: title, options: values.map { actions[$0] },
      selection: Binding(get: { values.firstIndex(of: snap.values[id]?.number ?? 0) ?? 0 }, set: { update(id, UInt8(values[$0])) }), enabled: snap.online)
  }
  func callTapPicker(_ title: String, id: UInt8) -> some View {
    OptionRow(title: title, options: ["无", "开启 / 关闭降噪", "开始 / 停止录音", "挂断电话", "音量 +", "音量 -"],
      selection: Binding(get: { snap.values[id]?.number ?? 0 }, set: { update(id, UInt8($0)) }), enabled: snap.online)
  }
}
struct Bud: View {
  let device: SavedDevice
  let side: String
  let battery: EarBattery
  var value: Int? { battery.percent }
  var body: some View {
    VStack(spacing: 4) {
      ResourceImage(device: device, part: side).frame(width: 110, height: 150).opacity(
        value == nil || value! < 0 ? 0.35 : 1)
      Text(side == "left" ? "左耳" : "右耳").font(.system(size: 12)).foregroundColor(Design.sub)
      Text(battery.text).font(.system(size: value == nil ? 16 : 20, weight: .bold))
        .foregroundColor(tone)
      GeometryReader { g in
        ZStack(alignment: .leading) {
          Capsule().fill(Design.fill)
          Capsule().fill(tone).frame(
            width: g.size.width * CGFloat(max(0, min(100, value ?? 0))) / 100)
        }
      }.frame(width: 80, height: 5)
    }.frame(maxWidth: .infinity).accessibilityIdentifier("battery-\(side)")
  }
  var tone: Color { guard let value = value, value >= 0 else { return Design.sub }; return value <= 20 ? Design.red : value <= 50 ? Design.orange : Design.green }
}
struct GuideSheet: View {
  let hasTap: Bool
  @Environment(\.dismiss) private var dismiss
  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 18) {
      Text("操作指南").font(.title2.bold())
      ForEach(
        Array(
          (hasTap
            ? [
              "空闲和听歌时双击、三击按设置执行；单击不做事。", "AI 对话：双击打断播报，三击退出。", "对讲：来电双击接听、三击拒接；呼叫和通话中双击挂断。", "电话：来电双击接听；去电和通话按通话时手势设置执行，出厂双击挂断。",
            ] : ["在好友对讲中配对两副耳机。", "两副耳机联网后双击呼叫。", "来电单击接听、双击拒接；通话中单击挂断。"]).enumerated()),
        id: \.offset
      ) { i, s in
        HStack(alignment: .top) {
          Text("\(i+1)").foregroundColor(Design.primary)
          Text(s)
        }
      }
      Button("知道了") { dismiss() }.buttonStyle(PrimaryButton())
      }.padding(24)
    }.presentationDragIndicator(.visible)
  }
}
@MainActor struct VoiceStatusView: View {
  let app: AppModel
  let mac: String
  @ObservedObject private var store: DeviceRepository
  @ObservedObject private var voice: VoiceHub
  init(app: AppModel, mac: String) {
    self.app = app
    self.mac = mac
    _store = ObservedObject(wrappedValue: app.store)
    _voice = ObservedObject(wrappedValue: app.voice)
  }
  var body: some View {
    Screen {
      Header(title: "语音通道", subtitle: "AI 对话、对讲、通话录音经手机联网")
      if !store.snapshot(mac).online {
        Card(flush: true) { Row(title: "耳机没连上", subtitle: "连上耳机后这里显示语音通道的状态。") { EmptyView() } }
      } else if store.snapshot(mac).capability & (1 << 11) == 0 {
        Card(flush: true) { Row(title: "这副耳机的固件不支持", subtitle: "需要支持 BLE 语音（协议 V3.1 及以上）的固件。") { EmptyView() } }
      } else {
        let v = voice.snapshots[mac] ?? VoiceSnapshot()
        Text(v.active ? "对话、对讲和录音期间请保持 App 在前台，切到后台语音会交还给耳机。" : "耳机当前没让本机经蓝牙联网，下面的 AI 与对讲状态不更新。")
          .font(.system(size: 13)).foregroundColor(Design.sub)
        ErrorBanner(text: v.error)
        Card(flush: true) {
          VStack(spacing: 0) {
            statusRow("当前通道", ["无", "PAN", "BLE"][min(2, max(0, v.route))])
            Divider()
            statusRow("已开通", v.hello ? [v.features & 1 != 0 ? "AI" : "", v.features & 2 != 0 ? "对讲" : "", v.features & 4 != 0 ? "录音" : ""].filter { !$0.isEmpty }.joined(separator: " · ") : "正在握手")
            Divider()
            statusRow("手机网络", v.net ? "可用" : "不可用")
            Divider()
            statusRow("占用", ["空闲", "AI", "对讲"][min(2, Int(v.owner))])
          }
        }
        Card(flush: true) {
          VStack(spacing: 0) {
            statusRow("AI 对话", v.ai, "接收 \(v.aiFrames) 帧 · 排队 \(v.aiPending) 帧")
            if !v.aiText.isEmpty { Text(v.aiText).font(.system(size: 13)).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 10) }
            Divider()
            statusRow("对讲中继", v.registered ? (v.peer ? "对方在线" : "已注册 · 对方离线") : "未注册")
            Divider()
            statusRow("对讲", ["空闲", "正在呼叫", "等待接听", "来电", "正在连接", "通话中"][min(5, v.call)], "发送 \(v.tx) 帧 · 接收 \(v.rx) 帧 · 丢弃 \(v.dropped) 帧")
            Divider()
            statusRow("通话录音", v.recording ? "本地录音中" : "空闲", "已接收 \(v.recordingPackets) 包")
          }
        }
        Card(flush: true) {
          VStack(spacing: 0) {
            statusRow("连接参数", v.link, "单包音频上限 \(v.mediaLimit) B")
            ForEach(v.streams.keys.sorted(), id: \.self) { sid in
              Divider()
              statusRow(String(format: "音频流 %02X", sid), v.streams[sid] ?? "")
            }
          }
        }
      }
    }.navigationTitle("语音通道").navigationBarTitleDisplayMode(.inline)
  }
  func statusRow(_ title: String, _ value: String, _ subtitle: String? = nil) -> some View {
    Row(title: title, subtitle: subtitle) { Text(value).font(.system(size: 13)).foregroundColor(Design.sub) }
  }
}

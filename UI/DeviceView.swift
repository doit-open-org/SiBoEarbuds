import SwiftUI

@MainActor struct DeviceView: View {
  let app: AppModel
  let mac: String
  @ObservedObject private var store: DeviceRepository
  @ObservedObject private var ble: BLEManager
  @State private var error = ""
  @State private var waiting = false
  init(app: AppModel, mac: String) {
    self.app = app; self.mac = mac
    _store = ObservedObject(wrappedValue:app.store)
    _ble = ObservedObject(wrappedValue:app.ble)
  }
  private var snap: DeviceSnapshot { store.snapshot(mac) }
  private var audioMissing: Bool { snap.online && snap.flag(67) == false && store.device(mac)?.knownDps?.contains(101) == true }
  private var interrupted: Bool { !ble.loaders(mac).isEmpty && !app.onlineFirmware.busy }
  private var status: String {
    if interrupted { return "升级中断" }
    var parts = [snap.status]
    if snap.online {
      if let pair = snap.flag(66) { parts.append(pair ? "双耳" : "单耳") }
      if let phone = snap.flag(67), !audioMissing {
        parts.append(phone ? "经典蓝牙已连接" : "音频未连接")
      }
      if snap.flag(2) == true { parts.append("充电中") }
    }
    return parts.joined(separator:" · ")
  }
  var body: some View {
    Screen {
      if let device = store.device(mac) {
        overview(device)
        if audioMissing {
          HStack {
            VStack(alignment:.leading,spacing:4) {
              Text("蓝牙音频未连接").font(.subheadline.bold())
              Text(waiting ? "如有配对弹窗，请点「配对」" : "连接后才可以使用音频和通话功能").font(.caption).foregroundColor(Design.sub)
            }
            Spacer()
            Button(waiting ? "连接中" : "连接") { waiting = true }.buttonStyle(.borderedProminent).disabled(waiting)
          }.padding(14).background(Design.primary.opacity(0.08)).cornerRadius(14)
            .onAppear { if ble.autoAudioMAC == mac { ble.autoAudioMAC = nil; waiting = true } }
            .task(id:waiting) {
              guard waiting else { return }
              defer { waiting = false }
              do {
                try await app.setDP(mac,V3.dpBool(101,true))
                try await Task.sleep(nanoseconds:30_000_000_000)
                if audioMissing { error = "蓝牙音频未连接，请重试" }
              } catch { if !Task.isCancelled { self.error = error.userMessage } }
            }
        }
        ErrorBanner(text:error.isEmpty ? snap.error ?? "" : error)
        if ProductCatalog.shared.products[device.pid]?.category == "earbuds" {
          let cards = EarbudFeature.allCases.filter { $0.visible(device.knownDps ?? []) }
          if !cards.isEmpty { SectionLabel(text:"功能") }
          LazyVGrid(columns:[GridItem(.flexible(),spacing:12),GridItem(.flexible())],spacing:12) {
            ForEach(cards) { card in
              NavigationLink(value:AppRoute.feature(mac,card)) { tile(card) }.buttonStyle(.plain)
                .accessibilityIdentifier("feature-" + card.rawValue)
            }
          }
        }
        if !store.notice.isEmpty { Text(store.notice).font(.footnote).foregroundColor(Design.sub) }
      }
    }.task(id:mac) { ble.link(mac)?.refreshSoon() }
      .onDisappear { if ble.autoAudioMAC == mac { ble.autoAudioMAC = nil } }
  }
  private func overview(_ d: SavedDevice) -> some View {
    VStack(alignment:.leading,spacing:10) {
      HStack(spacing:7) {
        Dot(online:snap.online && !interrupted)
        Text(status).accessibilityIdentifier("device-status").font(.system(size:13)).foregroundColor(Design.sub)
        Spacer()
        if interrupted {
          NavigationLink("升级",value:AppRoute.deviceFirmware(mac)).buttonStyle(.borderedProminent)
        } else if !snap.online {
          Button(ble.isConnecting(mac) ? "连接中" : "连接") {
            ble.connectBound(mac)
          }.buttonStyle(.borderedProminent).disabled(ble.isConnecting(mac))
        }
      }
      HStack(spacing:12) {
        Bud(device:d,side:"left",battery:snap.displayBattery(64))
        Bud(device:d,side:"right",battery:snap.displayBattery(65))
      }
      if interrupted { Text("升级中断，继续升级后耳机才能正常使用").font(.caption).foregroundColor(Design.red) }
      else if !snap.online { Text("请保持设备开机并靠近手机").font(.caption).foregroundColor(Design.sub) }
    }.padding(14).background(LinearGradient(colors:[.white,Color(hex:0xEEF0FA)],startPoint:.top,endPoint:.bottom))
      .cornerRadius(18).shadow(color:.black.opacity(0.05),radius:5,y:2)
  }
  private func tile(_ card: EarbudFeature) -> some View {
    let active = card.active(snap)
    return VStack(alignment:.leading,spacing:3) {
      Image(systemName:card.icon).font(.system(size:21)).foregroundColor(active ? .white : Design.primary)
        .frame(width:38,height:38).background(active ? Design.primary : Design.primary.opacity(0.1)).cornerRadius(11)
      Text(card.rawValue).font(.system(size:15,weight:.semibold)).foregroundColor(Design.text).padding(.top,8)
      TimelineView(.periodic(from:.now,by:1)) { _ in
        Text(card.status(snap,phoneActive:ble.phoneCallActive)).font(.system(size:12)).foregroundColor(active ? Design.primary : Design.sub)
          .lineLimit(1).minimumScaleFactor(0.75).monospacedDigit()
      }
    }.padding(14).frame(maxWidth:.infinity,minHeight:112,alignment:.leading)
      .background(.white).cornerRadius(16).shadow(color:.black.opacity(0.045),radius:5,y:2)
  }
}
struct Bud: View {
  let device: SavedDevice
  let side: String
  let battery: EarBattery
  var value: Int? { battery.percent }
  var body: some View {
    VStack(spacing: 4) {
      ResourceImage(device: device, part: side).frame(width: 110, height: 118).opacity(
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
  var touch = false
  @Environment(\.dismiss) private var dismiss
  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 18) {
      Text("操作指南").font(.title2.bold())
      ForEach(
        Array(
          (hasTap
            ? [
              touch ? "空闲时可设置单击、双击、三击。任意一只耳机长按 5 秒可清除绑定并重新配对。" : "空闲和听歌时双击、三击按设置执行；单击不做事。", "AI 对话：双击打断播报，三击退出。", "对讲：来电双击接听、三击拒接；呼叫和通话中双击挂断。", "电话：来电双击接听；去电和通话按通话时手势设置执行，出厂双击挂断。",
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
        Text(v.active ? (store.backgroundConnection ? "后台连接已开启，锁屏后语音转发受 iOS 调度限制。" : "后台连接已关闭，切到后台时让出语音通道。") : "耳机当前没让本机经蓝牙联网，下面的 AI 与对讲状态不更新。")
          .font(.system(size: 13)).foregroundColor(Design.sub)
        ErrorBanner(text: v.error)
        Card(flush: true) {
          VStack(spacing: 0) {
            statusRow("当前通道", ["无", "PAN", "BLE"][min(2, max(0, v.route))])
            Divider()
            statusRow("已开通", v.hello ? [v.features & 1 != 0 ? "AI" : "", v.features & 2 != 0 ? "对讲" : "", v.features & 4 != 0 ? "通话录音" : "", v.features & 8 != 0 ? "会议录音" : ""].filter { !$0.isEmpty }.joined(separator: " · ") : "正在握手")
            Divider()
            statusRow("手机网络", v.net ? "可用" : "不可用")
            Divider()
            statusRow("占用", ["空闲", "AI", "对讲", "会议录音"][min(3, Int(v.owner))])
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

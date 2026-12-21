import SwiftUI

@MainActor struct FeatureView: View {
  let app: AppModel
  let mac: String
  let feature: EarbudFeature
  @ObservedObject private var store: DeviceRepository
  @ObservedObject private var ble: BLEManager
  @ObservedObject private var voice: VoiceHub
  @State private var sending = false
  @State private var error = ""
  @State private var confirmRecording = false
  @State private var confirmOff = false
  @StateObject private var recent: RecordingStore

  init(app: AppModel, mac: String, feature: EarbudFeature) {
    self.app = app; self.mac = mac; self.feature = feature
    _store = ObservedObject(wrappedValue:app.store)
    _ble = ObservedObject(wrappedValue:app.ble)
    _voice = ObservedObject(wrappedValue:app.voice)
    _recent = StateObject(wrappedValue:RecordingStore(cloud:app.cloud,mac:mac,kind:.memo))
  }
  private var state: DeviceSnapshot { store.snapshot(mac) }
  private var known: Set<UInt8> { store.device(mac)?.knownDps ?? Set(state.values.keys) }
  private var disabled: Bool { !state.online || sending }
  private var needsPairing: Bool {
    feature == .intercom && state.online && state.flag(83) == true && state.values[69]?.number == 0
  }
  private var isJD: Bool { state.values[81]?.number == 1 }
  private func send(_ data: Data) {
    guard !disabled else { return }
    sending = true; error = ""
    Task {
      defer { sending = false }
      do { try await app.setDP(mac,data) }
      catch V3Error.device(7) {
        error = feature == .memo ? "请先结束电话、对话或对讲，并确认连接的是主耳" : "耳机正忙，请稍后再试"
      } catch { self.error = error.userMessage }
    }
  }
  var body: some View {
    Screen {
      if !state.online { Text("设备未连接，连上后可用").font(.footnote).padding(12).frame(maxWidth:.infinity).background(Design.orange.opacity(0.1)).cornerRadius(12) }
      ErrorBanner(text:error)
      if feature == .call || feature == .intercom { hero }
      switch feature {
      case .ai: chat
      case .intercom: intercom
      case .call: call
      case .memo: memo
      }
    }.navigationTitle(feature.rawValue).navigationBarTitleDisplayMode(.inline)
      .task {
        if feature == .call { await ble.link(mac)?.refreshCallState() }
        if feature == .memo {
          await ble.link(mac)?.readRecordingTime(.memo)
          await recent.refresh()
        }
      }
      .task(id:needsPairing) {
        guard needsPairing, !store.isDemo else { return }
        while !Task.isCancelled {
          do { try await Task.sleep(nanoseconds:5_000_000_000) } catch { return }
          try? await app.cloud.syncIntercomCode()
        }
      }
      .onChange(of:state.flag(92)) { value in
        // 本地录音由落盘通知刷新，PAN 录音需主动取回服务端列表。
        if feature == .memo, value == false, state.values[80]?.number == 1 {
          Task { await recent.refresh() }
        }
      }
      .alert("开启自动录音？",isPresented:$confirmRecording) {
        Button("取消",role:.cancel) {}
        Button("开启") { send(V3.dpBool(73,true)) }
      } message: { Text("开启后，接通电话时将自动录音。请先征得通话各方同意。") }
      .alert("关闭好友对讲？",isPresented:$confirmOff) {
        Button("取消",role:.cancel) {}
        Button("关闭",role:.destructive) { send(V3.dpBool(83,false)) }
      } message: { Text("关闭后将无法接听或发起对讲，对讲手势也会停用。") }
  }
  private var hero: some View {
    let active = feature.active(state)
    return Card {
      VStack(spacing:10) {
        Image(systemName:feature.icon).font(.system(size:32)).frame(width:64,height:64)
          .foregroundColor(active ? .white : Design.primary)
          .background(active ? Design.primary : Design.primary.opacity(0.1)).cornerRadius(20)
        TimelineView(.periodic(from:.now,by:1)) { _ in
          Text(feature.status(state,phoneActive:ble.phoneCallActive)).font(.title3.bold()).monospacedDigit()
        }
        if feature == .call && state.online {
          Text(state.callStatus(phoneActive:ble.phoneCallActive))
            .font(.footnote).foregroundColor(Design.sub).multilineTextAlignment(.center)
        }
      }.padding(.vertical,6).frame(maxWidth:.infinity)
    }
  }
  @ViewBuilder private var call: some View {
    if state.values[96] != nil {
      let recording = state.flag(74) == true
      Button(recording ? "停止录音" : "开始录音") { send(V3.dpEnum(74,recording ? 0 : 1)) }
        .buttonStyle(PrimaryButton()).disabled(disabled || state.values[96]?.number != 2)
    }
    SectionLabel(text:"自动录音")
    Card {
      Toggle("通话自动录音",isOn:Binding(get:{state.flag(73) == true},set:{ on in
        if on { confirmRecording = true } else { send(V3.dpBool(73,false)) }
      })).disabled(disabled)
    }
    if known.contains(82) { switchRow(82,"通话降噪") }
    entry("通话录音文件",.recordings(mac))
  }
  @ViewBuilder private var memo: some View {
    let recording = state.online && state.flag(92) == true
    Card {
      VStack(spacing:12) {
        Button { send(V3.dpBool(92,!recording)) } label: {
          ZStack {
            Circle().fill(!state.online ? Design.muted : recording ? Design.red : Design.primary)
              .shadow(color:.black.opacity(0.1),radius:recording ? 6 : 3,y:2)
            if sending { ProgressView().tint(.white) }
            else { Image(systemName:recording ? "stop.fill" : "mic.fill").font(.system(size:52)).foregroundColor(.white) }
          }.frame(width:132,height:132)
        }.disabled(disabled).accessibilityLabel(recording ? "停止录音" : "开始录音")
        Text(!state.online ? "离线" : recording ? "正在录音" : "点击开始录音").font(.headline)
        TimelineView(.periodic(from:.now,by:1)) { _ in
          Text(recording ? state.clockText(92) : "00:00").font(.title.bold()).monospacedDigit()
        }
        Text("录下身边的声音，最长 2 小时，来电时自动停止").font(.caption).foregroundColor(Design.sub)
      }.frame(maxWidth:.infinity).padding(.vertical,14)
    }
    HStack {
      SectionLabel(text:"最近录音")
      Spacer()
      NavigationLink("全部录音",value:AppRoute.memoFiles(mac))
    }
    let list = recent.items.filter { $0.kind == .memo && $0.mac == mac }.prefix(3)
    if list.isEmpty { Text(recent.busy ? "正在读取录音…" : "还没有会议录音").font(.footnote).foregroundColor(Design.sub) }
    ForEach(list) { item in
      NavigationLink { RecordingDetailView(records:recent,id:item.id) } label: {
        Card { Label(item.filename,systemImage:"waveform").lineLimit(1) }
      }.buttonStyle(.plain)
    }
  }
  @ViewBuilder private var intercom: some View {
    let on = state.flag(83) != false
    if state.online && on && known.contains(99) && !needsPairing {
      HStack {
        if state.icState == 4 {
          Button("接听") { send(V3.dpEnum(99,2)) }.buttonStyle(PrimaryButton())
        }
        if state.icState >= 3 {
          Button(state.icState == 4 ? "拒接" : "挂断") { send(V3.dpEnum(99,3)) }.buttonStyle(OutlineButton())
        } else {
          Button("呼叫") { send(V3.dpEnum(99,1)) }.buttonStyle(PrimaryButton()).disabled(![1,2].contains(state.icState))
        }
      }.disabled(disabled)
    }
    if known.contains(83) {
      Card {
        Toggle("好友对讲",isOn:Binding(get:{on},set:{ enabled in
          if enabled { send(V3.dpBool(83,true)) } else { confirmOff = true }
        })).disabled(disabled)
      }
    }
    entry("好友配对",.pairing(mac), subtitle: needsPairing ? "还没有配对，去和好友配成一对" : "更换或解除配对")
      .disabled(!on)
  }
  @ViewBuilder private var chat: some View {
    let lines = voice.snapshots[mac]?.subtitles ?? []
    HStack {
      Dot(online:state.online && state.aiPhase > 0)
      Text(feature.status(state)).font(.subheadline)
      Spacer()
      Text(isJD ? "京东 JoyInside" : "四博 Doit").foregroundColor(Design.sub).font(.footnote)
    }
    if known.contains(81) {
      Card(flush:true) {
        OptionRow(title:"对话服务器",options:["京东 JoyInside","四博 Doit"],
          selection:Binding(get:{isJD ? 0 : 1},set:{ send(V3.dpEnum(81,$0 == 0 ? 1 : 0)) }),enabled:!disabled && state.aiPhase < 2)
      }
    }
    if known.contains(102) { switchRow(102,"实时对话") }
    HStack {
      entry(isJD ? "京东角色" : "AI 设置",isJD ? .jdRoles(mac) : .aiSettings(mac))
      if !isJD { entry("对话记录",.aiHistory(mac)) }
    }
    if lines.isEmpty {
      VStack(spacing:12) {
        Image(systemName:"waveform.circle").font(.system(size:54)).foregroundColor(Design.primary)
        Text(state.values[80]?.number == 1 ? "蓝牙网络模式下，字幕由耳机提供" :
          state.values[95] == nil ? "在耳机上用手势或唤醒词开始对话" : "点下面的按钮开始对话，然后直接说话")
          .multilineTextAlignment(.center).font(.subheadline).foregroundColor(Design.sub)
      }.frame(maxWidth:.infinity,minHeight:180)
    } else {
      ScrollViewReader { proxy in
        ScrollView {
          LazyVStack {
            ForEach(lines) { line in
              Text(line.text).textSelection(.enabled).padding(12)
                .background(line.user ? Design.primary.opacity(0.12) : Color.white).cornerRadius(14)
                .frame(maxWidth:.infinity,alignment:line.user ? .trailing : .leading).id(line.id)
            }
          }
        }.frame(height:260).onChange(of:lines.last?.id) { id in if let id { proxy.scrollTo(id,anchor:.bottom) } }
          .onAppear { if let id = lines.last?.id { proxy.scrollTo(id,anchor:.bottom) } }
      }
    }
    if state.values[95] != nil {
      let phase = state.aiPhase
      HStack(spacing:22) {
        Button { send(V3.dpEnum(94,phase == 4 ? 2 : 1)) } label: {
          Image(systemName:phase == 4 ? "hand.raised.fill" : "mic.fill").font(.title)
            .frame(width:74,height:74).background(Design.primary).foregroundColor(.white).clipShape(Circle())
        }.disabled(phase != 1 && phase != 4).accessibilityLabel(phase == 4 ? "打断" : "开始对话")
        if phase >= 2 {
          Button { send(V3.dpEnum(94,3)) } label: {
            Image(systemName:"phone.down.fill").frame(width:52,height:52).background(Design.red).foregroundColor(.white).clipShape(Circle())
          }.accessibilityLabel("结束对话")
        }
      }.frame(maxWidth:.infinity).disabled(disabled)
      Text([0:"暂时不能对话，请确认耳机已联网",1:"开始对话",2:"正在连接…",3:"我在听",4:"打断"] [phase] ?? "")
        .font(.footnote).foregroundColor(Design.sub).frame(maxWidth:.infinity)
    }
    ErrorBanner(text:voice.snapshots[mac]?.error ?? "")
  }
  private func switchRow(_ id: UInt8,_ title: String) -> some View {
    Card { Toggle(title,isOn:Binding(get:{state.flag(id) == true},set:{send(V3.dpBool(id,$0))})).disabled(disabled) }
  }
  private func entry(_ title: String,_ route: AppRoute, subtitle: String? = nil) -> some View {
    NavigationLink(value:route) {
      Card(flush:true) { Row(title:title, subtitle:subtitle) { Image(systemName:"chevron.right").foregroundColor(Design.muted) } }
    }.buttonStyle(.plain)
  }
}

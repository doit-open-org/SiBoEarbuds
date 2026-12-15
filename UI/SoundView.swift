import SwiftUI

@MainActor struct SoundView: View {
  let app: AppModel
  let mac: String
  @ObservedObject private var store: DeviceRepository
  @State private var draft = EarbudEQ()
  @State private var custom = EarbudEQ()
  @State private var saving = false
  @State private var error = ""
  private var state: DeviceSnapshot { store.snapshot(mac) }
  private var key: String { "eq-custom-" + mac }
  init(app: AppModel, mac: String) {
    self.app = app; self.mac = mac
    _store = ObservedObject(wrappedValue:app.store)
  }
  var body: some View {
    Screen {
      ErrorBanner(text:state.online ? error : "设备未连接，连上后可用")
      if state.values[98] != nil {
        Card { Toggle("低音增强",isOn:Binding(get:{ state.flag(98) == true },set:{ save(V3.dpBool(98,$0)) })) }
      }
      if EarbudEQ(state.values[97]) != nil {
        Card { Toggle("手机 EQ",isOn:Binding(get:{draft.enabled},set:{ draft.enabled = $0; writeEQ() })) }
        if draft.enabled {
          SectionLabel(text:"预设")
          LazyVGrid(columns:[GridItem(.adaptive(minimum:74))],spacing:10) {
            ForEach(Array(1...9) + [0],id:\.self) { n in
              Button(EarbudEQ.names[n]) {
                if n == 0 { draft = custom; draft.enabled = true }
                else { draft.select(n) }
                writeEQ()
              }.font(.subheadline).frame(maxWidth:.infinity,minHeight:40)
                .foregroundColor(Int(draft.preset) == n ? .white : Design.primary)
                .background(Int(draft.preset) == n ? Design.primary : .white).clipShape(Capsule())
            }
          }
          Card {
            VStack(alignment:.leading,spacing:12) {
              HStack {
                Text(draft.name).font(.headline)
                Spacer()
                if draft.preset == 0 {
                  Button("重置") { for i in draft.gains.indices { draft.adjust(i,halfDB:0) }; writeEQ() }
                }
              }
              HStack(alignment:.center,spacing:0) {
                ForEach(0..<10,id:\.self) { i in band(i) }
              }.frame(height:205)
              Text(draft.preset == 0 ? "拖动调节各频段，范围 ±12 dB，每格 0.5 dB" : "预设曲线不能修改，选「自定义」后可拖动调节")
                .font(.caption).foregroundColor(Design.sub)
            }
          }
        } else { Text("关闭时使用耳机默认音效").font(.footnote).foregroundColor(Design.sub) }
      }
    }.disabled(!state.online || saving).navigationTitle("音效").navigationBarTitleDisplayMode(.inline)
      .onAppear {
        if !store.isDemo, let data = UserDefaults.standard.data(forKey:key), let saved = EarbudEQ(.raw(data)) { custom = saved }
        else { custom.adjust(0,halfDB:0) }
        sync()
      }.onChange(of:state.values[97]) { _ in if !saving { sync() } }
  }
  private func band(_ index: Int) -> some View {
    let gain = draft.gains[index]
    return VStack(spacing:8) {
      Text(String(format:"%g",Double(gain)/2)).monospacedDigit()
      GeometryReader { g in
        let height = max(1,g.size.height - 18)
        let at = 9 + height * CGFloat(24 - gain)/48
        ZStack {
          Capsule().fill(Design.fill).frame(width:5)
          Capsule().fill(Design.primary).frame(width:5,height:height + 9 - at).position(x:g.size.width/2,y:(at+height+9)/2)
          Circle().fill(draft.preset == 0 ? Design.primary : Design.muted).frame(width:17,height:17).position(x:g.size.width/2,y:at)
        }.contentShape(Rectangle()).gesture(DragGesture(minimumDistance:2).onChanged { value in
          draft.adjust(index,halfDB:Int((24 - (value.location.y - 9)*48/height).rounded()))
        }.onEnded { _ in writeEQ() }).allowsHitTesting(draft.preset == 0)
      }
      Text(EarbudEQ.bands[index])
    }.font(.system(size:10,weight:.medium)).lineLimit(1).minimumScaleFactor(0.65)
      .accessibilityElement(children:.ignore).accessibilityLabel(EarbudEQ.bands[index] + " Hz")
      .accessibilityValue(String(format:"%g dB",Double(gain)/2))
      .accessibilityAdjustableAction { direction in
        guard draft.preset == 0 else { return }
        draft.adjust(index,halfDB:gain + (direction == .increment ? 1 : -1)); writeEQ()
      }
  }
  private func sync() {
    guard let device = EarbudEQ(state.values[97]) else { return }
    draft = device
    if device.preset == 0 {
      custom = device
      if !store.isDemo { UserDefaults.standard.set(device.encoded,forKey:key) }
    }
  }
  private func writeEQ() { save(V3.dp(97,0,draft.encoded)) }
  private func save(_ payload: Data) {
    guard !saving else { return }
    saving = true; error = ""
    Task {
      defer { saving = false; sync() }
      do { try await app.setDP(mac,payload) } catch { self.error = error.userMessage }
    }
  }
}

@MainActor struct GestureSettingsView: View {
  let app: AppModel
  let mac: String
  @ObservedObject private var store: DeviceRepository
  @State private var error = ""
  @State private var saving = false
  init(app: AppModel, mac: String) { self.app = app; self.mac = mac; _store = ObservedObject(wrappedValue:app.store) }
  private var state: DeviceSnapshot { store.snapshot(mac) }
  private var touch: Bool { store.device(mac)?.pid == "EARP03" }
  var body: some View {
    Screen {
      ErrorBanner(text:state.online ? error : "设备未连接，连上后可用")
      group(touch ? "触摸手势" : "敲击手势",ids:touch ? [76,77,78] : [77,78])
      group("通话时手势",ids:[84,85,86])
    }.navigationTitle("手势设置").navigationBarTitleDisplayMode(.inline)
  }
  @ViewBuilder private func group(_ title: String,ids:[UInt8]) -> some View {
    let available = ids.filter { state.values[$0] != nil }
    if !available.isEmpty {
      SectionLabel(text:title)
      Card(flush:true) {
        VStack(spacing:0) {
          ForEach(available,id:\.self) { id in
            if id != available.first { Divider() }
            option(id)
          }
        }
      }
    }
  }
  private func option(_ id: UInt8) -> some View {
    let call = id >= 84
    let names = call ? ["无","开启 / 关闭降噪","开始 / 停止录音","挂断电话","音量 +","音量 -"] :
      ["无","播放 / 暂停","上一曲","下一曲","音量 +","音量 -","AI 对话","对讲","手机语音助手","来电接听","会议录音"]
    let ids = names.indices.filter { value in
      if call { return value != 1 || state.values[82] != nil }
      return value != 9 && (value != 7 || state.flag(83) != false) && (value != 10 || store.device(mac)?.knownDps?.contains(92) == true)
    }
    return OptionRow(title:["单击","双击","三击"][Int(id)-(call ? 84 : 76)],options:ids.map { names[$0] },
      selection:Binding(get:{ ids.firstIndex(of:state.values[id]?.number ?? 0) ?? 0 },set:{ index in
        saving = true; error = ""
        Task {
          defer { saving = false }
          do { try await app.setDP(mac,V3.dpEnum(id,UInt8(ids[index]))) } catch { self.error = error.userMessage }
        }
      }),enabled:state.online && !saving)
  }
}

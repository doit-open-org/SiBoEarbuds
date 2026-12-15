import SwiftUI

@MainActor struct SettingsPanelHost: View {
  let app: AppModel
  let mac: String
  @State private var bundle: PanelBundle?
  @State private var loading = true

  var body: some View {
    Group {
      if loading { ProgressView() }
      else if let bundle {
        SettingsPanel(app:app,mac:mac,bundle:bundle,pageName:"settings",store:app.store,params:[:]) {
          self.bundle = nil
        }
      } else { DeviceSettingsView(app:app,mac:mac) }
    }.task(id:mac) {
      defer { loading = false }
      guard let device = app.store.device(mac) else { return }
      let panel: PanelBundle?
      if app.store.isDemo {
        guard let json = ProcessInfo.processInfo.environment["UI_TEST_SETTINGS_PANEL"] else { return }
        panel = PanelBundle(Data(json.utf8),pid:device.pid,firmware:device.firmware)
      } else {
        panel = await PanelRepository.load(device)
      }
      guard !Task.isCancelled, panel?.pages["settings"]?["root"] is PanelObject else { return }
      bundle = panel
    }
  }
}

// 只解析声明式节点和受支持的动作，不运行服务器下发的脚本。
@MainActor private struct SettingsPanel: View {
  let app: AppModel
  let mac: String
  let bundle: PanelBundle
  let pageName: String
  @ObservedObject var store: DeviceRepository
  let params: PanelObject
  let fallback: () -> Void
  @EnvironmentObject var nav: NavigationModel
  @Environment(\.dismiss) var dismiss
  @State private var local: PanelObject = [:]
  @State private var message = ""
  @State private var sending = false
  @State private var subPage = ""
  @State private var subParams: PanelObject = [:]
  @State private var question: PanelObject = [:]
  @State private var continuation: (() -> Void)?
  private var page: PanelObject { bundle.pages[pageName] ?? [:] }
  private var context: PanelContext {
    let d = store.device(mac) ?? SavedDevice(mac:mac,pid:"")
    let defaults = page["local"] as? PanelObject ?? [:]
    var c = PanelContext(bundle,device:d,state:store.snapshot(mac),page:page,local:defaults.merging(local) { _,new in new })
    c.scope["params"] = params
    return c
  }
  var body: some View {
    Screen {
      ErrorBanner(text:message)
      if let root = page["root"] as? PanelObject { node(root,context,0) }
      Button("使用原生设置",action:fallback).font(.footnote)
    }.navigationTitle(context.resolve(page["title"]) as? String ?? "设置").navigationBarTitleDisplayMode(.inline)
      .navigationDestination(isPresented:Binding(get:{ !subPage.isEmpty },set:{ if !$0 { subPage = "" } })) {
        SettingsPanel(app:app,mac:mac,bundle:bundle,pageName:subPage,store:store,params:subParams,fallback:fallback)
      }
      .alert(question["title"] as? String ?? "确认操作",isPresented:Binding(get:{ !question.isEmpty },set:{ if !$0 { question = [:] } })) {
        Button("取消",role:.cancel) { continuation = nil }
        Button(question["ok"] as? String ?? "确认") {
          let run = continuation; continuation = nil; run?()
        }
      } message: { Text(question["content"] as? String ?? "") }
  }

  private func node(_ n:PanelObject,_ c:PanelContext,_ level:Int) -> AnyView {
    guard level < 18, c.consume(), let type = n["type"] as? String else { return AnyView(Color.clear.frame(height:0).onAppear(perform:fallback)) }
    if let source = n["for"] {
      let items = Array((c.resolve(source) as? [Any] ?? []).prefix(128))
      var row = n
      row.removeValue(forKey:"for")
      let key = n["item"] as? String ?? "item"
      return AnyView(ForEach(items.indices,id:\.self) { index -> AnyView in
        var nested = c
        nested.scope[key] = items[index]
        nested.scope["index"] = index
        return node(row,nested,level+1)
      })
    }
    if let test = n["if"], !PanelContext.truth(c.resolve(test)) { return AnyView(EmptyView()) }
    let props = c.resolve(n["props"]) as? PanelObject ?? [:]
    let disabled = PanelContext.truth(props["disabled"])
    let handlers = n["on"] as? [String:[PanelObject]] ?? [:]
    func fire(_ event:String,_ value:Any = NSNull()) {
      var ctx = c; ctx.scope["event"] = ["value":value]
      run(handlers[event] ?? [],ctx)
    }
    let children = n["children"] as? [PanelObject] ?? []
    let content = ForEach(children.indices,id:\.self) { index in node(children[index],c,level+1) }
    let label = props["text"] as? String ?? props["label"] as? String ?? ""
    let view: AnyView
    switch type {
    case "spacer": return AnyView(Spacer(minLength:0))
    case "divider": return AnyView(Divider())
    case "text": view = AnyView(Text(label).font(.subheadline).foregroundColor(Design.text))
    case "row": view = AnyView(HStack(spacing:10) { content })
    case "column","view": view = AnyView(VStack(alignment:.leading,spacing:12) { content }.frame(maxWidth:.infinity,alignment:.leading))
    case "image":
      guard let text = props["src"] as? String, let url = URL(string:text), url.scheme == "https" else { return AnyView(EmptyView()) }
      view = AnyView(AsyncImage(url:url) { $0.resizable().scaledToFit() } placeholder: { Color.clear }.frame(width:36,height:36))
    case "button":
      return AnyView(Button { fire("tap") } label: {
        if children.isEmpty { Text(label) } else { content }
      }.buttonStyle(PrimaryButton()).disabled(disabled || sending))
    case "switch":
      return AnyView(Toggle(label,isOn:Binding(get:{ PanelContext.truth(props["value"]) },set:{ fire("change",$0) }))
        .disabled(disabled || sending || !c.snapshot.online))
    case "select":
      let options = props["options"] as? [PanelObject] ?? []
      return AnyView(Menu {
        ForEach(options.indices,id:\.self) { index in
          let option = options[index]
          Button(PanelContext.string(option["label"])) { fire("change",option["value"] ?? index) }
        }
      } label: {
        if children.isEmpty { Text(label) } else { content }
      }.disabled(disabled || sending))
    case "use":
      guard let key = props["component"] as? String, let components = bundle.raw["components"] as? [String:PanelObject],
        !c.componentPath.contains(key), let component = components[key], let root = component["root"] as? PanelObject
      else { return AnyView(Color.clear.frame(height:0).onAppear(perform:fallback)) }
      var nested = c
      nested.componentPath.insert(key)
      nested.scope["props"] = (component["props"] as? PanelObject ?? [:]).merging(props) { _,v in v }
      nested.scope["slots"] = n["slots"] ?? ["default":children]
      nested.scope["events"] = handlers
      nested.computed.merge(component["computed"] as? PanelObject ?? [:]) { _,v in v }
      return node(root,nested,level+1)
    case "slot":
      let slots = c.scope["slots"] as? [String:[PanelObject]] ?? [:]
      let items = slots[props["name"] as? String ?? "default"] ?? children
      return AnyView(ForEach(items.indices,id:\.self) { i in node(items[i],c,level+1) })
    case "sheet":
      return AnyView(Color.clear.frame(height:0).sheet(isPresented:Binding(get:{ PanelContext.truth(props["open"]) },set:{ if !$0 { fire("close") } })) {
        ScrollView { VStack { content }.padding() }.presentationDragIndicator(.visible)
      })
    default: return AnyView(Color.clear.frame(height:0).onAppear(perform:fallback))
    }
    let card = (n["class"] as? String)?.hasPrefix("card") == true
    let styled = view.padding(card ? 14 : 0).background(card ? Color.white : .clear).cornerRadius(card ? 16 : 0)
    if handlers["tap"] != nil { return AnyView(styled.contentShape(Rectangle()).onTapGesture { if !disabled { fire("tap") } }) }
    return AnyView(styled)
  }

  private func run(_ actions:[PanelObject],_ context:PanelContext,depth:Int = 0) {
    guard depth < 32, let action = actions.first, context.consume() else { return }
    var c = context
    let rest = Array(actions.dropFirst())
    func next() { run(rest,c,depth:depth+1) }
    if let cond = action["if"], !PanelContext.truth(c.resolve(cond)) { next(); return }
    let a = c.resolve(action["args"]) as? PanelObject ?? [:]
    switch action["do"] as? String {
    case "stop": return
    case "toast": message = a["text"] as? String ?? ""
    case "confirm":
      question = a
      if let name = action["as"] as? String { c.scope[name] = true }
      continuation = next; return
    case "if":
      let branch = action[PanelContext.truth(a["cond"]) ? "then" : "else"] as? [PanelObject] ?? []
      run(branch + rest,c,depth:depth+1); return
    case "emit":
      if let event = a["event"] as? String, let events = c.scope["events"] as? [String:[PanelObject]] {
        run(events[event] ?? [],c,depth:depth+1)
      }
    case "set":
      if let path = a["path"] as? String, path.hasPrefix("local.") {
        local[String(path.dropFirst(6))] = a["value"]
        c.scope["local"] = local
      }
    case "device.connect": app.ble.connectBound(mac)
    case "back": dismiss()
    case "navigate":
      if let name = a["page"] as? String, bundle.pages[name]?["root"] != nil {
        subParams = a["params"] as? PanelObject ?? [:]; subPage = name
      } else if let host = a["host"] as? String {
        let routes:[String:AppRoute] = ["ota":.deviceFirmware(mac),"ai-settings":.aiSettings(mac),"ai-history":.aiHistory(mac),
          "pairing":.pairing(mac),"voice":.voice(mac),"recordings":.recordings(mac),"jd-roles":.jdRoles(mac)]
        if host == "device-settings" { fallback() }
        else if let route = routes[host] { nav.devicePath.append(route) }
      }
    case "dp.get","dp.set":
      guard !sending else { return }
      sending = true
      Task {
        defer { sending = false }
        do {
          guard let d = store.device(mac), store.snapshot(mac).online else { throw V3Error.disconnected }
          if action["do"] as? String == "dp.set" {
            var values = a["values"] as? PanelObject ?? [:]
            if let key = a["dp"] as? String, let value = a["value"] { values[key] = value }
            let bytes = try bundle.write(values,known:d.knownDps ?? [])
            try await app.setDP(mac,bytes)
          } else { try await app.ble.link(mac)?.refresh() }
          next()
        } catch { message = error.userMessage }
      }
      return
    default: fallback(); return
    }
    next()
  }
}

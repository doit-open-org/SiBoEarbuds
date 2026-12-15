import SwiftUI

@MainActor struct AiSettingsView: View {
  @StateObject private var ai: AiService
  @State private var error = ""
  @State private var roleOpen = false
  @State private var choice = ""
  @State private var search = ""
  @State private var confirmLeave = false
  @Environment(\.dismiss) private var dismiss
  init(app: AppModel, mac: String) {
    _ai = StateObject(wrappedValue: AiService(mac: mac, store: app.store, ble: app.ble))
  }
  var body: some View {
    Screen {
      HStack(spacing: 16) {
        OriginalIcon(name: "ai", size: 40).frame(width: 76, height: 76)
          .background(.white.opacity(0.85)).cornerRadius(23)
        VStack(alignment: .leading, spacing: 6) {
          Text("你的专属 AI").font(.system(size: 24, weight: .bold))
          Text(ai.store.device(ai.mac)?.displayName ?? "智能耳机").font(.system(size: 14, weight: .medium))
          Text(ai.state == "ready" ? "云端设置 · 随时调整" : "让每一次对话，更懂你").font(.system(size: 12)).foregroundColor(Design.sub)
        }
        Spacer(minLength: 0)
      }.padding(20).frame(maxWidth: .infinity).background(
        LinearGradient(colors: [Color(hex: 0xE8EAFF), Color(hex: 0xF2F0FF)], startPoint: .topLeading, endPoint: .bottomTrailing)
      ).cornerRadius(20).padding(.top, 8)
      if ai.state == "loading" || ai.state == "idle" {
        Card { ProgressView("正在检查 AI 服务").frame(maxWidth: .infinity).padding(30) }
      } else if ai.state == "unregistered" {
        Card {
          VStack(alignment: .leading, spacing: 18) {
            OriginalIcon(name: "bolt", size: 32)
            Text("先让耳机与 AI 见个面").font(.system(size: 20, weight: .semibold))
            Text("这副耳机还没有完成首次联网。完成后，就能选择模型、调整角色和查看对话。").font(.system(size: 13)).foregroundColor(Design.sub)
            Text("1. 将耳机连接手机，通过 BLE 通道或蓝牙网络共享联网。\n\n2. 唤醒 AI，让耳机完成首次联网。\n\n3. 回到这里，重新检查 AI 服务。").font(.system(size: 13)).foregroundColor(Design.sub)
            Button("已联网，重新检查") { Task { await ai.load() } }.buttonStyle(PrimaryButton())
          }
        }
      } else if ai.state == "error" {
        Card {
          VStack(spacing: 16) {
            Text("暂时无法读取设置").font(.headline)
            Text(ai.error).font(.system(size: 13)).foregroundColor(Design.sub)
            Button("重新检查") { Task { await ai.load() } }.buttonStyle(OutlineButton())
          }.frame(maxWidth: .infinity).padding(.vertical, 20)
        }
      } else {
        HStack {
          SectionLabel(text: "声音与思考")
          Spacer()
          Button(ai.dirty ? "请先保存修改" : "刷新") { Task { await ai.load() } }
            .font(.system(size: 12)).disabled(ai.dirty || ai.saving)
        }
        Card(flush: true) {
          VStack(spacing: 0) {
            choiceRow("大模型", field: "llm_model", subtitle: "选择对话时使用的模型", icon: "ai")
            Divider()
            choiceRow("音色", field: "voice_id", subtitle: "选择喜欢的声音", icon: "rec")
          }
        }
        SectionLabel(text: "角色设置")
        Card {
          VStack(alignment: .leading, spacing: 14) {
            Button { withAnimation { roleOpen.toggle() } } label: {
              HStack(spacing: 12) {
                Text(String((ai.draft["assistant_name"].flatMap { $0.isEmpty ? nil : $0 } ?? "智").prefix(1)))
                  .font(.system(size: 21, weight: .semibold)).foregroundColor(Design.primary)
                  .frame(width: 48, height: 48).background(Design.primary.opacity(0.1)).cornerRadius(15)
                VStack(alignment: .leading, spacing: 4) {
                  Text(ai.draft["character_name"].flatMap { $0.isEmpty ? nil : $0 } ?? "AI 助手").font(.system(size: 16, weight: .semibold)).foregroundColor(Design.text)
                  Text(ai.draft["assistant_name"].flatMap { $0.isEmpty ? nil : $0 } ?? "给助手起个称呼").font(.system(size: 12)).foregroundColor(Design.sub)
                }
                Spacer()
                Text(roleOpen ? "收起" : "编辑").font(.system(size: 12)).foregroundColor(Design.primary)
              }
            }.buttonStyle(.plain)
            if roleOpen {
              field("角色名称", "character_name")
              field("助手称呼", "assistant_name")
              HStack { Text("角色描述"); Spacer(); Text("\(ai.draft["character_description"]?.count ?? 0) / 4000").foregroundColor(Design.muted) }.font(.system(size: 12))
              TextEditor(text: binding("character_description")).frame(minHeight: 130).padding(8).background(Design.bg).cornerRadius(12)
              Text("告诉助手它是谁，以及你喜欢的对话方式。").font(.system(size: 11)).foregroundColor(Design.sub)
              Text("开场白（选填）").font(.system(size: 12))
              TextEditor(text: binding("opening_message")).frame(minHeight: 85).padding(8).background(Design.bg).cornerRadius(12)
            } else {
              Text(ai.draft["character_description"].flatMap { $0.isEmpty ? nil : $0 } ?? "为助手设定性格、说话方式和擅长的事。")
                .font(.system(size: 13)).foregroundColor(Design.sub).lineLimit(3)
            }
          }.disabled(ai.saving)
        }
        NavigationLink(value: AppRoute.aiHistory(ai.mac)) {
          Card(flush: true) {
            Row(title: "对话记录", subtitle: "回顾与这副耳机的 AI 对话", icon: "talk") {
              OriginalIcon(name: "chevron", size: 14)
            }
          }
        }.buttonStyle(.plain).disabled(ai.dirty || ai.saving)
        ErrorBanner(text: error)
        Text("设置保存到云端，无需保持蓝牙连接。保存后可重新开始一次 AI 对话，体验新的设置。").font(.system(size: 12)).foregroundColor(Design.sub)
      }
    }.navigationTitle("AI 设置").navigationBarTitleDisplayMode(.inline).task { if ai.state == "idle" { await ai.load() } }
      .navigationBarBackButtonHidden(ai.dirty || ai.saving)
      .toolbar {
        if ai.dirty || ai.saving {
          ToolbarItem(placement: .navigationBarLeading) {
            Button { confirmLeave = true } label: { Label("返回", systemImage: "chevron.left") }
              .disabled(ai.saving)
          }
        }
      }
      .alert("放弃未保存的修改？", isPresented: $confirmLeave) {
        Button("继续编辑", role: .cancel) {}
        Button("放弃修改", role: .destructive) { dismiss() }
      } message: { Text("离开后，尚未保存的设置会丢失。") }
      .safeAreaInset(edge: .bottom) {
        if ai.state == "ready" {
          VStack(spacing: 8) {
            Text(ai.saving ? "正在保存并核对云端设置…" : ai.dirty ? "有修改尚未保存" : "当前设置已同步").font(.system(size: 11)).foregroundColor(Design.sub)
            Button(ai.saving ? "正在保存" : "保存设置") {
              Task { do { try await ai.save(); error = "" } catch { self.error = error.userMessage } }
            }.buttonStyle(PrimaryButton()).disabled(ai.saving || !ai.dirty)
          }.padding(.horizontal, 18).padding(.vertical, 10).background(.white)
        }
      }
      .sheet(isPresented: Binding(get: { !choice.isEmpty }, set: { if !$0 { choice = "" } })) {
        NavigationStack {
          let options = choice == "llm_model" ? ai.models : ai.voices
          let shown = options.filter { search.isEmpty || ($0.title + " " + $0.subtitle).localizedCaseInsensitiveContains(search) }
          List {
            ForEach(shown) { row in
              Button { ai.draft[choice] = row.id; choice = "" } label: {
                HStack {
                  VStack(alignment: .leading, spacing: 5) {
                    Text(row.title).foregroundColor(Design.text)
                    if !row.subtitle.isEmpty { Text(row.subtitle).font(.caption).foregroundColor(Design.sub) }
                  }
                  Spacer()
                  Image(systemName: ai.draft[choice] == row.id ? "checkmark.circle.fill" : "circle").foregroundColor(Design.primary)
                }.padding(.vertical, 8)
              }
            }
            if shown.isEmpty { Text(search.isEmpty ? "暂时没有可选项" : "没有匹配的选项").foregroundColor(Design.sub) }
          }.searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: choice == "llm_model" ? "搜索模型" : "搜索音色或语言")
            .navigationTitle(choice == "llm_model" ? "大模型" : "音色").navigationBarTitleDisplayMode(.inline)
        }.safeAreaInset(edge: .bottom) {
          HStack(spacing: 16) {
            Text("选择后，点击页面底部「保存设置」应用。").font(.system(size: 11)).foregroundColor(Design.sub)
            Spacer(minLength: 0)
            Button("关闭") { choice = "" }.font(.system(size: 14, weight: .medium)).foregroundColor(Design.primary)
              .accessibilityIdentifier("ai-choice-close")
          }.padding(16).background(.regularMaterial)
        }.presentationDetents([.medium, .large])
      }
  }
  func binding(_ key: String) -> Binding<String> {
    Binding(get: { ai.draft[key] ?? "" }, set: { ai.draft[key] = String($0.prefix(key == "character_description" ? 4000 : key == "opening_message" ? 2000 : 60)) })
  }
  func field(_ title: String, _ key: String) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(title).font(.system(size: 12))
      TextField(title, text: binding(key)).padding(12).background(Design.bg).cornerRadius(10)
    }
  }
  func choiceRow(_ title: String, field: String, subtitle: String, icon: String) -> some View {
    Button { choice = field; search = "" } label: {
      Row(title: title, subtitle: subtitle, icon: icon) {
        let id = ai.draft[field] ?? ""
        let options = field == "llm_model" ? ai.models : ai.voices
        Text(options.first { $0.id == id }?.title ?? id).font(.system(size: 13)).foregroundColor(Design.sub).lineLimit(1)
        OriginalIcon(name: "chevron", size: 14)
      }
    }.buttonStyle(.plain).accessibilityIdentifier(title).disabled(ai.saving)
  }
}
@MainActor struct AiHistoryView: View {
  @StateObject private var ai: AiService
  @ObservedObject private var store: DeviceRepository
  @State private var waitingForEnd = false

  init(app: AppModel, mac: String) {
    _ai = StateObject(wrappedValue: AiService(mac: mac, store: app.store, ble: app.ble))
    _store = ObservedObject(wrappedValue: app.store)
  }
  private var chatting: Bool {
    let device = store.snapshot(ai.mac)
    return device.online && device.values[81]?.number != 1 && device.aiPhase >= 2
  }
  var body: some View {
    ScrollViewReader { proxy in
      Screen {
        Header(title: "对话记录", subtitle: "这副耳机在四博 Doit 保存的对话")
        ErrorBanner(text: ai.error)
        if ai.state == "unregistered" || ai.state == "error" {
          Card {
            VStack(spacing: 12) {
              if ai.state == "unregistered" {
                Text("耳机还没有与 AI 见面").fontWeight(.semibold)
                Text("先让耳机联网，再回来查看对话。").font(.system(size: 13)).foregroundColor(Design.sub)
              } else {
                Text("暂时无法读取对话记录").fontWeight(.semibold)
              }
              Button("重新检查") { Task { await ai.loadHistory(reset: true) } }.buttonStyle(OutlineButton())
            }
          }
        } else if ai.history.isEmpty {
          Card {
            VStack(spacing: 8) {
              if ai.state != "ready" || ai.historyLoading {
                Text("正在读取对话…")
              } else {
                Text("云端暂无对话记录")
                if chatting {
                  Text("对话还在进行，结束后会自动刷新。").font(.footnote).foregroundColor(Design.sub)
                }
              }
            }.frame(maxWidth: .infinity).padding(25)
          }
        } else {
          if ai.hasMore {
            Button(ai.historyLoading ? "正在读取…" : "查看更早的对话") {
              Task { await ai.loadHistory() }
            }.buttonStyle(OutlineButton()).disabled(ai.historyLoading)
          }
          ForEach(ai.history) { row in
            VStack(alignment: .leading, spacing: 8) {
              if !row.time.isEmpty {
                Text(row.time).font(.system(size: 11)).foregroundColor(Design.muted)
              }
              if !row.ask.isEmpty {
                HStack {
                  Spacer()
                  Text(row.ask).padding(12).background(Design.primary).foregroundColor(.white)
                    .cornerRadius(14)
                }
              }
              if !row.answer.isEmpty {
                HStack {
                  Text(row.answer).padding(12).background(.white).foregroundColor(Design.text)
                    .cornerRadius(14)
                  Spacer()
                }
              }
            }.font(.system(size: 14)).textSelection(.enabled).id(row.id)
          }
        }
      }.onChange(of: ai.history.last?.id) { id in
        if let id { proxy.scrollTo(id, anchor: .bottom) }
      }
    }.navigationTitle("对话记录").navigationBarTitleDisplayMode(.inline)
      .task {
        waitingForEnd = chatting
        await ai.loadHistory(reset: true)
      }
      .onChange(of: chatting) { active in
        if active { waitingForEnd = true }
      }
      // 实时字幕与云端历史分开。若对话结束时首屏还在加载，等它完成后再判断是否刷新。
      .onChange(of: chatting || ai.historyLoading) { busy in
        guard !busy, waitingForEnd else { return }
        waitingForEnd = false
        if ai.state == "ready" && ai.history.isEmpty {
          Task { await ai.loadHistory(reset: true) }
        }
      }
      .toolbar {
        Button("刷新") { Task { await ai.loadHistory(reset: true) } }.disabled(ai.historyLoading)
      }
  }
}

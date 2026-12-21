import SwiftUI

@MainActor struct PairingView: View {
  let app: AppModel
  let mac: String
  @ObservedObject private var store: DeviceRepository
  @ObservedObject private var cloud: Cloud
  @State private var token = ""
  private struct Invitation: Identifiable {
    let token: String
    let expires: String
    var id: String { token }
  }
  @State private var invitation: Invitation?
  @State private var waiting: Invitation?
  @State private var loading = true
  @State private var loadError = ""
  @State private var error = ""
  @State private var busy = false
  @State private var progressText = ""
  @State private var status = ""
  @State private var confirm = false
  @State private var unpairTarget: String?
  @State private var pendingPeer = ""
  @State private var preview: [String: String] = [:]
  init(app: AppModel, mac: String) {
    self.app = app
    self.mac = mac
    _store = ObservedObject(wrappedValue: app.store)
    _cloud = ObservedObject(wrappedValue: app.cloud)
  }
  var body: some View {
    Screen {
      if loading {
        ProgressView("正在加载配对信息…").frame(maxWidth: .infinity)
      } else if !loadError.isEmpty {
        Card {
          HStack {
            Text(loadError).font(.subheadline)
            Spacer()
            Button("重试") { Task { await refresh() } }
          }
        }
      } else {
        pairingContent
      }
    }.refreshable { await refresh() }
      .task { await refresh() }
      .task(id: waiting?.id) { if let waiting { await waitForPeer(waiting) } }
      .navigationTitle("好友对讲").navigationBarTitleDisplayMode(.inline)
      .overlay(alignment: .bottom) { feedback }
      .task(id: status) {
        guard !status.isEmpty else { return }
        do { try await Task.sleep(nanoseconds: status.count > 20 ? 8_000_000_000 : 4_000_000_000); status = "" } catch {}
      }
      .alert("解除配对？", isPresented: Binding(get: { unpairTarget != nil }, set: { if !$0 { unpairTarget = nil } }),
        presenting: unpairTarget) { target in
        Button("取消", role: .cancel) {}
        Button("解除", role: .destructive) { unpair(target) }
      } message: { target in
        Text("解除「\(deviceName(target))」与「\(peerName(target))」的配对后，两副耳机将不能互相对讲。")
      }
  }
  private var pairingContent: some View {
    VStack(alignment: .leading, spacing: 12) {
      ErrorBanner(text: error)
      Card {
        VStack(alignment: .leading, spacing: 14) {
          Text("怎么对讲").font(.system(size: 16, weight: .semibold))
          step(1, "把两副耳机配成一对，或把绑定码发给朋友")
          step(2, "两副耳机都联网后，双击耳机呼叫对方")
          step(3, "来电单击接听、双击拒接；通话中单击挂断")
        }
      }
      Card {
        VStack(alignment: .leading, spacing: 10) {
          Text("和朋友的耳机配对").fontWeight(.semibold)
          Text("输入朋友发来的 6 位绑定码").font(.system(size: 12)).foregroundColor(Design.sub)
          HStack {
            TextField("000000", text: $token).keyboardType(.numberPad).textFieldStyle(
              .roundedBorder)
              .disabled(busy)
            Button("下一步") { lookup() }.buttonStyle(PrimaryButton()).frame(width: 100).disabled(
              token.count != 6 || busy)
          }
          if !preview.isEmpty {
            Text("邀请来自 \(preview["owner"] ?? "好友") · 有效至 \(preview["expires"] ?? "—")").font(
              .system(size: 12))
            Button("用当前耳机配对") { confirm = true }.buttonStyle(PrimaryButton()).disabled(busy)
          }
        }
      }
      SectionLabel(text: "当前耳机")
      deviceCard(mac)
      SectionLabel(text: "我的其他耳机")
      if store.devices.filter({ $0.mac != mac }).isEmpty {
        Card { Text("没有其他耳机，可以生成绑定码和朋友的耳机配对").font(.system(size: 13)).foregroundColor(Design.sub) }
      } else {
        ForEach(store.devices.filter { $0.mac != mac }) { other in
          deviceCard(other.mac)
        }
      }
    }.alert("确认配对？", isPresented: $confirm) {
      Button("取消", role: .cancel) {}
      Button("确认") { accept() }
    } message: {
      Text("原来的配对可能会解除。")
    }.onChange(of: token) { input in
      let digits = String(input.filter(\.isNumber).prefix(6))
      if token != digits { token = digits }
      preview = [:]
    }
      .sheet(item: $invitation) { item in
        ScrollView {
          VStack(alignment: .leading, spacing: 20) {
            Text("耳机绑定码").font(.system(size: 20, weight: .semibold))
            Text(item.token).font(.system(size: 40, weight: .bold, design: .monospaced))
              .foregroundColor(Design.primary).frame(maxWidth: .infinity).textSelection(.enabled)
            Text(item.expires.isEmpty ? "有效期以服务器返回结果为准，只能使用一次。" : "有效至 \(item.expires)，只能使用一次。")
              .font(.system(size: 13)).foregroundColor(Design.sub)
            HStack(spacing: 12) {
              Button("复制") { UIPasteboard.general.string = item.token }.buttonStyle(OutlineButton())
              ShareLink(item: "我的耳机绑定码：\(item.token)（\(item.expires.isEmpty ? "请在有效期内使用" : item.expires)），只能使用一次。") {
                Text("分享")
              }.buttonStyle(PrimaryButton())
            }
            Button("关闭") { invitation = nil }.font(.system(size: 14)).frame(maxWidth: .infinity)
          }.padding(24)
        }.presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
      }
      .alert(
        "确认与这副耳机配对？",
        isPresented: Binding(get: { !pendingPeer.isEmpty }, set: { if !$0 { pendingPeer = "" } })
      ) {
        Button("取消", role: .cancel) { pendingPeer = "" }
        Button("确认") {
          let peer = pendingPeer
          pendingPeer = ""
          pair(peer)
        }
      } message: {
        Text("原有配对可能会解除。")
      }
  }
  @ViewBuilder private var feedback: some View {
    if busy && !progressText.isEmpty {
      ProgressView(progressText)
        .padding(16).background(.regularMaterial).cornerRadius(12).padding()
        .allowsHitTesting(false).accessibilityIdentifier("pairing-progress")
    } else if !status.isEmpty {
      Text(status).font(.system(size: 13)).foregroundColor(.white)
        .padding(14).background(Design.text).cornerRadius(12).padding()
        .allowsHitTesting(false).accessibilityIdentifier("pairing-result")
    }
  }
  private func deviceName(_ target: String) -> String {
    store.device(target)?.displayName ?? "智能耳机"
  }
  private func peerName(_ target: String) -> String {
    guard let peer = cloud.peers[target] else { return "好友" }
    if peer.mine { return peer.localMAC.flatMap { store.device($0)?.displayName } ?? "另一副耳机" }
    return peer.name
  }
  private func deviceCard(_ target: String) -> some View {
    let peer = cloud.peers[target]
    let isCurrent = target == mac
    let pairedWithCurrent = !isCurrent && cloud.peers[mac]?.localMAC == target
    return Card {
      VStack(alignment: .leading, spacing: 10) {
        Text(deviceName(target)).fontWeight(.semibold)
        HStack(spacing: 6) {
          Text(store.snapshot(target).online ? "已连接" : "未连接").foregroundColor(Design.sub)
          if let peer {
            Text(pairedWithCurrent ? "已和当前耳机配对" : "已和\(peerName(target))配对").foregroundColor(Design.primary)
            Text(peer.online ? "对方在线" : "对方离线").foregroundColor(Design.sub)
          } else {
            Text("未配对").foregroundColor(Design.sub)
          }
        }.font(.system(size: 13))
        HStack(spacing: 12) {
          if isCurrent {
            Button("生成绑定码") { create() }.buttonStyle(OutlineButton())
          } else if !pairedWithCurrent {
            Button("和它配对") { pendingPeer = target }.buttonStyle(OutlineButton())
          }
          if peer != nil {
            Button("解除配对", role: .destructive) { unpairTarget = target }
              .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.large)
              .accessibilityIdentifier(isCurrent ? "unpair-button" : "unpair-other-button")
          }
        }.disabled(busy)
      }
    }
  }
  private func refresh() async {
    guard !busy else { return }
    defer { loading = false }
    do {
      try await cloud.refreshPairing()
      loadError = ""
    } catch {
      if !Task.isCancelled { loadError = error.userMessage }
    }
  }
  // 分享后即使关闭弹层，仍在配对页等待好友用码，直到配对成功或邀请码过期。
  private func waitForPeer(_ item: Invitation) async {
    let before = cloud.peers[mac]?.mac
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions.insert(.withFractionalSeconds)
    let expiry = formatter.date(from:item.expires) ?? ISO8601DateFormatter().date(from:item.expires)
    while !Task.isCancelled {
      do { try await Task.sleep(nanoseconds: 3_000_000_000) } catch { return }
      if let expiry, Date() >= expiry { waiting = nil; return }
      guard !busy, unpairTarget == nil else { continue }
      do { try await cloud.refreshPairing() } catch { continue }
      guard !Task.isCancelled, let peer = cloud.peers[mac], peer.mac != before else { continue }
      invitation = nil; waiting = nil; loadError = ""
      status = "已和\(peerName(mac))配对"
      return
    }
  }
  func step(_ n: Int, _ s: String) -> some View {
    HStack(alignment: .top) {
      Text("\(n)").foregroundColor(Design.primary).frame(width: 24, height: 24).background(
        Design.primary.opacity(0.1)
      ).clipShape(Circle())
      Text(s).font(.system(size: 13))
    }
  }
  func perform(progress: String = "", _ block: @escaping () async throws -> Void) {
    guard !busy else { return }
    busy = true; error = ""; status = ""
    progressText = progress
    Task {
      defer { busy = false; progressText = "" }
      do {
        try await block()
      } catch { self.error = error.userMessage }
    }
  }
  func create() {
    if store.isDemo { invitation = .init(token: "701026", expires: "演示数据 · 24 小时内有效"); return }
    perform {
      let r = try await app.cloud.authorized(
        "/api/v1/pair-tokens", method: "POST", body: ["mac": mac])
      guard let value = r["token"] as? String else { throw CloudError(message: "未收到绑定码") }
      invitation = .init(token: value, expires: r["expiresAt"] as? String ?? "")
      waiting = invitation
    }
  }
  func lookup() {
    guard token.range(of: "^[0-9]{6}$", options: .regularExpression) != nil else {
      error = "请输入 6 位数字绑定码"
      return
    }
    perform {
      let r = try await app.cloud.authorized("/api/v1/pair-tokens/\(token)")
      preview = [
        "owner": r["ownerNick"] as? String ?? "好友", "expires": r["expiresAt"] as? String ?? "",
      ]
    }
  }
  func accept() {
    perform(progress: "正在配对…") {
      status = try await cloud.changePairing(mac: mac, token: token)
      waiting = nil
      preview = [:]
      token = ""
    }
  }
  func pair(_ peer: String) {
    perform(progress: "正在配对…") {
      status = try await cloud.changePairing(mac: mac, peer: peer)
      waiting = nil
    }
  }
  func unpair(_ target: String) {
    perform(progress: "正在解除配对…") {
      status = try await cloud.changePairing(mac: target)
      if target == mac { waiting = nil }
    }
  }
}

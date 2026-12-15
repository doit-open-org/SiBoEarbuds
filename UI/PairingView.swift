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
  @State private var error = ""
  @State private var busy = false
  @State private var progressText = ""
  @State private var status = ""
  @State private var confirm = false
  @State private var confirmUnpair = false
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
      Card {
        VStack(alignment: .leading, spacing: 12) {
          Text(store.device(mac)?.displayName ?? "智能耳机").fontWeight(.semibold)
          Text(peerText).font(
            .system(size: 12)
          ).foregroundColor(Design.sub)
          HStack {
            Button("生成绑定码") { create() }.buttonStyle(OutlineButton()).disabled(busy)
            Button("解除配对") { confirmUnpair = true }.buttonStyle(OutlineButton()).disabled(cloud.peers[mac] == nil || busy).accessibilityIdentifier("unpair-button")
          }
        }
      }
      SectionLabel(text: "我的其他耳机")
      if store.devices.filter({ $0.mac != mac }).isEmpty {
        Card { Text("没有其他耳机，可以生成绑定码和朋友的耳机配对").font(.system(size: 13)).foregroundColor(Design.sub) }
      } else {
        ForEach(store.devices.filter { $0.mac != mac }) { other in
          Card(flush: true) {
            Row(title: other.displayName) {
              Button("和它配对") { pendingPeer = other.mac }.font(.system(size: 13)).foregroundColor(
                Design.primary).disabled(busy || cloud.peers[mac]?.mac == other.mac)
            }
          }
        }
      }
    }.overlay(alignment: .bottom) {
        if busy && !progressText.isEmpty {
          ProgressView(progressText)
            .padding(16).background(.regularMaterial).cornerRadius(12).padding()
            .allowsHitTesting(false).accessibilityIdentifier("pairing-progress")
        } else if !status.isEmpty {
          Text(status).font(.system(size: 13)).foregroundColor(.white)
            .padding(14).background(Design.text).cornerRadius(12).padding()
            .allowsHitTesting(false)
            .accessibilityIdentifier("pairing-result")
        }
      }
      .task(id: status) {
        guard !status.isEmpty else { return }
        do { try await Task.sleep(nanoseconds: status.count > 20 ? 8_000_000_000 : 4_000_000_000); status = "" } catch {}
      }
      .navigationTitle("好友对讲").navigationBarTitleDisplayMode(.inline)
      .task { try? await cloud.refreshPairing() }
      .alert("确认配对？", isPresented: $confirm) {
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
      .alert("解除配对？", isPresented: $confirmUnpair) {
        Button("取消", role: .cancel) {}
        Button("解除", role: .destructive) { unpair() }
      } message: {
        Text("解除后两副耳机不能继续互相对讲。")
      }.alert(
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
  var peerText: String {
    guard let peer = cloud.peers[mac] else { return "未配对" }
    let name = peer.mine ? store.device(peer.mac)?.displayName ?? "我的耳机" : peer.name + "的耳机"
    return "已与「\(name)」配对 · \(peer.online ? "在线" : "离线")"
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
      preview = [:]
      token = ""
    }
  }
  func pair(_ peer: String) {
    perform(progress: "正在配对…") {
      status = try await cloud.changePairing(mac: mac, peer: peer)
    }
  }
  func unpair() {
    perform(progress: "正在解除配对…") {
      status = try await cloud.changePairing(mac: mac)
    }
  }
}

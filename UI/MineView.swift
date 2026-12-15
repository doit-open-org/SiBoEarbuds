import SwiftUI
import UIKit

@MainActor struct MineView: View {
  let app: AppModel
  @ObservedObject private var store: DeviceRepository
  @ObservedObject private var cloud: Cloud
  init(app: AppModel) { self.app = app; _store = ObservedObject(wrappedValue: app.store); _cloud = ObservedObject(wrappedValue: app.cloud) }
  var body: some View {
    Screen {
      Header(title: "我的")
      NavigationLink(value: AppRoute.profile) {
        Card {
          HStack(spacing: 14) {
            Image(systemName: "person.fill").font(.system(size: 24)).foregroundColor(Design.primary)
              .frame(width: 54, height: 54).background(Design.primary.opacity(0.1)).clipShape(Circle())
            VStack(alignment: .leading, spacing: 6) {
              Text(cloud.displayName).font(.system(size: 17, weight: .semibold)).foregroundColor(Design.text)
              Text("个人信息").font(.system(size: 12)).foregroundColor(Design.sub)
            }
            Spacer()
            Image(systemName: "chevron.right").foregroundColor(Design.muted)
          }
        }
      }.buttonStyle(.plain)
      ErrorBanner(text: cloud.error)
      Card(flush: true) {
        NavigationLink(value: AppRoute.recordings(nil)) {
          Row(title: "通话录音", subtitle: "本地录音与云端录音") { Image(systemName: "chevron.right").foregroundColor(Design.muted) }
        }.buttonStyle(.plain)
      }
      NavigationLink(value: AppRoute.about) {
        Card(flush: true) { Row(title: "关于") { Image(systemName: "chevron.right").foregroundColor(Design.muted) } }
      }.buttonStyle(.plain)
      NavigationLink(value: AppRoute.firmware(nil)) {
        Card(flush: true) { Row(title: "杰理 OTA", subtitle: "本地固件与局域网传输") { Image(systemName: "chevron.right").foregroundColor(Design.muted) } }
      }.buttonStyle(.plain)
    }.toolbar(.hidden, for: .navigationBar)
  }
}

@MainActor struct LoginView: View {
  @ObservedObject var cloud: Cloud
  var allowOffline: (() -> Void)? = nil
  var onSignedIn: (() -> Void)? = nil
  @State private var accountMode = false
  @State private var account = ""
  @State private var password = ""
  @State private var busy = false
  @State private var error = ""
  var body: some View {
    Screen {
      VStack(spacing: 16) {
        Image(systemName: "person.crop.circle.fill").font(.system(size: 64)).foregroundColor(Design.primary).padding(.top, 50)
        Text("SiBoEarbuds").font(.system(size: 24, weight: .bold))
        Text("登录后管理耳机、对讲配对和通话录音").font(.system(size: 13)).foregroundColor(Design.sub)
        if !cloud.accountDeletionMessage.isEmpty {
          Text(cloud.accountDeletionMessage).font(.system(size: 14)).foregroundColor(Design.sub)
            .accessibilityIdentifier("account-deletion-result")
        }
        ErrorBanner(text: error)
        if accountMode {
          TextField("账号", text: $account).textContentType(.username).textInputAutocapitalization(.never).autocorrectionDisabled().textFieldStyle(.roundedBorder)
          SecureField("密码", text: $password).textContentType(.password).textFieldStyle(.roundedBorder)
          Button(busy ? "正在登录…" : "登录") { perform { try await cloud.accountLogin(account: account, password: password) } }
            .buttonStyle(PrimaryButton()).disabled(busy || account.isEmpty || password.isEmpty)
          Button("返回") { accountMode = false; error = "" }.buttonStyle(OutlineButton()).disabled(busy)
        } else {
          Button(busy ? "正在创建…" : "直接使用") { perform { try await cloud.directUse() } }.buttonStyle(PrimaryButton()).disabled(busy)
          Button("账号密码登录") { accountMode = true }.buttonStyle(OutlineButton()).disabled(busy)
        }
        Text("已有账号？使用账号密码登录即可同步。还没设置过密码的账号，请先在原手机的个人信息中设置密码。")
          .font(.system(size: 12)).foregroundColor(Design.sub)
        if let allowOffline = allowOffline { Button("离线使用") { allowOffline() }.font(.system(size: 14)).disabled(busy) }
      }.padding(.horizontal, 12)
    }
  }
  private func perform(_ work: @escaping () async throws -> Void) {
    busy = true; error = ""
    Task { defer { busy = false }; do { try await work(); onSignedIn?() } catch { self.error = error.userMessage } }
  }
}

@MainActor struct ProfileView: View {
  let app: AppModel
  @ObservedObject var cloud: Cloud
  init(app: AppModel) { self.app = app; _cloud = ObservedObject(wrappedValue: app.cloud) }
  @State private var sheet = ""
  @State private var value = ""
  @State private var oldPassword = ""
  @State private var password = ""
  @State private var repeatedPassword = ""
  @State private var busy = false
  @State private var error = ""
  @State private var logout = false
  @State private var returnToDeletion = false
  var body: some View {
    Screen {
      VStack(spacing: 12) {
        Image(systemName: "person.crop.circle.fill").font(.system(size: 64)).foregroundColor(Design.primary)
        Text(cloud.displayName).font(.system(size: 20, weight: .semibold))
        if !cloud.loggedIn { Text("离线").foregroundColor(Design.sub) }
      }.frame(maxWidth: .infinity).padding(.vertical, 24)
      ErrorBanner(text: error)
      SectionLabel(text: "账号")
      Card(flush: true) {
        VStack(spacing: 0) {
          Row(title: "账号", subtitle: cloud.user?.account.isEmpty == false ? cloud.user?.account : "未登录") {
            Button("复制") { UIPasteboard.general.string = cloud.user?.account ?? "" }.disabled(cloud.user?.account.isEmpty != false)
          }
          if cloud.loggedIn, cloud.user?.accountChanged != true {
            Divider(); action("修改账号", subtitle: "只能修改一次") { value = ""; sheet = "account" }
          }
          Divider(); action(cloud.user?.hasPassword == true ? "修改密码" : "设置密码", subtitle: cloud.user?.hasPassword == true ? nil : "未设置") {
            oldPassword = ""; password = ""; repeatedPassword = ""; sheet = "password"
          }.disabled(!cloud.loggedIn)
          Divider(); action("登录其他账号") { sheet = "login" }
          Divider(); action("退出登录") { logout = true }
        }
      }
      if cloud.user?.hasPassword != true { Text("设置密码后，才能在其他手机或小程序上登录同一账号。").font(.system(size: 12)).foregroundColor(Design.sub) }
      Card(flush: true) {
        Button { error = ""; sheet = "delete" } label: {
          HStack {
            Text("注销账号").foregroundColor(Design.red)
            Spacer()
            Image(systemName: "chevron.right").foregroundColor(Design.muted)
          }.padding(.vertical, 16).contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(!cloud.loggedIn).accessibilityIdentifier("account-delete-open")
      }
    }.navigationTitle("个人信息").navigationBarTitleDisplayMode(.inline)
      .task { if !cloud.store.isDemo { try? await cloud.refreshUser() } }
      .alert("退出登录？", isPresented: $logout) {
        Button("取消", role: .cancel) {}
        Button("退出", role: .destructive) { cloud.logout() }
      } message: { Text(cloud.user?.hasPassword == true ? "退出后需要重新登录。" : "还没设置密码，退出后将无法再登录这个账号。") }
      .sheet(isPresented: Binding(get: { !sheet.isEmpty }, set: { if !$0 { sheet = "" } })) {
        if sheet == "login" { LoginView(cloud: cloud, onSignedIn: { sheet = "" }) }
        else if sheet == "delete" {
          AccountDeletionView(app: app, cloud: cloud) {
            oldPassword = ""; password = ""; repeatedPassword = ""; error = ""
            returnToDeletion = true; sheet = "password"
          }
        } else {
          NavigationStack {
            Form {
              if sheet == "account" {
                Text("账号只能修改一次，须为 6～20 位字母、数字或下划线。").font(.footnote)
                TextField("新账号", text: $value).textInputAutocapitalization(.never).autocorrectionDisabled()
              } else {
                if cloud.user?.hasPassword == true { SecureField("原密码", text: $oldPassword) }
                SecureField("新密码（8～64 位）", text: $password).textContentType(.newPassword)
                SecureField("再次输入新密码", text: $repeatedPassword)
              }
              ErrorBanner(text: error)
              Button(busy ? "正在保存…" : "保存") { save() }.disabled(busy)
            }.navigationTitle(sheet == "account" ? "修改账号" : (cloud.user?.hasPassword == true ? "修改密码" : "设置密码"))
              .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { sheet = ""; error = ""; returnToDeletion = false }.disabled(busy) } }
              .interactiveDismissDisabled(busy)
          }
        }
      }
  }
  private func action(_ title: String, subtitle: String? = nil, run: @escaping () -> Void) -> some View {
    Button(action: run) { Row(title: title, subtitle: subtitle) { Image(systemName: "chevron.right").foregroundColor(Design.muted) } }.buttonStyle(.plain)
  }
  private func save() {
    guard !busy else { return }
    if sheet == "password", password != repeatedPassword { error = "两次输入的密码不一致"; return }
    busy = true; error = ""
    Task {
      defer { busy = false }
      do {
        if sheet == "account" { try await cloud.changeAccount(value) }
        else { try await cloud.setPassword(password, oldPassword: cloud.user?.hasPassword == true ? oldPassword : nil) }
        sheet = returnToDeletion ? "delete" : ""; returnToDeletion = false
        password = ""; oldPassword = ""; repeatedPassword = ""
      } catch { self.error = error.userMessage }
    }
  }
}

@MainActor private struct AccountDeletionView: View {
  let app: AppModel
  @ObservedObject var cloud: Cloud
  var setPassword: () -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var password = ""
  @State private var confirm = false
  @State private var busy = false
  @State private var error = ""
  var body: some View {
    NavigationStack {
      Form {
        Section {
          Text(cloud.displayName).font(.headline)
          Text("注销后无法恢复这个账号，设备绑定、好友配对和账号相关云端资料将按注销规则处理。")
          Text("本机将移除该账号的耳机资料和录音，请先导出需要保留的文件。已分享或导出的副本不会被删除。")
          Text("请尽量保持耳机已连接。离线耳机或解绑失败的耳机，再次添加前需要按耳机说明进入配对模式。")
        } header: { Text("注销前请确认") }
        if cloud.user?.hasPassword == true {
          Section {
            SecureField("当前账号密码", text: $password).textContentType(.password)
              .accessibilityIdentifier("account-delete-password")
          } header: { Text("验证身份") }
          Section {
            Button(role: .destructive) { confirm = true } label: {
              HStack { Text(busy ? "正在注销…" : "注销账号"); if busy { Spacer(); ProgressView() } }
            }.disabled(busy || password.isEmpty).accessibilityIdentifier("account-delete-submit")
          }
        } else {
          Section {
            Text("这个账号还没有密码。请先设置密码，再输入密码确认注销。")
            Button("设置密码", action: setPassword).accessibilityIdentifier("account-delete-set-password")
          }
        }
        if !error.isEmpty { Section { ErrorBanner(text: error) } }
      }
      .disabled(busy)
      .navigationTitle("注销账号").navigationBarTitleDisplayMode(.inline)
      .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() }.disabled(busy) } }
      .interactiveDismissDisabled(busy)
      .alert("确认注销账号？", isPresented: $confirm) {
        Button("取消", role: .cancel) {}
        Button("确认注销", role: .destructive) { submit() }
      } message: { Text("账号注销后无法恢复，本机该账号的耳机资料和录音也会清除。") }
      .onDisappear { password = "" }
    }
  }
  private func submit() {
    guard !busy else { return }
    busy = true; error = ""
    let submittedPassword = password
    password = ""
    Task {
      defer { busy = false }
      do { try await app.deleteAccount(password: submittedPassword) }
      catch { self.error = error.userMessage }
    }
  }
}

@MainActor struct AboutView: View {
  @State private var licenses = false
  private var licenseText: String {
    guard let url = Bundle.main.privateFrameworksURL?.appendingPathComponent("MP3Encoder.framework/COPYING"), let value = try? String(contentsOf:url,encoding:.utf8) else { return "LAME 3.100 — LGPL. Source and license: https://lame.sourceforge.io/" }
    return "LAME 3.100 MP3 encoder\nhttps://lame.sourceforge.io/\n\n" + value
  }
  private var versionText: String {
    Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
  }
  var body: some View {
    Screen {
      Card(flush: true) {
        VStack(spacing: 0) {
          Row(title: "版本号") {
            Text(versionText).foregroundColor(Design.sub)
          }
          Divider()
          Link(destination: URL(string: "https://github.com/doit-open-org/SiBoEarbuds")!) {
            Row(title: "GitHub") { Image(systemName: "arrow.up.right").foregroundColor(Design.muted) }
          }.buttonStyle(.plain)
          Divider()
          Button { licenses = true } label: {
            Row(title:"开源许可") { Image(systemName:"chevron.right").foregroundColor(Design.muted) }
          }.buttonStyle(.plain)
        }
      }.padding(.top, 12)
    }
    .sheet(isPresented:$licenses) {
      NavigationStack {
        ScrollView { Text(licenseText).font(.system(size:12)).textSelection(.enabled).padding(20).frame(maxWidth:.infinity,alignment:.leading) }
          .navigationTitle("开源许可").navigationBarTitleDisplayMode(.inline)
          .toolbar { ToolbarItem(placement:.confirmationAction) { Button("关闭") { licenses = false } } }
      }
    }
    .navigationTitle("关于")
    .navigationBarTitleDisplayMode(.inline)
  }
}

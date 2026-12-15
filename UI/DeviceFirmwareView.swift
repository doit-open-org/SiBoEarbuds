import SwiftUI

@MainActor struct DeviceFirmwareView: View {
  let app: AppModel
  let mac: String
  @ObservedObject private var updates: OnlineFirmware
  @ObservedObject private var store: DeviceRepository
  @State private var checking = false
  @State private var confirm = false
  @State private var error = ""
  init(app: AppModel, mac: String) { self.app = app; self.mac = mac; _updates = ObservedObject(wrappedValue:app.onlineFirmware); _store = ObservedObject(wrappedValue:app.store) }
  var body: some View {
    Screen {
      if let device = store.device(mac) {
        let snapshot = store.snapshot(mac)
        let pending = updates.pending(device:device,snapshot:snapshot)
        let mine = updates.mac == mac
        Card {
          VStack(alignment:.leading,spacing:10) {
            Text(device.displayName).font(.headline)
            Text("当前版本 " + FirmwareVersion.pair(own:device.firmware,left:snapshot.values[87]?.number,right:snapshot.values[88]?.number)).font(.subheadline).foregroundColor(Design.sub)
            if checking { ProgressView("正在检查更新…") }
            else if let pending = pending {
              Text("新版本 " + pending.version).foregroundColor(Design.primary).fontWeight(.semibold)
              if !pending.notes.isEmpty { Text(pending.notes).font(.subheadline).foregroundColor(Design.sub) }
            } else if updates.checked.contains(device.pid.uppercased()) { Text("已是最新版本").foregroundColor(Design.sub) }
            else { Text("尚未取得服务器版本").foregroundColor(Design.sub) }
          }
        }
        ErrorBanner(text:error.isEmpty ? updates.errors[device.pid.uppercased()] ?? "" : error)
        if mine, !updates.detail.isEmpty {
          Card {
            VStack(alignment:.leading,spacing:12) {
              Text(updates.detail)
              ProgressView(value:updates.progress,total:100)
              Text("\(Int(updates.progress))%").foregroundColor(Design.primary)
            }
          }
        }
        if let pending = pending, !updates.busy {
          Button("立即升级") { confirm = true }.buttonStyle(PrimaryButton()).disabled(app.store.isDemo)
            .alert("升级整副耳机？",isPresented:$confirm) {
              Button("取消",role:.cancel) {}
              Button("开始升级") { do { try updates.start(mac:mac,firmware:pending) } catch { self.error = error.userMessage } }
            } message: { Text("两只耳机均需取出充电盒、电量不低于 30%，并结束 AI、对讲或录音。升级中请保持 App 在前台，过程不能取消。") }
        }
        if !updates.busy { Button("检查更新") { Task { checking = true; await updates.check(pid:device.pid,force:true); checking = false } }.buttonStyle(OutlineButton()).disabled(checking) }
        Text(updates.busy ? "升级中请将双耳放在手机旁边，保持 App 在前台。" : "请将两只耳机取出充电盒，电量不低于 30%。").font(.footnote).foregroundColor(Design.sub)
      }
    }.navigationTitle("固件升级").navigationBarTitleDisplayMode(.inline)
      .task { if let pid = store.device(mac)?.pid { checking = true; await updates.check(pid:pid); checking = false } }
  }
}

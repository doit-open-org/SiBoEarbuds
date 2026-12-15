import SwiftUI

@MainActor struct DeviceFirmwareView: View {
  let app: AppModel
  let mac: String
  @ObservedObject private var updates: OnlineFirmware
  @ObservedObject private var store: DeviceRepository
  @ObservedObject private var ble: BLEManager
  @State private var checking = false
  @State private var confirm = false
  @State private var parallel = false
  @State private var resumeTargets: Set<UUID> = []
  @State private var error = ""
  init(app: AppModel, mac: String) { self.app = app; self.mac = mac; _updates = ObservedObject(wrappedValue:app.onlineFirmware); _store = ObservedObject(wrappedValue:app.store); _ble = ObservedObject(wrappedValue:app.ble) }
  var body: some View {
    Screen {
      if let device = store.device(mac) {
        let snapshot = store.snapshot(mac)
        let stuck = !ble.loaders(mac).isEmpty && !updates.busy
        let pending = stuck ? updates.latest[device.pid.uppercased()] : updates.pending(device:device,snapshot:snapshot)
        let mine = updates.mac == mac
        let canTryBoth = FirmwareUpdater.supportsParallelTrial && (stuck
          ? Set(ble.loaders(mac)).count == 2
          : device.knownDps?.contains(100) == true && (pending.map {
            FirmwareVersion.bothNeedUpdate(snapshot,target:$0.code)
          } ?? true))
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
        if stuck {
          Card { Row(title:"发现待升级耳机",subtitle:"升级中断，继续升级后耳机才能正常使用") { Image(systemName:"exclamationmark.triangle").foregroundColor(Design.orange) } }
        }
        if canTryBoth, !updates.busy {
          Card {
            VStack(alignment:.leading,spacing:8) {
              Toggle("双耳并行升级",isOn:$parallel)
              Text(parallel ? "杰理 iOS SDK 未正式支持并行升级。中断后可能需要逐只恢复，请保持 App 在前台。" :
                "默认逐只升级。两只都需更新且能分别连接时，可尝试同时传输。")
                .font(.footnote).foregroundColor(parallel ? Design.orange : Design.sub)
            }
          }
        }
        if let pending = pending, !updates.busy {
          Button(stuck ? "继续升级" : "立即升级") {
            resumeTargets = Set(ble.loaders(mac)); confirm = true
          }.buttonStyle(PrimaryButton()).disabled(app.store.isDemo || checking)
            .alert(parallel && canTryBoth ? "尝试双耳并行升级？" :
              (resumeTargets.isEmpty ? "升级整副耳机？" : "恢复中断的耳机？"),isPresented:$confirm) {
              Button("取消",role:.cancel) {}
              Button("开始升级") {
                guard resumeTargets == Set(ble.loaders(mac)) else { error = "待升级耳机已变化，请重新确认"; return }
                do {
                  error = ""
                  try updates.start(mac:mac,firmware:pending,resume:!resumeTargets.isEmpty,parallel:parallel && canTryBoth)
                  parallel = false
                }
                catch { self.error = error.userMessage }
              }
            } message: {
              Text(resumeTargets.isEmpty ? "两只耳机均需取出充电盒、电量不低于 30%，并结束 AI、对讲或录音。升级中请保持 App 在前台，过程不能取消。" :
                "仅恢复已发现的 \(resumeTargets.count) 只耳机。请靠近手机并保持 App 在前台，过程不能取消。")
            }
        }
        if !updates.busy { Button("检查更新") { Task { checking = true; await updates.check(pid:device.pid,force:true); checking = false } }.buttonStyle(OutlineButton()).disabled(checking) }
        Text(updates.busy ? "升级中请将双耳放在手机旁边，保持 App 在前台。" : "请将两只耳机取出充电盒，电量不低于 30%。").font(.footnote).foregroundColor(Design.sub)
      }
    }.navigationBarBackButtonHidden(updates.isUpdating(mac)).navigationTitle("固件升级").navigationBarTitleDisplayMode(.inline)
      .task { if let pid = store.device(mac)?.pid { checking = true; await updates.check(pid:pid); checking = false } }
  }
}

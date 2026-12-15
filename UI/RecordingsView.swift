import AVFoundation
import SwiftUI

@MainActor struct RecordingsView: View {
  let app: AppModel
  var mac: String? = nil
  let kind: RecordingKind?
  @StateObject private var records: RecordingStore
  @State private var filter = 0
  @State private var settings = false
  @State private var hours = "24"
  @State private var error = ""
  @State private var savingRetention = false
  init(app: AppModel, mac: String? = nil, kind: RecordingKind? = nil) {
    let filterKind = kind ?? (mac == nil ? nil : .call)
    self.kind = filterKind
    self.app = app
    self.mac = mac
    _records = StateObject(wrappedValue: RecordingStore(cloud: app.cloud, mac: mac, kind:filterKind))
  }
  var shown: [Recording] {
    records.items.filter { item in
      (mac == nil || item.mac == mac) && (kind == nil || item.kind == kind)
        && (filter == 0
          || (filter == 1 ? item.localURL == nil && item.available : item.localURL != nil))
    }
  }
  var body: some View {
    Screen {
      HStack {
        Header(title: "录音文件", subtitle: kind.map { (mac == nil ? "全部设备的" : "这副耳机的") + $0.title } ?? "通话录音与会议录音")
        Spacer()
        Button {
          hours = String(records.retention)
          settings = true
        } label: {
          OriginalIcon(name: "gear", size: 19).frame(width: 38, height: 38)
            .background(.white).clipShape(Circle())
        }
      }
      Button {
        hours = String(records.retention)
        settings = true
      } label: {
        HStack {
          Circle().fill(Design.primary).frame(width: 7, height: 7)
          Text(records.retentionLoaded ? "云端保留 \(records.retention) 小时" : "云端保留时长加载中")
          Spacer()
          Text("更改")
          Image(systemName: "chevron.right")
        }.font(.system(size: 12)).foregroundColor(Design.sub).padding(.vertical, 8)
      }
      HStack(spacing: 0) {
        ForEach(0..<3) { value in
          Button { filter = value } label: {
            Text(["全部", "待下载", "本地"][value]).font(.system(size: 13.5, weight: filter == value ? .semibold : .regular))
              .foregroundColor(filter == value ? Design.primary : Design.sub).frame(maxWidth: .infinity, minHeight: 34)
              .background(filter == value ? Color.white : Color.clear).cornerRadius(8)
          }.buttonStyle(.plain)
        }
      }.padding(4).background(Design.fill).cornerRadius(11)
      ErrorBanner(text: error.isEmpty ? records.error : error)
      HStack {
        Text("\(["全部录音","等待下载","本地录音"][filter])").fontWeight(.semibold)
        Spacer()
        Text("\(shown.count) 个文件").foregroundColor(Design.sub)
      }.font(.system(size: 13)).padding(.top, 8)
      if shown.isEmpty, records.busy {
        ProgressView("正在读取录音…").frame(maxWidth: .infinity).padding(.vertical, 30)
      } else if shown.isEmpty {
        Card {
          VStack(spacing: 10) {
            Image(systemName: "waveform").font(.system(size: 28)).foregroundColor(Design.primary)
            Text(["还没有录音文件", "没有待下载的录音", "还没有本地录音"][filter]).fontWeight(.semibold)
            Text(filter == 2 ? "BLE 录音或云端下载完成后，可离线播放、分享和导出" : "录音结束后在这里查看")
              .font(.system(size: 12)).foregroundColor(Design.sub)
          }.frame(maxWidth: .infinity).padding(25)
        }
      }
      ForEach(shown) { item in
        NavigationLink {
          RecordingDetailView(records: records, id: item.id)
        } label: {
          Card {
            HStack(spacing: 11) {
              OriginalIcon(name: "rec", size: 21).frame(width: 40, height: 44)
                .background((item.localURL == nil ? Design.primary : Design.green).opacity(0.1)).cornerRadius(10)
              VStack(alignment: .leading, spacing: 5) {
                HStack {
                  Text(item.filename).font(.system(size: 14.5, weight: .semibold)).lineLimit(1)
                  Text(item.kind.title).font(.system(size: 9)).foregroundColor(Design.muted).padding(3).overlay(RoundedRectangle(cornerRadius: 3).stroke(Design.border))
                }
                Text("\(app.store.device(item.mac)?.displayName ?? "耳机录音") · \(ByteCountFormatter.string(fromByteCount: Int64(item.bytes), countStyle: .file))").font(.system(size: 11.5)).foregroundColor(Design.sub).lineLimit(1)
                HStack(spacing: 4) {
                  Circle().frame(width: 4, height: 4)
                  Text(item.pending ? "云端清理待同步" : item.localURL != nil ? "本地可播放" : item.available ? "等待下载" : "已无可下载文件")
                }.font(.system(size: 10.5)).foregroundColor(item.pending ? Design.orange : item.localURL != nil ? Design.green : Design.muted)
              }
              Spacer(minLength: 0)
              OriginalIcon(name: "chevron", size: 12)
            }
          }
        }.buttonStyle(.plain)
      }
      if records.nextCursor != nil, filter != 2 {
        Button(records.busy ? "正在加载…" : "加载更多") { Task { await records.loadMore() } }
          .frame(maxWidth: .infinity).font(.system(size: 13)).disabled(records.busy)
      }
      Text("下载后自动清理云端副本，请及时导出备份。").font(.system(size: 12)).foregroundColor(Design.sub)
    }.navigationTitle("录音文件").navigationBarTitleDisplayMode(.inline).task {
      await records.refresh()
    }.refreshable { await records.refresh() }.sheet(isPresented: $settings) {
      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          Text("云端保留时长").font(.title2.bold())
          Text("账号下所有设备共用。到期自动清理云端文件，本地录音不受影响。").font(.system(size: 13)).foregroundColor(Design.sub)
          HStack {
            ForEach([6, 24, 72, 168], id: \.self) { value in
              Button("\(value) 小时") { hours = String(value) }.font(.system(size: 12)).foregroundColor(Design.primary)
                .frame(maxWidth: .infinity, minHeight: 40).background(hours == String(value) ? Design.primary.opacity(0.1) : Design.fill).cornerRadius(8)
            }
          }
          TextField("24", text: $hours).keyboardType(.numberPad).textFieldStyle(.roundedBorder)
          Text("支持 1～168 小时，缩短时长会清理已超期文件。").font(.system(size: 12)).foregroundColor(Design.sub)
          Button("保存设置") {
            guard !savingRetention else { return }
            savingRetention = true
            Task {
              defer { savingRetention = false }
              do {
                try await records.updateRetention(Int(hours) ?? 0)
                settings = false
              } catch { self.error = error.userMessage }
            }
          }.buttonStyle(PrimaryButton()).disabled(savingRetention || !records.retentionLoaded || Int(hours) == records.retention)
        }.padding(24)
      }.presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
        .interactiveDismissDisabled(savingRetention)
    }
  }
}
@MainActor struct RecordingDetailView: View {
  @ObservedObject var records: RecordingStore
  let id: Int
  @State private var busy = false
  @State private var error = ""
  @State private var share = false
  @State private var exporting = false
  @State private var confirmDelete = false
  @Environment(\.dismiss) private var dismiss
  var item: Recording? { records.items.first { $0.id == id } }
  var body: some View {
    Screen {
      if let item = item {
        Text(item.localURL == nil ? "云端录音" : "本地录音").font(.system(size: 13)).foregroundColor(
          Design.sub)
        Card {
          VStack(spacing: 16) {
            Image(systemName: "waveform").font(.system(size: 52)).foregroundColor(Design.primary)
              .frame(width: 120, height: 120).background(Design.primary.opacity(0.08)).clipShape(
                Circle())
            Text(item.filename).font(.system(size: 19, weight: .bold))
            Text(
              "MP3 · \(ByteCountFormatter.string(fromByteCount:Int64(item.bytes),countStyle:.file)) · \((item.durationMs+999)/1000) 秒"
            ).font(.system(size: 12)).foregroundColor(Design.sub)
            if item.localURL != nil {
              Slider(
                value: Binding(get: { records.elapsed }, set: { records.seek($0) }),
                in: 0...max(records.duration, 1))
              HStack {
                Text(
                  String(format: "%d:%02d", Int(records.elapsed) / 60, Int(records.elapsed) % 60))
                Spacer()
                Text(
                  String(format: "%d:%02d", Int(records.duration) / 60, Int(records.duration) % 60))
              }.font(.system(size: 11)).foregroundColor(Design.sub)
              Button(records.playing ? "暂停播放" : "播放录音") {
                do { try records.play(item) } catch { self.error = error.userMessage }
              }.buttonStyle(PrimaryButton())
              HStack(spacing: 12) {
                Button { share = true } label: { VStack(spacing: 8) { OriginalIcon(name: "share-file", size: 28); Text("分享录音") } }.buttonStyle(OutlineButton())
                Button { exporting = true } label: { VStack(spacing: 8) { OriginalIcon(name: "export-file", size: 28); Text("导出文件") } }.buttonStyle(OutlineButton())
              }
            } else if item.available {
              if busy { ProgressView(value: records.downloadProgress); Text("\(Int(records.downloadProgress * 100))%").font(.caption) }
              Button(busy ? "正在保存录音" : "下载录音") {
                busy = true
                Task {
                  defer { busy = false }
                  do { try await records.download(item) } catch {
                    self.error = error.userMessage
                  }
                }
              }.buttonStyle(PrimaryButton()).disabled(busy)
            } else {
              Text("已无可下载文件").foregroundColor(Design.sub)
            }
            if item.pending {
              Text("云端清理待同步，下次打开会自动重试").font(.system(size: 12)).foregroundColor(Design.orange)
              Button("重试") { Task { await records.retryCleanup() } }.font(.system(size: 13)).foregroundColor(Design.primary)
            }
            if !item.expiresAt.isEmpty, item.localURL == nil { Text("云端保留至 " + item.expiresAt).font(.system(size: 12)).foregroundColor(Design.sub) }
          }.frame(maxWidth: .infinity).padding(.vertical, 15)
        }
        ErrorBanner(text: error)
        if item.localURL != nil {
          Button("删除录音") { confirmDelete = true }.foregroundColor(Design.red).frame(
            maxWidth: .infinity, minHeight: 48
          ).background(.white).cornerRadius(16)
        }
      } else {
        Card {
          VStack(spacing: 14) {
            Text(records.busy ? "正在读取录音…" : "这条录音已不在列表中").foregroundColor(Design.sub)
            Button("返回录音列表") { dismiss() }.buttonStyle(OutlineButton())
          }
        }
      }
    }.navigationTitle("录音详情").navigationBarTitleDisplayMode(.inline).onDisappear { records.stop() }
      .task(id: item?.localURL) {
        if let item = item, item.localURL != nil { do { try records.prepare(item) } catch { self.error = error.userMessage } }
      }
      .sheet(isPresented: $share) { if let u = item?.localURL { ShareSheet(items: [u]) } }.alert(
        "删除本地录音？", isPresented: $confirmDelete
      ) {
        Button("取消", role: .cancel) {}
        Button("删除", role: .destructive) {
          if let item = item {
            do {
              try records.delete(item)
              dismiss()
            } catch { self.error = error.userMessage }
          }
        }
      }
      .sheet(isPresented: $exporting) { if let url = item?.localURL { ExportFileSheet(url: url) } }
  }
}

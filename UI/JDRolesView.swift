import SwiftUI
import PhotosUI
import ImageIO

struct JDRole: Identifiable {
  let id: Int64
  var name = "", template = "", voice = "", avatar = "", subtitle = ""
  var mine = false
  // 先降采样并应用照片方向，居中裁剪为京东角色所需的 256 像素正方形。
  static func avatarJPEG(_ data: Data) -> Data? {
    let options: [CFString:Any] = [kCGImageSourceCreateThumbnailFromImageAlways:true,
      kCGImageSourceCreateThumbnailWithTransform:true,kCGImageSourceThumbnailMaxPixelSize:1024]
    guard let source = CGImageSourceCreateWithData(data as CFData,nil),
      let preview = CGImageSourceCreateThumbnailAtIndex(source,0,options as CFDictionary) else { return nil }
    let side = min(preview.width,preview.height)
    guard let image = preview.cropping(to:CGRect(x:(preview.width-side)/2,y:(preview.height-side)/2,width:side,height:side)) else { return nil }
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let size = CGSize(width:256,height:256)
    return UIGraphicsImageRenderer(size:size,format:format).jpegData(withCompressionQuality:0.88) { _ in
      UIImage(cgImage:image).draw(in:CGRect(origin:.zero,size:size))
    }
  }
  init(id: Int64 = 0) { self.id = id }
  init?(_ json: [String:Any], owner: Int64) {
    func string(_ key: String) -> String {
      guard let value = json[key], !(value is NSNull) else { return "" }
      return String(describing:value)
    }
    guard let value = Int64(string("id")) else { return nil }
    id = value; name = string("name"); template = string("role_code"); voice = string("timbre_id"); avatar = string("img_path")
    mine = json["is_general"] as? Bool != true && string("user_id") == String(owner)
    subtitle = [string("role_code_name"),string("timbre_name")].filter { !$0.isEmpty }.joined(separator:" · ")
  }
}

@MainActor struct JDRolesView: View {
  let app: AppModel
  let mac: String?
  @State private var roles: [JDRole] = []
  @State private var bot = ""
  @State private var uid = ""
  @State private var error = ""
  @State private var search = ""
  @State private var owner: Int64 = 0
  @State private var current: Int64?
  @State private var busy = false
  @State private var mine = false
  @State private var draft: JDRole?
  @State private var deleting: JDRole?
  @State private var templates: [String:String] = [:]
  @State private var voices: [String:String] = [:]
  private var filtered: [JDRole] {
    roles.filter { (!mine || $0.mine) && (search.isEmpty || ($0.name + $0.subtitle).localizedCaseInsensitiveContains(search)) }
  }
  var body: some View {
    Screen {
      ErrorBanner(text:error)
      if mac != nil && bot.isEmpty && !busy { Text("请先连接耳机，完成京东服务激活后再选择角色").font(.footnote).foregroundColor(Design.sub) }
      Picker("角色库",selection:$mine) { Text("全部角色").tag(false); Text("我的角色").tag(true) }.pickerStyle(.segmented)
      TextField("搜索角色或音色",text:$search).textFieldStyle(.roundedBorder)
      if busy { ProgressView().frame(maxWidth:.infinity) }
      ForEach(filtered) { role in
        Card {
          HStack {
            if let url = URL(string:role.avatar), url.scheme == "https" {
              AsyncImage(url:url) { $0.resizable().scaledToFill() } placeholder: { Color(hex:0xEEF0FA) }
                .frame(width:44,height:44).clipShape(Circle())
            }
            VStack(alignment:.leading) {
              Text(role.name).font(.headline)
              Text(role.subtitle).font(.caption).foregroundColor(Design.sub)
            }
            Spacer()
            if mac != nil {
            Button(current == role.id ? "使用中" : "使用") {
              run {
                _ = try await app.joy.roles(uid,"POST","/bind",body:["bot_id":bot,"role_id":role.id,"user_id":owner])
                current = role.id
              }
            }.disabled(bot.isEmpty || role.id == current)
            }
            if role.mine {
              Menu {
                Button("编辑") { edit(role) }
                Button("删除",role:.destructive) { deleting = role }.disabled(current == role.id)
              } label: { Image(systemName:"ellipsis.circle").padding(5) }
            }
          }
        }
      }
      Button("创建角色") { edit(JDRole()) }.buttonStyle(PrimaryButton()).disabled(uid.isEmpty || roles.filter(\.mine).count >= 10)
      Text("每人最多创建 10 个角色，切换后下次对话生效。").font(.footnote).foregroundColor(Design.sub)
      Button("刷新") { run { try await load() } }.buttonStyle(OutlineButton())
    }.disabled(busy).navigationTitle(mac == nil ? "京东角色管理" : "京东角色").navigationBarTitleDisplayMode(.inline)
      .onAppear { run { try await load() } }
      .alert("删除这个角色？",isPresented:Binding(get:{deleting != nil},set:{if !$0 { deleting = nil }}),presenting:deleting) { role in
        Button("取消",role:.cancel) {}
        Button("删除",role:.destructive) { run { _ = try await app.joy.roles(uid,"DELETE","/\(role.id)"); try await load() } }
      }
      .sheet(item:$draft) { value in
        RoleEditor(role:value,templates:templates,voices:voices) { result, jpeg in
            var body: [String:Any] = ["name":result.name.trimmingCharacters(in:.whitespacesAndNewlines),"role_code":result.template,"timbre_id":result.voice,"user_id":owner]
            if result.id != 0 { body["id"] = result.id }
            if let jpeg { body["img_path"] = try await app.joy.uploadAvatar(jpeg,uid:uid) }
            else if !result.avatar.isEmpty { body["img_path"] = result.avatar }
            _ = try await app.joy.roles(uid,result.id == 0 ? "POST" : "PUT",body:body)
            draft = nil
            run { try await load() }
        }
      }
  }
  private func run(_ operation: @escaping @MainActor () async throws -> Void) {
    guard !busy else { return }
    busy = true; error = ""
    Task {
      defer { busy = false }
      do { try await operation() } catch { self.error = error.userMessage }
    }
  }
  private func load() async throws {
    guard !app.store.isDemo else { return }
    let account = try await app.joy.roleAccount()
    uid = account.uid; owner = account.id
    if let mac { bot = await app.joy.roleBot(mac) ?? "" }
    let data = try await app.joy.roles(uid,"GET","/list",query:["user_id":String(owner)])
    roles = (data as? [[String:Any]] ?? []).compactMap { JDRole($0,owner:owner) }
    current = nil
    if !bot.isEmpty, let encoded = bot.addingPercentEncoding(withAllowedCharacters:.alphanumerics),
      let selected = try await app.joy.roles(uid,"GET","/bot/" + encoded) as? [String:Any] {
      current = JDRole(selected,owner:owner)?.id
    }
  }
  private func edit(_ value: JDRole) {
    run {
      func options(_ data: Any?, _ key: String, _ label: String) -> [String:String] {
        var result: [String:String] = [:]
        for item in data as? [[String:Any]] ?? [] where item["userEnable"] as? Bool != false {
          if let raw = item[key], let name = item[label] as? String { result[String(describing:raw)] = name }
        }
        return result
      }
      templates = options(try await app.joy.roles(uid,"GET","/template/list"),"role_code","role_name")
      voices = options(try await app.joy.roles(uid,"GET","/timbre/list"),"timbreId","voiceName")
      draft = value
    }
  }
}

private struct RoleEditor: View {
  @State var role: JDRole
  let templates, voices: [String:String]
  let save: (JDRole,Data?) async throws -> Void
  @State private var photo: PhotosPickerItem?
  @State private var jpeg: Data?
  @State private var busy = false
  @State private var error = ""
  @Environment(\.dismiss) private var dismiss
  var body: some View {
    NavigationStack {
      Form {
        TextField("角色名称",text:$role.name)
        Picker("人设",selection:$role.template) {
          Text("请选择").tag("")
          ForEach(templates.keys.sorted(),id:\.self) { key in Text(templates[key] ?? key).tag(key) }
        }
        Picker("音色",selection:$role.voice) {
          Text("请选择").tag("")
          ForEach(voices.keys.sorted(),id:\.self) { key in Text(voices[key] ?? key).tag(key) }
        }
        Section("头像") {
          PhotosPicker(selection:$photo,matching:.images) {
            HStack {
              if let jpeg, let preview = UIImage(data:jpeg) {
                Image(uiImage:preview).resizable().frame(width:46,height:46).clipShape(Circle())
              }
              Text("从相册选择，保存时上传")
            }
          }
          .onChange(of:photo) { item in
            guard let item else { return }
            busy = true; error = ""
            Task {
              defer { busy = false; photo = nil }
              guard let data = try? await item.loadTransferable(type:Data.self),
                let preview = JDRole.avatarJPEG(data) else { error = "无法读取照片"; return }
              jpeg = preview
            }
          }
          LazyVGrid(columns:[GridItem(.adaptive(minimum:48))]) {
            ForEach(1...36,id:\.self) { index in
              let path = QulianServer.current.base + String(format:"/api/v1/products/files/role-avatars/avatar-%02d.png",index)
              Button { jpeg = nil; role.avatar = path } label: {
                AsyncImage(url:URL(string:path)) { $0.resizable().scaledToFill() } placeholder: { Color.gray.opacity(0.12) }
                  .frame(width:46,height:46).clipShape(Circle())
                  .overlay(Circle().stroke(jpeg == nil && role.avatar == path ? Design.primary : .clear,lineWidth:3))
              }.buttonStyle(.plain)
            }
          }
        }
      }.navigationTitle(role.id == 0 ? "创建角色" : "编辑角色")
        .toolbar {
          ToolbarItem(placement:.cancellationAction) { Button("取消") { dismiss() } }
          ToolbarItem(placement:.confirmationAction) {
            Button("保存") {
              busy = true; error = ""
              Task {
                defer { busy = false }
                do { try await save(role,jpeg) } catch { self.error = error.userMessage }
              }
            }.disabled(role.name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || role.template.isEmpty || role.voice.isEmpty)
          }
        }
        .alert("提示",isPresented:Binding(get:{ !error.isEmpty },set:{ if !$0 { error = "" } })) {
          Button("知道了") { error = "" }
        } message: { Text(error) }
        .overlay { if busy { ProgressView() } }
        .disabled(busy).interactiveDismissDisabled(busy)
    }
  }
}

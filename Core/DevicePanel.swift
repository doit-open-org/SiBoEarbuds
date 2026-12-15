import Foundation
import CryptoKit

typealias PanelObject = [String:Any]

// 版本清单只作为选择依据。实际文件还须校验哈希、声明、PID 和固件区间。
struct PanelReference: Codable {
  let id, version, url, sha256: String
  let format: Int
  var minRuntime: Int?
  var requires: [String:[String]]?
  var fw: [String:String]?
  var size: Int?
  func eligible(_ firmware:String) -> Bool {
    format == 1 && (minRuntime ?? 1) <= 2 && PanelBundle.compatible(firmware,range:fw)
      && PanelBundle.supports(requires ?? [:]) && sha256.count == 64 && sha256.allSatisfy(\.isHexDigit)
  }
  func verify(_ data:Data) -> Bool {
    (size == nil || size == data.count) && data.count <= 2_000_000 &&
      Data(SHA256.hash(data:data)).hex.lowercased() == sha256.lowercased()
  }
}

struct PanelBundle {
  let raw: PanelObject
  var definitions: [String:PanelObject] { raw["dps"] as? [String:PanelObject] ?? [:] }
  var pages: [String:PanelObject] { raw["pages"] as? [String:PanelObject] ?? [:] }
  static func compatible(_ firmware:String,range:[String:String]?) -> Bool {
    let version = firmware.trimmingCharacters(in:CharacterSet(charactersIn:"vV "))
    guard !version.isEmpty else { return true }
    if let min = range?["min"], version.compare(min,options:.numeric) == .orderedAscending { return false }
    if let max = range?["max"], version.compare(max,options:.numeric) == .orderedDescending { return false }
    return true
  }
  static let available: [String:Set<String>] = [
    "components":["view","column","row","text","button","switch","select","spacer","divider","use","slot","image","sheet"],
    "actions":["dp.get","dp.set","device.connect","confirm","toast","if","stop","set","navigate","back","emit"],
    "functions":["has","len","enumLabel","enumOptions","join","supports","asset","filter","find"],
    "hosts":["ai-history","ai-settings","pairing","recordings","voice","device-settings","jd-roles","ota"]
  ]
  static func supports(_ requires:[String:[String]]) -> Bool {
    requires.allSatisfy { key, names in names.allSatisfy { available[key]?.contains($0) == true } }
  }
  init?(_ data:Data, pid:String, firmware:String, reference:PanelReference? = nil) {
    guard data.count <= 2_000_000, let obj = try? JSONSerialization.jsonObject(with:data) as? PanelObject,
      obj["format"] as? Int == 1, (obj["minRuntime"] as? Int ?? 1) <= 2,
      let products = obj["products"] as? [String], products.contains(pid.uppercased()),
      Self.compatible(firmware,range:obj["fw"] as? [String:String]),
      Self.supports(obj["requires"] as? [String:[String]] ?? [:]), obj["pages"] is [String:PanelObject]
    else { return nil }
    if obj["requires"] != nil && !(obj["requires"] is [String:[String]]) { return nil }
    if let reference {
      guard reference.eligible(firmware), reference.verify(data), obj["id"] as? String == reference.id,
        obj["version"] as? String == reference.version else { return nil }
    }
    raw = obj
  }
  // 面板仅能写设置，不从网络配置执行绑定、重置、OTA 或开始录音等操作。
  func write(_ values:PanelObject, known:Set<UInt8>) throws -> Data {
    var payload = Data()
    for (key,value) in values {
      guard let spec = definitions[key], let num = spec["id"] as? Int, let id = UInt8(exactly:num),
        known.contains(id), (spec["access"] as? String)?.contains("w") == true else { throw V3Error.unsupported }
      switch id {
      case 82,83,90,98,102:
        guard spec["type"] as? String == "bool", let flag = value as? Bool else { throw V3Error.device(0x42) }
        payload += V3.dpBool(id,flag)
      case 76...79,81,84...86:
        guard spec["type"] as? String == "enum", let n = value as? Int,
          let byte = UInt8(exactly:n), (spec["options"] as? [PanelObject])?.contains(where:{$0["value"] as? Int == n}) == true
          else { throw V3Error.device(0x43) }
        payload += V3.dpEnum(id,byte)
      default: throw V3Error.unsupported
      }
    }
    guard !payload.isEmpty else { throw V3Error.unsupported }
    return payload
  }
}

@MainActor enum PanelRepository {
  static let serverKey = "panel-dev-server"
  static func developerURL(_ input:String) -> URL? {
    guard let base = URL(string:input), ["https","http"].contains(base.scheme), base.host != nil,
      base.user == nil, base.password == nil, base.query == nil, base.fragment == nil else { return nil }
    return base.appendingPathComponent("bundle.json")
  }
  private static func fetch(_ url:URL) async -> Data? {
    let request = URLRequest(url:url,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:6)
    guard let (data,response) = try? await URLSession.shared.data(for:request),
      (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 2_000_000 else { return nil }
    return data
  }
  static func load(_ device:SavedDevice) async -> PanelBundle? {
    let pid = device.pid.uppercased(), fw = device.firmware
    if let dev = UserDefaults.standard.string(forKey:serverKey), let url = developerURL(dev),
      let data = await fetch(url), let bundle = PanelBundle(data,pid:pid,firmware:fw) { return bundle }
    let refs = ProductCatalog.shared.products[pid]?.panels ?? []
    let candidates = refs.filter { $0.eligible(fw) }.sorted { $0.version.compare($1.version,options:.numeric) == .orderedDescending }
    let cache = FileManager.default.urls(for:.cachesDirectory,in:.userDomainMask)[0]
      .appendingPathComponent(QulianServer.current.key("Panels"))
    func file(_ ref:PanelReference) -> URL { cache.appendingPathComponent(ref.sha256.lowercased() + ".json") }
    func cached(_ ref:PanelReference) -> PanelBundle? {
      guard let data = try? Data(contentsOf:file(ref)) else { return nil }
      return PanelBundle(data,pid:pid,firmware:fw,reference:ref)
    }
    let key = "panel-current-" + pid
    if let best = candidates.first {
      if let bundle = cached(best) { return bundle }
      // 新版本只影响下一次进入，当前页面不在操作过程中替换。
      if let url = URL(string:best.url,relativeTo:URL(string:Cloud.base))?.absoluteURL,
        url.scheme == "https", url.host == URL(string:Cloud.base)?.host, url.path.hasPrefix("/api/v1/panels/files/") {
        let dest = file(best)
        Task {
          guard let data = await fetch(url), PanelBundle(data,pid:pid,firmware:fw,reference:best) != nil else { return }
          do {
            try FileManager.default.createDirectory(at:cache,withIntermediateDirectories:true)
            try data.write(to:dest,options:.atomic)
            UserDefaults.standard.set(try JSONEncoder().encode(best),forKey:key)
          } catch { return }
        }
      }
    }
    if let data = UserDefaults.standard.data(forKey:key), let last = try? JSONDecoder().decode(PanelReference.self,from:data),
      last.eligible(fw), let bundle = cached(last) { return bundle }
    // Android 内置 1.0.0 只有 main 页，缺失 settings 时同样回到原生设置。
    return nil
  }
}

struct PanelContext {
  let bundle: PanelBundle
  let snapshot: DeviceSnapshot
  var scope: PanelObject
  var computed: PanelObject
  var componentPath = Set<String>()
  // 远端表达式和组件共用单次渲染的计算上限，避免循环引用或嵌套列表拖住主线程。
  private final class Budget {
    var remaining = 8192
    var resolving = Set<String>()
  }
  private let budget = Budget()
  func consume() -> Bool {
    guard budget.remaining > 0 else { return false }
    budget.remaining -= 1
    return true
  }

  init(_ bundle:PanelBundle,device:SavedDevice,state:DeviceSnapshot,page:PanelObject,local:PanelObject) {
    self.bundle = bundle; snapshot = state
    var dp: PanelObject = [:]
    for (name,desc) in bundle.definitions {
      guard let n = desc["id"] as? Int, let id = UInt8(exactly:n), let v = state.values[id] else { continue }
      switch v {
      case .bool(let flag): dp[name] = flag
      case .string(let text): dp[name] = text
      case .raw(let data): dp[name] = data.hex
      default: dp[name] = v.number
      }
    }
    scope = ["dp":dp,"device":["online":state.online,"name":device.displayName,"pid":device.pid,"mac":device.mac,"fwVer":device.firmware],
      "online":state.online,"theme":bundle.raw["theme"] ?? [:],"local":local]
    computed = page["computed"] as? PanelObject ?? [:]
  }
  static func truth(_ v:Any?) -> Bool {
    if v == nil || v is NSNull { return false }
    if let n = v as? NSNumber { return n.boolValue }
    if let s = v as? String { return !s.isEmpty }
    return true
  }
  static func string(_ value:Any?) -> String {
    guard let value, !(value is NSNull) else { return "" }
    if let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "true" : "false" }
    if let text = value as? String { return String(text.prefix(4096)) }
    return (value as? NSNumber)?.stringValue ?? ""
  }
  func resolve(_ object:Any?, depth:Int = 0) -> Any? {
    guard depth < 24, consume() else { return nil }
    guard let dict = object as? PanelObject else { return object }
    if let expr = dict["$"] { return eval(expr) }
    return dict.compactMapValues { resolve($0,depth:depth+1) }
  }
  private func eval(_ value:Any?, _ depth:Int = 0) -> Any? {
    guard depth < 24, consume() else { return nil }
    guard let a = value as? [Any], let op = a.first as? String else { return value }
    func arg(_ n:Int) -> Any? { a.indices.contains(n) ? eval(a[n],depth+1) : nil }
    func str(_ n:Int) -> String { Self.string(arg(n)) }
    func num(_ n:Int) -> Double { (arg(n) as? NSNumber)?.doubleValue ?? 0 }
    switch op {
    case "v":
      guard let key = a.dropFirst().first as? String else { return nil }
      if let v = scope[key] { return v }
      if let expr = (computed[key] as? PanelObject)?["$"] {
        guard budget.resolving.insert(key).inserted else { return nil }
        defer { budget.resolving.remove(key) }
        return eval(expr,depth+1)
      }
      return nil
    case "g": return (arg(1) as? PanelObject)?[str(2)]
    case "!": return !Self.truth(arg(1))
    case "?": return Self.truth(arg(1)) ? arg(2) : arg(3)
    case "??": let v = arg(1); return v == nil || v is NSNull ? arg(2) : v
    case "&&": return Self.truth(arg(1)) && Self.truth(arg(2))
    case "||": return Self.truth(arg(1)) || Self.truth(arg(2))
    case "==": return str(1) == str(2)
    case "!=": return str(1) != str(2)
    case "<": return num(1) < num(2)
    case ">": return num(1) > num(2)
    case "<=": return num(1) <= num(2)
    case ">=": return num(1) >= num(2)
    case "+":
      let lhs = arg(1), rhs = arg(2)
      if let x = lhs as? NSNumber, let y = rhs as? NSNumber { return x.doubleValue + y.doubleValue }
      return Self.string(lhs) + Self.string(rhs)
    case "s": return a.indices.dropFirst().map(str).joined()
    case "a": return a.indices.dropFirst().compactMap(arg)
    case "o":
      var result:PanelObject = [:]
      for i in stride(from:1,to:a.count-1,by:2) { result[str(i)] = arg(i+1) }
      return result
    case "c":
      let fn = str(1)
      if fn == "has" { let v = arg(2); return v != nil && !(v is NSNull) }
      if fn == "len" { return (arg(2) as? [Any])?.count ?? str(2).count }
      if fn == "join" { return (arg(2) as? [Any])?.map(Self.string).joined(separator:str(3)) }
      if fn == "supports" {
        let parts = str(2).split(separator:":").map(String.init)
        return parts.count == 2 && PanelBundle.available[parts[0]+"s"]?.contains(parts[1]) == true
      }
      if fn == "filter" || fn == "find" {
        guard let items = arg(2) as? [Any], a.count > 3, let lambda = a[3] as? [Any], lambda.count == 3,
          let key = (lambda[1] as? [String])?.first else { return nil }
        let matches = items.prefix(256).filter { item in
          var nested = self; nested.scope[key] = item
          return Self.truth(nested.eval(lambda[2],depth+1))
        }
        if fn == "find" { return matches.first }
        return matches
      }
      if fn == "asset" {
        guard let id = bundle.raw["id"] as? String, let version = bundle.raw["version"] as? String else { return nil }
        return QulianServer.current.base + "/api/v1/panels/files/\(id)/\(version)/assets/" + str(2)
      }
      let name = str(2)
      let options = bundle.definitions[name]?["options"] as? [PanelObject] ?? []
      if fn == "enumOptions" { return options }
      if fn == "enumLabel" {
        let v = arg(3) ?? (scope["dp"] as? PanelObject)?[name]
        return options.first(where:{ Self.string($0["value"]) == Self.string(v) })?["label"]
      }
      return nil
    default: return nil
    }
  }
}

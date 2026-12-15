import Foundation

/// 公开示例默认只使用本地 BLE。可在运行 scheme 的环境变量中设置自己的服务地址。
enum ServiceConfiguration {
  private static func https(_ name: String) -> String {
    guard let value = ProcessInfo.processInfo.environment[name],
      let url = URLComponents(string: value), url.scheme == "https", url.host?.isEmpty == false,
      url.user == nil, url.password == nil, url.query == nil, url.fragment == nil
    else { return "" }
    return value.hasSuffix("/") ? String(value.dropLast()) : value
  }

  static let api = https("SIBO_API_BASE")
  static let testAPI = https("SIBO_TEST_API_BASE")
  static let ai = https("SIBO_AI_BASE")
  static let relay = ProcessInfo.processInfo.environment["SIBO_RELAY_HOST"] ?? ""
  static let relayPort = UInt16(ProcessInfo.processInfo.environment["SIBO_RELAY_PORT"] ?? "") ?? 9100
  static var voiceFeatures: UInt8 {
    guard ProcessInfo.processInfo.environment["SIBO_VOICE_HOST"] == "1" else { return 0 }
    var features: UInt8 = 0
    if !ai.isEmpty || !QulianServer.current.base.isEmpty { features |= 1 }
    if !relay.isEmpty { features |= 2 }
    if ProcessInfo.processInfo.environment["SIBO_LOCAL_RECORDING"] == "1" { features |= 12 }
    return features
  }
}

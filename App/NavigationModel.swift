import Combine
import Foundation

enum AppRoute: Hashable {
  case scan
  case about
  case profile
  case device(String)
  case feature(String, EarbudFeature)
  case sound(String)
  case gestures(String)
  case deviceInfo(String)
  case roleLibrary
  case jdRoles(String)
  case memoFiles(String?)
  case deviceSettings(String)
  case pairing(String)
  case voice(String)
  case aiSettings(String)
  case aiHistory(String)
  case recordings(String?)
  case deviceFiles(String)
  case firmware(String?)
  case deviceFirmware(String)

  var requiredDevice: String? {
    switch self {
    case .feature(let mac,_), .sound(let mac), .gestures(let mac), .deviceInfo(let mac), .jdRoles(let mac),
      .device(let mac), .deviceSettings(let mac), .pairing(let mac), .voice(let mac),
      .aiSettings(let mac), .aiHistory(let mac), .deviceFiles(let mac), .deviceFirmware(let mac): return mac
    // Cloud recordings survive unbinding; firmware can select another saved device.
    case .scan, .roleLibrary, .about, .profile, .recordings, .memoFiles, .firmware: return nil
    }
  }
}

@MainActor final class NavigationModel: ObservableObject {
  @Published var selectedTab = 0
  @Published var devicePath: [AppRoute] = []
  @Published var minePath: [AppRoute] = []

  /// Remove the entire branch rooted at a deleted device, including any visible child page.
  func reconcileDevices(_ macs: Set<String>) {
    devicePath = validPrefix(devicePath, macs: macs)
    minePath = validPrefix(minePath, macs: macs)
  }
  private func validPrefix(_ path: [AppRoute], macs: Set<String>) -> [AppRoute] {
    Array(path.prefix { route in route.requiredDevice.map(macs.contains) ?? true })
  }
  func returnToDevices() {
    devicePath = []
    selectedTab = 0
  }
  func switchedTab() {
    // Android's switchTab returns to the chosen root instead of resurrecting an old detail page.
    devicePath = []
    minePath = []
  }
}

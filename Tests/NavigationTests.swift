import XCTest
@testable import SiBoEarbuds

final class NavigationTests: XCTestCase {
  private let first = "11:22:33:44:55:66"
  private let second = "22:33:44:55:66:77"

  @MainActor func testRemovingDeviceDropsDetailAndAllChildren() {
    let navigation = NavigationModel()
    let pages: [AppRoute] = [.deviceSettings(first), .pairing(first), .voice(first), .aiSettings(first),
      .aiHistory(first), .recordings(first), .deviceFiles(first), .firmware(first)]
    for page in pages {
      navigation.devicePath = [.device(first), page]
      navigation.reconcileDevices([second])
      XCTAssertEqual(navigation.devicePath, [], "Deleted device left a page in the stack: \(page)")
    }
  }
  @MainActor func testRemovingOtherDevicePreservesCurrentPage() {
    let navigation = NavigationModel()
    navigation.devicePath = [.device(first), .aiSettings(first)]
    navigation.reconcileDevices([first])
    XCTAssertEqual(navigation.devicePath, [.device(first), .aiSettings(first)])
  }
  @MainActor func testReconcilePreservesValidPrefixAndIndependentCloudPages() {
    let navigation = NavigationModel()
    navigation.devicePath = [.scan, .device(first), .deviceSettings(first)]
    navigation.minePath = [.recordings(nil)]
    navigation.reconcileDevices([])
    XCTAssertEqual(navigation.devicePath, [.scan])
    XCTAssertEqual(navigation.minePath, [.recordings(nil)])
  }
  @MainActor func testReturnToDeviceListAndTabSwitchResetNavigation() {
    let navigation = NavigationModel()
    navigation.devicePath = [.device(first), .deviceSettings(first)]
    navigation.minePath = [.firmware(nil)]
    navigation.selectedTab = 1
    navigation.returnToDevices()
    XCTAssertEqual(navigation.selectedTab, 0)
    XCTAssertTrue(navigation.devicePath.isEmpty)
    navigation.switchedTab()
    XCTAssertTrue(navigation.minePath.isEmpty)
  }
  @MainActor func testDemoUnbindRemovesOnlySelectedDevice() async throws {
    let app = AppModel()
    XCTAssertTrue(app.store.isDemo)
    app.store.upsert(SavedDevice(mac: second, pid: "EARP01"))
    try await app.removeDevice(first, reset: false)
    XCTAssertNil(app.store.device(first))
    XCTAssertNil(app.store.snapshots[first])
    XCTAssertNotNil(app.store.device(second))
  }
  @MainActor func testDemoFactoryResetRemovesDeviceWithoutCloudOrHardware() async throws {
    let app = AppModel()
    try await app.removeDevice(first, reset: true)
    XCTAssertTrue(app.store.devices.isEmpty)
    XCTAssertTrue(app.store.snapshots.isEmpty)
    XCTAssertTrue(app.cloud.tokenValue.isEmpty)
  }
}

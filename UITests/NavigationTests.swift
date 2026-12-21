import XCTest

final class NavigationTests: XCTestCase {
  private let device = "智能耳机 Pro（演示）"
  @MainActor private func launch(_ extra: [String] = []) -> XCUIApplication {
    let app = XCUIApplication()
    app.launchArguments = ["--ui-demo"] + extra
    app.launch()
    XCTAssertTrue(app.buttons["device-switcher"].waitForExistence(timeout: 10))
    return app
  }
  @MainActor private func openSettings(_ app: XCUIApplication) {
    app.buttons["device-settings"].tap()
    XCTAssertTrue(app.staticTexts["关于设备"].waitForExistence(timeout:5))
    XCTAssertFalse(app.tabBars.buttons["我的"].isHittable)
    app.staticTexts["关于设备"].tap()
    XCTAssertTrue(app.staticTexts["设备名称"].waitForExistence(timeout: 5))
  }
  @MainActor private func reveal(_ element: XCUIElement, app: XCUIApplication) {
    for _ in 0..<6 {
      if element.exists && element.isHittable { return }
      app.swipeUp()
    }
    XCTAssertTrue(element.isHittable)
  }
  @MainActor private func capture(_ name: String) {
    let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
    attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
  }
  @MainActor private func assertReturnedToList(_ app: XCUIApplication, empty: Bool = true) {
    XCTAssertTrue(app.buttons["device-switcher"].waitForExistence(timeout: 5))
    XCTAssertFalse(app.staticTexts["设备记录不存在"].exists)
    XCTAssertEqual(app.buttons["device-settings"].exists,!empty)
    XCTAssertTrue(app.tabBars.buttons["设备"].isHittable)
    XCTAssertTrue(app.tabBars.buttons["我的"].isHittable)
    if empty { XCTAssertTrue(app.staticTexts["添加你的第一个设备"].exists) }
    XCTAssertEqual(app.scrollViews.firstMatch.frame.width, app.windows.firstMatch.frame.width, accuracy: 1)
  }
  @MainActor func testUnbindLastDeviceReturnsDirectlyToEmptyList() {
    let app = launch()
    openSettings(app)
    let unbind = app.buttons["解绑设备"]; reveal(unbind, app: app); unbind.tap()
    app.alerts.buttons["确认解绑"].tap()
    assertReturnedToList(app)
    capture("13-解绑后返回设备列表")
    app.buttons["添加设备"].tap()
    XCTAssertTrue(app.staticTexts["没找到设备"].waitForExistence(timeout: 5))
    XCTAssertEqual(app.scrollViews.firstMatch.frame.width, app.windows.firstMatch.frame.width, accuracy: 1)
  }
  @MainActor func testOtherEndRemovalNoticeIsConsumedAndDoesNotRemainOnHome() {
    let app = XCUIApplication()
    app.launchArguments = ["--ui-demo", "--ui-other-end-removal"]
    app.launch()
    let message = "耳机「智能耳机 Pro（演示）」已在其他端移除"
    let alert = app.alerts["提示"]
    XCTAssertTrue(alert.waitForExistence(timeout:10))
    XCTAssertTrue(alert.staticTexts[message].exists)
    alert.buttons["知道了"].tap()
    XCTAssertTrue(app.staticTexts["添加你的第一个设备"].waitForExistence(timeout:5))
    XCTAssertFalse(app.staticTexts[message].exists)
    app.tabBars.buttons["我的"].tap()
    app.tabBars.buttons["设备"].tap()
    XCUIDevice.shared.press(.home)
    app.activate()
    XCTAssertTrue(app.staticTexts["添加你的第一个设备"].waitForExistence(timeout:5))
    XCTAssertFalse(app.alerts["提示"].exists)
    XCTAssertFalse(app.staticTexts[message].exists)
    XCTAssertFalse(app.staticTexts["耳机已在其他端移除"].exists)
  }
  @MainActor func testOfflineUnbindPreservesOtherDevice() {
    let app = launch(["--ui-two-devices", "--ui-offline"])
    openSettings(app)
    let unbind = app.buttons["解绑设备"]; reveal(unbind, app: app); unbind.tap()
    app.alerts.buttons["确认解绑"].tap()
    assertReturnedToList(app, empty: false)
    XCTAssertEqual(app.buttons["device-switcher"].label,"智能耳机（演示）")
    capture("14-解绑后保留其他设备")
  }
  @MainActor func testFactoryResetReturnsToDeviceListAndCancelPreservesDevice() {
    let app = launch()
    openSettings(app)
    let reset = app.buttons["恢复出厂设置"]; reveal(reset, app: app); reset.tap()
    app.alerts.buttons["取消"].tap()
    XCTAssertTrue(reset.exists)
    reset.tap()
    app.alerts.buttons["确认恢复"].tap()
    assertReturnedToList(app)
    capture("15-恢复出厂后返回设备列表")
  }
  @MainActor func testScanSuccessPopsScanInsteadOfPushingAnotherDevicePage() {
    let app = launch(["--ui-empty", "--ui-nearby"])
    app.buttons["添加设备"].tap()
    XCTAssertTrue(app.staticTexts["找到这些设备"].waitForExistence(timeout: 5))
    app.staticTexts["添加"].tap()
    assertReturnedToList(app, empty: false)
    XCTAssertEqual(app.buttons["device-switcher"].label,device)
    capture("16-扫描添加后返回设备列表")
  }
  @MainActor func testNativeTabsAndRecordingsEmptyFilter() {
    let app = launch()
    app.tabBars.buttons["我的"].tap()
    XCTAssertTrue(app.staticTexts["个人信息"].firstMatch.waitForExistence(timeout: 5))
    capture("17-系统TabBar")
    app.staticTexts["通话录音"].tap()
    XCTAssertTrue(app.staticTexts["通话录音（演示）.mp3"].waitForExistence(timeout: 5))
    app.buttons["本地"].tap()
    XCTAssertTrue(app.staticTexts["还没有本地录音"].exists)
    XCTAssertEqual(app.scrollViews.firstMatch.frame.width, app.windows.firstMatch.frame.width, accuracy: 1)
    capture("18-本地录音空状态")
    app.navigationBars.buttons.element(boundBy: 0).tap()
    app.tabBars.buttons["设备"].tap()
    app.tabBars.buttons["我的"].tap()
    XCTAssertTrue(app.staticTexts["个人信息"].firstMatch.exists)
    XCTAssertFalse(app.staticTexts["录音文件"].exists)
  }
  @MainActor func testFriendUnpairNeedsConfirmationEvenWhenPeerOffline() {
    let app = launch(["--ui-paired-friend"])
    app.buttons["feature-好友对讲"].tap()
    app.staticTexts["好友配对"].tap()
    let button = app.buttons["unpair-button"]
    XCTAssertTrue(button.waitForExistence(timeout: 5))
    reveal(button, app: app)
    XCTAssertTrue(app.staticTexts["已和小明配对"].exists)
    XCTAssertTrue(app.staticTexts["对方离线"].exists)
    XCTAssertTrue(button.isEnabled)
    button.tap()
    let alert = app.alerts["解除配对？"]
    XCTAssertTrue(alert.waitForExistence(timeout: 3))
    alert.buttons["取消"].tap()
    XCTAssertTrue(app.staticTexts["已和小明配对"].exists)
    button.tap()
    alert.buttons["解除"].tap()
    XCTAssertTrue(app.staticTexts["未配对"].waitForExistence(timeout: 5))
    XCTAssertFalse(button.exists)
  }
  @MainActor func testInviteSheetKeepsCodeWhenSharingAndDismissesCleanly() {
    let app = launch()
    app.buttons["feature-好友对讲"].tap()
    app.staticTexts["好友配对"].tap()
    let generate = app.buttons["生成绑定码"]; reveal(generate, app: app); generate.tap()
    XCTAssertTrue(app.staticTexts["701026"].waitForExistence(timeout: 5))
    capture("19-绑定码弹层")
    app.buttons["复制"].tap()
    XCTAssertTrue(app.staticTexts["701026"].exists)
    app.buttons["分享"].tap()
    XCTAssertTrue(app.otherElements["ActivityListView"].waitForExistence(timeout: 5) || app.buttons["关闭"].exists)
    capture("20-绑定码系统分享")
  }
  @MainActor func testAISearchEmptyStateAndUnsavedChangesConfirmation() {
    let app = launch()
    app.buttons["feature-AI 对话"].tap()
    let settings = app.staticTexts["AI 设置"]; reveal(settings, app: app); settings.tap()
    XCTAssertTrue(app.buttons["大模型"].waitForExistence(timeout: 5))
    app.buttons["大模型"].tap()
    let search = app.searchFields.firstMatch
    XCTAssertTrue(search.waitForExistence(timeout: 5)); search.tap(); search.typeText("no-such-model")
    XCTAssertTrue(app.staticTexts["没有匹配的选项"].waitForExistence(timeout: 5))
    capture("21-AI搜索无结果")
    app.buttons["ai-choice-close"].tap()
    app.buttons["大模型"].tap()
    app.staticTexts["DeepSeek"].tap()
    XCTAssertTrue(app.staticTexts["有修改尚未保存"].waitForExistence(timeout: 5))
    app.navigationBars.buttons.element(boundBy: 0).tap()
    XCTAssertTrue(app.alerts["放弃未保存的修改？"].waitForExistence(timeout: 5))
    capture("22-AI未保存返回确认")
    app.alerts.buttons["继续编辑"].tap()
    XCTAssertTrue(app.buttons["保存设置"].isEnabled)
    app.navigationBars.buttons.element(boundBy: 0).tap()
    app.alerts.buttons["放弃修改"].tap()
    XCTAssertTrue(app.staticTexts["AI 设置"].waitForExistence(timeout: 5))
  }
  @MainActor func testRetentionSheetSaveRemainsReachableOnSmallScreen() {
    let app = launch()
    app.tabBars.buttons["我的"].tap()
    app.staticTexts["通话录音"].tap()
    XCTAssertTrue(app.staticTexts["通话录音（演示）.mp3"].waitForExistence(timeout: 5))
    app.staticTexts["更改"].tap()
    XCTAssertTrue(app.staticTexts["云端保留时长"].waitForExistence(timeout: 5))
    app.buttons["72 小时"].tap()
    let save = app.buttons["保存设置"]
    reveal(save, app: app)
    capture("23-录音保留时长弹层")
    save.tap()
    XCTAssertTrue(app.staticTexts["云端保留 72 小时"].waitForExistence(timeout: 5))
  }
}

import XCTest

final class ScreenTests: XCTestCase {
  private func screenshot(_ name: String) {
    let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
    attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
  }
  @MainActor func testDeviceSettingsAIAndVoicePages() {
    let app = XCUIApplication(); app.launchArguments = ["--ui-demo"]; app.launch()
    XCTAssertTrue(app.staticTexts["我的设备"].waitForExistence(timeout: 15))
    screenshot("01-设备列表")
    app.staticTexts["智能耳机 Pro（演示）"].firstMatch.tap()
    XCTAssertTrue(app.descendants(matching:.any)["pairing-open"].waitForExistence(timeout: 5))
    screenshot("02-设备详情")
    app.buttons["device-settings"].tap()
    XCTAssertTrue(app.staticTexts["设备名称"].waitForExistence(timeout: 5))
    screenshot("03-设备设置")
    app.navigationBars.buttons.element(boundBy: 0).tap()
    app.swipeUp()
    app.staticTexts["AI 设置"].firstMatch.tap()
    XCTAssertTrue(app.staticTexts["你的专属 AI"].waitForExistence(timeout: 5))
    screenshot("04-AI设置")
    app.buttons["大模型"].firstMatch.tap()
    XCTAssertTrue(app.searchFields.firstMatch.waitForExistence(timeout: 5))
    screenshot("05-模型搜索")
    app.buttons["ai-choice-close"].tap()
    app.navigationBars.buttons.element(boundBy: 0).tap()
    app.staticTexts["当前通道"].firstMatch.tap()
    XCTAssertTrue(app.staticTexts["对讲中继"].waitForExistence(timeout: 5))
    screenshot("06-语音通道")
  }
  @MainActor func testMineRecordingsAndFirmwarePages() {
    let app = XCUIApplication(); app.launchArguments = ["--ui-demo"]; app.launch()
    app.tabBars.buttons["我的"].tap()
    XCTAssertTrue(app.staticTexts["个人信息"].firstMatch.waitForExistence(timeout: 5))
    screenshot("07-我的")
    app.staticTexts["通话录音"].tap()
    XCTAssertTrue(app.staticTexts["通话录音（演示）.mp3"].waitForExistence(timeout: 5))
    screenshot("08-录音列表")
    app.staticTexts["通话录音（演示）.mp3"].tap()
    XCTAssertTrue(app.staticTexts["已无可下载文件"].waitForExistence(timeout: 5))
    screenshot("09-录音详情")
    app.navigationBars.buttons.element(boundBy: 0).tap()
    app.navigationBars.buttons.element(boundBy: 0).tap()
    app.swipeUp()
    app.staticTexts["杰理 OTA"].firstMatch.tap()
    XCTAssertTrue(app.staticTexts["从电脑传送固件"].waitForExistence(timeout: 5))
    screenshot("10-固件升级")
  }
  @MainActor func testProfileLogoutAndDirectUsePreserveLocalDevices() {
    let app = XCUIApplication(); app.launchArguments = ["--ui-demo"]; app.launch()
    app.tabBars.buttons["我的"].tap()
    app.staticTexts["个人信息"].tap()
    XCTAssertTrue(app.staticTexts["账号"].firstMatch.waitForExistence(timeout:5))
    XCTAssertFalse(app.staticTexts["账号凭证"].exists)
    app.buttons["退出登录"].tap(); app.alerts.buttons["退出"].tap()
    XCTAssertTrue(app.buttons["直接使用"].waitForExistence(timeout:5))
    app.buttons["直接使用"].tap()
    XCTAssertTrue(app.tabBars.buttons["设备"].waitForExistence(timeout:5))
    app.tabBars.buttons["设备"].tap()
    XCTAssertTrue(app.staticTexts["智能耳机 Pro（演示）"].exists)
  }
  @MainActor func testModernFirmwareSettingsFollowReportedDPs() {
    let app = XCUIApplication(); app.launchArguments = ["--ui-demo","--ui-modern-firmware"]; app.launch()
    app.staticTexts["智能耳机 Pro（演示）"].tap()
    XCTAssertTrue(app.switches["好友对讲"].waitForExistence(timeout:5))
    app.switches["好友对讲"].tap()
    XCTAssertTrue(app.alerts["关闭好友对讲？"].waitForExistence(timeout:5))
    app.alerts.buttons["关闭"].tap()
    let switchedOff = XCTNSPredicateExpectation(predicate:NSPredicate(format:"value == %@","0"),object:app.switches["好友对讲"])
    XCTAssertEqual(XCTWaiter.wait(for:[switchedOff],timeout:5),.completed)
    app.switches["call-recording-switch"].tap()
    XCTAssertTrue(app.alerts["打开通话录音？"].waitForExistence(timeout:5))
    app.alerts.buttons["开启"].tap()
    app.swipeUp()
    XCTAssertTrue(app.staticTexts["通话时手势"].exists)
    app.staticTexts["对话服务器"].tap()
    app.buttons["京东 JoyInside"].tap()
    XCTAssertTrue(app.staticTexts["京东 JoyInside"].exists)
    XCTAssertFalse(app.buttons["关闭"].exists)
    XCTAssertFalse(app.descendants(matching:.any)["ai-settings-open"].isEnabled)
    app.swipeUp()
    XCTAssertTrue(app.switches["通话降噪"].exists)
    XCTAssertFalse(app.switches["通话降噪"].isEnabled)
  }
  @MainActor func testDeleteAccountConfirmationAndLocalDeviceCleanup() {
    let app = XCUIApplication(); app.launchArguments = ["--ui-demo"]; app.launch()
    app.tabBars.buttons["我的"].tap(); app.staticTexts["个人信息"].tap()
    app.buttons["account-delete-open"].tap()
    let password = app.secureTextFields["account-delete-password"]
    XCTAssertTrue(password.waitForExistence(timeout:5))
    XCTAssertFalse(app.buttons["account-delete-submit"].isEnabled)
    password.tap(); password.typeText("test-password")
    app.buttons["account-delete-submit"].tap()
    XCTAssertTrue(app.alerts["确认注销账号？"].waitForExistence(timeout:5))
    app.alerts.buttons["取消"].tap()
    XCTAssertTrue(password.exists)
    app.buttons["account-delete-submit"].tap(); app.alerts.buttons["确认注销"].tap()
    XCTAssertTrue(app.buttons["直接使用"].waitForExistence(timeout:10))
    XCTAssertTrue(app.staticTexts["account-deletion-result"].exists)
    app.buttons["直接使用"].tap()
    XCTAssertTrue(app.staticTexts["添加你的第一个设备"].waitForExistence(timeout:5))
  }
  @MainActor func testTemporaryAccountMustSetPasswordBeforeDeletion() {
    let app = XCUIApplication(); app.launchArguments = ["--ui-demo","--ui-no-password"]; app.launch()
    app.tabBars.buttons["我的"].tap(); app.staticTexts["个人信息"].tap()
    app.buttons["account-delete-open"].tap()
    XCTAssertTrue(app.buttons["account-delete-set-password"].waitForExistence(timeout:5))
    XCTAssertFalse(app.buttons["account-delete-submit"].exists)
    app.buttons["account-delete-set-password"].tap()
    app.secureTextFields["新密码（8～64 位）"].tap(); app.secureTextFields["新密码（8～64 位）"].typeText("new-password")
    app.secureTextFields["再次输入新密码"].tap(); app.secureTextFields["再次输入新密码"].typeText("new-password")
    app.buttons["保存"].tap()
    XCTAssertTrue(app.secureTextFields["account-delete-password"].waitForExistence(timeout:5))
    XCTAssertFalse(app.buttons["account-delete-submit"].isEnabled)
  }
  @MainActor func testEmptyDeviceAndScanPages() {
    let app = XCUIApplication(); app.launchArguments = ["--ui-demo", "--ui-empty"]; app.launch()
    XCTAssertTrue(app.staticTexts["添加你的第一个设备"].waitForExistence(timeout: 5))
    screenshot("11-空设备列表")
    app.buttons["添加设备"].tap()
    XCTAssertTrue(app.staticTexts["没找到设备"].waitForExistence(timeout: 5))
    screenshot("12-扫描空状态")
  }
  @MainActor func testMissingBatteryShowsWaitingWithoutCopyingOtherEar() {
    let app = XCUIApplication(); app.launchArguments = ["--ui-demo", "--ui-battery-missing-left"]; app.launch()
    XCTAssertTrue(app.staticTexts["我的设备"].waitForExistence(timeout: 10))
    app.staticTexts["智能耳机 Pro（演示）"].firstMatch.tap()
    XCTAssertTrue(app.staticTexts["待上报"].waitForExistence(timeout: 5))
    XCTAssertEqual(app.staticTexts.matching(identifier: "91%").count, 1)
    XCTAssertFalse(app.staticTexts["0%"].exists)
    XCTAssertFalse(app.staticTexts["部分耳机电量尚未上报，已自动补读；可下拉刷新。"].exists)
    screenshot("24-无有效电量显示待上报")
  }
  @MainActor func testExplicitOfflineBatteryUsesProtocolMeaningWithoutSwappingSides() {
    let app = XCUIApplication(); app.launchArguments = ["--ui-demo", "--ui-battery-offline-left"]; app.launch()
    XCTAssertTrue(app.staticTexts["我的设备"].waitForExistence(timeout: 10))
    app.staticTexts["智能耳机 Pro（演示）"].firstMatch.tap()
    XCTAssertTrue(app.staticTexts["待上报"].waitForExistence(timeout: 5))
    XCTAssertEqual(app.staticTexts.matching(identifier: "91%").count, 1)
    XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "双耳已连接").firstMatch.exists)
    XCTAssertFalse(app.staticTexts["未连接"].exists)
    screenshot("27-明确离线与左右字段对应")
  }
  @MainActor func testBLETimeoutShowsDisconnectedLabelsAndHidesCachedPercentages() {
    let app = XCUIApplication(); app.launchArguments = ["--ui-demo", "--ui-connection-timeout"]; app.launch()
    XCTAssertTrue(app.staticTexts["我的设备"].waitForExistence(timeout: 10))
    app.staticTexts["智能耳机 Pro（演示）"].firstMatch.tap()
    XCTAssertTrue(app.staticTexts["蓝牙连接超时，请确认耳机已开机并靠近手机后重试"].waitForExistence(timeout: 5))
    for text in ["对方在线", "已开启", "双耳状态未知", "手机状态未知", "网络状态未知"] {
      XCTAssertFalse(app.staticTexts[text].exists, text)
    }
    for text in ["双耳未连接", "手机未连接", "网络未连接"] {
      let chip = app.descendants(matching: .any).matching(identifier: text).firstMatch
      XCTAssertTrue(chip.exists, text)
      XCTAssertEqual(chip.value as? String, "未确认当前状态", text)
    }
    for text in ["双耳已连接", "手机已连接", "已联网"] {
      XCTAssertFalse(app.descendants(matching: .any).matching(identifier: text).firstMatch.exists)
    }
    XCTAssertFalse(app.staticTexts["84%"].exists)
    XCTAssertFalse(app.staticTexts["76%"].exists)
    XCTAssertEqual(app.staticTexts.matching(identifier: "待上报").count, 2)
    for text in ["双耳待确认", "手机待确认", "网络待确认"] {
      XCTAssertFalse(app.descendants(matching: .any).matching(identifier: text).firstMatch.exists)
    }
    screenshot("25-连接失败显示未连接")
    let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
    let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    from.press(forDuration: 0.1, thenDragTo: to)
    XCTAssertTrue(app.staticTexts["连接后可用"].exists)
    XCTAssertEqual(app.switches.firstMatch.value as? String, "0")
    screenshot("26-断开后功能状态")
  }
}

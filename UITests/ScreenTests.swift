import XCTest

final class ScreenTests: XCTestCase {
  private func screenshot(_ name: String) {
    let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
    attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
  }
  @MainActor func testDeviceSettingsAIAndVoicePages() {
    let app = XCUIApplication(); app.launchArguments = ["--ui-demo"]; app.launch()
    XCTAssertTrue(app.buttons["device-switcher"].waitForExistence(timeout: 15))
    XCTAssertFalse(app.buttons["feature-会议录音"].exists)
    screenshot("01-设备首页")
    app.buttons["device-switcher"].tap()
    XCTAssertTrue(app.staticTexts["切换设备"].waitForExistence(timeout:5))
    screenshot("02-设备切换")
    app.staticTexts["智能耳机 Pro（演示）"].firstMatch.tap()
    app.buttons["device-settings"].tap()
    XCTAssertTrue(app.staticTexts["关于设备"].waitForExistence(timeout:5))
    XCTAssertFalse(app.staticTexts["耳机音效"].exists)
    screenshot("03-设备设置")
    app.staticTexts["当前通道"].firstMatch.tap()
    XCTAssertTrue(app.staticTexts["对讲中继"].waitForExistence(timeout:5))
    screenshot("06-语音通道")
    back(app); back(app)
    app.buttons["feature-AI 对话"].tap()
    app.staticTexts["AI 设置"].firstMatch.tap()
    XCTAssertTrue(app.staticTexts["你的专属 AI"].waitForExistence(timeout: 5))
    screenshot("04-AI设置")
    app.buttons["大模型"].firstMatch.tap()
    XCTAssertTrue(app.searchFields.firstMatch.waitForExistence(timeout: 5))
    screenshot("05-模型搜索")
    app.buttons["ai-choice-close"].tap()
  }
  @MainActor func testDoitHistoryFromChatAndSettings() {
    let app = XCUIApplication()
    app.launchArguments = ["--ui-demo", "--ui-modern-firmware"]
    app.launch()
    let chat = app.buttons["feature-AI 对话"]
    XCTAssertTrue(chat.waitForExistence(timeout: 15))
    chat.tap()
    let history = app.staticTexts["对话记录"].firstMatch
    let question = app.staticTexts["今天有什么学习建议？"]
    let answer = app.staticTexts["每天留出一点时间，选一个感兴趣的问题，动手试一试。"]
    XCTAssertTrue(history.waitForExistence(timeout: 5))
    history.tap()
    XCTAssertTrue(question.waitForExistence(timeout: 5))
    XCTAssertTrue(answer.exists)
    app.buttons["刷新"].firstMatch.tap()
    XCTAssertTrue(question.waitForExistence(timeout: 5))
    back(app)
    app.staticTexts["AI 设置"].firstMatch.tap()
    XCTAssertTrue(app.staticTexts["你的专属 AI"].waitForExistence(timeout: 5))
    if !history.isHittable { app.swipeUp() }
    history.tap()
    XCTAssertTrue(question.waitForExistence(timeout: 5))
    XCTAssertTrue(answer.exists)
  }
  @MainActor private func back(_ app: XCUIApplication) {
    app.navigationBars.buttons.element(boundBy:0).tap()
  }
  @MainActor func testDeveloperServerSwitchRequiresConfirmation() {
    let app = XCUIApplication()
    app.launchArguments = ["--ui-demo"]
    app.launchEnvironment["SIBO_TEST_API_BASE"] = "https://test.example.org"
    app.launch()
    app.tabBars.buttons["我的"].tap()
    let about = app.descendants(matching:.any)["mine-about"].firstMatch
    if !about.isHittable { app.swipeUp() }
    about.tap()
    let title = app.descendants(matching:.any)["about-title"].firstMatch
    XCTAssertTrue(title.waitForExistence(timeout:5))
    title.tap(withNumberOfTaps:10,numberOfTouches:1)
    let option = app.buttons["切换到测试服务器"]
    XCTAssertTrue(option.waitForExistence(timeout:5))
    option.tap()
    let alert = app.alerts["切换到测试服务器？"]
    XCTAssertTrue(alert.waitForExistence(timeout:5))
    alert.buttons["取消"].tap()
    XCTAssertFalse(app.buttons["取消切换"].exists)
    XCTAssertTrue(app.staticTexts["版本号"].exists)
  }
  @MainActor func testParallelUpgradeIsExplicitAndOffByDefault() {
    let app = XCUIApplication()
    app.launchArguments = ["--ui-demo","--ui-modern-firmware"]
    app.launch()
    XCTAssertTrue(app.buttons["device-settings"].waitForExistence(timeout: 15))
    app.buttons["device-settings"].tap()
    let deviceInfo = app.staticTexts["关于设备"].firstMatch
    XCTAssertTrue(deviceInfo.waitForExistence(timeout: 5))
    deviceInfo.tap()
    let firmware = app.staticTexts["固件升级"].firstMatch
    if !firmware.isHittable { app.swipeUp() }
    firmware.tap()
    let toggle = app.switches["双耳并行升级"].firstMatch
    XCTAssertTrue(toggle.waitForExistence(timeout: 5))
    XCTAssertEqual(toggle.value as? String,"0")
    toggle.tap()
    XCTAssertTrue(app.staticTexts["杰理 iOS SDK 未正式支持并行升级。中断后可能需要逐只恢复，请保持 App 在前台。"].waitForExistence(timeout: 5))
    back(app)
    firmware.tap()
    XCTAssertEqual(toggle.value as? String,"0")
  }
  @MainActor func testInterruptedOTAOffersRecoveryOnlyOnce() {
    let app = XCUIApplication()
    app.launchArguments = ["--ui-demo","--ui-loader"]
    app.launch()
    let alert = app.alerts["发现待升级的耳机"]
    XCTAssertTrue(alert.waitForExistence(timeout:12))
    alert.buttons["去升级"].tap()
    XCTAssertTrue(app.staticTexts["发现待升级耳机"].waitForExistence(timeout:5))
    XCTAssertFalse(app.switches["双耳并行升级"].exists)
    back(app)
    XCTAssertTrue(app.buttons["device-settings"].waitForExistence(timeout:5))
    XCTAssertFalse(alert.exists)
  }
  @MainActor func testDynamicSettingsWriteAndNativeFallback() {
    let app = XCUIApplication()
    app.launchArguments = ["--ui-demo","--ui-modern-firmware"]
    app.launchEnvironment["UI_TEST_SETTINGS_PANEL"] = #"""
    {"format":1,"products":["EARP02"],"dps":{"voice":{"type":"bool","access":"rw","id":90}},
     "pages":{"settings":{"root":{"type":"column","children":[
       {"type":"text","props":{"text":{"$":["?",["g",["v","dp"],"voice"],"语音已开","语音已关"]}}},
       {"type":"switch","props":{"label":"面板语音开关","value":{"$":["g",["v","dp"],"voice"]}},
        "on":{"change":[{"do":"dp.set","args":{"dp":"voice","value":{"$":["g",["v","event"],"value"]}}}]}}
     ]}}}}
    """#
    app.launch()
    XCTAssertTrue(app.buttons["device-settings"].waitForExistence(timeout:15))
    app.buttons["device-settings"].tap()
    XCTAssertTrue(app.staticTexts["语音已开"].waitForExistence(timeout:5))
    app.switches["面板语音开关"].firstMatch.tap()
    XCTAssertTrue(app.staticTexts["语音已关"].waitForExistence(timeout:5))
    app.buttons["使用原生设置"].tap()
    XCTAssertTrue(app.staticTexts["关于设备"].waitForExistence(timeout:5))
  }
  @MainActor func testAccountAvatarAndBackgroundConnection() {
    let app = XCUIApplication()
    app.launchArguments = ["--ui-demo"]; app.launch()
    app.tabBars.buttons["我的"].tap()
    let toggle = app.switches["后台连接"]
    XCTAssertTrue(toggle.waitForExistence(timeout:8))
    XCTAssertEqual(toggle.value as? String,"1")
    toggle.tap()
    XCTAssertEqual(toggle.value as? String,"0")
    app.images["账号头像"].firstMatch.tap()
    XCTAssertTrue(app.staticTexts["账号"].firstMatch.waitForExistence(timeout:5))
    back(app)
    XCTAssertEqual(toggle.value as? String,"0")
    toggle.tap()
    app.staticTexts["京东角色管理"].tap()
    XCTAssertTrue(app.buttons["创建角色"].waitForExistence(timeout:5))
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
    XCTAssertEqual(app.buttons["device-switcher"].label,"智能耳机 Pro（演示）")
  }
  @MainActor func testModernFirmwareSettingsFollowReportedDPs() {
    let app = XCUIApplication(); app.launchArguments = ["--ui-demo","--ui-modern-firmware"]; app.launch()
    for name in ["AI 对话","通话录音","会议录音","好友对讲"] {
      XCTAssertTrue(app.buttons["feature-" + name].waitForExistence(timeout:5))
    }
    screenshot("28-四张功能卡片")
    app.buttons["feature-好友对讲"].tap()
    app.buttons["呼叫"].tap()
    app.buttons["挂断"].tap()
    app.switches["好友对讲"].tap()
    XCTAssertTrue(app.alerts["关闭好友对讲？"].waitForExistence(timeout:5))
    app.alerts.buttons["关闭"].tap()
    // 等待异步写入的界面结果，避免在确认框收起动画期间采到旧按钮。
    let hidden = XCTNSPredicateExpectation(predicate:NSPredicate(format:"exists == false"),object:app.buttons["呼叫"])
    XCTAssertEqual(XCTWaiter.wait(for:[hidden],timeout:5),.completed)
    XCTAssertEqual(app.switches["好友对讲"].value as? String,"0")
    back(app)
    app.buttons["feature-通话录音"].tap()
    XCTAssertTrue(app.staticTexts["通话中，当前未录音"].waitForExistence(timeout:5))
    app.buttons["开始录音"].tap()
    XCTAssertTrue(app.staticTexts["通话中"].waitForExistence(timeout:5))
    app.buttons["停止录音"].tap()
    XCTAssertTrue(app.staticTexts["通话中，当前未录音"].waitForExistence(timeout:5))
    app.switches["通话自动录音"].tap()
    XCTAssertTrue(app.alerts["开启自动录音？"].waitForExistence(timeout:5))
    app.alerts.buttons["开启"].tap()
    XCTAssertTrue(app.switches["通话降噪"].isEnabled)
    back(app)
    app.buttons["feature-AI 对话"].tap()
    app.switches["实时对话"].tap()
    app.buttons["开始对话"].tap()
    app.buttons["结束对话"].tap()
    app.staticTexts["对话服务器"].tap()
    app.buttons["京东 JoyInside"].tap()
    XCTAssertTrue(app.staticTexts["京东角色"].waitForExistence(timeout:5))
    XCTAssertFalse(app.staticTexts["AI 设置"].exists)
  }
  @MainActor func testMemoEQAndDeviceSwitch() {
    let app = XCUIApplication()
    app.launchArguments = ["--ui-demo","--ui-modern-firmware","--ui-two-devices"]; app.launch()
    app.buttons["feature-会议录音"].tap()
    app.buttons["开始录音"].tap()
    XCTAssertTrue(app.buttons["停止录音"].waitForExistence(timeout:5))
    screenshot("29-会议录音")
    app.buttons["停止录音"].tap()
    app.buttons["全部录音"].tap()
    XCTAssertTrue(app.staticTexts["还没有录音文件"].waitForExistence(timeout:5))
    XCTAssertFalse(app.staticTexts["通话录音（演示）.mp3"].exists)
    back(app); back(app)
    app.buttons["device-settings"].tap()
    app.staticTexts["耳机音效"].tap()
    app.switches["手机 EQ"].tap()
    app.buttons["摇滚"].tap()
    app.buttons["自定义"].tap()
    XCTAssertTrue(app.buttons["重置"].waitForExistence(timeout:5))
    screenshot("30-自定义EQ")
    back(app); back(app)
    app.buttons["device-switcher"].tap()
    app.staticTexts["智能耳机（演示）"].tap()
    XCTAssertTrue(app.buttons["feature-AI 对话"].waitForExistence(timeout:5))
    XCTAssertFalse(app.buttons["feature-会议录音"].exists)
    XCTAssertEqual(app.buttons["device-switcher"].label,"智能耳机（演示）")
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
    XCTAssertTrue(app.buttons["device-switcher"].waitForExistence(timeout: 10))
    XCTAssertTrue(app.staticTexts["待上报"].waitForExistence(timeout: 5))
    XCTAssertEqual(app.staticTexts.matching(identifier: "91%").count, 1)
    XCTAssertFalse(app.staticTexts["0%"].exists)
    XCTAssertFalse(app.staticTexts["部分耳机电量尚未上报，已自动补读；可下拉刷新。"].exists)
    screenshot("24-无有效电量显示待上报")
  }
  @MainActor func testExplicitOfflineBatteryUsesProtocolMeaningWithoutSwappingSides() {
    let app = XCUIApplication(); app.launchArguments = ["--ui-demo", "--ui-battery-offline-left"]; app.launch()
    XCTAssertTrue(app.buttons["device-switcher"].waitForExistence(timeout: 10))
    XCTAssertTrue(app.staticTexts["待上报"].waitForExistence(timeout: 5))
    XCTAssertEqual(app.staticTexts.matching(identifier: "91%").count, 1)
    XCTAssertTrue(app.staticTexts["device-status"].label.contains("双耳"))
    XCTAssertFalse(app.staticTexts["未连接"].exists)
    screenshot("27-明确离线与左右字段对应")
  }
  @MainActor func testBLETimeoutShowsDisconnectedLabelsAndHidesCachedPercentages() {
    let app = XCUIApplication(); app.launchArguments = ["--ui-demo", "--ui-connection-timeout"]; app.launch()
    XCTAssertTrue(app.buttons["device-switcher"].waitForExistence(timeout: 10))
    XCTAssertTrue(app.staticTexts["蓝牙连接超时，请确认耳机已开机并靠近手机后重试"].waitForExistence(timeout: 5))
    for text in ["对方在线", "已开启", "双耳状态未知", "手机状态未知", "网络状态未知"] {
      XCTAssertFalse(app.staticTexts[text].exists, text)
    }
    XCTAssertEqual(app.staticTexts["device-status"].label,"连接失败")
    XCTAssertTrue(app.buttons["连接"].isEnabled)
    XCTAssertFalse(app.staticTexts["84%"].exists)
    XCTAssertFalse(app.staticTexts["76%"].exists)
    XCTAssertEqual(app.staticTexts.matching(identifier: "待上报").count, 2)
    for text in ["双耳待确认", "手机待确认", "网络待确认"] {
      XCTAssertFalse(app.descendants(matching: .any).matching(identifier: text).firstMatch.exists)
    }
    screenshot("25-连接失败显示未连接")
    app.buttons["feature-通话录音"].tap()
    XCTAssertTrue(app.staticTexts["设备未连接，连上后可用"].waitForExistence(timeout:5))
    XCTAssertFalse(app.switches["通话自动录音"].isEnabled)
    screenshot("26-断开后功能状态")
  }
}

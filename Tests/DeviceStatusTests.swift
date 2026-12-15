import XCTest
import CoreBluetooth
@testable import SiBoEarbuds

final class DeviceStatusTests: XCTestCase {
  @MainActor func testCallReadRepairsMissedStartAndEndWithoutChangingAutomaticSetting() async throws {
    let store = DeviceRepository(demo:true)
    let mac = try XCTUnwrap(store.activeDevice?.mac)
    store.apply(mac,values:[73:.bool(true),74:.enumeration(0),96:.enumeration(0)])
    var inCall = true
    let sync = DeviceStatusSync(earbuds:true,read:{ ids in
      XCTAssertTrue(Set([UInt8(67),73,74,91,96]).isSubset(of:Set(ids ?? [])))
      return [73:.bool(true),74:.enumeration(inCall ? 1 : 0),91:.int(inCall ? 23 : 0),
        96:.enumeration(inCall ? 2 : 0)]
    },apply:{ store.apply(mac,values:$0) },snapshot:{ store.snapshot(mac) })
    XCTAssertTrue(store.snapshot(mac).callStatus(phoneActive:true).contains("手机已接通"))
    try await sync.refreshCall()
    XCTAssertEqual(store.snapshot(mac).callStatus(phoneActive:true),"通话中")
    XCTAssertTrue(EarbudFeature.call.active(store.snapshot(mac)))
    XCTAssertEqual(store.snapshot(mac).values[91]?.number,23)
    inCall = false
    try await sync.refreshCall()
    XCTAssertEqual(store.snapshot(mac).callStatus(phoneActive:false),"未在通话")
    XCTAssertEqual(store.snapshot(mac).flag(73),true)
    XCTAssertFalse(EarbudFeature.call.active(store.snapshot(mac)))
    XCTAssertNil(store.snapshot(mac).recordingSince[74])
  }

  @MainActor func testCallReadAfterPartialReportKeepsManualStopAndEarbudState() async throws {
    var state = DeviceSnapshot()
    state.online = true
    state.values = [67:.enumeration(1),73:.bool(true),74:.enumeration(1),96:.enumeration(2)]
    XCTAssertTrue(DeviceStatusSync.needsCallRead(after:[74:.enumeration(0)],previous:state))
    XCTAssertTrue(DeviceStatusSync.needsCallRead(after:[96:.enumeration(0)],previous:state))
    XCTAssertFalse(DeviceStatusSync.needsCallRead(after:[96:.enumeration(2)],previous:state))
    XCTAssertFalse(DeviceStatusSync.needsCallRead(after:[74:.enumeration(0),96:.enumeration(0)],previous:state))
    XCTAssertFalse(DeviceStatusSync.needsCallRead(after:[65:.int(80)],previous:state))
    let sync = DeviceStatusSync(earbuds:true,read:{ _ in [74:.enumeration(0),96:.enumeration(2)] },
      apply:{ state.values.merge($0) { _,new in new } },snapshot:{ state })
    try await sync.refreshCall()
    XCTAssertEqual(state.flag(73),true)
    XCTAssertEqual(state.callStatus(phoneActive:false),"通话中，当前未录音")
    XCTAssertFalse(EarbudFeature.call.active(state))
    state.values[67] = .enumeration(0); state.values[96] = .enumeration(0)
    XCTAssertTrue(state.callStatus(phoneActive:true).contains("蓝牙未连接"))
  }

  @MainActor func testHangupDuringCallReadFetchesLatestStateOnlyOnce() async throws {
    var state = DeviceSnapshot(); state.online = true
    var reads = 0
    var sync: DeviceStatusSync!
    sync = DeviceStatusSync(earbuds:true,read:{ _ in
      reads += 1
      if reads == 1 {
        try await sync.refreshCall()
        try await sync.refreshCall()
        return [96:.enumeration(2)]
      }
      return [96:.enumeration(0)]
    },apply:{ state.values.merge($0) { _,new in new } },snapshot:{ state })
    try await sync.refreshCall()
    XCTAssertEqual(reads,2)
    XCTAssertEqual(state.values[96]?.number,0)
    sync.stop()
    try await sync.refreshCall()
    XCTAssertEqual(reads,2)
    sync = nil
  }

  @MainActor func testLegacyCallReadDoesNotInventCallState() async throws {
    var state = DeviceSnapshot(); state.online = true
    var reads = [[UInt8]]()
    let sync = DeviceStatusSync(earbuds:true,read:{ ids in
      reads.append(ids ?? [])
      if ids?.contains(96) == true { throw V3Error.device(0x40) }
      return [73:.bool(true),74:.enumeration(0)]
    },apply:{ state.values.merge($0) { _,new in new } },snapshot:{ state })
    try await sync.refreshCall()
    XCTAssertEqual(reads,[DeviceStatusSync.callDPs,[67,73,74]])
    XCTAssertNil(state.values[96])
    XCTAssertEqual(state.callStatus(phoneActive:true),"手机通话中，耳机未上报通话状态")
  }

  func testBluetoothConnectionDoesNotMeanThePhoneCallUsesTheHeadset() {
    var s = DeviceSnapshot()
    s.online = true
    s.values = [67:.enumeration(1),68:.enumeration(1),73:.bool(true),74:.enumeration(0),96:.enumeration(0)]
    XCTAssertEqual(EarbudFeature.call.status(s,phoneActive:false),"自动录音已开启")
    XCTAssertEqual(EarbudFeature.call.status(s,phoneActive:true),"通话未接入耳机")
    XCTAssertTrue(s.callStatus(phoneActive:true).contains("免提"))
    s.values[96] = .enumeration(2)
    XCTAssertFalse(s.awaitingCallAudio(phoneActive:true))
    XCTAssertEqual(s.callStatus(phoneActive:true),"通话中，当前未录音")
    s.values[74] = .enumeration(1)
    XCTAssertTrue(EarbudFeature.call.status(s,phoneActive:true).hasPrefix("正在录"))
    s.values[96] = .enumeration(0)
    XCTAssertFalse(s.awaitingCallAudio(phoneActive:true))
    s.values[74] = .enumeration(0); s.values[96] = nil
    XCTAssertFalse(s.awaitingCallAudio(phoneActive:true))
  }

  func testUnknownOfflineAndZeroPercentAreDistinct() {
    var state = DeviceSnapshot(); state.online = true
    state.values = [64: .int(-1), 65: .int(91), 66: .enumeration(1), 1: .int(91)]
    XCTAssertEqual(state.earBattery(64), .offline)
    XCTAssertEqual(state.earBattery(64).text, "待上报")
    XCTAssertEqual(state.earBattery(65), .level(91))
    state.values.removeValue(forKey: 64)
    XCTAssertEqual(state.earBattery(64), .unknown)
    XCTAssertEqual(state.earBattery(64).text, "待上报")
    state.values[64] = .int(0)
    XCTAssertEqual(state.earBattery(64), .level(0))
    XCTAssertEqual(state.earBattery(64).text, "0%")
    state.values[64] = .int(255)
    XCTAssertEqual(state.earBattery(64), .unknown)
  }
  func testBLEDisconnectPreservesTWSClassicAndPANReportsWithInactiveIndicators() {
    var state = DeviceSnapshot(); state.online = true
    state.values = [64: .int(81), 65: .int(91), 66: .enumeration(1), 67: .enumeration(1),
      68: .enumeration(1), 71: .bool(true), 73: .bool(true), 74: .enumeration(1),
      13: .int(300), 76: .enumeration(6), 79: .enumeration(1)]
    state.resetConnection(status: "连接失败", error: "蓝牙连接超时")
    for id: UInt8 in [66,67,68] {
      XCTAssertEqual(state.flag(id), true)
      XCTAssertFalse(state.indicatorActive(id))
    }
    XCTAssertEqual(state.earBattery(64), .level(81))
    XCTAssertEqual(state.earBattery(65), .level(91))
    XCTAssertNil(state.values[71]); XCTAssertNil(state.values[74])
    XCTAssertEqual(state.values[73], .bool(true))
    XCTAssertEqual(state.values[13], .int(300))
    XCTAssertEqual(state.values[76], .enumeration(6))
  }
  func testNewConnectionDiscardsThePreviousReportsBeforeReadingFreshValues() {
    var state = DeviceSnapshot(); state.online = true
    state.values = [64: .int(81), 65: .int(91), 66: .enumeration(1), 67: .enumeration(1), 68: .enumeration(1), 73: .bool(true)]
    state.resetConnection(status: "正在连接", clearReportedState: true)
    XCTAssertNil(state.flag(66)); XCTAssertNil(state.flag(67)); XCTAssertNil(state.flag(68))
    XCTAssertEqual(state.earBattery(64), .unknown)
    XCTAssertEqual(state.values[73], .bool(true))
  }
  func testCachedConnectionsArePendingUntilBLEAndReportsAreConfirmed() {
    var state = DeviceSnapshot()
    state.values = [66: .enumeration(1), 67: .enumeration(1), 68: .enumeration(1)]
    XCTAssertEqual(state.connectionLabel(66), "双耳未连接")
    XCTAssertEqual(state.connectionLabel(67), "手机未连接")
    XCTAssertEqual(state.connectionLabel(68), "网络未连接")
    state.online = true
    XCTAssertEqual(state.connectionLabel(66), "双耳已连接")
    XCTAssertEqual(state.connectionLabel(67), "手机已连接")
    XCTAssertEqual(state.connectionLabel(68), "已联网")
    state.values[66] = .enumeration(0); state.values[67] = .enumeration(0); state.values[68] = .enumeration(0)
    XCTAssertEqual(state.connectionLabel(66), "双耳未连接")
    XCTAssertEqual(state.connectionLabel(67), "手机未连接")
    XCTAssertEqual(state.connectionLabel(68), "未联网")
    state.values.removeValue(forKey: 66)
    XCTAssertEqual(state.connectionLabel(66), "双耳待确认")
  }
  func testDisconnectedCachedBatteryIsNotPresentedAsCurrentPercentage() {
    var state = DeviceSnapshot(); state.values = [64: .int(100), 65: .int(-1)]
    XCTAssertEqual(state.earBattery(64), .level(100))
    XCTAssertEqual(state.earBattery(65), .offline)
    XCTAssertEqual(state.displayBattery(64).text, "待上报")
    XCTAssertEqual(state.displayBattery(65).text, "待上报")
    state.online = true
    XCTAssertEqual(state.displayBattery(64).text, "100%")
    XCTAssertEqual(state.displayBattery(65).text, "待上报")
  }
  func testProtocolPhoneAndNetworkEnumsAreSeparateFromBLEReadiness() throws {
    var state = DeviceSnapshot(); state.online = true
    state.values = try V3.parseDP(Data([0x43,3,0,1,1, 0x44,3,0,1,0]))
    XCTAssertEqual(state.connectionLabel(67), "手机已连接")
    XCTAssertEqual(state.connectionLabel(68), "未联网")
    state.values.merge(try V3.parseDP(Data([0x43,3,0,1,0, 0x44,3,0,1,1]))) { _, new in new }
    XCTAssertEqual(state.connectionLabel(67), "手机未连接")
    XCTAssertEqual(state.connectionLabel(68), "已联网")
    XCTAssertTrue(state.online)
  }
  func testDP64And65NeverSwapWhenOneEarIsOfflineOrChangesRole() throws {
    var state = DeviceSnapshot()
    let first = try V3.parseDP(Data([0x40,2,0,4,255,255,255,255, 0x41,2,0,4,0,0,0,91, 0x42,3,0,1,1]))
    state.values.merge(first) { _, new in new }
    XCTAssertEqual(state.earBattery(64), .offline)
    XCTAssertEqual(state.earBattery(65), .level(91))
    XCTAssertEqual(state.flag(66), true)
    let rightUpdate = try V3.parseDP(Data([0x41,2,0,4,0,0,0,87]))
    state.values.merge(rightUpdate) { _, new in new }
    XCTAssertEqual(state.earBattery(64), .offline)
    XCTAssertEqual(state.earBattery(65), .level(87))
    let rolesChanged = try V3.parseDP(Data([0x40,2,0,4,0,0,0,87, 0x41,2,0,4,255,255,255,255]))
    state.values.merge(rolesChanged) { _, new in new }
    XCTAssertEqual(state.earBattery(64), .level(87))
    XCTAssertEqual(state.earBattery(65), .offline)
  }
  @MainActor func testExplicitOfflineDoesNotTriggerMissingFieldRecovery() async throws {
    var state = DeviceSnapshot(); state.online = true; var count = 0
    let sync = DeviceStatusSync(earbuds: true, read: { _ in
      count += 1; return [64: .int(-1), 65: .int(91), 66: .enumeration(1), 67: .enumeration(1), 68: .enumeration(1)]
    }, apply: { state.values.merge($0) { _, new in new } }, snapshot: { state }, delay: { _ in await Task.yield() })
    try await sync.refresh(); sync.connected()
    for _ in 0..<30 { await Task.yield() }
    XCTAssertEqual(count, 1)
    XCTAssertEqual(state.earBattery(64), .offline)
    sync.stop()
  }
  @MainActor func testMissingBatteryTriggersExplicitReadAndMergesEachSide() async throws {
    var state = DeviceSnapshot(); var requests: [[UInt8]?] = []
    let sync = DeviceStatusSync(earbuds: true, read: { ids in
      requests.append(ids)
      return ids == nil ? [65: .int(91), 66: .enumeration(1), 67: .enumeration(1), 68: .enumeration(1)] : [64: .int(82)]
    }, apply: { values in state.values.merge(values) { _, new in new } }, snapshot: { state })
    try await sync.refresh()
    XCTAssertEqual(requests.count, 2)
    XCTAssertEqual(requests[1], [64,65,66])
    XCTAssertEqual(state.reportedBattery(64), 82)
    XCTAssertEqual(state.reportedBattery(65), 91)
    sync.stop()
  }
  @MainActor func testRefreshCoalescesAndValidBatteriesDoNotCauseExtraReads() async throws {
    var state = DeviceSnapshot(); var count = 0
    let sync = DeviceStatusSync(earbuds: true, read: { _ in
      count += 1; await Task.yield()
      return [64: .int(0), 65: .int(91), 66: .enumeration(1), 67: .enumeration(1), 68: .enumeration(1)]
    }, apply: { state.values.merge($0) { _, new in new } }, snapshot: { state })
    async let first: Void = sync.refresh()
    async let second: Void = sync.refresh()
    _ = try await (first, second)
    XCTAssertEqual(count, 1)
    sync.stop()
  }
  @MainActor func testPeerReconnectRetriesUntilDelayedBatteryArrives() async throws {
    var state = DeviceSnapshot(); state.online = true
    state.values = [64: .int(82), 66: .enumeration(0), 67: .enumeration(1), 68: .enumeration(1)]
    var count = 0
    let sync = DeviceStatusSync(earbuds: true, read: { ids in
      XCTAssertEqual(ids, [64,65,66]); count += 1
      return count < 2 ? [:] : [65: .int(91)]
    }, apply: { state.values.merge($0) { _, new in new } }, snapshot: { state }, delay: { _ in await Task.yield() })
    sync.connected()
    state.values[66] = .enumeration(1); sync.reported([66: .enumeration(1)])
    for _ in 0..<40 { await Task.yield() }
    XCTAssertEqual(count, 2)
    XCTAssertEqual(state.reportedBattery(65), 91)
    sync.stop()
  }
  @MainActor func testUnavailableBatteryHasBoundedRecoveryAndStopDropsLateReplies() async throws {
    var state = DeviceSnapshot(); state.online = true
    state.values = [65: .int(91), 66: .enumeration(1), 67: .enumeration(1), 68: .enumeration(1)]
    var count = 0
    let sync = DeviceStatusSync(earbuds: true, read: { _ in count += 1; return [:] },
      apply: { state.values.merge($0) { _, new in new } }, snapshot: { state }, delay: { _ in await Task.yield() })
    sync.connected()
    for _ in 0..<50 { await Task.yield() }
    XCTAssertEqual(count, 3)
    sync.reported([:])
    for _ in 0..<10 { await Task.yield() }
    XCTAssertEqual(count, 3)
    sync.stop()
    var applied = false
    var response: CheckedContinuation<[UInt8: DPValue], Never>?
    let late = DeviceStatusSync(earbuds: true, read: { _ in
      await withCheckedContinuation { response = $0 }
    },
      apply: { _ in applied = true }, snapshot: { state })
    let task = Task { try await late.refresh() }
    for _ in 0..<30 { if response != nil { break }; await Task.yield() }
    XCTAssertNotNil(response)
    late.stop()
    response?.resume(returning: [64: .int(82)])
    do { try await task.value; XCTFail("Stopped reader must not apply replies") } catch {}
    XCTAssertFalse(applied)
  }
  @MainActor func testOversizedFullDPResponseIsReadInBatches() async throws {
    var state = DeviceSnapshot(); var requests: [[UInt8]?] = []
    let sync = DeviceStatusSync(earbuds: true, read: { ids in
      requests.append(ids)
      guard let ids = ids else { throw V3Error.device(9) }
      return Dictionary(uniqueKeysWithValues: ids.compactMap { id -> (UInt8, DPValue)? in
        if id == 64 || id == 65 { return (id, .int(80)) }
        if [66,67,68].contains(id) { return (id, .enumeration(1)) }
        return nil
      })
    }, apply: { state.values.merge($0) { _, new in new } }, snapshot: { state })
    try await sync.refresh()
    XCTAssertEqual(requests.count, 6)
    XCTAssertEqual(requests.last ?? nil, Array(UInt8(90)...UInt8(102)))
    XCTAssertTrue(requests.compactMap { $0 }.joined().contains(76))
    XCTAssertEqual(state.reportedBattery(64), 80); XCTAssertEqual(state.reportedBattery(65), 80)
    sync.stop()
  }
  func testBluetoothTimeoutIsChineseEvenWithEnglishSystemDescription() {
    let error = NSError(domain: CBErrorDomain, code: CBError.Code.connectionTimeout.rawValue,
      userInfo: [NSLocalizedDescriptionKey: "The connection has timed out unexpectedly."])
    XCTAssertEqual(error.userMessage, "蓝牙连接超时，请确认耳机已开机并靠近手机后重试")
    XCTAssertFalse(error.userMessage.contains("timed out"))
    XCTAssertTrue(NSError(domain: CBErrorDomain, code: 999).userMessage.contains("错误码 999"))
  }
  func testNetworkFileAndProtocolErrorsHaveChineseMessages() {
    XCTAssertTrue(URLError(.notConnectedToInternet).userMessage.contains("网络不可用"))
    XCTAssertTrue(URLError(.timedOut).userMessage.contains("网络请求超时"))
    XCTAssertTrue(NSError(domain: NSCocoaErrorDomain, code: NSFileNoSuchFileError).userMessage.contains("文件不存在"))
    XCTAssertEqual(V3Error.device(7).userMessage, "设备正忙，请稍后重试")
    XCTAssertEqual(CloudError(message: "Invalid access key", code: "INVALID_ACCESS_KEY").userMessage,
      "账号凭证已失效，请使用有效凭证重新登录")
    XCTAssertEqual(CloudError(message: "Internal Server Error", status: 503).userMessage, "服务器暂时不可用，请稍后重试")
    XCTAssertEqual(NSError(domain: "UnexpectedDomain", code: 1,
      userInfo: [NSLocalizedDescriptionKey: "Something went wrong"]).userMessage, "操作失败，请稍后重试")
  }
  @MainActor func testNewReportCannotBeOverwrittenByOlderQueryInEitherDirection() async throws {
    for (old, fresh): (UInt8, UInt8) in [(0,1),(1,0)] {
      var state = DeviceSnapshot()
      var sync: DeviceStatusSync!
      sync = DeviceStatusSync(earbuds: true, read: { _ in
        let older: [UInt8: DPValue] = [64: .int(82), 65: .int(91), 66: .enumeration(1),
          67: .enumeration(old), 68: .enumeration(old)]
        sync.receivedQuery(older)
        // A notification can run before the pending request continuation resumes,
        // including before authentication has finished marking BLE as ready.
        await Task.yield()
        let report: [UInt8: DPValue] = [67: .enumeration(fresh), 68: .enumeration(fresh)]
        sync.reported(report)
        return older
      }, apply: { state.values.merge($0) { _, new in new } }, snapshot: { state }, readsAppliedOnReceive: true)
      try await sync.refresh()
      XCTAssertEqual(state.flag(67), fresh == 1)
      XCTAssertEqual(state.flag(68), fresh == 1)
      XCTAssertEqual(state.reportedBattery(64), 82)
      XCTAssertFalse(state.online)
      sync.stop()
    }
  }
  @MainActor func testPartialNotificationKeepsOtherFieldsFromTheReceivedQuery() async throws {
    var state = DeviceSnapshot(); var sync: DeviceStatusSync!
    sync = DeviceStatusSync(earbuds: true, read: { _ in
      let response: [UInt8: DPValue] = [64: .int(0), 65: .int(91), 66: .enumeration(1), 67: .enumeration(0), 68: .enumeration(0)]
      sync.receivedQuery(response)
      let report: [UInt8: DPValue] = [67: .enumeration(1)]
      sync.reported(report)
      return response
    }, apply: { state.values.merge($0) { _, new in new } }, snapshot: { state }, readsAppliedOnReceive: true)
    try await sync.refresh()
    XCTAssertEqual(state.flag(67), true)
    XCTAssertEqual(state.flag(68), false)
    XCTAssertEqual(state.reportedBattery(64), 0)
    sync.stop()
  }
  @MainActor func testQueryReceivedAfterNotificationIsNotMistakenForStaleData() async throws {
    var state = DeviceSnapshot(); var sync: DeviceStatusSync!
    sync = DeviceStatusSync(earbuds: true, read: { _ in
      sync.reported([67: .enumeration(0), 68: .enumeration(0)])
      let response: [UInt8: DPValue] = [64: .int(82), 65: .int(91), 66: .enumeration(1), 67: .enumeration(1), 68: .enumeration(1)]
      sync.receivedQuery(response)
      return response
    }, apply: { state.values.merge($0) { _, new in new } }, snapshot: { state }, readsAppliedOnReceive: true)
    try await sync.refresh()
    XCTAssertEqual(state.flag(67), true); XCTAssertEqual(state.flag(68), true)
    sync.stop()
  }
  @MainActor func testMissingConnectionFieldsAreReadWithoutDefaultingThemToZero() async throws {
    var state = DeviceSnapshot(); var requests: [[UInt8]?] = []
    let sync = DeviceStatusSync(earbuds: true, read: { ids in
      requests.append(ids)
      if ids == nil { return [64: .int(80), 65: .int(90), 66: .enumeration(1)] }
      XCTAssertNil(state.flag(67)); XCTAssertNil(state.flag(68))
      return [67: .enumeration(1), 68: .enumeration(1)]
    }, apply: { state.values.merge($0) { _, new in new } }, snapshot: { state })
    try await sync.refresh()
    XCTAssertEqual(requests.count, 2); XCTAssertEqual(requests[1], [67,68])
    XCTAssertEqual(state.flag(67), true); XCTAssertEqual(state.flag(68), true)
    sync.stop()
  }
  @MainActor func testClassicBluetoothAndPANCatchingUpAfterBLEAreRechecked() async throws {
    var state = DeviceSnapshot(); state.online = true
    state.values = [64: .int(82), 65: .int(91), 66: .enumeration(1), 67: .enumeration(0), 68: .enumeration(0)]
    var count = 0
    let sync = DeviceStatusSync(earbuds: true, read: { ids in
      XCTAssertEqual(ids, [66,67,68]); count += 1
      return [66: .enumeration(1), 67: .enumeration(1), 68: .enumeration(count < 2 ? 0 : 1)]
    }, apply: { state.values.merge($0) { _, new in new } }, snapshot: { state }, delay: { _ in await Task.yield() })
    XCTAssertEqual(state.connectionLabel(67), "手机未连接")
    sync.connected()
    for _ in 0..<50 { await Task.yield() }
    XCTAssertEqual(count, 2)
    XCTAssertEqual(state.connectionLabel(67), "手机已连接")
    XCTAssertEqual(state.connectionLabel(68), "已联网")
    sync.stop()
  }
  @MainActor func testActualZeroStatesStayDisconnectedAndRechecksAreBounded() async throws {
    var state = DeviceSnapshot(); state.online = true
    state.values = [64: .int(82), 65: .int(91), 66: .enumeration(1), 67: .enumeration(0), 68: .enumeration(0)]
    var count = 0
    let sync = DeviceStatusSync(earbuds: true, read: { _ in
      count += 1; return [66: .enumeration(1), 67: .enumeration(0), 68: .enumeration(0)]
    }, apply: { state.values.merge($0) { _, new in new } }, snapshot: { state }, delay: { _ in await Task.yield() })
    sync.connected()
    for _ in 0..<60 { await Task.yield() }
    XCTAssertEqual(count, 3)
    XCTAssertEqual(state.connectionLabel(67), "手机未连接")
    XCTAssertEqual(state.connectionLabel(68), "未联网")
    sync.reported([67: .enumeration(0)])
    for _ in 0..<10 { await Task.yield() }
    XCTAssertEqual(count, 3)
    sync.stop()
  }
}

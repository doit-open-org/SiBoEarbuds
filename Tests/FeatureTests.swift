import XCTest
import CryptoKit
import UIKit
import JL_OTALib
@testable import SiBoEarbuds

final class FeatureTests: XCTestCase {
  @MainActor private func pairingCloud(_ request: @escaping Cloud.AccountRequest) -> Cloud {
    let store = DeviceRepository(demo: false)
    store.devices = []
    let credentials = AccountCredentials(read: { "" }, write: { _ in false }, remove: {})
    let cloud = Cloud(store: store, credentials: credentials, accountRequest: request)
    cloud.userID = "pairing-test"
    cloud.tokenValue = "test"
    return cloud
  }
  @MainActor func testLocalPairingRejectsMissingServiceWithoutInjectedRequest() async throws {
    try XCTSkipUnless(Cloud.base.isEmpty, "仅适用于未配置云服务的本地模式")
    let credentials = AccountCredentials(read: { "" }, write: { _ in false }, remove: {})
    let cloud = Cloud(store: DeviceRepository(demo: false), credentials: credentials)
    do {
      try await cloud.refreshPairing()
      XCTFail("本地模式不应发起配对请求")
    } catch let error as CloudError {
      XCTAssertEqual(error.message, "本地模式未配置云服务")
    }
  }
  @MainActor func testMaskedFriendSurvivesRefreshAndUnpairsOnlyMyDevice() async throws {
    let mac = "AA:BB:CC:DD:EE:FF"
    var removed = false
    var calls: [String] = []
    let cloud = pairingCloud { path, method, body, _ in
      calls.append(method + " " + path)
      if method == "DELETE" {
        XCTAssertNil(body)
        removed = true
      }
      let peer: [String: Any] = ["mine":false, "mac":"**:**:**:**:12:34", "ownerNick":"小明", "online":false]
      var row: [String: Any] = ["mac":"aabbccddeeff"]
      if !removed { row["ic"] = ["code":42, "peer":peer] as [String: Any] }
      return ["devices":[row]]
    }
    try await cloud.refreshPairing()
    let peer = try XCTUnwrap(cloud.peers[mac])
    XCTAssertEqual(peer.name, "小明")
    XCTAssertFalse(peer.mine)
    XCTAssertFalse(peer.online)
    XCTAssertNil(V3.canonicalMAC(peer.mac))
    let result = try await cloud.changePairing(mac:mac)
    XCTAssertEqual(result, "已解除配对")
    XCTAssertNil(cloud.peers[mac])
    XCTAssertEqual(calls, ["GET /api/v1/devices", "DELETE /api/v1/pairs/AABBCCDDEEFF", "GET /api/v1/devices"])
  }
  @MainActor func testPairingRefreshTracksInviteAcceptanceAndOrphanCode() async throws {
    let mac = "AA:BB:CC:DD:EE:FF"
    var peer: Any = NSNull()
    let cloud = pairingCloud { _, _, _, _ in
      ["devices":[["mac":mac, "ic":["code":42, "peer":peer]]]]
    }
    try await cloud.refreshPairing()
    XCTAssertNil(cloud.peers[mac])
    peer = ["mine":false, "mac":"**:**:**:**:33:44", "ownerNick":NSNull(), "online":true] as [String:Any]
    try await cloud.refreshPairing()
    XCTAssertEqual(cloud.peers[mac]?.name, "好友")
    XCTAssertEqual(cloud.peers[mac]?.online, true)
    peer = ["mine":true, "mac":"1122334455aa"] as [String:Any]
    try await cloud.refreshPairing()
    XCTAssertEqual(cloud.peers[mac]?.mac, "11:22:33:44:55:AA")
    XCTAssertEqual(cloud.peers[mac]?.mine, true)
    peer = NSNull()
    try await cloud.refreshPairing()
    XCTAssertNil(cloud.peers[mac])
  }
  @MainActor func testServerChangeRequiresFreshLoginAndIsolatesDeviceQueue() throws {
    let suite = "server-tests-" + UUID().uuidString
    let prefs = try XCTUnwrap(UserDefaults(suiteName:suite))
    defer { prefs.removePersistentDomain(forName:suite) }
    prefs.set("invalid",forKey:QulianServer.selectionKey)
    XCTAssertEqual(QulianServer.selected(in:prefs),.production)
    let store = DeviceRepository(demo:true)
    let mac = try XCTUnwrap(store.activeDevice?.mac)
    store.modify(mac) { $0.syncedUserID = "42"; $0.pendingBind = false }
    prefs.set("42",forKey:"last-account-id")
    prefs.set(true,forKey:"panel-current-EARP02")
    prefs.set("test",forKey:QulianServer.selectionKey)
    let selected = QulianServer.selected(in:prefs)
    var removed = [String]()
    selected.prepare(store:store,defaults:prefs) { removed.append($0) }
    XCTAssertEqual(removed,["account-access","test-account-access"])
    XCTAssertNil(prefs.string(forKey:"last-account-id"))
    XCTAssertNil(prefs.object(forKey:"panel-current-EARP02"))
    XCTAssertTrue(prefs.bool(forKey:"server-login-required"))
    XCTAssertNil(store.device(mac)?.syncedUserID)
    XCTAssertEqual(store.device(mac)?.pendingBind,true)
    XCTAssertNotEqual(selected.key("pending-unbind-42"),QulianServer.production.key("pending-unbind-42"))
    selected.prepare(store:store,defaults:prefs) { _ in XCTFail("正常启动不应再次清理") }
  }
  func testBackgroundAndBackoffFromAppSpec() {
    var mode = EarbudConnectionPolicy(foreground:true,backgroundEnabled:false)
    XCTAssertTrue(mode.maintainConnection)
    XCTAssertEqual(mode.pollInterval,15)
    mode.foreground = false
    XCTAssertFalse(mode.maintainConnection)
    XCTAssertEqual(mode.pollInterval,60)
    mode.backgroundEnabled = true
    XCTAssertTrue(mode.maintainConnection)
    XCTAssertEqual((1...4).map { EarbudConnectionPolicy.backoff(failures:$0,released:true) },[75,150,300,300])
    XCTAssertEqual((1...7).map { EarbudConnectionPolicy.backoff(failures:$0,released:false) },[5,10,15,20,25,30,30])
  }
  func testFreshBindingDefaultsAndFailureTLV() throws {
    XCTAssertEqual(V3.bindingDefaults,Data([79,3,0,1,1,90,1,0,1,1]))
    let response = Data([0x31,0x20,3,0,0,1,0x0b,1,0,2,90,0x40])
    XCTAssertThrowsError(try V3Packet(response).result()) { XCTAssertEqual($0 as? V3Error,.device(0x40)) }
    let single = Data([0x31,0x20,4,0,0,1,7,1,0,2,92,7])
    XCTAssertThrowsError(try V3Packet(single).result()) { XCTAssertEqual($0 as? V3Error,.device(7)) }
  }
  @MainActor func testTransferAndRestoredBindingCannotConflict() {
    let list = ["transferred":["aa1122334455","AA1122334455","aabbccddeeff","invalid"]]
    XCTAssertEqual(Cloud.transfers(list,devices:["AA:BB:CC:DD:EE:FF"]),["AA:11:22:33:44:55"])
  }
  @MainActor func testAIIdentityUpdateAndPendingSync() throws {
    let store = DeviceRepository(demo:true)
    let mac = try XCTUnwrap(store.activeDevice?.mac)
    store.modify(mac) { $0.pendingBind = false; $0.syncedUserID = "1" }
    store.apply(mac,values:[75:.string("ab123456789012345678")])
    XCTAssertEqual(store.device(mac)?.aiDeviceID,"AB123456789012345678")
    XCTAssertEqual(store.device(mac)?.pendingBind,true)
    XCTAssertTrue(Cloud.unboundElsewhere(server:[],local:store.devices,owner:"1").isEmpty)
    store.modify(mac) { $0.pendingBind = false }
    store.apply(mac,values:[75:.string("AB123456789012345678")])
    store.apply(mac,values:[75:.string("bad")])
    XCTAssertEqual(store.device(mac)?.pendingBind,false)
    XCTAssertEqual(store.device(mac)?.aiDeviceID,"AB123456789012345678")
    XCTAssertEqual(Cloud.unboundElsewhere(server:[],local:store.devices,owner:"1"),[mac])
  }
  func testPanelBundleChecksBeforeUse() throws {
    let raw = Data(#"{"format":1,"id":"earbuds","version":"1.0.8","products":["EARP02"],"fw":{"min":"1.2.1"},"pages":{"settings":{"root":{"type":"column"}}},"requires":{"components":["column","switch"]},"dps":{"voice":{"type":"bool","access":"rw","id":90},"ota":{"type":"bool","access":"rw","id":100}}}"#.utf8)
    let ref = PanelReference(id:"earbuds",version:"1.0.8",url:"",sha256:Data(SHA256.hash(data:raw)).hex,format:1)
    let b = try XCTUnwrap(PanelBundle(raw,pid:"EARP02",firmware:"v1.3.0",reference:ref))
    XCTAssertNil(PanelBundle(raw + Data([32]),pid:"EARP02",firmware:"1.3.0",reference:ref))
    XCTAssertNil(PanelBundle(raw,pid:"EARP03",firmware:"1.3.0"))
    XCTAssertNil(PanelBundle(raw,pid:"EARP02",firmware:"1.2.0"))
    XCTAssertFalse(PanelBundle.supports(["actions":["not-a-command"]]))
    XCTAssertThrowsError(try b.write(["ota":true],known:[100]))
    XCTAssertThrowsError(try b.write(["voice":true],known:[]))
    XCTAssertEqual(try b.write(["voice":true],known:[90]),V3.dpBool(90,true))
    var snapshot = DeviceSnapshot(); snapshot.values[90] = .bool(true)
    let c = PanelContext(b,device:.init(mac:"01:02:03:04:05:06",pid:"EARP02"),state:snapshot,page:[:],local:[:])
    let condition = try JSONSerialization.jsonObject(with:Data(#"{"$":["?",["g",["v","dp"],"voice"],"开","关"]}"#.utf8))
    XCTAssertEqual(c.resolve(condition) as? String,"开")
    XCTAssertEqual(PanelContext.string(NSNumber(value:false)),PanelContext.string(false))
    var cycle = c
    cycle.computed["x"] = ["$":["v","x"]]
    XCTAssertNil(cycle.resolve(["$":["v","x"]]))
  }
  func testFeatureVisibility() {
    func cards(_ ids: Set<UInt8>) -> [EarbudFeature] { EarbudFeature.allCases.filter { $0.visible(ids) } }
    XCTAssertEqual(cards([]), [.ai,.call,.intercom])
    XCTAssertEqual(cards([72,73,70]), [.ai,.call,.intercom])
    XCTAssertEqual(cards([95,83,92]), [.ai,.intercom,.memo])
    XCTAssertEqual(cards([64,65]), [])
  }
  @MainActor func testReportsAccumulateUntilFirmwareRefresh() throws {
    let store = DeviceRepository(demo:true)
    let mac = try XCTUnwrap(store.activeDevice?.mac)
    store.apply(mac, values:[6:.string("耳机"),92:.bool(true),95:.enumeration(4)])
    store.apply(mac, values:[68:.enumeration(0)])
    XCTAssertEqual(store.device(mac)?.knownDps, [6,68,92,95])
    XCTAssertTrue(EarbudFeature.memo.active(store.snapshot(mac)))
    XCTAssertEqual(EarbudFeature.ai.status(store.snapshot(mac)), "在说")
    store.apply(mac, values:[6:.string("耳机"),72:.bool(false)])
    XCTAssertEqual(store.device(mac)?.knownDps, [6,72])
    XCTAssertNil(store.snapshot(mac).recordingSince[92])
    XCTAssertEqual(EarbudFeature.ai.status(store.snapshot(mac)), "空闲")
    let legacy = SavedDevice(mac:mac,pid:"EARP01")
    XCTAssertNil(try JSONDecoder().decode(SavedDevice.self,from:JSONEncoder().encode(legacy)).knownDps)
  }
  func testRecordingKindAndReadbackDPs() {
    XCTAssertEqual(RecordingKind.fromDevice(nil),.call)
    XCTAssertEqual(RecordingKind.fromDevice(0),.call)
    XCTAssertEqual(RecordingKind.fromDevice(1),.memo)
    XCTAssertEqual(RecordingKind.fromDevice(2),.call)
    XCTAssertEqual([RecordingKind.call.stateDP,RecordingKind.call.durationDP],[74,91])
    XCTAssertEqual([RecordingKind.memo.stateDP,RecordingKind.memo.durationDP],[92,93])
  }
  func testRecordingTimersUseSeparateCalibrationAndStop() {
    var s = DeviceSnapshot()
    s.values = [74:.enumeration(1),92:.bool(true)]
    s.syncRecordingTime(s.values,now:100)
    s.syncRecordingTime([91:.int(62),93:.int(3601)],now:102)
    s.syncRecordingTime([68:.enumeration(1)],now:105)
    XCTAssertEqual(s.clockText(74,now:106),"01:06")
    XCTAssertEqual(s.clockText(92,now:106),"01:00:05")
    s.values[74] = .enumeration(0)
    s.syncRecordingTime([74:.enumeration(0)],now:107)
    XCTAssertNil(s.recordingSince[74])
    XCTAssertEqual(s.clockText(92,now:108),"01:00:07")
  }
  func testSixDigitPairingAndLegacyBind() throws {
    XCTAssertEqual(V3.Command.pairCode.rawValue,0x13)
    let tag = Data([1,2,3,4])
    let legacy = Data([1,0,4,1,2,3,4])
    XCTAssertEqual(try V3.bindBody(tag:tag,code:nil),legacy)
    XCTAssertEqual(try V3.bindBody(tag:tag,code:"012345"),legacy + Data([2,0,6]) + Data("012345".utf8))
    for code in ["","12345","1234567","12345A","１２３４５６"] {
      XCTAssertThrowsError(try V3.bindBody(tag:tag,code:code))
    }
  }
  func testAdvertisementAndOTATargets() throws {
    let ad = try XCTUnwrap(V3.advertisement(Data([0x32]) + Data("EARP03".utf8) + Data([1,2,3,4,5,6,0xD1,80])))
    XCTAssertTrue(ad.bound && ad.otaBusy && ad.otaPeer && ad.supportsPairCode)
    let peer = try XCTUnwrap(V3.peerMAC(ad.mac))
    XCTAssertEqual(peer,"81:02:03:04:05:06")
    XCTAssertEqual(V3.peerMAC(peer),ad.mac)
    XCTAssertNil(V3.peerMAC("11:22"))
    let packet = Data([0xD6,0x05]) + Data("ATOLJ".utf8) + Data([1,6,5,4,3,2,1,0])
    XCTAssertEqual(V3.loaderMAC(packet),ad.mac)
    XCTAssertNil(V3.loaderMAC(packet.prefix(13)))
    XCTAssertNil(V3.loaderMAC(Data(repeating:0,count:14)))
  }
  func testOTAScanFilter() {
    var device = OTACandidate(id:"BFE1-0C82",name:"Doit Lite",rssi:-70,mac:"01:EF:45:AB:23:67")
    XCTAssertTrue(device.matches("lite",minimum:-70))
    XCTAssertTrue(device.matches(" ef-45ab ",minimum:-90))
    XCTAssertTrue(device.matches("bfe10",minimum:nil))
    XCTAssertFalse(device.matches("Pro",minimum:nil))
    XCTAssertFalse(device.matches("",minimum:-60))
    device.rssi = 127
    XCTAssertFalse(device.matches("",minimum:-90))
  }
  func testRecordingReportCompatibility() throws {
    var report = LocalRecordingReport(mac:"01:02:03:04:05:06",recId:1,startedAt:"",durationMs:20,bytes:20,endReason:"done",lostFrames:0)
    let legacy = try JSONEncoder().encode(report)
    XCTAssertNil(try JSONDecoder().decode(LocalRecordingReport.self,from:legacy).kind)
    report.kind = .memo
    XCTAssertEqual(report.body["kind"] as? String,"memo")
    report.kind = .call
    XCTAssertEqual(report.body["kind"] as? String,"call")
  }
  func testFirmwareCacheMustMatchHashAndSize() throws {
    let data = Data([1,2,3,4])
    let firmware = try RemoteFirmware(["id":42,"pid":"EARP02","version":"1.2.3","url":"/firmware",
      "size":data.count,"sha256":Data(SHA256.hash(data:data)).hex])
    XCTAssertTrue(firmware.verified(data))
    XCTAssertFalse(firmware.verified(Data([1,2,3,5])))
    XCTAssertFalse(firmware.verified(data.dropLast()))
  }
  func testDeviceOTARequiresIdleAndBothBatteries() {
    var snap = DeviceSnapshot()
    snap.online = true
    snap.values = [64:.int(30),65:.int(80),70:.enumeration(2),95:.enumeration(1)]
    XCTAssertNoThrow(try FirmwareVersion.preflight(snap))
    let busy: [UInt8:DPValue] = [64:.int(29),65:.int(-1),70:.enumeration(4),74:.enumeration(1),
      92:.bool(true),95:.enumeration(2),96:.enumeration(1)]
    for (id,value) in busy {
      var changed = snap; changed.values[id] = value
      XCTAssertThrowsError(try FirmwareVersion.preflight(changed),"DP \(id)")
    }
  }
  @MainActor func testJieliFractionStopsAt99UntilReboot() async throws {
    let updater = FirmwareUpdater(ble:BLEManager(store:DeviceRepository(demo:true)))
    let device = SavedDevice(mac:"01:23:45:67:89:AB",pid:"EARP03",peripheralID:UUID().uuidString)
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".ufw")
    try Data([1]).write(to:url)
    defer { try? FileManager.default.removeItem(at:url) }
    try updater.start(device:device,file:url)
    updater.otaUpgradeResult(.upgrading,progress:0.5)
    XCTAssertEqual(updater.progress,50)
    updater.otaUpgradeResult(.upgrading,progress:0.25)
    XCTAssertEqual(updater.progress,50)
    updater.otaUpgradeResult(.upgrading,progress:1)
    XCTAssertEqual(updater.progress,99)
    updater.otaUpgradeResult(.success,progress:1)
    XCTAssertTrue(updater.busy)
    updater.otaUpgradeResult(.reboot,progress:1)
    for _ in 0..<20 where updater.busy { await Task.yield() }
    XCTAssertEqual(updater.progress,100)
    XCTAssertFalse(updater.busy)
  }
  @MainActor func testMeetingRecordingStartTagsReachCapture() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:folder) }
    var kinds: [RecordingKind] = []
    let recorder = LocalCallRecorder(folder:folder) { kinds.append($0.kind) }
    var fields: [UInt8:Data] = [1:Data([0x30]),2:Data([1]),3:V3.u32(7),4:Data([1])]
    recorder.event(fields)
    fields[0x10] = Data([1])
    recorder.event(fields)
    recorder.event([1:Data([0x31]),3:V3.u32(7)])
    XCTAssertEqual(kinds,[.call,.memo])
  }
  @MainActor func testJDRoleOwnershipAndAvatar() throws {
    let role: [String:Any] = ["user_id":"15","id":2,"is_general":false]
    XCTAssertEqual(JDRole(role,owner:15)?.mine,true)
    XCTAssertEqual(JDRole(role,owner:12)?.mine,false)
    XCTAssertNil(JDRole.avatarJPEG(Data([0,1])))
    let input = UIGraphicsImageRenderer(size:CGSize(width:180,height:90)).pngData { ctx in
      UIColor.blue.setFill()
      ctx.fill(CGRect(x:0,y:0,width:180,height:90))
    }
    let jpg = try XCTUnwrap(JDRole.avatarJPEG(input))
    XCTAssertTrue(jpg.starts(with:[0xff,0xd8]))
    XCTAssertEqual(UIImage(data:jpg)?.size,CGSize(width:256,height:256))
  }
  func testEQ() throws {
    var eq = EarbudEQ()
    eq.enabled = true; eq.select(4)
    XCTAssertEqual(eq.encoded,Data([1,1,4,10,10,8,4,254,252,254,2,6,8,8]))
    eq.adjust(4,halfDB:-45)
    XCTAssertEqual(eq.gains[4],-24)
    XCTAssertEqual(eq.preset,0)
    XCTAssertEqual(EarbudEQ(try V3.parseDP(V3.dp(97,0,eq.encoded))[97]),eq)
    XCTAssertNil(EarbudEQ(.raw(Data(repeating:0,count:14))))
    XCTAssertNil(EarbudEQ(.raw(Data([1,1,1,10]))))
  }
}

import XCTest
import Network
import JL_OTALib
@testable import SiBoEarbuds

final class FirmwareTests: XCTestCase {
  @MainActor private func startTestOTA() throws -> FirmwareUpdater {
    let updater = FirmwareUpdater(ble: BLEManager(store: DeviceRepository(demo: true)))
    let device = SavedDevice(mac: "11:22:33:44:55:66", pid: "EARP02", peripheralID: UUID().uuidString)
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".ufw")
    try Data([0x01]).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    try updater.start(device: device, file: file)
    return updater
  }
  @MainActor private func waitForCleanup() async {
    await withCheckedContinuation { continuation in
      DispatchQueue.main.async { continuation.resume() }
    }
  }
  @MainActor private func replayOTASuccess(_ updater: FirmwareUpdater) -> JL_OTAManager {
    let sdk = JL_OTAManager.getOTAManager()
    sdk.mBLE_UUID = UUID().uuidString
    sdk.mBLE_NAME = "OTA Test"
    sdk.noteEntityConnected()
    sdk.cmdOTAData(Data(repeating: 0, count: 256))
    // 仅在内存中回放 RCSP 的传输结束请求 (E5) 和校验成功应答 (E6)。
    sdk.cmdOtaDataReceive(Data([0xFE, 0xDC, 0xBA, 0xC0, 0xE5, 0, 7, 1, 0, 0, 0, 0, 0, 0, 0xEF]))
    let nextSN = sdk.mCmdSN
    sdk.cmdOtaDataReceive(Data([0xFE, 0xDC, 0xBA, 0, 0xE6, 0, 3, 0, nextSN &- 1, 0, 0xEF]))
    XCTAssertEqual(updater.progress, 99)
    XCTAssertTrue(updater.busy)
    XCTAssertFalse(updater.canCancel)
    XCTAssertEqual(sdk.mCmdSN, nextSN &+ 1, "SDK 应能继续发出重启指令")
    return sdk
  }
  @MainActor func testOTARebootOnDisconnectWithJieliSDK() async throws {
    let updater = try startTestOTA()
    let sdk = replayOTASuccess(updater)
    sdk.noteEntityDisconnected()
    await waitForCleanup()
    XCTAssertFalse(updater.busy)
    XCTAssertEqual(updater.progress, 100)
  }
  @MainActor func testOTASuccessWaitsForRebootAndLeavesCallbackBeforeCleanup() async throws {
    let updater = try startTestOTA()
    let sdk = replayOTASuccess(updater)
    // 单独验证重启应答 (E7)，避免断连触发的第二次 .reboot 掩盖应答处理失败。
    sdk.cmdOtaDataReceive(Data([0xFE, 0xDC, 0xBA, 0, 0xE7, 0, 2, 0, sdk.mCmdSN &- 1, 0xEF]))
    XCTAssertTrue(updater.busy, "重启回调返回前不能重置 SDK")
    updater.otaUpgradeResult(.disconnect, progress: 0)
    await waitForCleanup()
    XCTAssertFalse(updater.busy)
    XCTAssertEqual(updater.progress, 100)
    XCTAssertTrue(updater.detail.contains("升级成功"))
  }
  @MainActor func testOTARebootWithoutSuccessDoesNotCompleteUpgrade() async throws {
    let updater = try startTestOTA()
    updater.otaUpgradeResult(.reboot, progress: 1)
    XCTAssertTrue(updater.busy)
    updater.otaCancel()
    XCTAssertTrue(updater.busy)
    await waitForCleanup()
    XCTAssertFalse(updater.busy)
    XCTAssertLessThan(updater.progress, 100)
    XCTAssertEqual(updater.detail, "已取消升级")
  }
  @MainActor func testOTAFailureAfterSuccessDoesNotReportCompletion() async throws {
    let updater = try startTestOTA()
    updater.otaUpgradeResult(.success, progress: 1)
    updater.otaUpgradeResult(.failCmdTimeout, progress: 0)
    XCTAssertTrue(updater.busy)
    await waitForCleanup()
    XCTAssertFalse(updater.busy)
    XCTAssertLessThan(updater.progress, 100)
    XCTAssertEqual(updater.detail, "等待耳机重启超时")
  }
  func testParallelRequiresTwoOldReportedVersions() {
    var snapshot = DeviceSnapshot()
    snapshot.values[87] = .int(1)
    XCTAssertFalse(FirmwareVersion.bothNeedUpdate(snapshot,target:2))
    for version: Int32 in [-1, 2, 3] {
      snapshot.values[88] = .int(version)
      XCTAssertFalse(FirmwareVersion.bothNeedUpdate(snapshot,target:2))
    }
    snapshot.values[88] = .int(-2)
    XCTAssertTrue(FirmwareVersion.bothNeedUpdate(snapshot,target:2))
    snapshot.values[88] = .int(1)
    XCTAssertTrue(FirmwareVersion.bothNeedUpdate(snapshot,target:2))
  }

  @MainActor func testParallelLoaderGateAndAddressIsolation() throws {
    let mac = "11:22:33:44:55:66", peer = try XCTUnwrap(V3.peerMAC(mac))
    let a = UUID(), b = UUID(), loader = UUID()
    XCTAssertNil(OTAPairRun(mac:mac,primary:a,peer:a,recovering:false))
    let run = try XCTUnwrap(OTAPairRun(mac:mac,primary:a,peer:b,recovering:false))
    run.enteringLoader(mac,now:10)
    run.enteringLoader(mac,now:11)
    XCTAssertFalse(run.canScan(now:12))
    XCTAssertTrue(run.canScan(now:70))
    run.enteringLoader(peer,now:13)
    XCTAssertTrue(run.canScan(now:13))
    XCTAssertFalse(run.claim(b,old:mac,for:mac))
    XCTAssertFalse(run.claim(loader,old:peer,for:mac))
    XCTAssertFalse(run.claim(loader,old:nil,for:mac))
    XCTAssertTrue(run.claim(loader,old:mac,for:mac))
    XCTAssertFalse(run.claim(loader,old:peer,for:peer))
    XCTAssertTrue(run.claim(UUID(),old:peer,for:peer))
    let early = try XCTUnwrap(OTAPairRun(mac:mac,primary:a,peer:b,recovering:false))
    early.enteringLoader(peer,now:100)
    early.finish(mac)
    XCTAssertTrue(early.canScan(now:101))
    let recovery = try XCTUnwrap(OTAPairRun(mac:mac,primary:a,peer:b,recovering:true))
    XCTAssertTrue(recovery.canScan(now:0))
  }

  @MainActor private final class OTASink: NSObject, @preconcurrency JL_OTAManagerDelegate {
    var packets = [Data]()
    func otaDataSend(_ data: Data) { packets.append(data) }
  }

  @MainActor func testParallelSdkNeverMixesFirmwareChunksWithEqualSequenceNumbers() throws {
    let a = JL_OTAManager.getOTAManager(), b = try XCTUnwrap(FirmwareUpdater.independentManager())
    let first = OTASink(), second = OTASink()
    let previous = a.delegate
    defer { a.resetOTAManager(); b.resetOTAManager(); a.delegate = previous }
    for (manager, sink, byte) in [(a, first, UInt8(0xAA)), (b, second, UInt8(0xBB))] {
      manager.resetOTAManager()
      manager.delegate = sink
      manager.mBLE_UUID = UUID().uuidString
      manager.mBLE_NAME = "模拟耳机"
      manager.noteEntityConnected()
      manager.cmdOTAData(Data(repeating:byte,count:256))
    }
    // 模拟两台设备同时用相同序号读取第一个分片，检查响应内容和代理归属。
    let request = Data([0xFE,0xDC,0xBA,0xC0,0xE5,0,7,11,0,0,0,0,0,8,0xEF])
    a.cmdOtaDataReceive(request)
    b.cmdOtaDataReceive(request)
    XCTAssertEqual(first.packets.last?.dropLast().suffix(8),Data(repeating:0xAA,count:8))
    XCTAssertEqual(second.packets.last?.dropLast().suffix(8),Data(repeating:0xBB,count:8))
    a.resetOTAManager()
    let count = second.packets.count
    var next = request
    next[7] = 12; next[11] = 8
    b.cmdOtaDataReceive(next)
    XCTAssertEqual(second.packets.count,count + 1)
    XCTAssertEqual(second.packets.last?.dropLast().suffix(8),Data(repeating:0xBB,count:8))
  }

  @MainActor func testParallelSdkCallbacksAndCleanupAreIndependent() async throws {
    let store = DeviceRepository(demo:true), sdk = JL_OTAManager.getOTAManager()
    let updater = FirmwareUpdater(ble:BLEManager(store:store))
    let mac = try XCTUnwrap(store.activeDevice?.mac)
    updater.pairReservation = mac
    let second = try XCTUnwrap(FirmwareUpdater.independentManager())
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".ufw")
    try Data(repeating:0x12,count:256).write(to:file)
    defer { try? FileManager.default.removeItem(at:file) }
    let rejected = try await updater.upgradeTogether(mac:mac,primary:UUID(),peer:UUID(),file:file,
      recovering:false,peerManager:sdk) { _,_ in XCTFail("同一 SDK 实例不能启动双路") }
    XCTAssertFalse(rejected)
    let ready = expectation(description:"两路已启动")
    var samples: [Float] = []
    let task = Task {
      try await updater.upgradeTogether(mac:mac,primary:UUID(),peer:UUID(),file:file,
        recovering:false,peerManager:second) { progress,_ in
          if samples.isEmpty { ready.fulfill() }
          samples.append(progress)
        }
    }
    await fulfillment(of:[ready],timeout:3)
    let other = try XCTUnwrap(second.delegate as? FirmwareUpdater)
    XCTAssertTrue(sdk.delegate === updater)
    XCTAssertFalse(other === updater)
    updater.otaUpgradeResult(.upgrading,progress:0.2)
    other.otaUpgradeResult(.upgrading,progress:0.6)
    XCTAssertEqual(samples.last ?? 0,40,accuracy:0.01)
    // 两路相同序号同时等待校验。先让副耳重启并清理，再完成主耳。
    for manager in [sdk,second] {
      manager.mBLE_UUID = UUID().uuidString
      manager.mBLE_NAME = "模拟耳机"
      manager.noteEntityConnected()
      manager.cmdOTAData(Data(repeating:0x12,count:256))
      manager.cmdOtaDataReceive(Data([0xFE,0xDC,0xBA,0xC0,0xE5,0,7,1,0,0,0,0,0,0,0xEF]))
    }
    let sn = sdk.mCmdSN &- 1
    second.cmdOtaDataReceive(Data([0xFE,0xDC,0xBA,0,0xE6,0,3,0,second.mCmdSN &- 1,0,0xEF]))
    second.noteEntityDisconnected()
    await waitForCleanup()
    XCTAssertFalse(other.busy)
    XCTAssertTrue(updater.busy)
    XCTAssertLessThan(samples.last ?? 100,100)
    sdk.cmdOtaDataReceive(Data([0xFE,0xDC,0xBA,0,0xE6,0,3,0,sn,0,0xEF]))
    XCTAssertEqual(updater.progress,99)
    sdk.noteEntityDisconnected()
    let started = try await task.value
    XCTAssertTrue(started)
    XCTAssertFalse(updater.busy)
    XCTAssertEqual(samples.last,100)
  }

  @MainActor func testParallelRecoveryFailureWaitsForOtherEar() async throws {
    let store = DeviceRepository(demo:true)
    let updater = FirmwareUpdater(ble:BLEManager(store:store))
    let mac = try XCTUnwrap(store.activeDevice?.mac)
    updater.pairReservation = mac
    let second = try XCTUnwrap(FirmwareUpdater.independentManager())
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".ufw")
    try Data([1]).write(to:file)
    defer { try? FileManager.default.removeItem(at:file) }
    let ready = expectation(description:"两路恢复已启动")
    var started = false
    let task = Task {
      try await updater.upgradeTogether(mac:mac,primary:UUID(),peer:UUID(),file:file,
        recovering:true,peerManager:second) { _,_ in
          if !started { started = true; ready.fulfill() }
        }
    }
    await fulfillment(of:[ready],timeout:3)
    let other = try XCTUnwrap(second.delegate as? FirmwareUpdater)
    updater.otaUpgradeResult(.failCmdTimeout,progress:0)
    await waitForCleanup()
    XCTAssertFalse(updater.busy)
    XCTAssertTrue(other.busy)
    other.otaUpgradeResult(.success,progress:1)
    other.otaUpgradeResult(.reboot,progress:1)
    do {
      _ = try await task.value
      XCTFail("单路中断不得报告整副成功")
    } catch { XCTAssertTrue(error.userMessage.contains("继续升级")) }
    XCTAssertFalse(other.busy)
  }

  @MainActor func testImportDeduplicatesAndRejectsWrongExtension() throws {
    let store = FirmwareStore()
    let data = Data(UUID().uuidString.utf8)
    let first = try store.importData(data, name: "../test.ufw")
    defer { try? store.delete(first) }
    XCTAssertEqual(first.name, "test.ufw")
    XCTAssertEqual(first.sha256.count, 64)
    XCTAssertEqual(try store.importData(data, name: "duplicate.ufw").id, first.id)
    XCTAssertThrowsError(try store.importData(data, name: "test.mp3"))
    XCTAssertThrowsError(try store.importData(Data(), name: "empty.ufw"))
  }
  @MainActor func testComputerUploadUsesRealHTTPListener() async throws {
    let store = FirmwareStore()
    try store.startReceiving(); defer { store.stopReceiving() }
    for _ in 0..<30 {
      if store.receiving { break }
      try await Task.sleep(nanoseconds: 100_000_000)
    }
    XCTAssertTrue(store.receiving, store.error)
    let body = Data(UUID().uuidString.utf8)
    let request = Data("POST /api/firmware HTTP/1.1\r\nHost: localhost\r\nX-Filename: test.ufw\r\nContent-Length: \(body.count)\r\n\r\n".utf8) + body
    let response = try await rawHTTP(request, port: store.port)
    XCTAssertTrue(String(decoding: response, as: UTF8.self).hasPrefix("HTTP/1.1 200"))
    let file = try XCTUnwrap(store.files.first { $0.name == "test.ufw" && $0.size == body.count && (try? Data(contentsOf: store.url($0))) == body })
    defer { try? store.delete(file) }
    let invalid = Data("POST /api/firmware HTTP/1.1\r\nHost: localhost\r\nX-Filename: bad.txt\r\nContent-Length: 1\r\n\r\na".utf8)
    let invalidResponse = try await rawHTTP(invalid, port: store.port)
    XCTAssertTrue(String(decoding: invalidResponse, as: UTF8.self).hasPrefix("HTTP/1.1 400"))
    let remoteFlash = Data("POST /api/upgrade HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\n\r\n".utf8)
    let remoteResponse = try await rawHTTP(remoteFlash, port: store.port)
    XCTAssertTrue(String(decoding: remoteResponse, as: UTF8.self).hasPrefix("HTTP/1.1 404"))
  }
  private func rawHTTP(_ request: Data, port: UInt16) async throws -> Data {
    try await withCheckedThrowingContinuation { continuation in
      let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
      let queue = DispatchQueue(label: "firmware.test.client")
      var bytes = Data(), finished = false
      func finish(_ result: Result<Data, Error>) {
        guard !finished else { return }; finished = true
        connection.stateUpdateHandler = nil; connection.cancel(); continuation.resume(with: result)
      }
      func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
          if let data = data { bytes.append(data) }
          if let error = error { finish(.failure(error)) }
          else if complete { finish(.success(bytes)) }
          else { receive() }
        }
      }
      connection.stateUpdateHandler = { state in
        switch state {
        case .ready:
          connection.send(content: request, completion: .contentProcessed { error in
            if let error = error { finish(.failure(error)) } else { receive() }
          })
        case .failed(let error): finish(.failure(error))
        default: break
        }
      }
      connection.start(queue: queue)
      queue.asyncAfter(deadline: .now() + 8) { finish(.failure(V3Error.timeout)) }
    }
  }
}

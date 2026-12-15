import Foundation

/// Keeps reads together; a missing field is different from the explicit offline value -1.
@MainActor final class DeviceStatusSync {
  typealias Values = [UInt8: DPValue]
  private let earbuds: Bool
  private let read: ([UInt8]?) async throws -> Values
  private let apply: (Values) -> Void
  private let snapshot: () -> DeviceSnapshot
  private let delay: (UInt64) async throws -> Void
  private let readsAppliedOnReceive: Bool
  private var refreshTask: Task<Void, Error>?
  private var readingCall = false
  private var callChangedDuringRead = false
  private var batteryTask: Task<Void, Never>?
  private var batteryGeneration = 0
  private var connectionTask: Task<Void, Never>?
  private var connectionGeneration = 0
  private var stopped = false
  private var previousTWS: Int?
  private var previousLeft: Int?
  private var previousRight: Int?

  init(earbuds: Bool, read: @escaping ([UInt8]?) async throws -> Values,
       apply: @escaping (Values) -> Void, snapshot: @escaping () -> DeviceSnapshot,
       readsAppliedOnReceive: Bool = false,
       delay: @escaping (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }) {
    self.earbuds = earbuds; self.read = read; self.apply = apply; self.snapshot = snapshot; self.delay = delay
    self.readsAppliedOnReceive = readsAppliedOnReceive
  }
  func refresh() async throws {
    guard !stopped else { throw V3Error.disconnected }
    if let refreshTask = refreshTask { return try await refreshTask.value }
    let task = Task { @MainActor [weak self] in
      guard let self = self else { throw V3Error.disconnected }
      do { try await self.readAndApply(nil) }
      catch V3Error.device(0x09) where self.earbuds {
        // V3 requires the host to split an oversized full DP response.
        for ids: [UInt8] in [[1,2,5,6], [64,65,66,67,68], [69,70,71,72,73,74,75], [76,77,78,79,80,81,82,83,84,85,86,87,88], [90,91,92,93,94,95,96,97,98,99,100,101,102]] {
          do { try await self.readAndApply(ids) }
          catch V3Error.device(0x40) where ids.first == 90 { continue }
        }
      }
      if self.earbuds {
        var missing = [UInt8]()
        if self.missingBattery { missing += [64,65,66] }
        for id: UInt8 in [66,67,68] where self.snapshot().flag(id) == nil && !missing.contains(id) { missing.append(id) }
        if !missing.isEmpty { try await self.readAndApply(missing) }
      }
      self.remember()
    }
    refreshTask = task
    defer { refreshTask = nil }
    try await task.value
  }
  // 电话接通与耳机接入通话音频可以先后发生。只回读耳机状态，不把系统通话当成录音指令。
  static let callDPs: [UInt8] = [67,68,70,73,74,80,91,96]
  static func needsCallRead(after report: Values, previous: DeviceSnapshot) -> Bool {
    guard previous.online else { return false }
    func changed(_ id: UInt8) -> Bool {
      report[id] != nil && report[id]?.number != previous.values[id]?.number
    }
    if report[74] != nil && report[96] != nil { return false }
    return changed(96) || changed(74) || (changed(67) && previous.values[73] != nil)
  }
  func refreshCall() async throws {
    guard earbuds, !stopped, snapshot().online else { return }
    if readingCall { callChangedDuringRead = true; return }
    readingCall = true
    defer { readingCall = false }
    repeat {
      callChangedDuringRead = false
      do { try await readAndApply(Self.callDPs) }
      catch V3Error.device(0x40) {
        // 部分旧固件遇到不支持的 DP 会拒绝整组读取。
        try await readAndApply([67,73,74])
      }
    } while callChangedDuringRead && !stopped && snapshot().online
  }
  private func readAndApply(_ ids: [UInt8]?) async throws {
    let values = try await read(ids)
    try Task.checkCancellation()
    guard !stopped else { throw V3Error.disconnected }
    // The real BLE transport applies the response synchronously at packet receipt.
    // Re-applying it after the continuation resumes could overwrite a later report.
    if !readsAppliedOnReceive, !values.isEmpty { apply(values) }
  }
  private var missingBattery: Bool {
    snapshot().earBattery(64) == .unknown || snapshot().earBattery(65) == .unknown
  }
  private func remember() {
    let state = snapshot()
    previousTWS = state.values[66]?.number
    previousLeft = state.reportedBattery(64); previousRight = state.reportedBattery(65)
  }
  func connected() { remember(); recoverBatteryIfNeeded(); refreshConnectionsIfNeeded() }
  func receivedQuery(_ values: Values) {
    guard !stopped else { return }
    if !values.isEmpty { apply(values) }
  }
  /// Called after DP_REPORT is merged, including the peer reconnecting or losing its reading.
  func reported(_ values: Values) {
    guard !stopped else { return }
    if !values.isEmpty { apply(values) }
    let state = snapshot()
    let peerConnected = state.values[66]?.number == 1 && previousTWS != 1
    let lostReading = (previousLeft != nil && state.earBattery(64) == .unknown)
      || (previousRight != nil && state.earBattery(65) == .unknown)
    remember()
    if !missingBattery || state.values[66]?.number != 1 { cancelBattery() }
    else if peerConnected || lostReading { recoverBatteryIfNeeded() }
    if !connectionsNeedRefresh { cancelConnectionRefresh() }
    else if peerConnected { refreshConnectionsIfNeeded() }
  }
  private var connectionsNeedRefresh: Bool {
    snapshot().flag(66) == nil || snapshot().flag(67) != true || snapshot().flag(68) != true
  }
  /// BR/EDR and PAN may come up after BLE authentication. Re-read their own DP
  /// values instead of treating BLE readiness as proof that they are connected.
  private func refreshConnectionsIfNeeded() {
    guard earbuds, !stopped, snapshot().online, connectionsNeedRefresh, connectionTask == nil else { return }
    connectionGeneration += 1
    let generation = connectionGeneration
    connectionTask = Task { @MainActor [weak self] in
      guard let self = self else { return }
      defer { if self.connectionGeneration == generation { self.connectionTask = nil } }
      for seconds: UInt64 in [1,2,4] {
        do {
          try await self.delay(seconds * 1_000_000_000)
          try Task.checkCancellation()
          guard !self.stopped, self.snapshot().online, self.connectionsNeedRefresh else { return }
          try await self.readAndApply([66,67,68])
        } catch { return }
      }
    }
  }
  private func recoverBatteryIfNeeded() {
    guard earbuds, !stopped, snapshot().online, snapshot().values[66]?.number == 1,
      missingBattery, batteryTask == nil else { return }
    batteryGeneration += 1
    let generation = batteryGeneration
    batteryTask = Task { @MainActor [weak self] in
      guard let self = self else { return }
      defer { if self.batteryGeneration == generation { self.batteryTask = nil } }
      for seconds: UInt64 in [1, 2, 4] {
        do {
          try await self.delay(seconds * 1_000_000_000)
          try Task.checkCancellation()
          guard !self.stopped, self.snapshot().online, self.snapshot().values[66]?.number == 1,
            self.missingBattery else { return }
          try await self.readAndApply([64,65,66])
          self.remember()
        } catch { return }
      }
    }
  }
  func stop() {
    stopped = true
    refreshTask?.cancel(); cancelBattery(); cancelConnectionRefresh()
    refreshTask = nil
  }
  private func cancelBattery() { batteryGeneration += 1; batteryTask?.cancel(); batteryTask = nil }
  private func cancelConnectionRefresh() { connectionGeneration += 1; connectionTask?.cancel(); connectionTask = nil }
}

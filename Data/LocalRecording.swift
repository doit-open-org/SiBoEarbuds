import Foundation
import AVFoundation
import MP3Encoder

enum RecordingKind: String, Codable, CaseIterable {
  case call, memo
  var stateDP: UInt8 { self == .call ? 74 : 92 }
  var durationDP: UInt8 { self == .call ? 91 : 93 }
  static func fromDevice(_ kind: UInt8?) -> Self { kind == 1 ? .memo : .call }
  var title: String { self == .memo ? "会议录音" : "通话录音" }
}
struct LocalRecordingReport: Codable {
  var kind: RecordingKind? = nil
  var mac: String
  var recId: UInt32
  var startedAt: String
  var durationMs: Int
  var bytes: Int
  var endReason: String
  var lostFrames: Int
  var body: [String:Any] { (try? JSONSerialization.jsonObject(with:JSONEncoder().encode(self))) as? [String:Any] ?? [:] }
}

/// Stored frame stream: big-endian u32 sequence, u8 length, then one Opus packet.
enum LocalAudioEncoder {
  struct Result { var frames: Int; var received: Int; var bytes: Int; var durationMs: Int { frames * 20 }; var lost: Int { frames - received } }
  static func convert(source: URL, destination: URL) throws -> Result {
    var description = AudioStreamBasicDescription(mSampleRate:48000,mFormatID:kAudioFormatOpus,mFormatFlags:0,mBytesPerPacket:0,mFramesPerPacket:960,mBytesPerFrame:0,mChannelsPerFrame:1,mBitsPerChannel:0,mReserved:0)
    guard let input = AVAudioFormat(streamDescription:&description),
      let output = AVAudioFormat(commonFormat:.pcmFormatInt16,sampleRate:48000,channels:1,interleaved:true),
      let decoder = AVAudioConverter(from:input,to:output), let encoder = QLMP3Create(48000,16000,32) else {
      throw CloudError(message:"无法初始化本地录音编解码器")
    }
    defer { QLMP3Close(encoder) }; decoder.primeMethod = .none
    let data = try Data(contentsOf:source,options:.mappedIfSafe)
    FileManager.default.createFile(atPath:destination.path,contents:nil)
    let sink = try FileHandle(forWritingTo:destination); defer { try? sink.close() }
    var offset = 0, next = 0, received = 0, written = 0
    var mp3 = [UInt8](repeating:0,count:16384)
    func encode(_ samples: [Int16]) throws {
      let count = samples.withUnsafeBufferPointer { ptr in QLMP3Encode(encoder,ptr.baseAddress,Int32(samples.count),&mp3,Int32(mp3.count)) }
      guard count >= 0 else { throw CloudError(message:"录音 MP3 编码失败") }
      if count > 0 { try sink.write(contentsOf:Data(mp3.prefix(Int(count)))); written += Int(count) }
    }
    let silence = [Int16](repeating:0,count:960)
    while offset + 5 <= data.count {
      guard let value = V3.read32(data,offset) else { break }
      let seq = Int(value), length = Int(data[offset+4]); offset += 5
      guard length > 0, offset + length <= data.count else { break }
      let bytes = data.subdata(in:offset..<offset+length); offset += length
      guard seq >= next else { continue }
      guard seq <= 540_000 else { throw CloudError(message:"录音时长超出 3 小时限制") }
      while next < seq { try encode(silence); next += 1 }
      let packet = AVAudioCompressedBuffer(format:input,packetCapacity:1,maximumPacketSize:length)
      bytes.copyBytes(to:packet.data.assumingMemoryBound(to:UInt8.self),count:length)
      packet.byteLength = UInt32(length); packet.packetCount = 1
      packet.packetDescriptions?.pointee = AudioStreamPacketDescription(mStartOffset:0,mVariableFramesInPacket:960,mDataByteSize:UInt32(length))
      guard let pcm = AVAudioPCMBuffer(pcmFormat:output,frameCapacity:5760) else { throw CloudError(message:"无法分配录音缓冲") }
      var supplied = false; var error: NSError?
      let status = decoder.convert(to:pcm,error:&error) { _,state in
        guard !supplied else { state.pointee = .noDataNow; return nil }
        supplied = true; state.pointee = .haveData; return packet
      }
      if let error = error { throw error }
      guard status != .error, let samples = pcm.int16ChannelData?[0], pcm.frameLength > 0 else { throw CloudError(message:"耳机录音帧无法解码") }
      var frame = Array(UnsafeBufferPointer(start:samples,count:min(960,Int(pcm.frameLength))))
      if frame.count < 960 { frame += [Int16](repeating:0,count:960-frame.count) }
      try encode(frame); received += 1; next = seq + 1
    }
    let end = QLMP3Finish(encoder,&mp3,Int32(mp3.count))
    guard end >= 0 else { throw CloudError(message:"录音 MP3 收尾失败") }
    if end > 0 { try sink.write(contentsOf:Data(mp3.prefix(Int(end)))); written += Int(end) }
    try sink.synchronize()
    return Result(frames:next,received:received,bytes:written)
  }
}

@MainActor final class LocalCallRecorder {
  struct Capture {
    var kind: RecordingKind = .call
    var id: UInt32
    var started: Date
    var reason: UInt8
    var deviceLost: UInt32
    var source: URL
  }
  private struct Current { var kind: RecordingKind; var id: UInt32; var started: Date; var source: URL; var handle: FileHandle; var next: Int64? }
  private var current: Current?
  private let folder: URL
  private let finished: (Capture) -> Void
  private(set) var packets = 0
  var recording: Bool { current != nil }
  var recordingCall: Bool { current?.kind == .call }
  init(folder: URL, finished: @escaping (Capture) -> Void) { self.folder = folder; self.finished = finished }
  func event(_ fields: [UInt8:Data]) {
    guard let event = fields[1]?.first else { return }
    if event == 0x30 {
      close()
      guard fields[4]?.first == 1, (fields[2]?.first ?? 0) != 0, let id = fields[3].flatMap({V3.read32($0)}) else { return }
      do {
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        let source = folder.appendingPathComponent(UUID().uuidString + ".frames")
        guard FileManager.default.createFile(atPath:source.path,contents:nil,attributes:[.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication]) else { return }
        current = Current(kind:.fromDevice(fields[0x10]?.first),id:id,started:Date(),source:source,handle:try FileHandle(forWritingTo:source),next:nil)
        packets = 0
      } catch { current = nil }
    } else if event == 0x31, let id = fields[3].flatMap({V3.read32($0)}), id == current?.id {
      finish(reason:fields[2]?.first ?? 0,lost:fields[7].flatMap { V3.read32($0,8) } ?? 0)
    }
  }
  func media(_ packet: VoiceFrames.Packet) {
    guard packet.sid == 0xC7, var c = current else { return }
    let expanded = c.next.map { $0 + Int64(VoiceFrames.sequenceDifference(packet.sequence,UInt16(truncatingIfNeeded:$0))) } ?? Int64(packet.sequence)
    guard expanded >= (c.next ?? 0), expanded >= 0, expanded + Int64(packet.frames.count) <= 540_000 else { return }
    do {
      var seq = UInt32(expanded)
      for frame in packet.frames {
        guard !frame.isEmpty, frame.count <= 255 else { continue }
        try c.handle.write(contentsOf:V3.u32(seq) + Data([UInt8(frame.count)]) + frame); seq &+= 1
      }
      c.next = Int64(seq); current = c; packets += 1
    } catch { finish(reason:5,lost:0) }
  }
  private func finish(reason: UInt8, lost: UInt32) {
    guard let c = current else { return }; current = nil
    try? c.handle.close()
    finished(Capture(kind:c.kind,id:c.id,started:c.started,reason:reason,deviceLost:lost,source:c.source))
  }
  func close() { finish(reason:3,lost:0) }
}

@MainActor final class LocalRecordingService {
  private let cloud: Cloud
  private var recordingEpochs: [String: Int] = [:]
  var onError: ((String) -> Void)?
  init(cloud: Cloud) {
    self.cloud = cloud
    if !cloud.store.isDemo {
      let pending = UserDefaults.standard.stringArray(forKey: QulianServer.current.key("deleted-recording-owners")) ?? []
      let failed = pending.filter { owner in
        do { try Self.removeFiles(owner); return false } catch { return true }
      }
      UserDefaults.standard.set(failed, forKey: QulianServer.current.key("deleted-recording-owners"))
    }
  }
  private static func removeFiles(_ owner: String) throws {
    let folder = RecordingStore.directory(userID: owner)
    if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
  }
  func deleteAccountData(_ owner: String) -> Bool {
    recordingEpochs[owner, default: 0] += 1
    var pending = Set(UserDefaults.standard.stringArray(forKey: QulianServer.current.key("deleted-recording-owners")) ?? [])
    pending.insert(owner)
    UserDefaults.standard.set(Array(pending), forKey: QulianServer.current.key("deleted-recording-owners"))
    do {
      try Self.removeFiles(owner)
      pending.remove(owner)
      UserDefaults.standard.set(Array(pending), forKey: QulianServer.current.key("deleted-recording-owners"))
      return true
    } catch { return false }
  }
  func recorder(mac: String) -> LocalCallRecorder {
    let owner = cloud.userID
    let epoch = recordingEpochs[owner, default: 0]
    let folder = RecordingStore.directory(userID:owner)
    let temporary = FileManager.default.urls(for:.cachesDirectory,in:.userDomainMask)[0].appendingPathComponent("RecordingFrames/" + UUID().uuidString,isDirectory:true)
    return LocalCallRecorder(folder:temporary) { [weak self] capture in
      Task { [weak self] in
        guard let self = self else { return }
        do { try await self.save(mac:mac,owner:owner,epoch:epoch,folder:folder,capture:capture) }
        catch { if self.recordingEpochs[owner, default: 0] == epoch { self.onError?(error.userMessage) } }
      }
    }
  }
  private func save(mac: String, owner: String, epoch: Int, folder: URL, capture: LocalCallRecorder.Capture) async throws {
    let part = folder.appendingPathComponent(UUID().uuidString + ".mp3.part")
    defer { try? FileManager.default.removeItem(at:capture.source); try? FileManager.default.removeItem(at:capture.source.deletingLastPathComponent()); try? FileManager.default.removeItem(at:part) }
    guard recordingEpochs[owner, default: 0] == epoch else { return }
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
    let result = try await Task.detached(priority:.utility) { try LocalAudioEncoder.convert(source:capture.source,destination:part) }.value
    guard recordingEpochs[owner, default: 0] == epoch else { return }
    guard result.frames > 0 else { return }
    var catalog = RecordingStore.readIndex(folder:folder)
    var id = -max(1,Int(capture.id & 0x7fff_ffff))
    while catalog[id] != nil { id -= 1 }
    let fmt = DateFormatter(); fmt.locale = Locale(identifier:"en_US_POSIX"); fmt.dateFormat = "yyMMdd_HHmm"
    let name = fmt.string(from:capture.started) + "_\((result.durationMs+999)/1000)s.mp3"
    let relative = "\(id)/" + name, dest = folder.appendingPathComponent(relative)
    try FileManager.default.createDirectory(at:dest.deletingLastPathComponent(),withIntermediateDirectories:true)
    try FileManager.default.moveItem(at:part,to:dest)
    let reasons = ["hangup","disabled","role_switch","net","limit","nomem","encoder"]
    let report = LocalRecordingReport(kind:capture.kind,mac:mac,recId:capture.id,startedAt:ISO8601DateFormatter().string(from:capture.started),durationMs:result.durationMs,bytes:result.bytes,
      endReason:Int(capture.reason) < reasons.count ? reasons[Int(capture.reason)] : "reason_\(capture.reason)",lostFrames:max(result.lost,Int(capture.deviceLost)))
    var entry = SavedRecording(id:id,path:relative,bytes:result.bytes,sha1:"",pending:false,mac:mac,name:name,durationMs:result.durationMs)
    entry.kind = capture.kind; entry.startedAt = capture.started.timeIntervalSince1970; entry.report = report
    catalog[id] = entry
    try RecordingStore.writeIndex(catalog,folder:folder)
    NotificationCenter.default.post(name:.localRecordingSaved,object:nil)
    guard cloud.userID == owner else { return }
    try? await RecordingStore.flushReports(cloud:cloud,folder:folder)
  }
}
extension Notification.Name { static let localRecordingSaved = Notification.Name("qulian.localRecordingSaved") }

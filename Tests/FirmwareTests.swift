import XCTest
import Network
@testable import SiBoEarbuds

final class FirmwareTests: XCTestCase {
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

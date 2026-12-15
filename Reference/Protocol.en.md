# BLE V3 integration guide

[English overview](../README.md) · [中文通用协议](BLE_PROTOCOL_v3.md) · [耳机 DP](BLE_DP_EARPHONE.md) · [语音协议](BLE_VOICE_v3.1.md)

This guide describes the earbud client in this repository. All multi-byte protocol integers are big-endian. The examples use synthetic data. For another language, start with the byte arrays in [vectors.json](../Tests/vectors.json) and compare your results byte for byte.

## Discovery

Read the FF00 Service Data entry. On iOS, `CBAdvertisementDataServiceDataKey` maps the service UUID to a value that starts at offset zero below. In a raw AD type `0x16` record the little-endian UUID `00 FF` precedes that value. The fixed part is 15 bytes after stripping the UUID, 17 with it. Ignore trailing extensions.

| Offset | Size | Field |
| --- | --- | --- |
| 0 | 1 | Version, major in high nibble. Accept major 3 |
| 1 | 6 | PID, case-sensitive alphanumeric ASCII. The app knows EARP01 and EARP02 |
| 7 | 6 | Device MAC in display order. Both buds share it |
| 13 | 1 | Status, bit 0 bound, bit 1 charging |
| 14 | 1 | Battery percentage. Treat values over 100 as unknown |

Use the advertised business MAC for saved device identity. Keep the CoreBluetooth UUID for transport. The primary earbud advertises, so it can change while the device identity stays the same.

## Connect and authenticate

Discover service `0000FF00-0000-1000-8000-00805F9B34FB`. Each characteristic below uses the same base UUID.

| UUID | Client operation | Contents |
| --- | --- | --- |
| FF01 | Write with response | Control requests, one L1 fragment per write |
| FF02 | Subscribe | Control responses and notifications |
| FF03 | Write without response | File or voice data |
| FF04 | Subscribe | File or voice data |

Wait for both subscriptions. Serialize control requests and match replies by command and sequence. Re-authenticate after every reconnect. [DeviceLink.handshake](../BLE/BLEManager.swift) follows this sequence.

1. Send `CAPABILITY 02` with body `01 00 01 03`. Read response tag 1 (u16 version, high byte 3), 2 (u32 capability bits), and 5 (u16 maximum logical packet size). Respect the peer limit. Common earbud firmware reports 512 bytes. Bit 0 permits sending files, bit 1 receiving files and bit 11 voice hosting.
2. Send `DEVICE_INFO 01` with an empty body. Tags 1 and 2 must match the PID and MAC from the advertisement. Tags 3–6 give serial, firmware, hardware and bound status.
3. For a new unbound device with user approval, send `BIND 10` with tag 1 holding eight random bytes. Save the 16-byte response tag 1 to Keychain. Binding authenticates this connection. For subsequent connections send `AUTH 11` with the saved key as tag 1. A bound device without a local key requires owner recovery or physical pairing mode. Keep keys out of logs.
4. Send `TIME_SYNC 03` if supported (UTC seconds u32 in tag 1, minutes west of UTC i16 in tag 2). Read current state using `DP_GET 21`, then merge `DP_REPORT 22` changes as they arrive. Only perform `UNBIND 12` or `FACTORY_RESET 04` at the owner's request.

## Control framing

| Layer | Layout | Rules |
| --- | --- | --- |
| L1 | `flags:2 + packetID:6, fragmentIndex:u8, payload` | Flags in high two bits. 3 single, 1 first, 0 middle, 2 last. Start index at 0. Keep one packet ID throughout, then increment modulo 64 |
| L2 | `versionAndType:u8, command:u8, sequence:u8, body` | `30` request, `31` response, `32` notification in hex. Requests use 1…255, wrapping to 1 |
| TLV | `tag:u8, length:u16, value` | Byte count excludes the header. A response begins with `00 00 01 result`. Check success (0) before parsing the remainder |
| DP | `id:u8, type:u8, length:u16, value` | 0 raw, 1 bool (1 byte), 2 signed int (4), 3 enum (1), 4 UTF-8, 5 bitmap |

Subtract the two L1 bytes from the characteristic write limit. The iOS client caps the limit at the minimum of 512 and the two CoreBluetooth maximum write lengths. Discard incomplete packets on an index gap, mismatched ID, overflow or five-second timeout. Reset the reassembler after disconnection.

A `DP_GET` body is either empty (all fields) or tag 1 containing a byte array of IDs. Its successful result contains concatenated DP units. `DP_SET 20` and `DP_REPORT` carry DP units directly. Send writes only for supported writable fields. A full read can exceed the device limit (result `09`), in which case split the ID list. Missing fields on a partial update retain their previous state in that connection.

## Worked exchange

Read DP 64 and 65 using sequence 1 and a characteristic limit of 20. The response has its own L1 packet ID (2). These bytes are asserted by [testBatteryExchange](../Tests/ProtocolTests.swift).

```text
FF01   C1 00 30 21 01 01 00 02 40 41
FF02   42 00 31 21 01 00 00 01 00 40 02 00 04 00 00 00 54 41 02 00
FF02   82 01 04 FF FF FF FF
```

After reassembly, `31 21 01` matches the request and `00 00 01 00` signals success. The first value is `0x54` (left 84%). The second is signed −1 (right offline).

```swift
import Foundation
import SiBoProtocol

struct BatteryReader {
  private var rx = V3Reassembler()

  mutating func receive(_ fragment: Data) throws -> [UInt8: DPValue]? {
    guard let pdu = rx.feed(fragment) else { return nil }
    let packet = try V3Packet(pdu)
    guard packet.type == 1, packet.command == V3.Command.dpGet.rawValue,
          packet.sequence == 1 else { return nil }
    return try V3.parseDP(packet.result())
  }
}
```

Keep the reader between notifications. A full client also routes unsolicited messages, tracks the outstanding sequence and detects timeouts. See [BLEManager](../BLE/BLEManager.swift) and [DeviceStatusSync](../BLE/DeviceStatusSync.swift).

## Earbud data points

IDs are decimal. Treat unreported fields as optional. The original [earbud profile](BLE_DP_EARPHONE.md) covers earlier firmware. The [iOS extension notes](iOS-extensions.md) describe later fields and gesture mappings.

| ID | Type | Meaning |
| --- | --- | --- |
| 1, 2, 5, 6 | int, bool, int, string | Lower battery, primary charging, RSSI, Bluetooth name |
| 13 | int RW | Idle timeout in seconds, 0 or 60–3600 on the original profile |
| 64, 65 | int | Left and right battery. −1 offline, 0–100 valid. Never swap sides when the primary changes |
| 66, 67, 68 | enum | TWS pair, Classic Bluetooth phone link, network. Each 0 disconnected or 1 connected |
| 69 | int RW | Relay pairing code. Preserve the 32-bit bit pattern. Use a server-assigned value |
| 70, 71, 72 | enum, bool, enum | Intercom state (0 offline, 1 registering, 2 online, 3 calling, 4 ringing, 5 active), peer online, AI active |
| 73, 74, 75 | bool RW, enum, string | Automatic call recording, recording state, 20-character hex AI device ID |
| 76–78 | enum RW | Legacy single tap, double tap, triple tap. This client edits 77 and 78 |
| 79 | enum RW | 0 prefer PAN, 1 prefer BLE, 2 BLE only, 3 PAN only |
| 80 | enum | Selected route. 0 none, 1 PAN, 2 BLE |
| 81–89 | mixed | [Backend selection, noise reduction, intercom, call gestures and firmware versions](iOS-extensions.md) |

## Voice and routing

After authentication and capability bit 11, a configured phone can send `VOICE_HELLO 40`. Tag 1 is an 8-bit feature mask (1 AI, 2 intercom, 4 recording, OR as needed). Tag 2 is network availability (0/1). Use the intersection with the accepted mask. On V3.2, HELLO response tag `12` and `VOICE_EVENT 42` event 3 tag `0B` specify the route. A newer event takes precedence over an older HELLO reply. Host media only on route 2. Release the host with HELLO features 0 on entering the background. See [VoiceHost](../BLE/VoiceHost.swift).

Voice values on FF03/FF04 have no L1 header. Each value holds `sid:u8, firstSeq:u16, flags:u8, count:u8, [timestampMs:u32], count × (len:u8, encodedFrame)`. Bit 0 indicates a gap. Bit 2 includes the timestamp. Count is at least one. Pack consecutive frames within the negotiated media limit and ATT payload capacity. Each sequence counts individual frames modulo 65536.

| SID | Direction | Payload |
| --- | --- | --- |
| C1, C2 | From buds, to buds | AI audio up and synthesized speech down |
| C3, C4 | From buds, to buds | Intercom media |
| C5, C6, C7 | From buds | Raw recording directions and mixed Opus respectively. The local iOS recorder consumes C7 |

For C2, `MEDIA_CREDIT 43` tag 2 is an **exclusive** u16 window end. Compare sequences with signed 16-bit modular subtraction. Prioritize intercom and control traffic. See [VoiceFrames](../Core/VoiceFrames.swift) and [VoiceDownlink](../Core/IntercomProtocol.swift). The [voice supplement](BLE_VOICE_v3.1.md) lists all command fields and timing requirements.

## File transfer and OTA

On file-capable firmware, `FILE_LIST 30` enumerates entries. Commands `38/39` start/end sending to the device, `3A/3B` start/end receiving. File data uses `session:u8, absoluteOffset:u32, bytes`. Respect negotiated chunk size, byte window and `PRN 3D` receipts. Validate whole-file CRC32 before promoting a partial download. `ABORT 3E` ends a transfer. [BLEFileTransfer](../BLE/BLEFileTransfer.swift) includes resume and cancellation handling. The original earbud profile does not advertise these file capabilities. Jieli firmware updates use the separate AE00 service.

## UDP relay

The client uses an eight-byte header `pair:u32, kind:u8, 80(hex), call:u16`. Registration (1), unregistration (3) and keepalive (4) append the six-byte device ID in reverse order from HELLO tag 2. For registration and keepalive replies (2 and 5), the client checks for at least 16 bytes, success at offset 8 and peer presence at offset 9.

- Signal `10` hex carries a signal kind and sequence (one byte each). An invite (1) appends codec count and offers. Accept (3) appends a selected codec. Reject (4) and end (6) append a reason. Each codec is `id:u8, bitrate:u16, frameDurationInTenthsOfMs:u16`.
- Media `20` hex carries `codec:u8, count:u8` and repeated `seq:u16, len:u8, frame`.
- Recording `30/31/32` hex represents start/data/end. See [IntercomProtocol](../Core/IntercomProtocol.swift), [call state machine](../Core/IntercomCall.swift) and [250 synthetic packet sets](../Tests/relay-vectors.json) for exact byte layouts.

The relay service itself is outside this repository. Keep unencrypted media on a trusted test network. See [services](Services.md) for optional integrations.

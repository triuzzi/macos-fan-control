import Darwin
import Foundation
import IOKit

enum SMCError: Error {
  case serviceMissing
  case openFailed
  case callFailed
  case keyRejected
}

struct SMCMessage {
  var bytes = [UInt8](repeating: 0, count: 80)

  var key: UInt32 {
    get { readUInt32(at: 0) }
    set { writeUInt32(newValue, at: 0) }
  }

  var size: UInt32 {
    get { readUInt32(at: 28) }
    set { writeUInt32(newValue, at: 28) }
  }

  var type: UInt32 {
    get { readUInt32(at: 32) }
    set { writeUInt32(newValue, at: 32) }
  }

  var result: UInt8 { bytes[40] }

  var command: UInt8 {
    get { bytes[42] }
    set { bytes[42] = newValue }
  }

  var index: UInt32 {
    get { readUInt32(at: 44) }
    set { writeUInt32(newValue, at: 44) }
  }

  var payload: [UInt8] {
    get { Array(bytes[48..<80]) }
    set { for offset in 0..<min(newValue.count, 32) { bytes[48 + offset] = newValue[offset] } }
  }

  static func encode(_ name: String) -> UInt32 {
    let characters = Array(name.utf8)
    return UInt32(characters[0]) << 24 | UInt32(characters[1]) << 16 | UInt32(characters[2]) << 8 | UInt32(characters[3])
  }

  static func decode(_ key: UInt32) -> String {
    let characters = [UInt8(key >> 24 & 0xFF), UInt8(key >> 16 & 0xFF), UInt8(key >> 8 & 0xFF), UInt8(key & 0xFF)]
    return String(decoding: characters, as: UTF8.self)
  }

  static func number(type: UInt32, size: UInt32, payload: [UInt8]) -> Double {
    if decode(type) == "flt ", size == 4 {
      let bits = UInt32(payload[0]) | UInt32(payload[1]) << 8 | UInt32(payload[2]) << 16 | UInt32(payload[3]) << 24
      return Double(Float(bitPattern: bits))
    }
    if size == 1 { return Double(payload[0]) }
    if size == 4 {
      return Double(UInt32(payload[0]) << 24 | UInt32(payload[1]) << 16 | UInt32(payload[2]) << 8 | UInt32(payload[3]))
    }
    return -1
  }

  static func payload(of value: Float) -> [UInt8] {
    let bits = value.bitPattern
    return [UInt8(bits & 0xFF), UInt8(bits >> 8 & 0xFF), UInt8(bits >> 16 & 0xFF), UInt8(bits >> 24 & 0xFF)]
  }

  private func readUInt32(at offset: Int) -> UInt32 {
    UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
  }

  private mutating func writeUInt32(_ value: UInt32, at offset: Int) {
    bytes[offset] = UInt8(truncatingIfNeeded: value)
    bytes[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
    bytes[offset + 2] = UInt8(truncatingIfNeeded: value >> 16)
    bytes[offset + 3] = UInt8(truncatingIfNeeded: value >> 24)
  }
}

final class SMC {
  private var connection: io_connect_t = 0

  init() throws {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
    guard service != 0 else { throw SMCError.serviceMissing }
    defer { IOObjectRelease(service) }
    guard IOServiceOpen(service, mach_task_self_, 0, &connection) == kIOReturnSuccess else { throw SMCError.openFailed }
  }

  func close() {
    guard connection != 0 else { return }
    IOServiceClose(connection)
    connection = 0
  }

  func call(_ input: inout SMCMessage, _ output: inout SMCMessage) throws -> UInt8 {
    var outputSize = 80
    let status = input.bytes.withUnsafeBytes { inputBuffer in
      output.bytes.withUnsafeMutableBytes { outputBuffer in
        IOConnectCallStructMethod(connection, 2, inputBuffer.baseAddress, 80, outputBuffer.baseAddress, &outputSize)
      }
    }
    guard status == kIOReturnSuccess else { throw SMCError.callFailed }
    return output.bytes[40]
  }

  func readKey(_ name: String) throws -> (size: UInt32, type: UInt32, payload: [UInt8]) {
    var info = SMCMessage()
    info.key = SMCMessage.encode(name)
    info.command = 9
    var infoReply = SMCMessage()
    guard try call(&info, &infoReply) == 0 else { throw SMCError.keyRejected }

    var read = SMCMessage()
    read.key = SMCMessage.encode(name)
    read.command = 5
    read.size = infoReply.size
    var readReply = SMCMessage()
    guard try call(&read, &readReply) == 0 else { throw SMCError.keyRejected }

    return (infoReply.size, infoReply.type, readReply.payload)
  }

  func readNumber(_ name: String) throws -> Double {
    let key = try readKey(name)
    return SMCMessage.number(type: key.type, size: key.size, payload: key.payload)
  }

  func writeKey(_ name: String, size: UInt32, payload: [UInt8]) throws {
    var message = SMCMessage()
    message.key = SMCMessage.encode(name)
    message.command = 6
    message.size = size
    message.payload = payload
    var reply = SMCMessage()
    guard try call(&message, &reply) == 0 else { throw SMCError.keyRejected }
  }

  func writeFlag(_ name: String, _ flag: UInt8) throws {
    try writeKey(name, size: 1, payload: [flag])
  }
}

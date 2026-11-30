import Foundation

struct CommandFailure: Error {
  let message: String
  let code: Int32
  var prefixed = true

  static func usage(_ message: String) -> CommandFailure { CommandFailure(message: message, code: 2) }
  static func runtime(_ message: String) -> CommandFailure { CommandFailure(message: message, code: 1) }
}

func report(_ message: String) {
  FileHandle.standardError.write(Data(("fan_control: " + message + "\n").utf8))
}

func say(_ message: String) {
  FileHandle.standardOutput.write(Data((message + "\n").utf8))
}

func fixed(_ value: Double, _ digits: Int) -> String {
  String(format: "%.\(digits)f", value)
}

let settleMicroseconds: UInt32 = 400_000
let tolerance = 25.0
let maximumFans = 8
let defaultCeiling = 95.0
let defaultBelow = 50.0
let defaultTriggerOn = 80.0
let defaultTriggerBelow = 60.0
let sensorHottest = 0
let sensorCPU = 1
let sensorGPU = 2
let watchPollMicroseconds: UInt32 = 1_000_000
let stateDirectory = "/var/run"
let coolStatePath = "\(stateDirectory)/fan_control.cool"
let triggerStatePath = "\(stateDirectory)/fan_control.trigger"
let lockPath = "\(stateDirectory)/fan_control.lock"

var lockDescriptor: Int32 = -1

func sensorName(_ sensor: Int) -> String {
  sensor == sensorCPU ? "cpu" : sensor == sensorGPU ? "gpu" : "max"
}

func parseSensor(_ name: String) -> Int? {
  switch name {
  case "cpu": return sensorCPU
  case "gpu": return sensorGPU
  case "max": return sensorHottest
  default: return nil
  }
}

func groupPresent(_ sensor: Int, _ cpuCount: Int, _ gpuCount: Int) -> Bool {
  if sensor == sensorCPU { return cpuCount > 0 }
  if sensor == sensorGPU { return gpuCount > 0 }
  return cpuCount > 0 || gpuCount > 0
}

func reading(_ sensor: Int, _ cpu: Double, _ gpu: Double) -> Double {
  if sensor == sensorCPU { return cpu }
  if sensor == sensorGPU { return gpu }
  return max(cpu, gpu)
}

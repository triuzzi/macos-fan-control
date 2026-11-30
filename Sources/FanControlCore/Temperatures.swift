import Foundation

struct Temperatures {
  var cpu = 0.0
  var cpuSensors = 0
  var gpu = 0.0
  var gpuSensors = 0
}

func readTemperatures(_ smc: SMC) throws -> Temperatures {
  let total: Double
  do { total = try smc.readNumber("#KEY") } catch { throw CommandFailure.runtime("cannot read sensors") }

  var result = Temperatures()
  var cpuSum = 0.0
  var gpuSum = 0.0

  for index in 0..<Int(total) {
    var message = SMCMessage()
    message.command = 8
    message.index = UInt32(index)
    var reply = SMCMessage()
    guard (try? smc.call(&message, &reply)) != nil else { continue }

    let name = SMCMessage.decode(reply.key)
    let isCPU = name.hasPrefix("Tp")
    let isGPU = name.hasPrefix("Tg")
    if !isCPU && !isGPU { continue }

    guard let key = try? smc.readKey(name) else { continue }
    guard SMCMessage.decode(key.type) == "flt " else { continue }

    let celsius = SMCMessage.number(type: key.type, size: key.size, payload: key.payload)
    if celsius <= 20 || celsius >= 130 { continue }

    if isCPU {
      cpuSum += celsius
      result.cpuSensors += 1
    } else {
      gpuSum += celsius
      result.gpuSensors += 1
    }
  }

  result.cpu = result.cpuSensors > 0 ? cpuSum / Double(result.cpuSensors) : 0
  result.gpu = result.gpuSensors > 0 ? gpuSum / Double(result.gpuSensors) : 0
  return result
}

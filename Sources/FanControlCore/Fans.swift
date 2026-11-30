import Darwin
import Foundation

struct Fan {
  var actual = 0.0
  var minimum = 0.0
  var maximum = 0.0
  var target = 0.0
  var forced = false
}

func readFan(_ smc: SMC, index: Int) throws -> Fan {
  var fan = Fan()
  fan.actual = try smc.readNumber("F\(index)Ac")
  fan.minimum = try smc.readNumber("F\(index)Mn")
  fan.maximum = try smc.readNumber("F\(index)Mx")
  fan.target = try smc.readNumber("F\(index)Tg")
  fan.forced = try smc.readNumber("F\(index)md") >= 0.5
  return fan
}

func percent(_ fan: Fan, _ rpm: Double) -> Double {
  let span = fan.maximum - fan.minimum
  guard span > 0 else { return 0 }
  let result = (rpm - fan.minimum) / span * 100
  return min(max(result, 0), 100)
}

func force(_ smc: SMC, count: Int, percent requested: Double) throws {
  guard requested >= 0, requested <= 100 else { throw CommandFailure.usage("percent must be 0-100") }
  var wanted = [Float](repeating: 0, count: count)

  for index in 0..<count {
    let fan: Fan
    do { fan = try readFan(smc, index: index) } catch { throw CommandFailure.runtime("cannot read fan \(index)") }
    wanted[index] = Float(fan.minimum + (fan.maximum - fan.minimum) * requested / 100)
    do {
      try smc.writeKey("F\(index)Tg", size: 4, payload: SMCMessage.payload(of: wanted[index]))
      try smc.writeFlag("F\(index)md", 1)
    } catch {
      throw CommandFailure.runtime("write failed on fan \(index) (needs root)")
    }
  }

  usleep(settleMicroseconds)

  for index in 0..<count {
    guard let fan = try? readFan(smc, index: index) else { throw CommandFailure.runtime("cannot read fan \(index)") }
    guard fan.forced, abs(fan.target - Double(wanted[index])) <= tolerance else {
      throw CommandFailure.runtime("fan \(index) rejected the request")
    }
    say("fan \(index) forced to \(fixed(fan.target, 0)) rpm (\(fixed(requested, 0))%)")
  }
}

func automatic(_ smc: SMC, count: Int) throws {
  for index in 0..<count {
    do { try smc.writeFlag("F\(index)md", 0) } catch {
      throw CommandFailure.runtime("write failed on fan \(index) (needs root)")
    }
  }

  usleep(settleMicroseconds)

  for index in 0..<count {
    guard let fan = try? readFan(smc, index: index) else { throw CommandFailure.runtime("cannot read fan \(index)") }
    guard !fan.forced else { throw CommandFailure.runtime("fan \(index) still forced") }
    say("fan \(index) automatic")
  }
}

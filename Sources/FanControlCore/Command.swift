import Foundation

let usageText =
  "usage: fan_control status [--json] [--temps] | set <0-100> | max | auto | guard [--max-temp C] | cool [<0-100>] [--below C] [--max-temp C] | trigger [<0-100>] [--on C] [--below C] [--sensor max|cpu|gpu] [--max-temp C] | keys [prefix]"

func rawReport(_ message: String) {
  FileHandle.standardError.write(Data((message + "\n").utf8))
}

func strictNumber(_ text: String) -> Double? {
  guard !text.isEmpty else { return nil }
  return Double(text)
}

func printStatus(_ smc: SMC, count: Int, json: Bool, withTemperatures: Bool) throws {
  var fans: [Fan] = []
  for index in 0..<count {
    guard let fan = try? readFan(smc, index: index) else { throw CommandFailure.runtime("cannot read fan \(index)") }
    fans.append(fan)
  }

  var temperatures = Temperatures()
  if withTemperatures {
    do {
      temperatures = try readTemperatures(smc)
    } catch {
      throw CommandFailure.runtime("cannot read sensors")
    }
  }

  let cooling = readWatch(.cool)
  let trigger = readWatch(.trigger)

  if !json {
    for (index, fan) in fans.enumerated() {
      say(
        "fan \(index)  \(fixed(fan.actual, 0)) rpm  \(fixed(percent(fan, fan.actual), 0))%  target \(fixed(fan.target, 0))  \(fan.forced ? "forced" : "auto")"
      )
    }
    if withTemperatures { say("cpu \(fixed(temperatures.cpu, 1))C  gpu \(fixed(temperatures.gpu, 1))C") }
    if let cooling {
      say("cooling \(fixed(cooling.percent, 0))% until below \(fixed(cooling.below, 0))C (pid \(cooling.pid))")
    }
    if let trigger {
      say(
        "trigger \(trigger.holding ? "holding" : "armed") at \(fixed(trigger.on, 0))C: hold \(fixed(trigger.percent, 0))% until below \(fixed(trigger.below, 0))C (\(sensorName(trigger.sensor)), pid \(trigger.pid))"
      )
    }
    return
  }

  let fanEntries = fans.enumerated().map { index, fan in
    "{\"index\":\(index),\"actual\":\(fixed(fan.actual, 0)),\"minimum\":\(fixed(fan.minimum, 0)),\"maximum\":\(fixed(fan.maximum, 0)),\"target\":\(fixed(fan.target, 0)),\"percent\":\(fixed(percent(fan, fan.actual), 1)),\"forced\":\(fan.forced ? "true" : "false")}"
  }
  var output = "{\"fanCount\":\(count),\"fans\":[\(fanEntries.joined(separator: ","))]"
  if let cooling {
    output +=
      ",\"cooling\":{\"percent\":\(fixed(cooling.percent, 0)),\"below\":\(fixed(cooling.below, 0)),\"pid\":\(cooling.pid)}"
  }
  if let trigger {
    output +=
      ",\"trigger\":{\"percent\":\(fixed(trigger.percent, 0)),\"on\":\(fixed(trigger.on, 0)),\"below\":\(fixed(trigger.below, 0)),\"sensor\":\"\(sensorName(trigger.sensor))\",\"state\":\"\(trigger.holding ? "holding" : "armed")\",\"pid\":\(trigger.pid)}"
  }
  if withTemperatures {
    output +=
      ",\"temperatures\":{\"cpu\":\(fixed(temperatures.cpu, 1)),\"cpuSensors\":\(temperatures.cpuSensors),\"gpu\":\(fixed(temperatures.gpu, 1)),\"gpuSensors\":\(temperatures.gpuSensors)}"
  }
  say(output + "}")
}

func listKeys(_ smc: SMC, prefix: String?) throws {
  guard let total = try? smc.readNumber("#KEY") else { throw CommandFailure(message: "", code: 1) }

  for index in 0..<Int(total) {
    var message = SMCMessage()
    message.command = 8
    message.index = UInt32(index)
    var reply = SMCMessage()
    guard (try? smc.call(&message, &reply)) != nil else { continue }

    let name = SMCMessage.decode(reply.key)
    if let prefix, !name.hasPrefix(prefix) { continue }
    guard let key = try? smc.readKey(name) else { continue }

    let typeName = SMCMessage.decode(key.type)
    let value = SMCMessage.number(type: key.type, size: key.size, payload: key.payload)
    say("\(name.padding(toLength: 5, withPad: " ", startingAt: 0)) \(typeName.padding(toLength: 5, withPad: " ", startingAt: 0)) \(fixed(value, 2))")
  }
}

func execute(_ arguments: [String]) throws -> Int32 {
  let command = arguments.count > 1 ? arguments[1] : "status"
  var json = false
  var withTemperatures = false
  var ceiling = defaultCeiling
  var below = defaultBelow
  var onTemperature = defaultTriggerOn
  var belowGiven = false
  var onGiven = false
  var sensorGiven = false
  var sensor = sensorHottest

  var index = 2
  while index < arguments.count {
    switch arguments[index] {
    case "--json":
      json = true
    case "--temps":
      withTemperatures = true
    case "--max-temp":
      index += 1
      guard index < arguments.count, let value = strictNumber(arguments[index]) else {
        throw CommandFailure.usage("--max-temp needs a number")
      }
      ceiling = value
    case "--below":
      index += 1
      guard index < arguments.count, let value = strictNumber(arguments[index]) else {
        throw CommandFailure.usage("--below needs a number")
      }
      below = value
      belowGiven = true
    case "--on":
      index += 1
      guard index < arguments.count, let value = strictNumber(arguments[index]) else {
        throw CommandFailure.usage("--on needs a number")
      }
      onTemperature = value
      onGiven = true
    case "--sensor":
      index += 1
      guard index < arguments.count, let value = parseSensor(arguments[index]) else {
        throw CommandFailure.usage("--sensor must be max, cpu or gpu")
      }
      sensor = value
      sensorGiven = true
    default:
      break
    }
    index += 1
  }

  let takesPercent = command == "set" || command == "cool" || command == "trigger"
  var positional = 100.0
  var positionalGiven = false
  if takesPercent, arguments.count > 2, !arguments[2].hasPrefix("-") {
    guard let value = strictNumber(arguments[2]), value >= 0, value <= 100 else {
      throw CommandFailure.usage("percent must be 0-100")
    }
    positional = value
    positionalGiven = true
  }
  if command == "trigger" && !belowGiven { below = defaultTriggerBelow }
  if onGiven && command != "trigger" { throw CommandFailure.usage("--on only applies to trigger") }
  if sensorGiven && command != "trigger" { throw CommandFailure.usage("--sensor only applies to trigger") }

  let smc: SMC
  do {
    smc = try SMC()
  } catch SMCError.serviceMissing {
    throw CommandFailure.runtime("no AppleSMC")
  } catch {
    throw CommandFailure.runtime("cannot open AppleSMC")
  }
  defer { smc.close() }

  if command == "keys" {
    try listKeys(smc, prefix: arguments.count > 2 ? arguments[2] : nil)
    return 0
  }

  if command == "__watch" {
    guard arguments.count == 10 else { throw CommandFailure.usage(usageText) }
    var watch = Watch()
    watch.kind = arguments[2] == "cool" ? .cool : .trigger
    let count = Int(arguments[3]) ?? 0
    watch.percent = Double(arguments[4]) ?? 0
    watch.below = Double(arguments[5]) ?? 0
    watch.ceiling = Double(arguments[6]) ?? 0
    watch.on = Double(arguments[7]) ?? 0
    watch.sensor = Int(arguments[8]) ?? sensorHottest
    watch.holding = arguments[9] == "1"
    watch.pid = getpid()
    guard let started = processStartTime(watch.pid) else { throw CommandFailure.runtime("cannot read the watcher identity") }
    watch.started = started
    guard writeWatch(watch) else { throw CommandFailure.runtime("cannot record the watcher state") }
    watchLoop(smc, count: count, watch: watch)
  }

  guard let fanCount = try? smc.readNumber("FNum"), fanCount > 0 else {
    throw CommandFailure.runtime("cannot read FNum")
  }
  let fans = min(Int(fanCount), maximumFans)

  let writes =
    command == "max" || command == "auto" || command == "guard" || command == "cool" || command == "trigger"
    || (command == "set" && positionalGiven)

  if command == "cool" {
    guard below > 0, below < 130 else { throw CommandFailure.usage("--below must be 0-130") }
    guard below < ceiling else {
      throw CommandFailure.usage("--below must be under the \(fixed(ceiling, 0))C ceiling")
    }
  }
  if command == "trigger" {
    guard below > 0, below < 130 else { throw CommandFailure.usage("--below must be 0-130") }
    guard onTemperature > 0, onTemperature < 130 else { throw CommandFailure.usage("--on must be 0-130") }
    guard onTemperature > below else { throw CommandFailure.usage("--on must be above --below") }
    guard onTemperature < ceiling else {
      throw CommandFailure.usage("--on must be under the \(fixed(ceiling, 0))C ceiling")
    }
  }
  if writes && geteuid() != 0 { throw CommandFailure.runtime("\(command) needs root") }
  if writes { try lockCommands() }

  switch command {
  case "status":
    try printStatus(smc, count: fans, json: json, withTemperatures: withTemperatures)
  case "max":
    stopWatchers()
    try force(smc, count: fans, percent: 100)
  case "auto":
    stopWatchers()
    try automatic(smc, count: fans)
  case "set" where positionalGiven:
    stopWatchers()
    try force(smc, count: fans, percent: positional)
  case "guard":
    try guardFans(smc, count: fans, ceiling: ceiling)
  case "cool":
    try cool(smc, count: fans, percent: positional, below: below, ceiling: ceiling)
  case "trigger":
    var request = Watch()
    request.kind = .trigger
    request.on = onTemperature
    request.percent = positional
    request.below = below
    request.ceiling = ceiling
    request.sensor = sensor
    try armTrigger(smc, count: fans, request: request)
  default:
    throw CommandFailure(message: usageText, code: 2, prefixed: false)
  }
  return 0
}

public func run(_ arguments: [String]) -> Int32 {
  do {
    return try execute(arguments)
  } catch let failure as CommandFailure {
    guard !failure.message.isEmpty else { return failure.code }
    if failure.prefixed { report(failure.message) } else { rawReport(failure.message) }
    return failure.code
  } catch {
    report("\(error)")
    return 1
  }
}

import Darwin
import Foundation

enum WatchKind {
  case cool
  case trigger

  var path: String { self == .cool ? coolStatePath : triggerStatePath }
}

struct Watch {
  var kind: WatchKind = .cool
  var pid: Int32 = 0
  var started: UInt64 = 0
  var percent = 0.0
  var below = 0.0
  var ceiling = 0.0
  var on = 0.0
  var sensor = sensorHottest
  var holding = false
}

func processStartTime(_ pid: Int32) -> UInt64? {
  var info = kinfo_proc()
  var size = MemoryLayout<kinfo_proc>.size
  var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
  guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, info.kp_proc.p_pid == pid else { return nil }
  return UInt64(info.kp_proc.p_starttime.tv_sec) * 1_000_000 + UInt64(info.kp_proc.p_starttime.tv_usec)
}

private func fields(_ path: String) -> [String]? {
  guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
  let parts = text.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init)
  return parts.isEmpty ? nil : parts
}

private func parseRecord(_ kind: WatchKind, _ parts: [String]) -> Watch? {
  var watch = Watch()
  watch.kind = kind
  if parts.first == "v2" {
    guard parts.count == (kind == .cool ? 6 : 9),
          let pid = Int32(parts[1]), let started = UInt64(parts[2]) else { return nil }
    watch.pid = pid
    watch.started = started
    if kind == .cool {
      guard let percent = Double(parts[3]), let below = Double(parts[4]), let ceiling = Double(parts[5]) else { return nil }
      watch.percent = percent
      watch.below = below
      watch.ceiling = ceiling
    } else {
      guard let on = Double(parts[3]), let percent = Double(parts[4]), let below = Double(parts[5]),
            let ceiling = Double(parts[6]), let sensor = Int(parts[7]), let holding = Int(parts[8]) else { return nil }
      watch.on = on
      watch.percent = percent
      watch.below = below
      watch.ceiling = ceiling
      watch.sensor = sensor
      watch.holding = holding != 0
    }
    return watch
  }

  guard parts.count == (kind == .cool ? 4 : 7), let pid = Int32(parts[0]) else { return nil }
  watch.pid = pid
  if kind == .cool {
    guard let percent = Double(parts[1]), let below = Double(parts[2]), let ceiling = Double(parts[3]) else { return nil }
    watch.percent = percent
    watch.below = below
    watch.ceiling = ceiling
  } else {
    guard let on = Double(parts[1]), let percent = Double(parts[2]), let below = Double(parts[3]),
          let ceiling = Double(parts[4]), let sensor = Int(parts[5]), let holding = Int(parts[6]) else { return nil }
    watch.on = on
    watch.percent = percent
    watch.below = below
    watch.ceiling = ceiling
    watch.sensor = sensor
    watch.holding = holding != 0
  }

  guard let started = processStartTime(pid) else { return nil }
  guard let attributes = try? FileManager.default.attributesOfItem(atPath: kind.path),
        let modified = attributes[.modificationDate] as? Date else { return nil }
  let written = UInt64(modified.timeIntervalSince1970 * 1_000_000)
  guard started <= written else { return nil }
  watch.started = started
  return watch
}

func readWatch(_ kind: WatchKind) -> Watch? {
  guard let parts = fields(kind.path), let watch = parseRecord(kind, parts) else { return nil }
  guard let started = processStartTime(watch.pid), started == watch.started else { return nil }
  return watch
}

@discardableResult
func writeWatch(_ watch: Watch) -> Bool {
  let text: String
  if watch.kind == .cool {
    text = String(format: "v2 %d %llu %.2f %.2f %.2f\n", watch.pid, watch.started, watch.percent, watch.below, watch.ceiling)
  } else {
    text = String(
      format: "v2 %d %llu %.2f %.2f %.2f %.2f %d %d\n",
      watch.pid, watch.started, watch.on, watch.percent, watch.below, watch.ceiling, watch.sensor, watch.holding ? 1 : 0
    )
  }
  return (try? text.write(toFile: watch.kind.path, atomically: false, encoding: .utf8)) != nil
}

func removeOwnWatch(_ kind: WatchKind) {
  guard let own = processStartTime(getpid()), let watch = readWatch(kind) else { return }
  guard watch.pid == getpid(), watch.started == own else { return }
  try? FileManager.default.removeItem(atPath: kind.path)
}

func stopWatch(_ kind: WatchKind) {
  if let watch = readWatch(kind) {
    kill(watch.pid, SIGTERM)
    var attempt = 0
    while attempt < 40 && kill(watch.pid, 0) == 0 {
      usleep(25_000)
      attempt += 1
    }
    if kill(watch.pid, 0) == 0 { kill(watch.pid, SIGKILL) }
  }
  try? FileManager.default.removeItem(atPath: kind.path)
}

func stopWatchers() {
  stopWatch(.cool)
  stopWatch(.trigger)
}

func lockCommands() throws {
  lockDescriptor = open(lockPath, O_CREAT | O_RDWR, 0o644)
  guard lockDescriptor >= 0 else { throw CommandFailure.runtime("cannot open \(lockPath)") }
  guard flock(lockDescriptor, LOCK_EX) == 0 else {
    close(lockDescriptor)
    lockDescriptor = -1
    throw CommandFailure.runtime("cannot lock \(lockPath)")
  }
}

func watchLoop(_ smc: SMC, count: Int, watch: Watch) -> Never {
  var current = watch
  while true {
    usleep(watchPollMicroseconds)

    guard let owner = readWatch(current.kind), owner.pid == getpid(), owner.started == current.started else {
      if current.kind == .cool || current.holding { _ = try? automatic(smc, count: count) }
      _exit(0)
    }

    guard let temperatures = try? readTemperatures(smc),
          groupPresent(current.sensor, temperatures.cpuSensors, temperatures.gpuSensors) else {
      _ = try? automatic(smc, count: count)
      removeOwnWatch(current.kind)
      _exit(0)
    }

    let hottest = reading(current.sensor, temperatures.cpu, temperatures.gpu)

    if current.kind == .cool {
      if hottest < current.below || hottest > current.ceiling {
        _ = try? automatic(smc, count: count)
        removeOwnWatch(current.kind)
        _exit(0)
      }
      continue
    }

    if !current.holding && hottest >= current.on {
      if (try? force(smc, count: count, percent: current.percent)) == nil {
        _ = try? automatic(smc, count: count)
        removeOwnWatch(current.kind)
        _exit(1)
      }
      current.holding = true
      if !writeWatch(current) {
        _ = try? automatic(smc, count: count)
        _exit(1)
      }
    } else if current.holding && hottest > current.ceiling {
      _ = try? automatic(smc, count: count)
      removeOwnWatch(current.kind)
      _exit(0)
    } else if current.holding && hottest <= current.below {
      if (try? automatic(smc, count: count)) != nil {
        current.holding = false
        writeWatch(current)
      }
    }
  }
}

func executablePath() -> String {
  var size = UInt32(PATH_MAX)
  var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
  guard _NSGetExecutablePath(&buffer, &size) == 0 else { return CommandLine.arguments[0] }
  return String(cString: buffer)
}

func spawnWatcher(_ watch: Watch, count: Int) throws -> Int32 {
  var fileActions: posix_spawn_file_actions_t?
  posix_spawn_file_actions_init(&fileActions)
  defer { posix_spawn_file_actions_destroy(&fileActions) }
  for descriptor in Int32(0)...2 {
    posix_spawn_file_actions_addopen(&fileActions, descriptor, "/dev/null", O_RDWR, 0)
  }

  var attributes: posix_spawnattr_t?
  posix_spawnattr_init(&attributes)
  defer { posix_spawnattr_destroy(&attributes) }
  posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))

  // Built as a typed array before mapping: inferring the element type from the
  // ternaries and the `strdup` map at once exceeds the type checker's budget on
  // older toolchains (Xcode 26.4 fails with "unable to type-check this
  // expression in reasonable time").
  let stringArguments: [String] = [
    "fan_control",
    "__watch",
    watch.kind == .cool ? "cool" : "trigger",
    String(count),
    String(watch.percent),
    String(watch.below),
    String(watch.ceiling),
    String(watch.on),
    String(watch.sensor),
    watch.holding ? "1" : "0",
  ]
  var rawArguments: [UnsafeMutablePointer<CChar>?] = stringArguments.map {
    strdup($0)
  }
  rawArguments.append(nil)
  defer { for argument in rawArguments where argument != nil { free(argument) } }

  var pid: pid_t = 0
  let result = posix_spawn(&pid, executablePath(), &fileActions, &attributes, &rawArguments, environ)
  guard result == 0 else { throw CommandFailure.runtime("cannot start the watcher") }
  return pid
}

func startWatch(_ smc: SMC, count: Int, watch: Watch) throws -> Watch {
  let pid = try spawnWatcher(watch, count: count)

  for _ in 0..<80 {
    if let record = readWatch(watch.kind), record.pid == pid { return record }
    usleep(25_000)
  }

  kill(pid, SIGKILL)
  throw CommandFailure.runtime("cannot record the watcher state")
}

func cool(_ smc: SMC, count: Int, percent: Double, below: Double, ceiling: Double) throws {
  stopWatchers()

  do {
    try force(smc, count: count, percent: percent)
  } catch {
    _ = try? automatic(smc, count: count)
    throw error
  }

  var watch = Watch()
  watch.kind = .cool
  watch.percent = percent
  watch.below = below
  watch.ceiling = ceiling

  do {
    _ = try startWatch(smc, count: count, watch: watch)
  } catch {
    _ = try? automatic(smc, count: count)
    throw error
  }

  say("cooling at \(fixed(percent, 0))% until below \(fixed(below, 0))C (background)")
}

func armTrigger(_ smc: SMC, count: Int, request: Watch) throws {
  let temperatures: Temperatures
  do {
    temperatures = try readTemperatures(smc)
  } catch {
    throw CommandFailure.runtime("cannot read sensors")
  }
  guard groupPresent(request.sensor, temperatures.cpuSensors, temperatures.gpuSensors) else {
    throw CommandFailure.runtime("no \(sensorName(request.sensor)) sensors to watch")
  }

  stopWatchers()

  var armed = request
  armed.holding = reading(request.sensor, temperatures.cpu, temperatures.gpu) >= request.on
  if armed.holding {
    do {
      try force(smc, count: count, percent: request.percent)
    } catch {
      _ = try? automatic(smc, count: count)
      throw error
    }
  } else if (try? automatic(smc, count: count)) == nil {
    throw CommandFailure.runtime("cannot hand the fans back to the firmware")
  }

  do {
    _ = try startWatch(smc, count: count, watch: armed)
  } catch {
    _ = try? automatic(smc, count: count)
    throw error
  }

  say(
    "trigger \(armed.holding ? "holding" : "armed") at \(fixed(armed.on, 0))C: hold \(fixed(armed.percent, 0))% until below \(fixed(armed.below, 0))C (\(sensorName(armed.sensor)), background)"
  )
}

func guardFans(_ smc: SMC, count: Int, ceiling: Double) throws {
  let temperatures: Temperatures
  do {
    temperatures = try readTemperatures(smc)
  } catch {
    throw CommandFailure.runtime("cannot read sensors")
  }

  let hottest = max(temperatures.cpu, temperatures.gpu)
  var forced = false
  for index in 0..<count {
    guard let fan = try? readFan(smc, index: index) else { throw CommandFailure.runtime("cannot read fan \(index)") }
    if fan.forced { forced = true }
  }

  guard forced, hottest > ceiling else {
    say("ok \(fixed(hottest, 1))C")
    return
  }

  say("guard tripped at \(fixed(hottest, 1))C (ceiling \(fixed(ceiling, 0))C)")
  stopWatchers()
  try automatic(smc, count: count)
}

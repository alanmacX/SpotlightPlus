import Foundation
import Darwin

typealias Map = [String: Any]
let fm = FileManager.default
let library = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library")
let root = library.appendingPathComponent("Application Support/SpotlightPlus")
let prefs = library.appendingPathComponent("Preferences")
let cache = prefs.appendingPathComponent("com.apple.CloudSubscriptionFeatures.cache.plist")
let hosts = prefs.appendingPathComponent("ByHost")
let journal = root.appendingPathComponent("silent-ui-journal.plist")
let marker = root.appendingPathComponent("silent-ui-process.json")
let service = "gui/\(getuid())/com.apple.campo"
let feature = "ai.enhanced-siri"
let denied = "com.apple.gms.availability.accessNotGrantedUseCases"
let prefix = "com.apple.gms.enhancedSiri."
let clockNow = { ProcessInfo.processInfo.systemUptime }
struct Failure: Error { let reason: String; init(_ s: String) { reason = s } }

func task(_ path: String, _ args: [String], _ pipe: Pipe) throws -> Process {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    p.standardOutput = pipe
    try p.run()
    return p
}

func campo() throws -> Int32? {
    let pipe = Pipe()
    let p = try task("/bin/launchctl", ["print", service], pipe)
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    guard p.terminationStatus == 0 else { throw Failure("Campo not registered") }
    for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
        let s = line.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("pid = ") { return Int32(s.dropFirst(6)) }
    }
    return nil
}

func bootID() throws -> String {
    var bytes = [CChar](repeating: 0, count: 64)
    var size = bytes.count
    guard sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0 else {
        throw Failure("boot ID unavailable")
    }
    return String(cString: bytes)
}

func encode(_ x: Any) throws -> Data {
    try PropertyListSerialization.data(fromPropertyList: x, format: .binary, options: 0)
}
func decode<T>(_ data: Data) throws -> T {
    guard let x = try PropertyListSerialization.propertyList(from: data, format: nil) as? T
    else { throw Failure("invalid plist") }
    return x
}
func hostFile(_ url: URL) -> Bool {
    url.deletingLastPathComponent().path == hosts.path &&
    url.lastPathComponent.hasPrefix(".GlobalPreferences.") && url.pathExtension == "plist"
}

// Journal only touched keys so concurrent updates to other preferences survive.
func prepare() throws -> [(URL, Data)] {
    let files = try fm.contentsOfDirectory(at: hosts, includingPropertiesForKeys: nil).filter(hostFile)
    guard !files.isEmpty else { throw Failure("ByHost not ready") }
    var records = [Map]()
    var updates = [(URL, Data)]()
    for url in [cache] + files {
        var data: Map = try decode(Data(contentsOf: url))
        var changes = Map()
        if url == cache {
            guard let blob = data[feature] as? Data else { throw Failure("cache not ready") }
            var entry: Map = try decode(blob)
            guard var value = entry["value"] as? Map else { throw Failure("missing value") }
            let expiry = Date().addingTimeInterval(600)
            value["canUse"] = true
            value["cacheTill"] = expiry
            entry["value"] = value
            entry["expiration"] = expiry
            entry["fetched"] = Date()
            changes[feature] = try encode(entry)
        } else {
            if let list = data[denied] as? [String] {
                changes[denied] = list.filter { $0 != "com.apple.Siri.EnhancedSiriDisablement" }
            }
            changes[prefix+"availability"] = true
            changes[prefix+"reasons"] = [String]()
            changes[prefix+"lastUpdated"] = Date()
        }
        var keys = Map()
        for (key, value) in changes {
            var old: Map = ["present": data[key] != nil]
            old["value"] = data[key]
            keys[key] = old
            data[key] = value
        }
        records.append(["path": url.path, "keys": keys])
        updates.append((url, try encode(data)))
    }
    try encode(records).write(to: journal, options: .atomic)
    return updates
}

func restore() throws {
    guard fm.fileExists(atPath: journal.path) else { return }
    let records: [Map] = try decode(Data(contentsOf: journal))
    for record in records {
        guard let path = record["path"] as? String, let keys = record["keys"] as? [String: Map]
        else { throw Failure("invalid journal") }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        guard url.path == cache.path || hostFile(url) else { throw Failure("unexpected journal path") }
        var data: Map = try decode(Data(contentsOf: url))
        for (key, old) in keys { data[key] = old["value"] }
        try encode(data).write(to: url, options: .atomic)
    }
    try fm.removeItem(at: journal)
}

// Never open the historical unified log archive. Match only the new Campo PID.
func selectUI() throws -> Int32 {
    let pipe = Pipe()
    let stream = try task("/usr/bin/log", ["stream", "--style", "ndjson", "--info", "--timeout", "15s",
        "--predicate", """
        eventMessage BEGINSWITH "Enhanced Siri returning:" OR
        (subsystem == "com.apple.CampoUI" AND category == "AssistantIsland" AND
        (eventMessage BEGINSWITH "#islandWindow" OR eventMessage BEGINSWITH "#islandTransition"))
        """], pipe)
    defer {
        if stream.isRunning { kill(stream.processIdentifier, SIGKILL) }
        stream.waitUntilExit()
    }
    let fd = pipe.fileHandleForReading.fileDescriptor
    guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw Failure("pipe setup") }
    var buffer = Data()
    var bytes = [UInt8](repeating: 0, count: 8192)
    func drain() {
        let n = read(fd, &bytes, bytes.count)
        if n > 0 { buffer.append(contentsOf: bytes.prefix(n)) }
    }
    let ready = clockNow() + 1
    repeat {
        usleep(20000)
        drain()
    } while buffer.isEmpty && clockNow() < ready
    guard stream.isRunning else { throw Failure("live logs unavailable") }
    let previous = try campo()
    let updates = try prepare()
    for (url, data) in updates { try data.write(to: url, options: .atomic) }
    if let previous {
        guard previous > 1, try campo() == previous, kill(previous, SIGTERM) == 0
        else { throw Failure("Campo changed during startup") }
    } else {
        let start = try task("/bin/launchctl", ["kickstart", service], Pipe())
        start.waitUntilExit()
        guard start.terminationStatus == 0 else { throw Failure("Campo kickstart failed") }
    }
    var next: Int32?
    var available = false
    var island = false
    let deadline = clockNow() + 10
    while clockNow() < deadline {
        if next == nil || next == previous { next = try campo() }
        drain()
        if let pid = next, pid != previous {
            while let end = buffer.firstIndex(of: 10) {
                let line = buffer[..<end]
                buffer.removeSubrange(...end)
                if let row = try? JSONSerialization.jsonObject(with: line) as? Map,
                   row["processID"] as? Int32 == pid,
                   let message = row["eventMessage"] as? String {
                    if message.hasPrefix("Enhanced Siri returning:") {
                        available = message.hasPrefix("Enhanced Siri returning: available")
                    } else if message.hasPrefix("#islandWindow") || message.hasPrefix("#islandTransition") {
                        island = true
                    }
                }
            }
            if available && island {
                usleep(700000)
                guard try campo() == pid else { throw Failure("Campo exited") }
                return pid
            }
        }
        usleep(50000)
    }
    throw Failure("Campo startup timed out: available=\(available) island=\(island)")
}



// A normal Island dismissal can be followed by another generic Spotlight
// dismissal. Only count an isolated legacy dismissal, not the trailing one.
struct Detector {
    var lastIsland = -Double.infinity
    var pending: Double?
    var active = false

    mutating func observe(_ message: String, at now: Double) {
        if message.hasPrefix("#islandWindow dismissWindow state=SpotlightWindowState"),
           message.contains("SFViewDisappearEvent(rawValue: 0)") {
            if now - lastIsland > 5 && pending == nil {
                active = false
                pending = now + 2
            }
        } else if message.hasPrefix("#islandTransition") || message.hasPrefix("#islandWindow invocation=")
                    || message.hasPrefix("#islandWindow bring-up") {
            lastIsland = now
            pending = nil
            if message.contains("→ hidden") || message.contains("invocation=dismissed") {
                active = false
            } else if message.contains("→ prompt") || message.contains("invocation=invok") {
                active = true
            }
        } else if message.hasPrefix("Enhanced Siri returning: unavailable") {
            if !active { pending = now + 3 }
        } else if message.hasPrefix("Enhanced Siri returning: available") {
            pending = nil
        }
    }

    mutating func due(_ now: Double) -> Bool {
        guard let deadline = pending, now >= deadline else { return false }
        pending = nil
        return !active && now - deadline < 10
    }
}

func watch() throws {
    // Keep one filtered live subscription. No history, search text or log files.
    let pipe = Pipe()
    let predicate = """
    process == "Siri AI" AND
    ((subsystem == "com.apple.CampoUI" AND category == "AssistantIsland" AND
    (eventMessage BEGINSWITH "#islandWindow" OR eventMessage BEGINSWITH "#islandTransition"))
    OR eventMessage BEGINSWITH "Enhanced Siri returning:")
    """
    let stream = try task("/usr/bin/log", ["stream", "--style", "ndjson", "--info",
        "--no-backtrace", "--predicate", predicate], pipe)
    defer {
        if stream.isRunning { kill(stream.processIdentifier, SIGKILL) }
        stream.waitUntilExit()
    }
    let fd = pipe.fileHandleForReading.fileDescriptor
    var buffer = Data()
    var bytes = [UInt8](repeating: 0, count: 8192)
    var detector = Detector()
    var tracked: Int32?
    var check = 0.0
    while stream.isRunning {
        let now = clockNow()
        let repair = detector.due(now)
        if repair || now >= check {
            do {
                try autoreleasepool { try main(recover: repair ? tracked : nil) }
                let current = try campo()
                if current != tracked {
                    tracked = current
                    detector = Detector()
                }
            } catch { print("monitor: \(error)") }
            check = clockNow() + 60
        }
        let deadline = min(check, detector.pending ?? check)
        var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let result = poll(&item, 1, Int32(max(0, ceil((deadline - clockNow()) * 1000))))
        if result < 0 && errno != EINTR { throw Failure("monitor poll failed") }
        if result <= 0 { continue }
        let count = read(fd, &bytes, bytes.count)
        if count <= 0 { break }
        buffer.append(contentsOf: bytes.prefix(count))
        while let end = buffer.firstIndex(of: 10) {
            let line = buffer[..<end]
            buffer.removeSubrange(...end)
            autoreleasepool {
                guard let pid = tracked,
                      let row = try? JSONSerialization.jsonObject(with: line) as? Map,
                      row["processID"] as? Int32 == pid,
                      let message = row["eventMessage"] as? String else { return }
                detector.observe(message, at: clockNow())
            }
        }
        if buffer.count > 65536 { buffer.removeAll() }
    }
    throw Failure("live subscription ended")
}

func main(recover: Int32? = nil) throws {
    let begin = clockNow()
    let boot = try bootID()
    func readMarker() -> Map { (try? JSONSerialization.jsonObject(with: Data(contentsOf: marker)) as? Map) ?? [:] }
    if CommandLine.arguments.contains("status") {
        let saved = readMarker()
        let pid = try campo()
        let matched = pid != nil && saved["pid"] as? Int32 == pid && saved["boot"] as? String == boot
        print("campo_pid=\(pid ?? 0) marker_matches=\(matched) island_seen_at_startup=\(matched && saved["island"] as? Bool == true) pending_restore=\(fm.fileExists(atPath: journal.path))")
        return
    }
    let lock = open(root.appendingPathComponent("silent-ui.lock").path, O_CREAT | O_RDWR, 0o600)
    guard lock >= 0 else { throw Failure("lock open failed") }
    defer { close(lock) }
    guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { return }
    try restore()
    let saved = readMarker()
    if CommandLine.arguments.contains("--restore") { return }
    if !CommandLine.arguments.contains("--force"), saved["boot"] as? String == boot,
       let pid = saved["pid"] as? Int32, try campo() == pid {
        guard recover == pid else { return }
        let cooldown = root.appendingPathComponent("last-fallback")
        let now = Date().timeIntervalSince1970
        if let text = try? String(contentsOf: cooldown, encoding: .utf8),
           let last = Double(text), (0..<120).contains(now - last) { return }
        try String(now).write(to: cooldown, atomically: true, encoding: .utf8)
        print("fallback_detected_pid=\(pid)")
    }
    let attempt = root.appendingPathComponent("last-attempt")
    if !CommandLine.arguments.contains("--force"),
       let last = try? String(contentsOf: attempt, encoding: .utf8),
       let stamp = Double(last), (0..<45).contains(Date().timeIntervalSince1970 - stamp) { return }
    // Retry only while login services initialize, before any temporary change.
    let deadline = begin + 12
    while clockNow() < deadline {
        if fm.fileExists(atPath: cache.path),
           let files = try? fm.contentsOfDirectory(at: hosts, includingPropertiesForKeys: nil),
           files.contains(where: hostFile) {
            do { _ = try campo(); break } catch { /* Wait for launchd registration. */ }
        }
        usleep(250000)
    }
    let pid: Int32
    try String(Date().timeIntervalSince1970).write(to: attempt, atomically: true, encoding: .utf8)
    do { pid = try selectUI() }
    catch { try restore(); throw error }
    try restore()
    let state: Map = ["pid": pid, "boot": boot, "island": true, "selectedAt": Date().timeIntervalSince1970]
    try JSONSerialization.data(withJSONObject: state).write(to: marker, options: .atomic)
    try? fm.removeItem(at: attempt)
    print("confirmed_pid=\(pid) restored=true elapsed_ms=\(Int((clockNow()-begin)*1000))")
}
umask(0o077)
setbuf(stdout, nil)
if CommandLine.arguments.contains("--watch") {
    do { try watch() } catch { print("monitor: \(error)"); exit(1) }
    exit(0)
}
signal(SIGTERM, SIG_IGN)
signal(SIGINT, SIG_IGN)
do { try main() } catch { print("keeper: \(error)"); exit(1) }

import Foundation
import Darwin
import XPC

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
    var unavailableSince: Double?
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
                        unavailableSince = available ? nil : (unavailableSince ?? clockNow())
                    } else if message.hasPrefix("#islandWindow") || message.hasPrefix("#islandTransition") {
                        island = true
                    }
                }
            }
            if let since = unavailableSince, clockNow() - since > 1 {
                throw Failure("Campo reported unavailable")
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

// launchd holds the notifyd subscription while the helper is not running.
let events = DispatchSemaphore(value: 0)

func gmsStamp() -> String {
    let path = prefs.appendingPathComponent("com.apple.gms.availability.plist")
    var info = stat()
    guard stat(path.path, &info) == 0 else { return "missing" }
    return "\(info.st_ino):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec)"
}

func main() throws {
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
    guard flock(lock, LOCK_EX) == 0 else { throw Failure("lock failed") }
    try restore()
    let saved = readMarker()
    if CommandLine.arguments.contains("--restore") { return }
    let agent = CommandLine.arguments.contains("--agent")
    let notified = agent && events.wait(timeout: .now() + 0.25) == .success
    let changed = saved["gmsStamp"] as? String != gmsStamp()
    let forced = CommandLine.arguments.contains("--force")
    if !forced, saved["boot"] as? String == boot, let pid = saved["pid"] as? Int32 {
        // A quit-time preference write can precede the actual process exit.
        // Do not treat a routine Campo preference update as a GMS reset.
        let current = try campo()
        if current == pid {
            guard agent && (notified || changed) else { return }
            print("availability_update pid=\(pid) notified=\(notified) file_changed=\(changed)")
        } else {
            print("campo_changed previous=\(pid) current=\(current ?? 0)")
        }
    }
    // Coalesce a burst without waiting indefinitely for a quiet period.
    if agent && (notified || changed) {
        let limit = clockNow() + 3
        while clockNow() < limit && events.wait(timeout: .now() + 0.8) == .success {}
    }
    let attempt = root.appendingPathComponent("last-attempt")
    if !forced, let text = try? String(contentsOf: attempt, encoding: .utf8),
       let stamp = Double(text), (0..<30).contains(Date().timeIntervalSince1970 - stamp) {
        print("recent_failed_attempt")
        return
    }
    // Each attempt restores the journal before the next backoff. Never leave
    // temporary preferences in place while waiting for services to settle.
    let delays = agent ? [0, 2, 5, 10] : [0]
    for (index, delay) in delays.enumerated() {
        if delay > 0 { sleep(UInt32(delay)) }
        let stamp = gmsStamp()
        do {
            let pid = try selectUI()
            try restore()
            let state: Map = ["pid": pid, "boot": boot, "island": true, "gmsStamp": stamp,
                              "selectedAt": Date().timeIntervalSince1970]
            try JSONSerialization.data(withJSONObject: state).write(to: marker, options: .atomic)
            print("confirmed_pid=\(pid) restored=true attempt=\(index+1) elapsed_ms=\(Int((clockNow()-begin)*1000))")
        } catch {
            try restore()
            print("attempt=\(index+1) error=\(error)")
            if index == delays.count - 1 {
                try String(Date().timeIntervalSince1970).write(to: attempt, atomically: true, encoding: .utf8)
                throw error
            }
            continue
        }
        // A new update can race Campo startup. Retry once the batch settles.
        if agent && index < delays.count - 1 &&
           (events.wait(timeout: .now() + 0.15) == .success || stamp != gmsStamp()) {
            for _ in 0..<128 {
                if events.wait(timeout: .now()) != .success { break }
            }
            continue
        }
        try? fm.removeItem(at: attempt)
        return
    }
}
umask(0o077)
setbuf(stdout, nil)
signal(SIGTERM, SIG_IGN)
signal(SIGINT, SIG_IGN)
if CommandLine.arguments.contains("--agent") {
    xpc_set_event_stream_handler("com.apple.notifyd.matching", DispatchQueue.global()) { _ in
        events.signal()
    }
}
do { try main() } catch { print("keeper: \(error)"); exit(1) }

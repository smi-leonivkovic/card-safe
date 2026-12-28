import AppKit
import Foundation

/// The office NAS as the rclone mount `~/NAS` (LaunchAgent de.smi.rclone-nas) sees it: reachable or not, through
/// the office network or Tailscale, free space, and what the mount still has to upload. It only reads the mount's
/// rc interface and the mount table, so a hanging NAS never freezes the app.
final class NAS: ObservableObject {
    enum State: Equatable { case checking, connected, unreachable, notMounted }

    @Published private(set) var state = State.checking
    @Published private(set) var route = ""          // "office network" or "Tailscale"
    @Published private(set) var free: Int64 = 0
    @Published private(set) var total: Int64 = 0
    @Published private(set) var queue: Job?           // the mount's uploads, shown with the other transfers
    @Published var problem: String?

    private let defaults = UserDefaults.standard
    var mount: URL { URL(fileURLWithPath: ((defaults.string(forKey: "nas.mount") ?? "~/NAS") as NSString).expandingTildeInPath) }
    var remote: String { defaults.string(forKey: "nas.remote") ?? "nas:smiFreigabe" }
    var host: String { defaults.string(forKey: "nas.host") ?? "192.168.123.20" }
    var rc: String { defaults.string(forKey: "nas.rc") ?? "http://127.0.0.1:5572" }
    var agent: String { defaults.string(forKey: "nas.agent") ?? "de.smi.rclone-nas" }
    var log: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/rclone-nas.log") }

    private var timer: Timer?
    private var lastSlow = Date.distantPast
    private let busy = Flag()
    private var reachable = false

    var status: String {
        switch state {
        case .checking: return "Checking…"
        case .notMounted: return "The NAS isn't mounted. Restart the connection."
        case .unreachable: return route.isEmpty ? "Can't reach the NAS. Is Tailscale on?" : "Can't reach the NAS via \(route)."
        case .connected:
            var text = "Connected" + (route.isEmpty ? "" : " via \(route)")
            if total > 0 { text += " · \(gigabytes(free)) free of \(gigabytes(total))" }
            return text
        }
    }

    var low: Bool { total > 0 && free < total / 10 }

    func start() {
        poll()
        let timer = Timer(timeInterval: 3, repeats: true) { [weak self] _ in self?.poll() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func poll() {
        guard !busy.isSet else { return }
        busy.isSet = true
        let slow = Date().timeIntervalSince(lastSlow) > 30
        if slow { lastSlow = Date() }
        DispatchQueue.global(qos: .utility).async {
            defer { self.busy.isSet = false }
            let mounted = Self.mounted(self.mount.path)
            let alive = self.call("core/stats", timeout: 2)
            let queued = alive.flatMap { _ in self.call("vfs/queue", timeout: 2) }
            let route = slow ? Self.route(to: self.host) : nil
            let about = slow && alive != nil ? self.call("operations/about", ["fs": self.remote + "/"], timeout: 10) : nil
            let job = Self.queueJob(queued, alive)
            DispatchQueue.main.async {
                if let route { self.route = route }
                if let about {
                    self.free = (about["free"] as? NSNumber)?.int64Value ?? self.free
                    self.total = (about["total"] as? NSNumber)?.int64Value ?? self.total
                }
                if slow { self.reachable = about != nil }  // the NAS itself is asked every 30 s
                let state: State = !mounted || alive == nil ? .notMounted : self.reachable ? .connected : .unreachable
                if state != self.state { self.state = state }
                if job != self.queue { self.queue = job }
            }
        }
    }

    /// The mount's uploads as one transfer: everything waiting, and how far the running ones are.
    static func queueJob(_ queue: [String: Any]?, _ stats: [String: Any]?) -> Job? {
        guard let items = queue?["queue"] as? [[String: Any]], !items.isEmpty else { return nil }
        let size = items.reduce(Int64(0)) { $0 + ((($1["size"] as? NSNumber)?.int64Value) ?? 0) }
        let names = Set(items.compactMap { $0["name"] as? String })
        let running = (stats?["transferring"] as? [[String: Any]] ?? []).filter { names.contains($0["name"] as? String ?? "") }
        let done = running.reduce(Int64(0)) { $0 + ((($1["bytes"] as? NSNumber)?.int64Value) ?? 0) }
        let speed = running.reduce(0.0) { $0 + ((($1["speed"] as? NSNumber)?.doubleValue) ?? 0) }
        let uploading = items.filter { ($0["uploading"] as? Bool) == true }.count
        let failing = items.compactMap { ($0["tries"] as? NSNumber)?.intValue }.max() ?? 0
        return Job(id: "nas-queue", title: "~/NAS: \(items.count) \(items.count == 1 ? "file" : "files") to upload", from: nil, to: "NAS",
                   state: "running", done: done, total: max(size, 1), speed: speed, files: items.count, filesDone: nil, errors: nil,
                   problem: failing > 1 ? "\(failing) tries so far" : uploading == 0 ? "Waiting a few seconds before uploading" : nil,
                   pid: getpid(), log: nil, started: nil, updated: Date())
    }

    // MARK: Actions

    func open() {
        guard state != .notMounted else { restart(); return }
        NSWorkspace.shared.open(mount)
    }

    func restart() {
        problem = nil
        state = .checking
        run("/bin/launchctl", ["kickstart", "-k", "gui/\(getuid())/\(agent)"])
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { self.lastSlow = .distantPast; self.poll() }
    }

    /// Copies folders or files to a folder on the NAS as an rclone job, with progress under Transfers.
    /// Not through the mount: that would park everything in this Mac's cache first.
    func copyTo() {
        NSApp.activate(ignoringOtherApps: true)
        let pick = NSOpenPanel()
        pick.canChooseDirectories = true; pick.canChooseFiles = true; pick.allowsMultipleSelection = true
        pick.message = "What should go to the NAS?"; pick.prompt = "Next"
        guard pick.runModal() == .OK, !pick.urls.isEmpty else { return }
        let target = NSOpenPanel()
        target.canChooseDirectories = true; target.canChooseFiles = false; target.canCreateDirectories = true
        target.directoryURL = mount
        target.message = "Pick the folder on the NAS. Everything is copied into it, nothing on the NAS is deleted or overwritten with older files."
        target.prompt = "Copy here"
        guard target.runModal() == .OK, let folder = target.url else { return }
        guard let inside = Self.relative(folder.resolvingSymlinksInPath().path, in: mount.resolvingSymlinksInPath().path) else {
            problem = "Pick a folder inside \(mount.path)."; return
        }
        for source in pick.urls { copy(source, to: inside) }
    }

    /// `relative` is the path inside the share, "" for its top.
    func copy(_ source: URL, to relative: String) {
        let base = relative.isEmpty ? remote : remote + "/" + relative
        let directory = (try? source.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        let destination = directory ? base + "/" + source.lastPathComponent : base
        let shown = (relative.isEmpty ? "NAS" : "NAS/" + relative)
        guard let rclone = ["/opt/homebrew/bin/rclone", "/usr/local/bin/rclone"].first(where: FileManager.default.isExecutableFile) else {
            problem = "rclone isn't installed."; return
        }
        guard let job = Bundle.main.url(forResource: "cardsafe-job", withExtension: nil)?.path ?? Optional(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/cardsafe-job").path),
              FileManager.default.fileExists(atPath: job) else { problem = "cardsafe-job is missing."; return }
        run("/usr/bin/python3", [job, "--detach", "--title", "\(source.lastPathComponent) → \(shown)", "--",
                                 rclone, "copy", source.path, destination, "--transfers", "2", "--checkers", "4",
                                 "--retries", "10", "--low-level-retries", "20", "--log-level", "INFO"])
    }

    static func relative(_ path: String, in mount: String) -> String? {
        if path == mount { return "" }
        guard path.hasPrefix(mount + "/") else { return nil }
        return String(path.dropFirst(mount.count + 1))
    }

    // MARK: Helpers

    private func run(_ tool: String, _ arguments: [String]) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        do { try process.run() } catch { problem = error.localizedDescription }
    }

    /// One rc call to the mount, nil when it doesn't answer.
    private func call(_ method: String, _ body: [String: Any] = [:], timeout: Double) -> [String: Any]? {
        guard let url = URL(string: "\(rc)/\(method)") else { return nil }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        var result: [String: Any]?
        let done = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: request) { data, response, _ in
            if (response as? HTTPURLResponse)?.statusCode == 200, let data { result = try? JSONSerialization.jsonObject(with: data) as? [String: Any] }
            done.signal()
        }.resume()
        _ = done.wait(timeout: .now() + timeout + 1)
        return result
    }

    /// From the mount table, without touching the mount itself (a hung NFS mount would block).
    static func mounted(_ path: String) -> Bool {
        var list: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&list, MNT_NOWAIT)
        guard count > 0, let list else { return false }
        return (0..<Int(count)).contains { index in
            var entry = list[index]
            let point = withUnsafePointer(to: &entry.f_mntonname) { $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) } }
            return point == path
        }
    }

    /// Which way the NAS is reached: a utun interface is Tailscale.
    static func route(to host: String) -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/sbin/route")
        process.arguments = ["-n", "get", host]
        process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return "" }
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard let line = text.split(separator: "\n").first(where: { $0.contains("interface:") }) else { return "" }
        return line.contains("utun") ? "Tailscale" : "office network"
    }
}

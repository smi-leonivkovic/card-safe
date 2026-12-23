import AppKit
import Combine
import NetFS

/// A second copy of an event's footage, on the office NAS or in Google Drive. It reads from the drive, never from
/// the card, waits while a card is being copied and keeps trying when the connection drops. Nothing is ever deleted.
final class Place: ObservableObject, Identifiable {
    enum Kind: String { case nas, drive }
    struct Record: Codable { let sha256: String; let target: String }
    struct Offer { let drive: URL; let shoots: [URL]; let size: Int64; let free: Int64
        var text: String {
            let what = "\(shoots.count) \(shoots.count == 1 ? "shoot" : "shoots") (\(gigabytes(size))) \(shoots.count == 1 ? "isn't" : "aren't") on the NAS yet."
            return size < free ? what : what + " Only \(gigabytes(max(0, free))) fits, newest first."
        }
    }

    let kind: Kind
    var id: String { kind.rawValue }
    var name: String { kind == .nas ? "Office NAS" : "Google Drive" }
    var symbol: String { kind == .nas ? "externaldrive.connected.to.line.below" : "icloud" }

    @Published private(set) var on: Bool
    @Published private(set) var folder: URL?
    @Published private(set) var running = false
    @Published private(set) var waiting = false
    @Published private(set) var files = 0
    @Published private(set) var saved = 0
    @Published private(set) var done: Int64 = 0
    @Published private(set) var total: Int64 = 0
    @Published private(set) var speed = 0.0
    @Published private(set) var problem: String?
    @Published private(set) var once: Bool  // one accepted backup, without saving every later event too
    @Published var offer: Offer?
    /// Called when an accepted backup is over, with what to tell the user.
    var finished: (String) -> Void = { _ in }

    private let cardsBusy: () -> Bool
    private let lock = NSLock()
    private var records: [String: Record] = [:]
    private var projects: [String]
    private var stop = Flag()
    private var again = false
    private let full = Flag()
    private let store: URL
    private let defaults = UserDefaults.standard

    init(_ kind: Kind, cardsBusy: @escaping () -> Bool) {
        self.kind = kind
        self.cardsBusy = cardsBusy
        store = CopyIndex.home.appendingPathComponent("backup-\(kind.rawValue).json")
        on = defaults.bool(forKey: "backup.\(kind.rawValue).on")
        once = defaults.bool(forKey: "backup.\(kind.rawValue).once")
        folder = defaults.string(forKey: "backup.\(kind.rawValue).folder").map { URL(fileURLWithPath: $0) }
        projects = defaults.stringArray(forKey: "backup.\(kind.rawValue).projects") ?? []
        if kind == .drive { try? FileManager.default.removeItem(at: CopyIndex.home.appendingPathComponent("upload")) }  // left over from a crash
        if let data = try? Data(contentsOf: store), let saved = try? JSONDecoder().decode([String: Record].self, from: data) { records = saved }
    }

    var progress: Double { total > 0 ? min(1, Double(done) / Double(total)) : 0 }

    var active: Bool { on || once }

    var status: String {
        if !active { return "Off" }
        if let problem { return problem }
        if waiting { return "Waits until the cards are copied" }
        if running, total > 0 {
            let left = speed > 0 ? Double(total - done) / speed : 0
            let time = left <= 0 ? "" : left < 3600 ? " · \(Int(left / 60) + 1) min left" : " · about \(Int((left / 3600).rounded(.up))) h left"
            return "\(gigabytes(done)) of \(gigabytes(total))\(time)"
        }
        return files > 0 ? "\(files) files saved" : "Starts after the next copy"
    }

    // MARK: Controls (main thread)

    func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        panel.message = kind == .nas ? "Pick a folder on the NAS. Events are saved as Client / Event inside it." : "Pick a folder in Google Drive. Events are saved as Client / Event inside it."
        panel.prompt = "Use this folder"
        panel.directoryURL = folder ?? (kind == .drive ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/CloudStorage") : URL(fileURLWithPath: "/Volumes"))
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard fits(url) else { problem = kind == .nas ? "That folder isn't on a network share." : "That folder isn't in Google Drive."; return }
        use(url)
    }

    private func fits(_ url: URL) -> Bool {
        switch kind {
        case .drive: return url.path.contains("/Library/CloudStorage/GoogleDrive-")
        case .nas: return (try? url.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == false
        }
    }

    func use(_ url: URL) {
        halt()
        folder = url; problem = nil
        defaults.set(url.path, forKey: "backup.\(kind.rawValue).folder")
        if kind == .nas, let share = (try? url.resourceValues(forKeys: [.volumeURLForRemountingKey]))?.volumeURLForRemounting {
            defaults.set(share.absoluteString, forKey: "backup.nas.share")
        }
        if on { run() }
    }

    func turn(_ value: Bool, project: URL?) {
        if value, folder == nil { choose(); if folder == nil { return } }
        on = value; problem = nil; offer = nil
        setOnce(false)
        defaults.set(value, forKey: "backup.\(kind.rawValue).on")
        if value { if let project { add(project) } else { run() } } else { halt() }
    }

    /// Saves this event now and whenever something is added to it.
    func add(_ project: URL) {
        guard on else { return }
        projects.removeAll { $0 == project.path }
        projects.append(project.path)
        defaults.set(projects, forKey: "backup.\(kind.rawValue).projects")
        run()
    }

    private func setOnce(_ value: Bool) { once = value; defaults.set(value, forKey: "backup.\(kind.rawValue).once") }

    /// Backs up the offered shoots, then switches itself off again.
    func accept() {
        guard let offer else { return }
        self.offer = nil
        if !on { setOnce(true) }
        projects = offer.shoots.map(\.path) + projects.filter { path in !offer.shoots.contains { $0.path == path } }
        defaults.set(projects, forKey: "backup.\(kind.rawValue).projects")
        run()
    }

    private var share: URL? { defaults.string(forKey: "backup.nas.share").flatMap(URL.init(string:)) }

    /// Looks for shoots on this drive that aren't on the NAS. Only in the office, and never from the main thread.
    func unsaved(on drive: URL) -> Offer? {
        guard kind == .nas, let folder, let host = share?.host, Office.here(host), (try? connect(folder)) != nil else { return nil }
        var size: Int64 = 0
        let shoots = Shoots.on(drive).filter { shoot in
            let root = Self.target(shoot, in: folder)
            let open = ((try? Self.footage(in: shoot)) ?? []).filter { file in
                // the other Mac may have saved it: same name and size is enough here, the backup itself compares the content
                !isSaved(file, in: root) && Engine.size(root.appendingPathComponent(file.relative).path) != file.size
            }
            size += open.reduce(0) { $0 + $1.size }
            return !open.isEmpty
        }
        return shoots.isEmpty ? nil : Offer(drive: drive, shoots: shoots, size: size, free: Self.free(folder) - Self.reserve(folder))
    }

    private func halt() { stop.isSet = true; stop = Flag(); running = false; waiting = false; speed = 0 }

    func run() {
        guard active, let folder, !projects.isEmpty else { return }
        if running { again = true; return }
        running = true; again = false; problem = nil; full.isSet = false
        let stop = stop, projects = projects
        DispatchQueue.global(qos: .utility).async {
            let awake = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled, reason: "Saving footage to \(self.name)")
            let finished = self.save(projects, to: folder, stop: stop)
            ProcessInfo.processInfo.endActivity(awake)
            DispatchQueue.main.async {
                guard !stop.isSet else { return }
                self.running = false; self.waiting = false
                self.projects.removeAll { finished.contains($0) }
                self.defaults.set(self.projects, forKey: "backup.\(self.kind.rawValue).projects")
                if self.again { self.run(); return }
                if self.once, self.projects.isEmpty {
                    self.setOnce(false); self.finished("\(self.files) files are on the NAS and checked.")
                } else if self.once, self.full.isSet {
                    // no point in trying again every minute
                    self.setOnce(false); self.projects = []; self.defaults.set([String](), forKey: "backup.nas.projects")
                    self.finished("The NAS is almost full. \(self.saved) of \(self.files) files are saved, the rest didn't fit.")
                }
                // a drive that is unplugged, or a line that dropped: look again in a while
                if !self.projects.isEmpty { DispatchQueue.main.asyncAfter(deadline: .now() + 60) { if !stop.isSet { self.run() } } }
            }
        }
    }

    // MARK: Work (background)

    private struct Item { let file: CardFile; let project: URL }

    private static let left: Set<String> = ["exports", "cache", "cacheclip", "card log.csv"]

    /// Everything in the event folder except exports and caches.
    static func footage(in project: URL) throws -> [CardFile] {
        try Engine.files(on: project).filter { file in
            file.url.pathExtension != "part" && !left.contains(file.relative.split(separator: "/").first.map { $0.lowercased() } ?? "")
        }
    }

    static func target(_ project: URL, in folder: URL) -> URL {
        // same place as on the drive: /Volumes/<drive>/<Client>/<Event>
        let parts = project.pathComponents
        let inside = parts.count > 3 && parts[1] == "Volumes" ? Array(parts.dropFirst(3)) : Array(parts.suffix(2))
        return inside.reduce(folder) { $0.appendingPathComponent($1) }
    }

    private func key(_ file: CardFile) -> String { "\(file.url.path)|\(file.size)|\(Int(file.modified.timeIntervalSince1970))" }

    private func isSaved(_ file: CardFile, in root: URL) -> Bool {
        lock.lock(); let record = records[key(file)]; lock.unlock()
        guard let record, record.target.hasPrefix(root.path + "/"), Engine.size(record.target) == file.size else { return false }
        return kind == .nas || Self.upload(record.target).done
    }

    private func remember(_ file: CardFile, _ target: URL, _ sha: String) throws {
        lock.lock(); defer { lock.unlock() }
        records[key(file)] = Record(sha256: sha, target: target.path)
        try JSONEncoder().encode(records).write(to: store, options: .atomic)
    }

    private func show(_ change: @escaping () -> Void, _ stop: Flag) { DispatchQueue.main.async { if !stop.isSet { change() } } }

    /// Returns the events that are completely saved.
    func save(_ projects: [String], to folder: URL, stop: Flag) -> [String] {
        do {
            if kind == .nas, once, !on, let host = share?.host, !Office.here(host) { throw CopyError(message: "Continues when you're in the office.") }
            try connect(folder)
            var open: [Item] = [], all = 0, size: Int64 = 0, ready: Int64 = 0, unplugged: String?
            var left: Set<String> = []
            for path in projects {
                let project = URL(fileURLWithPath: path)
                guard FileManager.default.fileExists(atPath: path) else {
                    // a deleted event is done; an unplugged drive is waited for
                    let volume = project.pathComponents.prefix(3).joined(separator: "/").replacingOccurrences(of: "//", with: "/")
                    if path.hasPrefix("/Volumes/"), !Engine.volumes(local: true).contains(where: { $0.path == volume }) { unplugged = URL(fileURLWithPath: volume).lastPathComponent; left.insert(path) }
                    continue
                }
                let root = Self.target(project, in: folder)
                for file in try Self.footage(in: project) {
                    all += 1; size += file.size
                    if isSaved(file, in: root) { ready += file.size } else { open.append(Item(file: file, project: project)) }
                }
            }
            let count = all, bytes = size, before = ready, first = all - open.count
            show({ self.files = count; self.saved = first; self.total = bytes; self.done = before; self.problem = unplugged.map { "\($0) isn't connected" } }, stop)
            left.formUnion(work(open, to: folder, before: before, stop: stop))
            return projects.filter { !left.contains($0) }
        } catch {
            show({ self.problem = error.localizedDescription }, stop)
            return []
        }
    }

    /// Two files to the NAS (one is sent while the other is checked), four to Drive (it waits a while after each file).
    private func work(_ items: [Item], to folder: URL, before: Int64, stop: Flag) -> Set<String> {
        let sync = NSLock(), began = Date()
        var next = 0, moved: Int64 = 0, paused = 0.0, shown = Date.distantPast, failed: Set<String> = [], errors = 0
        var inFlight: Int64 = 0
        func locked<T>(_ work: () -> T) -> T { sync.lock(); defer { sync.unlock() }; return work() }
        func pause() {
            guard cardsBusy(), !stop.isSet else { return }
            let from = Date()
            show({ self.waiting = true }, stop)
            while cardsBusy(), !stop.isSet { Thread.sleep(forTimeInterval: 1) }
            show({ self.waiting = false }, stop)
            locked { paused = max(paused, Date().timeIntervalSince(from)) }
        }
        func count(_ bytes: Int64) {
            pause()
            locked {
                moved += bytes
                guard Date().timeIntervalSince(shown) > 0.5 else { return }
                shown = Date()
                let now = before + moved, rate = Double(moved) / max(1, Date().timeIntervalSince(began) - paused)
                show({ self.done = now; self.speed = rate }, stop)
            }
        }
        DispatchQueue.concurrentPerform(iterations: min(kind == .nas ? 2 : 4, items.count)) { _ in
            while let item = locked({ () -> Item? in
                guard !stop.isSet, errors < 3, next < items.count else { return nil }
                next += 1; return items[next - 1]
            }) {
                pause()
                var mine: Int64 = 0
                do {
                    let root = Self.target(item.project, in: folder)
                    if kind == .nas {
                        try room(for: item.file.size, at: folder)
                        let (target, sha) = try Engine.transfer(item.file, to: root, cancelled: { stop.isSet }) { mine += $0; count($0) }
                        try remember(item.file, target, sha)
                    } else {
                        // Drive keeps each file on this Mac until it is uploaded, so big ones take turns
                        while !locked({ () -> Bool in
                            guard inFlight == 0 || Self.free(CopyIndex.home) > inFlight + item.file.size + 10_000_000_000 else { return false }
                            inFlight += item.file.size; return true
                        }) { if stop.isSet { return }; Thread.sleep(forTimeInterval: 2) }
                        defer { locked { inFlight -= item.file.size } }
                        try sendToDrive(item.file, root, stop)
                        mine = item.file.size; count(mine)
                    }
                    show({ self.saved += 1 }, stop)
                } catch {
                    let text = error.localizedDescription
                    locked { moved -= mine; errors += 1; failed.insert(item.project.path) }
                    show({ self.problem = "\(item.file.url.lastPathComponent): \(text)" }, stop)
                }
            }
        }
        return stop.isSet || next < items.count ? failed.union(items.map(\.project.path)) : failed
    }

    static func free(_ url: URL) -> Int64 {
        var url = url
        url.removeAllCachedResourceValues()
        return Int64((try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity ?? 0)
    }

    private func room(for size: Int64, at folder: URL) throws {
        guard Self.free(folder) > size + Self.reserve(folder) else { full.isSet = true; throw CopyError(message: "The NAS is almost full.") }
    }

    /// 5 % stays free: a NAS that is filled up gets slow for everyone.
    private static func reserve(_ url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.volumeTotalCapacityKey]))?.volumeTotalCapacity ?? 0) / 20
    }

    /// Makes sure the folder is really there, so nothing lands on this Mac's own disk instead.
    private func connect(_ folder: URL) throws {
        if kind == .drive {
            guard FileManager.default.fileExists(atPath: folder.path) else { throw CopyError(message: "Google Drive isn't running.") }
            return
        }
        let volume = "/" + folder.pathComponents.dropFirst().prefix(2).joined(separator: "/")
        func mounted() -> Bool { Engine.volumes(local: false).contains { $0.path == volume } }
        if !mounted(), let share {
            // uses the login saved in the keychain and never shows a window; a soft mount gives errors instead of hanging
            let quiet = NSMutableDictionary(dictionary: [kNAUIOptionKey as String: kNAUIOptionNoUI as String])
            let soft = NSMutableDictionary(dictionary: [kNetFSSoftMountKey as String: true])
            NetFSMountURLSync(share as CFURL, nil, nil, nil, quiet, soft, nil)
        }
        guard mounted(), FileManager.default.fileExists(atPath: folder.path) else { throw CopyError(message: "The NAS can't be reached.") }
    }

    static func upload(_ path: String) -> (done: Bool, error: String?) {
        let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.ubiquitousItemIsUploadedKey, .ubiquitousItemUploadingErrorKey])
        return (values?.ubiquitousItemIsUploaded == true, values?.ubiquitousItemUploadingError?.localizedDescription)
    }

    /// Hands the finished file to Drive, waits until Google has it, then frees the space on this Mac.
    private func sendToDrive(_ file: CardFile, _ root: URL, _ stop: Flag) throws {
        let fm = FileManager.default
        lock.lock(); let known = records[key(file)]; lock.unlock()
        var target = root.appendingPathComponent(file.relative)
        if let known, known.target.hasPrefix(root.path + "/"), Engine.size(known.target) == file.size {
            target = URL(fileURLWithPath: known.target)  // handed over earlier, the upload is still running
        } else {
            guard Self.free(CopyIndex.home) > file.size + 5_000_000_000 else {
                throw CopyError(message: "This Mac needs \(gigabytes(file.size + 5_000_000_000)) free space to upload it.")
            }
            let temp = CopyIndex.home.appendingPathComponent("upload/\(UUID().uuidString)")
            defer { try? fm.removeItem(at: temp) }
            let (copy, sha) = try Engine.transfer(CardFile(url: file.url, relative: file.url.lastPathComponent, size: file.size, modified: file.modified), to: temp, cancelled: { stop.isSet }) { _ in }
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            let first = target, ext = target.pathExtension
            var number = 2
            while fm.fileExists(atPath: target.path) {
                target = first.deletingLastPathComponent().appendingPathComponent("\(first.deletingPathExtension().lastPathComponent)_\(number)" + (ext.isEmpty ? "" : ".\(ext)"))
                number += 1
            }
            try fm.moveItem(at: copy, to: target)
            try remember(file, target, sha)
        }
        while true {
            if stop.isSet { throw CopyError(message: "Stopped") }
            let state = Self.upload(target.path)
            if state.done { break }
            if let error = state.error { throw CopyError(message: error) }
            Thread.sleep(forTimeInterval: 1)
        }
        // macOS refuses this for a moment after an upload; if it keeps refusing, it clears the space itself later
        for _ in 0..<10 where (try? fm.evictUbiquitousItem(at: target)) == nil { Thread.sleep(forTimeInterval: 1) }
    }
}

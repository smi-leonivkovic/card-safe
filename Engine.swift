import CryptoKit
import Foundation

// Copies never write to or delete from a card. A file counts as safe only after
// the copy was read back from the destination and its SHA-256 matched the card.

struct CopyError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct IndexEntry: Codable {
    let sample: String
    let sha256: String
    let dest: String
    let volumeUUID: String
    var card: String?
    var copied: Date?
}

struct CardFile {
    let url: URL
    let relative: String
    let size: Int64
    let modified: Date
    var key: String { "\(url.lastPathComponent)|\(size)" }
}

enum FileState { case new, safe, driveMissing }

private let mediaExtensions: Set<String> = [
    "mov", "mp4", "mxf", "m4v", "avi", "braw", "r3d", "crm", "insv", "360", "lrf", "wav", "mp3", "aac", "m4a",
    "rw2", "arw", "cr3", "dng", "raf", "nef", "jpg", "jpeg", "heic", "heif", "png", "tif", "tiff", "xml",
]

final class CopyIndex {
    static let shared = CopyIndex()
    private var entries: [String: [IndexEntry]] = [:]
    private let lock = NSLock()
    private let file: URL

    static let home: URL = {
        let base = ProcessInfo.processInfo.environment["CARDSAFE_HOME"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Card Safe")
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }()

    private init() {
        let base = Self.home
        file = base.appendingPathComponent("index.json")
        guard let data = try? Data(contentsOf: file) else { return }
        if let saved = try? JSONDecoder().decode([String: [IndexEntry]].self, from: data) { entries = saved; return }
        // unreadable: keep it aside, files then simply count as new
        try? FileManager.default.moveItem(at: file, to: base.appendingPathComponent("index-damaged-\(Int(Date().timeIntervalSince1970)).json"))
    }

    func find(_ key: String) -> [IndexEntry] {
        lock.lock(); defer { lock.unlock() }
        return entries[key] ?? []
    }

    func all() -> [(String, IndexEntry)] {
        lock.lock(); defer { lock.unlock() }
        return entries.flatMap { key, list in list.map { (key, $0) } }
    }

    func add(_ key: String, _ entry: IndexEntry) throws {
        lock.lock(); defer { lock.unlock() }
        entries[key, default: []].removeAll { $0.dest == entry.dest }
        entries[key, default: []].append(entry)
        try JSONEncoder().encode(entries).write(to: file, options: .atomic)
    }
}

/// File names being written right now, so two cards copied at once can never write to the same file.
private final class Claims {
    private let lock = NSLock()
    private var paths: Set<String> = []
    func take(_ path: String) -> Bool { lock.lock(); defer { lock.unlock() }; return paths.insert(path.lowercased()).inserted }
    func free(_ path: String) { lock.lock(); defer { lock.unlock() }; paths.remove(path.lowercased()) }
}

enum Engine {
    private static let claims = Claims()
    static let chunk = 8 << 20

    static func files(on root: URL) throws -> [CardFile] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        var failure: Error?
        guard let walker = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles],
            errorHandler: { _, error in failure = error; return false }
        ) else { throw CopyError(message: "Can't read the card.") }
        var found: [CardFile] = []
        let base = root.standardizedFileURL.path
        for case let url as URL in walker {
            let values = try url.resourceValues(forKeys: Set(keys))
            guard values.isRegularFile == true else { continue }
            var relative = String(url.standardizedFileURL.path.dropFirst(base.count))
            while relative.hasPrefix("/") { relative.removeFirst() }
            // the camera's own index files (DJI: MISC); Sony keeps its clips in PRIVATE, so media there still counts
            if ["PRIVATE/", "MISC/"].contains(where: relative.uppercased().hasPrefix), !mediaExtensions.contains(url.pathExtension.lowercased()) { continue }
            if relative.hasPrefix("DCIM/") { relative.removeFirst(5) }
            found.append(CardFile(url: url, relative: relative, size: Int64(values.fileSize ?? 0),
                                  modified: values.contentModificationDate ?? Date()))
        }
        if let failure { throw failure }
        return found.sorted { $0.relative < $1.relative }
    }

    static func size(_ path: String) -> Int64? {
        ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value
    }

    static func uuid(_ url: URL) -> String {
        (try? url.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString ?? ""
    }

    static func hex<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func open(_ path: String, _ flags: Int32) throws -> Int32 {
        let fd = Darwin.open(path, flags, 0o644)
        guard fd >= 0 else { throw CopyError(message: "\(String(cString: strerror(errno))): \(path)") }
        _ = fcntl(fd, F_NOCACHE, 1)
        return fd
    }

    /// Reads a file to its end, bypassing the cache, and returns its SHA-256.
    /// The gate lets several files of one card overlap while the card itself still serves one read at a time.
    static func read(_ path: String, gate: NSLock? = nil, each: (UnsafeRawBufferPointer) throws -> Void) throws -> String {
        let fd = try open(path, O_RDONLY)
        defer { close(fd) }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16384)
        defer { buffer.deallocate() }
        var hash = SHA256()
        while true {
            gate?.lock()
            let count = Darwin.read(fd, buffer, chunk)
            gate?.unlock()
            if count < 0 { throw CopyError(message: "Read error: \(String(cString: strerror(errno)))") }
            if count == 0 { break }
            let part = UnsafeRawBufferPointer(start: buffer, count: count)
            hash.update(bufferPointer: part)
            try each(part)
        }
        return hex(hash.finalize())
    }

    /// Quick fingerprint: start, middle and end of the file.
    static func sample(_ path: String, size: Int64) throws -> String {
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        var hash = SHA256()
        for offset in [0, size / 2, max(0, size - 65536)] {
            try handle.seek(toOffset: UInt64(offset))
            hash.update(data: try handle.read(upToCount: 65536) ?? Data())
        }
        return hex(hash.finalize())
    }

    static func state(of file: CardFile) throws -> FileState {
        let entries = CopyIndex.shared.find(file.key)
        guard !entries.isEmpty else { return .new }
        let mark = try sample(file.url.path, size: file.size)
        let same = entries.filter { $0.sample == mark }
        guard !same.isEmpty else { return .new }
        let live = same.contains { entry in
            size(entry.dest) == file.size && uuid(URL(fileURLWithPath: entry.dest)) == entry.volumeUUID
        }
        if live { return .safe }
        // a missing file on a connected drive was deleted, so it is new again
        let mounted = Set(volumes(local: true).map(uuid))
        return same.contains { !mounted.contains($0.volumeUUID) } ? .driveMissing : .new
    }

    /// Copies one file, reads the copy back, compares, and only then gives it its final name.
    /// Returns where it ended up and its SHA-256.
    static func transfer(_ file: CardFile, to folder: URL, gate: NSLock? = nil, cancelled: () -> Bool, progress: (Int64) -> Void) throws -> (URL, String) {
        let fm = FileManager.default
        var target = folder.appendingPathComponent(file.relative)
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        func stop() throws { if cancelled() { throw CopyError(message: "Stopped") } }

        // same name already there: identical content is reused, other content is never overwritten
        let first = target, ext = target.pathExtension
        var number = 2
        var source: String?
        var mine = claims.take(target.path)
        defer { if mine { claims.free(target.path) } }
        while !mine || fm.fileExists(atPath: target.path) {
            if mine, size(target.path) == file.size {
                let known = try source ?? read(file.url.path, gate: gate) { _ in try stop() }
                source = known
                if try read(target.path, each: { _ in try stop() }) == known {
                    progress(file.size)
                    return (target, known)
                }
            }
            if mine { claims.free(target.path) }
            target = first.deletingPathExtension().deletingLastPathComponent()
                .appendingPathComponent("\(first.deletingPathExtension().lastPathComponent)_\(number)" + (ext.isEmpty ? "" : ".\(ext)"))
            number += 1
            mine = claims.take(target.path)
        }

        let partial = target.path + ".part"
        var copiedHash = ""
        do {
            let out = try open(partial, O_WRONLY | O_CREAT | O_TRUNC)
            var source = ""
            do {
                defer { close(out) }
                source = try read(file.url.path, gate: gate) { part in
                    try stop()
                    var done = 0
                    while done < part.count {
                        let count = write(out, part.baseAddress! + done, part.count - done)
                        if count <= 0 { throw CopyError(message: "Write error: \(String(cString: strerror(errno)))") }
                        done += count
                    }
                    progress(Int64(part.count) / 2)
                }
                if fcntl(out, F_FULLFSYNC) != 0, fsync(out) != 0 { throw CopyError(message: "The drive didn't confirm the write.") }
            }
            let copied = try read(partial) { part in try stop(); progress(Int64(part.count) / 2) }
            copiedHash = copied
            guard copied == source, size(partial) == file.size else { throw CopyError(message: "The copy didn't match the card.") }
            try fm.setAttributes([.modificationDate: file.modified], ofItemAtPath: partial)
            guard rename(partial, target.path) == 0 else { throw CopyError(message: "Couldn't name the finished file.") }
        } catch {
            try? fm.removeItem(atPath: partial)
            throw error
        }
        return (target, copiedHash)
    }

    static func copy(_ file: CardFile, to folder: URL, card: String, gate: NSLock? = nil, cancelled: () -> Bool, progress: (Int64) -> Void) throws {
        let (target, sha) = try transfer(file, to: folder, gate: gate, cancelled: cancelled, progress: progress)
        try record(file, target, sha, card, folder)
    }

    /// Copies a whole card. While one file is written and checked, the next is already being read, so the card never waits.
    static func copyAll(_ files: [CardFile], to folder: URL, card: String, attempts: Int = 5, stop: Flag,
                        ready: () throws -> Void, progress: (Int64) -> Void) -> [String] {
        let gate = NSLock(), lock = NSLock()
        var next = 0, moved: Int64 = 0, failures: [String] = []
        func locked<T>(_ work: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return work() }
        func take() -> CardFile? {
            locked {
                guard !stop.isSet, failures.count < 3, next < files.count else { return nil }
                next += 1
                return files[next - 1]
            }
        }
        DispatchQueue.concurrentPerform(iterations: min(3, files.count)) { _ in
            while let file = take() {
                for attempt in 1...attempts {
                    var mine: Int64 = 0
                    do {
                        try ready()
                        try copy(file, to: folder, card: card, gate: gate, cancelled: { stop.isSet }) { count in
                            mine += count
                            locked { moved += count; progress(moved) }
                        }
                        break
                    } catch {
                        locked { moved -= mine }
                        if stop.isSet { break }
                        if attempt == attempts { locked { failures.append("\(file.url.lastPathComponent): \(error.localizedDescription)") }; break }
                        for _ in 0..<(attempt * 10) where !stop.isSet { Thread.sleep(forTimeInterval: 1) }
                    }
                }
            }
        }
        return failures
    }

    private static func record(_ file: CardFile, _ target: URL, _ sha: String, _ card: String, _ folder: URL) throws {
        try EventLog.add(folder.deletingLastPathComponent(), card: card, file: file, dest: target.path, sha: sha)
        try CopyIndex.shared.add(file.key, IndexEntry(
            sample: try sample(file.url.path, size: file.size), sha256: sha, dest: target.path, volumeUUID: uuid(target), card: card, copied: Date()))
    }

    /// Mounted disks, without asking the disks themselves: a network share that is out of reach would block.
    static func volumes(local: Bool) -> [URL] {
        var list: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&list, MNT_NOWAIT)
        defer { free(list) }
        guard count > 0, let list else { return [] }
        return (0..<Int(count)).compactMap { index in
            if local, list[index].f_flags & UInt32(MNT_LOCAL) == 0 { return nil }
            let path = withUnsafePointer(to: list[index].f_mntonname) { $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) } }
            return path.hasPrefix("/Volumes/") ? URL(fileURLWithPath: path, isDirectory: true) : nil
        }
    }

    static func isCard(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.volumeIsRootFileSystemKey, .volumeIsLocalKey, .volumeTotalCapacityKey])
        guard values?.volumeIsRootFileSystem != true, values?.volumeIsLocal == true, url.path.hasPrefix("/Volumes/") else { return false }
        if FileManager.default.fileExists(atPath: url.appendingPathComponent("DCIM").path) { return true }
        // freshly formatted cards have no DCIM yet; a stick that already holds client folders is a drive
        let type = try? url.resourceValues(forKeys: [.volumeIsRemovableKey, .volumeTypeNameKey])
        if type?.volumeIsRemovable == true, ["exfat", "msdos"].contains(type?.volumeTypeName ?? "") {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
            return !names.contains { Folders.number($0) != nil }
        }
        // sound recorders: small volume with WAV files up to one folder deep
        guard (values?.volumeTotalCapacity ?? .max) < 600_000_000_000 else { return false }
        let options: FileManager.DirectoryEnumerationOptions = [.skipsHiddenFiles, .skipsPackageDescendants]
        guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil, options: options) else { return false }
        var seen = 0
        for case let item as URL in walker {
            seen += 1
            if seen > 400 { return false }
            if walker.level >= 3 { walker.skipDescendants() }
            if item.pathExtension.lowercased() == "wav" { return true }
        }
        return false
    }
}

import Foundation

/// Which named card currently holds which files. Cards are recognised by their footage: every Lumix card
/// is called LUMIX and their volume IDs repeat, and nothing may be written to a card. After formatting
/// a card has to be named again; its old files then no longer count as being on it.
final class CardNames {
    struct Known: Codable { var seen: Date; var keys: Set<String> }
    static let shared = CardNames()
    private var cards: [String: Known] = [:]
    private let lock = NSLock()
    private let file = CopyIndex.home.appendingPathComponent("cards.json")

    private init() {
        if let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode([String: Known].self, from: data) { cards = saved }
    }

    var names: [String] { lock.lock(); defer { lock.unlock() }; return cards.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending } }

    private func match(_ files: [CardFile]) -> String? {
        let keys = Set(files.filter { $0.size > 1_000_000 }.map(\.key))
        return cards.map { ($0.key, $0.value.keys.intersection(keys).count) }.filter { $0.1 > 0 }.max { $0.1 < $1.1 }?.0
    }

    func recognise(_ files: [CardFile]) -> String? { lock.lock(); defer { lock.unlock() }; return match(files) }

    func save(_ name: String, _ files: [CardFile]) throws {
        lock.lock(); defer { lock.unlock() }
        if let old = match(files), old != name { cards[old] = nil }
        cards[name] = Known(seen: Date(), keys: Set(files.map(\.key)))
        try JSONEncoder().encode(cards).write(to: file, options: .atomic)
    }

    func holding(_ key: String) -> (name: String, seen: Date)? {
        lock.lock(); defer { lock.unlock() }
        return cards.first { $0.value.keys.contains(key) }.map { ($0.key, $0.value.seen) }
    }
}

struct HistoryRow: Identifiable {
    let id: String, file: String, from: String, copied: Date?, dest: String, now: String

    static func search(_ text: String) -> [HistoryRow] {
        let words = text.lowercased().split(separator: " ")
        let day = DateFormatter()
        day.dateFormat = "d MMM yyyy"
        return CopyIndex.shared.all().filter { key, entry in
            let hay = (key + " " + entry.dest + " " + (entry.card ?? "")).lowercased()
            return words.allSatisfy { hay.contains($0) }
        }.sorted { ($0.1.copied ?? .distantPast, $1.1.dest) > ($1.1.copied ?? .distantPast, $0.1.dest) }.prefix(300).map { key, entry in
            let now = CardNames.shared.holding(key).map { "Still on card \($0.name), last seen \(day.string(from: $0.seen))" } ?? "Not on any known card any more"
            return HistoryRow(id: entry.dest + key, file: String(key.split(separator: "|")[0]), from: entry.card ?? "unnamed card", copied: entry.copied, dest: entry.dest, now: now)
        }
    }
}

enum EventLog {
    private static let lock = NSLock()

    /// Adds a line to "Card log.csv" in the event folder, so the drive itself knows where each file came from.
    static func add(_ project: URL, card: String, file: CardFile, dest: String, sha: String) throws {
        lock.lock(); defer { lock.unlock() }
        let url = project.appendingPathComponent("Card log.csv")
        func cell(_ text: String) -> String { "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
        let relative = dest.hasPrefix(project.path + "/") ? String(dest.dropFirst(project.path.count + 1)) : dest
        let stamp = ISO8601DateFormatter()
        stamp.timeZone = .current
        let line = [stamp.string(from: Date()), card, file.relative, relative, String(file.size), sha].map(cell).joined(separator: ",") + "\n"
        if !FileManager.default.fileExists(atPath: url.path) {
            try Data("copied,card,file on card,copy,bytes,sha256\n".utf8).write(to: url)
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(line.utf8))
    }
}

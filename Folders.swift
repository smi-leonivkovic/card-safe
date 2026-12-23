import Foundation

// <drive>/<NN_Client>/<yyyyMMdd>_<Event>/<Wide|Tele|Moving|DJI|Audio|Photos|Misc>
enum Folders {
    static let cameras = ["Wide", "Tele", "Moving", "DJI", "Audio", "Photos", "Misc"]
    static let extra = ["Exports"]

    static func clean(_ text: String) -> String {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        return name.hasPrefix(".") ? "" : name
    }

    /// "02" for "02_Plutoo.ofc", nil for "20261218_Mauss" or "Cache".
    static func number(_ folder: String) -> Int? {
        let parts = folder.split(separator: "_", maxSplits: 1)
        return parts.count == 2 && parts[0].count == 2 ? Int(parts[0]) : nil
    }

    private static func plain(_ folder: String) -> String {
        (number(folder) == nil ? folder : String(folder.dropFirst(3))).lowercased()
    }

    /// An existing client folder if the typed name matches one, with or without its number; else the next free number.
    static func client(_ typed: String, existing: [String]) -> String {
        let name = clean(typed)
        if name.isEmpty { return "" }
        if let same = existing.first(where: { $0.lowercased() == name.lowercased() }) { return same }
        if number(name) != nil { return name }
        if let same = existing.first(where: { plain($0) == name.lowercased() }) { return same }
        let next = (existing.compactMap(number).filter { $0 < 90 }.max() ?? 0) + 1
        return String(format: "%02d_", next) + name
    }

    /// The day the event started: anything recorded before 8 in the morning belongs to the night before.
    static func eventDay(_ lastRecording: Date, calendar: Calendar = .current) -> Date {
        calendar.startOfDay(for: calendar.date(byAdding: .hour, value: -8, to: lastRecording) ?? lastRecording)
    }

    static func event(_ name: String, day: Date) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyyMMdd"
        return format.string(from: day) + "_" + clean(name)
    }

    static func create(_ project: URL) throws {
        for name in cameras + extra {
            try FileManager.default.createDirectory(at: project.appendingPathComponent(name), withIntermediateDirectories: true)
        }
    }
}

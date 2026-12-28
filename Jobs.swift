import Foundation

/// A copy or upload that runs outside the app, e.g. rclone to Google Drive started with `cardsafe-job`.
/// It reports into `<home>/jobs/<id>.json`; the app only reads those files and shows them.
struct Job: Codable, Identifiable, Equatable {
    var id: String
    var title: String
    var from: String?
    var to: String?
    var state: String          // running, done, failed
    var done: Int64?
    var total: Int64?
    var speed: Double?         // bytes per second
    var files: Int?
    var filesDone: Int?
    var errors: Int?
    var problem: String?
    var pid: Int32?
    var log: String?
    var started: Date?
    var updated: Date?

    /// Running in the file, but its process is gone: it was stopped or crashed.
    var stopped: Bool { state == "running" && !(pid.map(Job.alive) ?? false) }
    var running: Bool { state == "running" && !stopped }
    var failed: Bool { state == "failed" || stopped }
    var progress: Double { guard let total, total > 0 else { return 0 }; return min(1, Double(done ?? 0) / Double(total)) }

    var status: String {
        if stopped { return "Stopped" + (done.map { " at \(gigabytes($0))" } ?? "") }
        if state == "done" { return "Done" + (filesDone.map { " · \($0) files" } ?? "") + ((errors ?? 0) > 0 ? " · \(errors!) errors" : "") }
        if state == "failed" { return problem ?? "Failed" }
        guard let total, total > 0 else { return "Starting…" }
        var text = "\(gigabytes(done ?? 0)) of \(gigabytes(total))"
        if let speed, speed > 0 {
            let left = Double(total - (done ?? 0)) / speed
            text += left < 3600 ? " · \(Int(left / 60) + 1) min left" : " · about \(Int((left / 3600).rounded(.up))) h left"
            text += " · \(String(format: "%.1f", speed * 8 / 1_000_000)) Mbit/s"
        }
        return text
    }

    static func alive(_ pid: Int32) -> Bool { pid > 0 && (kill(pid, 0) == 0 || errno == EPERM) }
}

final class Jobs: ObservableObject {
    @Published private(set) var list: [Job] = []
    static var folder: URL { CopyIndex.home.appendingPathComponent("jobs") }
    private var timer: Timer?

    func start() {
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        read()
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.read() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    static func load() -> [Job] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let week = Date().addingTimeInterval(-7 * 24 * 3600)
        return files.filter { $0.pathExtension == "json" }.compactMap { url -> Job? in
            guard let data = try? Data(contentsOf: url), let job = try? decoder.decode(Job.self, from: data) else { return nil }
            // finished jobs older than a week are tidied away
            if !job.running, (job.updated ?? .distantPast) < week { try? FileManager.default.removeItem(at: url); return nil }
            return job
        }.sorted { ($0.running ? 0 : 1, $1.started ?? .distantPast) < ($1.running ? 0 : 1, $0.started ?? .distantPast) }
    }

    func read() {
        DispatchQueue.global(qos: .utility).async {
            let jobs = Self.load()
            DispatchQueue.main.async { if jobs != self.list { self.list = jobs } }
        }
    }

    /// Hides a finished or stopped job. A running one keeps going.
    func dismiss(_ job: Job) {
        guard !job.running else { return }
        try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent("\(job.id).json"))
        read()
    }
}

import AppKit
import SwiftUI

let gigabytes: (Int64) -> String = { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }

final class Card: ObservableObject, Identifiable {
    let url: URL
    var id: String { url.path }
    var name: String { url.lastPathComponent }
    @Published var checking = true
    @Published var files: [CardFile] = []
    @Published var open: [CardFile] = []
    @Published var driveMissing = 0
    @Published var copying = false
    @Published var done: Int64 = 0
    @Published var total: Int64 = 1
    @Published var speed = 0.0
    @Published var problem: String?
    @Published var role = "Wide"
    @Published var label = ""
    let stopFlag = Flag()
    init(url: URL) { self.url = url }
    var isSafe: Bool { !checking && !copying && problem == nil && !files.isEmpty && open.isEmpty && driveMissing == 0 }
}

final class Flag {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}

final class Model: ObservableObject {
    @Published var cards: [Card] = []
    @Published var drives: [URL] = []
    @Published var drive: URL? { didSet { loadCustomers(); if let drive { UserDefaults.standard.set(drive.lastPathComponent, forKey: "drive") } } }
    @Published var customers: [String] = []
    @Published var cardNames = CardNames.shared.names
    @Published var customer = UserDefaults.standard.string(forKey: "customer") ?? ""
    @Published var event = UserDefaults.standard.string(forKey: "event") ?? ""
    @Published var day = (UserDefaults.standard.object(forKey: "day") as? Date) ?? Folders.eventDay(Date())
    private var folders: [String] = []
    var onCard: (() -> Void)?
    var namedAt: Date?

    var client: String { Folders.client(customer, existing: folders) }
    var project: String { Folders.event(event, day: day) }
    var ready: Bool { drive != nil && !client.isEmpty && !Folders.clean(event).isEmpty }

    func start() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self?.refresh() }
        }
        center.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main) { [weak self] _ in self?.refresh() }
        refresh()
    }

    func refresh() {
        DispatchQueue.global().async {
            let keys: [URLResourceKey] = [.volumeIsReadOnlyKey, .volumeIsBrowsableKey, .volumeIsLocalKey]
            let volumes = (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: .skipHiddenVolumes) ?? [])
                .filter { $0.path.hasPrefix("/Volumes/") }
            let cards = volumes.filter(Engine.isCard)
            let drives = volumes.filter { url in
                let values = try? url.resourceValues(forKeys: Set(keys))
                return !cards.contains(url) && values?.volumeIsReadOnly == false && values?.volumeIsLocal == true && url.lastPathComponent != "Recovery"
            }
            DispatchQueue.main.async { self.update(cards, drives) }
        }
    }

    private func update(_ found: [URL], _ drives: [URL]) {
        cards.removeAll { card in !card.copying && !found.contains(card.url) }
        self.drives = drives
        loadCustomers()
        if drive.map({ !drives.contains($0) }) ?? true {
            let saved = UserDefaults.standard.string(forKey: "drive")
            drive = drives.first { $0.lastPathComponent == saved } ?? drives.first { $0.lastPathComponent.contains("Enclosure") } ?? drives.first
        }
        let fresh = found.filter { url in !cards.contains { $0.url == url } }
        for url in fresh { let card = Card(url: url); cards.append(card); check(card, first: true) }
        for card in cards where !card.copying && !fresh.contains(card.url) { check(card, first: false) }
        if !fresh.isEmpty { onCard?() }
    }

    private func loadCustomers() {
        folders = drive.flatMap { try? FileManager.default.contentsOfDirectory(atPath: $0.path) }?.filter { !$0.hasPrefix(".") }.sorted() ?? []
        customers = folders.filter { Folders.number($0).map { $0 < 90 } ?? false }
    }

    func check(_ card: Card, first: Bool) {
        card.checking = true
        DispatchQueue.global().async {
            let result = Result { () -> ([CardFile], [CardFile], Int) in
                let files = try Engine.files(on: card.url)
                var open: [CardFile] = [], missing = 0
                for file in files {
                    switch try Engine.state(of: file) {
                    case .new: open.append(file)
                    case .driveMissing: missing += 1
                    case .safe: break
                    }
                }
                return (files, open, missing)
            }
            DispatchQueue.main.async {
                card.checking = false
                switch result {
                case .success(let (files, open, missing)):
                    card.files = files; card.open = open; card.driveMissing = missing
                    if card.label.isEmpty, let known = CardNames.shared.recognise(files) { card.label = known }
                    if !first || CardNames.shared.recognise(files) == card.label { self.remember(card) }
                    if first { card.role = self.guessRole(files, name: card.name); self.suggestDay(open) }
                case .failure(let error): card.problem = error.localizedDescription
                }
            }
        }
    }

    /// Takes the date from the newest uncopied recording. A different day means a different event.
    private func suggestDay(_ open: [CardFile]) {
        guard !cards.contains(where: \.copying), let last = open.map(\.modified).max() else { return }
        let found = Folders.eventDay(last)
        guard found != day else { return }
        // two cards of one night can disagree: keep the day for 12 hours after the event was named
        if let namedAt, Date().timeIntervalSince(namedAt) < 12 * 3600 { return }
        day = found
        event = ""
    }

    private func guessRole(_ files: [CardFile], name: String) -> String {
        let names = files.map { $0.url.lastPathComponent.uppercased() }
        if names.contains(where: { $0.hasPrefix("DJI_") && !$0.hasSuffix(".WAV") }) { return "DJI" }
        if !names.isEmpty, names.allSatisfy({ $0.hasSuffix(".WAV") || $0.hasSuffix(".XML") }) { return "Audio" }
        let taken = Set(cards.filter { $0.name != name }.map(\.role))
        return ["Wide", "Tele", "Moving"].first { !taken.contains($0) } ?? "Wide"
    }

    /// Stores the card's name together with the files on it now.
    func remember(_ card: Card) {
        let name = Folders.clean(card.label)
        guard !name.isEmpty, !card.files.isEmpty else { return }
        if cards.contains(where: { $0 !== card && Folders.clean($0.label) == name }) { return }
        do { try CardNames.shared.save(name, card.files) } catch { card.problem = "Couldn't save the card name: \(error.localizedDescription)" }
        cardNames = CardNames.shared.names
    }

    func copy(_ card: Card) {
        let label = Folders.clean(card.label)
        if label.isEmpty { return }
        if cards.contains(where: { $0 !== card && Folders.clean($0.label) == label }) {
            card.problem = "Another connected card is already called \(label)."
            return
        }
        guard ready, let drive, !card.copying else { return }
        // two cards in one folder is fine: same names with other content get a number
        let project = drive.appendingPathComponent(client).appendingPathComponent(self.project)
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: project.deletingLastPathComponent().path)) != nil {
            card.problem = "\(client) is only a link to another drive. Pick that drive under Copy to."
            return
        }
        let folder = project.appendingPathComponent(card.role)
        let todo = card.open, driveID = Engine.uuid(drive)
        let need = todo.reduce(0) { $0 + $1.size }
        let running = cards.filter(\.copying).reduce(Int64(0)) { $0 + max(0, $1.total - $1.done) }
        let free = (try? URL(fileURLWithPath: drive.path).resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity ?? 0
        guard Int64(free) > need + running + 5_000_000_000 else {
            card.problem = "Not enough space on \(drive.lastPathComponent): \(gigabytes(need)) needed, \(gigabytes(Int64(free) - running)) free."
            return
        }
        customer = client
        for (key, value) in ["customer": customer, "event": event, "day": day] as [String: Any] { UserDefaults.standard.set(value, forKey: key) }
        card.problem = nil; remember(card); card.copying = true; card.done = 0; card.total = max(1, need); card.speed = 0; card.stopFlag.isSet = false
        let awake = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated], reason: "Copying a card")
        DispatchQueue.global(qos: .userInitiated).async {
            var moved: Int64 = 0, shown = Date()
            let began = Date()
            var failures: [String] = []
            for file in todo where !card.stopFlag.isSet {
                let before = moved
                for attempt in 1...5 {
                    do {
                        // never create folders on the system disk when the drive is gone
                        guard Engine.uuid(drive) == driveID, !driveID.isEmpty else { throw CopyError(message: "\(drive.lastPathComponent) is disconnected.") }
                        try Folders.create(project)
                        try Engine.copy(file, to: folder, card: label, cancelled: { card.stopFlag.isSet }) { count in
                            moved += count
                            if Date().timeIntervalSince(shown) > 0.5 {
                                shown = Date()
                                let now = moved, rate = Double(moved) / Date().timeIntervalSince(began)
                                DispatchQueue.main.async { card.done = now; card.speed = rate }
                            }
                        }
                        break
                    } catch {
                        moved = before
                        if card.stopFlag.isSet { break }
                        if attempt == 5 { failures.append("\(file.url.lastPathComponent): \(error.localizedDescription)"); break }
                        for _ in 0..<(attempt * 10) where !card.stopFlag.isSet { Thread.sleep(forTimeInterval: 1) }
                    }
                }
                if failures.count >= 3 { break }
            }
            DispatchQueue.main.async {
                ProcessInfo.processInfo.endActivity(awake)
                card.copying = false
                if !failures.isEmpty { card.problem = failures.joined(separator: "\n") }
                self.refresh()
                NSSound(named: failures.isEmpty ? "Glass" : "Basso")?.play()
                self.onCard?()
            }
        }
    }

    func eject(_ url: URL) {
        do { try NSWorkspace.shared.unmountAndEjectDevice(at: url) } catch {
            cards.first { $0.url == url }?.problem = "Can't eject: \(error.localizedDescription)"
        }
    }
}

struct CardView: View {
    @ObservedObject var card: Card
    @ObservedObject var model: Model

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: card.isSafe ? "checkmark.shield.fill" : "sdcard.fill").foregroundStyle(card.isSafe ? .green : .orange)
                Text(card.name).font(.headline)
                Spacer()
                Text("\(card.files.count) files · \(gigabytes(card.files.reduce(0) { $0 + $1.size }))").foregroundStyle(.secondary)
            }
            status
            if let problem = card.problem { Text(problem).foregroundStyle(.red).font(.callout).textSelection(.enabled) }
            HStack {
                Text("Card").foregroundStyle(.secondary)
                TextField("Card", text: $card.label, prompt: Text("Name on the sticker, e.g. SD 1")).labelsHidden().disabled(card.copying)
                    .onSubmit { model.remember(card) }
                Menu("") { ForEach(model.cardNames, id: \.self) { name in Button(name) { card.label = name; model.remember(card) } } }
                    .frame(width: 30).disabled(card.copying)
            }
            HStack {
                if card.copying {
                    Button("Stop") { card.stopFlag.isSet = true }
                } else {
                    if !card.open.isEmpty {
                        Picker("Folder", selection: $card.role) { ForEach(Folders.cameras, id: \.self) { Text($0) } }.frame(width: 170)
                        Button("Copy \(card.open.count) files") { model.copy(card) }.buttonStyle(.borderedProminent).disabled(!model.ready || card.checking || Folders.clean(card.label).isEmpty)
                    }
                    Spacer()
                    Button("Eject") { model.eject(card.url) }
                }
            }
        }
        .padding(12).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder private var status: some View {
        if card.copying {
            ProgressView(value: min(Double(max(0, card.done)), Double(card.total)), total: Double(card.total))
            let left = card.speed > 0 ? Int(Double(card.total - card.done) / card.speed / 60) + 1 : 0
            Text("\(gigabytes(max(0, card.done))) of \(gigabytes(card.total)) copied and checked" + (left > 0 ? " · about \(left) min left" : "")).font(.callout)
        } else if card.checking {
            Text("Looking for files that aren't copied yet…").font(.callout)
        } else if card.isSafe {
            Text("Everything is copied and checked. Safe to eject.").foregroundStyle(.green)
        } else if card.files.isEmpty && card.problem == nil {
            Text("No footage on this card.").foregroundStyle(.secondary)
        } else {
            if !card.open.isEmpty {
                Text("\(card.open.count) files (\(gigabytes(card.open.reduce(0) { $0 + $1.size }))) are not copied yet.").foregroundStyle(.orange)
            }
            if card.driveMissing > 0 {
                Text("\(card.driveMissing) files were copied to a drive that isn't connected. Connect it to check.").font(.callout)
            }
        }
    }
}

struct FindView: View {
    @Binding var shown: Bool
    @State var text = ""

    var body: some View {
        let rows = HistoryRow.search(text)
        VStack(alignment: .leading, spacing: 10) {
            TextField("Search", text: $text, prompt: Text("File, event, client or card")).textFieldStyle(.roundedBorder)
            if rows.isEmpty { Text("Nothing found.").foregroundStyle(.secondary) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(rows) { row in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.file).font(.headline)
                            Text("Copied from \(row.from)" + (row.copied.map { " on " + $0.formatted(date: .abbreviated, time: .shortened) } ?? ""))
                            Text(row.now).foregroundStyle(row.now.hasPrefix("Still") ? .green : .secondary)
                            Text(row.dest).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack { Spacer(); Button("Done") { shown = false }.keyboardShortcut(.cancelAction) }
        }
        .padding(16).frame(width: 460, height: 440)
    }
}

struct MainView: View {
    @ObservedObject var model: Model
    @State var finding = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Form {
                Picker("Copy to", selection: $model.drive) {
                    if model.drive == nil { Text("Connect a drive").tag(URL?.none) }
                    ForEach(model.drives, id: \.self) { Text($0.lastPathComponent).tag(URL?.some($0)) }
                }
                HStack {
                    TextField("Client", text: $model.customer, prompt: Text("Pick or type a new one"))
                    Menu("") { ForEach(model.customers, id: \.self) { name in Button(name) { model.customer = name } } }.frame(width: 30)
                }
                TextField("Event", text: Binding(get: { model.event }, set: { model.event = $0; model.namedAt = $0.isEmpty ? nil : Date() }), prompt: Text("e.g. Pacha"))
                DatePicker("Recorded on", selection: Binding(get: { model.day }, set: { model.day = $0; model.namedAt = Date() }), displayedComponents: .date)
            }
            if let drive = model.drive, model.ready {
                Text("\(drive.lastPathComponent) / \(model.client) / \(model.project)").font(.caption).foregroundStyle(.secondary)
            }
            if model.cards.isEmpty { Text("Plug in a card.").foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(20) }
            ScrollView { VStack(spacing: 10) { ForEach(model.cards) { CardView(card: $0, model: model) } } }
            HStack {
                Text("Cards are only read, never changed.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Find a file…") { finding = true }
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
        .padding(16).frame(minWidth: 460, minHeight: 420)
        .sheet(isPresented: $finding) { FindView(shown: $finding) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = Model()
    var item: NSStatusItem!
    var window: NSWindow!

    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "sdcard", accessibilityDescription: "Card Safe")
        item.button?.target = self
        item.button?.action = #selector(toggle)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 560), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "Card Safe"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: MainView(model: model))
        window.center()
        model.onCard = { [weak self] in self?.show() }
        model.start()
        show()
        if let flag = CommandLine.arguments.firstIndex(of: "--demo") { demo(CommandLine.arguments[flag + 1], CommandLine.arguments[flag + 2]) }
    }

    /// Test mode: copies the card with the given name through the real window and saves pictures of it.
    private func demo(_ cardName: String, _ folder: String) {
        func picture(_ name: String) {
            guard let view = window.contentView, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(folder)/\(name).png"))
        }
        var step = 0
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [model] _ in
            guard let card = model.cards.first(where: { $0.name == cardName }) else { return }
            if step == 0, !card.checking { card.label = "Demo"; model.event = "Test"; model.namedAt = Date(); step = 1 }
            else if step == 1 { picture("1-new"); model.copy(card); step = 2 }
            else if step == 2, card.done > card.total / 3 { picture("2-copying"); step = 3 }
            else if step >= 2, !card.copying, !card.checking { step += 1; if step > 6 { picture("3-done"); NSApp.terminate(nil) } }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard model.cards.contains(where: \.copying) else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "A card is still being copied."
        alert.informativeText = "If you quit now, the rest isn't copied. Finished files are kept."
        alert.addButton(withTitle: "Keep copying")
        alert.addButton(withTitle: "Quit")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateCancel : .terminateNow
    }

    @objc func toggle() { window.isVisible && NSApp.isActive ? window.orderOut(nil) : show() }
    func show() { NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil) }
}

@main
enum Main {
    static func main() {
        let arguments = CommandLine.arguments
        // test entry points: --copy <card> <folder> and --status <card>
        if arguments.count >= 3, ["--copy", "--status", "--folders", "--name", "--whois", "--find"].contains(arguments[1]) { exit(commandLine(arguments)) }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }

    static func commandLine(_ arguments: [String]) -> Int32 {
        if arguments[1] == "--folders" {
            // <typed client> <ISO time of last recording> <event> <existing folders...>
            guard arguments.count > 4, let last = ISO8601DateFormatter().date(from: arguments[3]) else { return 1 }
            print(Folders.client(arguments[2], existing: Array(arguments.dropFirst(5))) + "/" + Folders.event(arguments[4], day: Folders.eventDay(last)))
            return 0
        }
        if arguments[1] == "--find" {
            for row in HistoryRow.search(arguments[2]) { print("\(row.file) from \(row.from): \(row.now)") }
            return 0
        }
        do {
            let card = URL(fileURLWithPath: arguments[2])
            if arguments[1] == "--name" { try CardNames.shared.save(arguments[3], try Engine.files(on: card)); return 0 }
            if arguments[1] == "--whois" { print(CardNames.shared.recognise(try Engine.files(on: card)) ?? "unknown"); return 0 }
            let files = try Engine.files(on: card)
            if arguments[1] == "--copy" {
                var moved: Int64 = 0
                for file in files where try Engine.state(of: file) == .new {
                    try Engine.copy(file, to: URL(fileURLWithPath: arguments[3]), card: CardNames.shared.recognise(files) ?? "unnamed", cancelled: { false }) { moved += $0 }
                }
                print("moved \(moved)")
            }
            let states = try files.map(Engine.state)
            print("card \(Engine.isCard(card)) files \(files.count) new \(states.filter { $0 == .new }.count) safe \(states.filter { $0 == .safe }.count) missing \(states.filter { $0 == .driveMissing }.count)")
            return 0
        } catch { print("ERROR \(error.localizedDescription)"); return 1 }
    }
}

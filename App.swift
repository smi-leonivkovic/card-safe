import AppKit
import Combine
import SwiftUI

let gigabytes: (Int64) -> String = { bytes in
    let format = ByteCountFormatter(); format.countStyle = .file; format.allowsNonnumericFormatting = false  // "0 KB", not "Zero KB"
    return format.string(fromByteCount: bytes)
}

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
    @Published var landed = true  // false until a card that was just plugged in drops into the panel
    let born = Date()
    let stopFlag = Flag()
    init(url: URL) { self.url = url }
    var isSafe: Bool { !checking && !copying && problem == nil && !files.isEmpty && open.isEmpty && driveMissing == 0 }
    var state: CardIcon.State {
        problem != nil ? .problem : copying ? .copying : checking ? .checking : files.isEmpty ? .empty : isSafe ? .safe : .waiting
    }
    var progress: Double { min(1, Double(max(0, done)) / Double(total)) }
    var openSize: Int64 { open.reduce(0) { $0 + $1.size } }
    var minutesLeft: Int { speed > 0 ? Int(Double(max(0, total - done)) / speed / 60) + 1 : 0 }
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
    @Published var drive: URL? { didSet { if drive != oldValue { foldersOf = nil; folders = []; customers = [] }; loadCustomers(); if let drive { UserDefaults.standard.set(drive.lastPathComponent, forKey: "drive") } } }
    @Published var customers: [String] = []
    @Published var cardNames = CardNames.shared.names
    @Published var customer = UserDefaults.standard.string(forKey: "customer") ?? ""
    @Published var event = UserDefaults.standard.string(forKey: "event") ?? ""
    @Published var day = (UserDefaults.standard.object(forKey: "day") as? Date) ?? Folders.eventDay(Date())
    private var folders: [String] = []
    @Published private var foldersOf: URL?  // the drive the client folders were read from
    var namedAt: Date?
    private let busy = Flag()  // a card is being copied: backups wait
    lazy var places = [Place(.nas) { [busy] in busy.isSet }, Place(.drive) { [busy] in busy.isSet }]
    let jobs = Jobs()  // copies and uploads started outside the app (cardsafe-job)
    let nas = NAS()    // the office NAS through the rclone mount ~/NAS
    /// Transfers to show: the NAS mount's upload queue first, then cardsafe-job jobs.
    var transfers: [Job] { (nas.queue.map { [$0] } ?? []) + jobs.list }
    private var watching: [String: AnyCancellable] = [:]
    private var started = false
    var onArrival: () -> Void = {}
    var onOffer: (Place.Offer) -> Void = { _ in }

    /// A drive was just plugged in: offer to back up what the NAS doesn't have yet.
    fileprivate func offerBackup(_ drive: URL) {
        let nas = places[0]
        guard !nas.on, !nas.running else { nas.run(); return }
        DispatchQueue.global(qos: .utility).async {
            guard let offer = nas.unsaved(on: drive) else { return }
            DispatchQueue.main.async { nas.offer = offer; self.onOffer(offer) }
        }
    }

    /// Lets newly plugged in cards drop into place, one after the other.
    func land() {
        for (index, card) in cards.filter({ !$0.landed }).enumerated() {
            withAnimation(.spring(duration: 0.55, bounce: 0.35).delay(0.2 + Double(index) * 0.12)) { card.landed = true }
        }
    }

    var client: String { Folders.client(customer, existing: folders) }
    var project: String { Folders.event(event, day: day) }
    /// The event folder, once something was copied to it.
    var projectFolder: URL? {
        guard ready, let folder = drive?.appendingPathComponent(client).appendingPathComponent(project) else { return nil }
        return FileManager.default.fileExists(atPath: folder.path) ? folder : nil
    }
    var ready: Bool { drive != nil && foldersOf == drive && !client.isEmpty && !Folders.clean(event).isEmpty }

    /// Cards that can be copied now.
    var pending: [Card] { cards.filter { !$0.open.isEmpty && !$0.copying && !$0.checking } }

    /// What still has to be filled in before these cards can be copied.
    func missing(for cards: [Card]) -> String? {
        if drive == nil { return "Connect a drive to copy to." }
        if Folders.clean(customer).isEmpty { return "Pick a client first." }
        if Folders.clean(event).isEmpty { return "Name the event first." }
        if !ready { return "Reading \(drive!.lastPathComponent)…" }
        if cards.contains(where: { Folders.clean($0.label).isEmpty }) { return cards.count > 1 ? "Give each card a name first." : "Give the card a name first." }
        return nil
    }

    var summary: String {
        let copying = cards.filter(\.copying)
        if let left = copying.map(\.minutesLeft).max(), left > 0 { return "\(copying.count == 1 ? "Copying" : "Copying \(copying.count) cards") · \(left) min left" }
        return cards.isEmpty ? "" : cards.count == 1 ? "1 card" : "\(cards.count) cards"
    }

    func start() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self?.refresh() }
        }
        center.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main) { [weak self] _ in self?.refresh() }
        refresh()
        places.forEach { $0.run() }  // continue what was open when the app was quit
        watching["jobs"] = jobs.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        jobs.start()
        watching["nas"] = nas.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        nas.start()
    }

    func refresh() {
        DispatchQueue.global().async {
            let keys: [URLResourceKey] = [.volumeIsReadOnlyKey, .volumeIsBrowsableKey, .volumeIsLocalKey]
            let volumes = Engine.volumes(local: true).filter { (try? $0.resourceValues(forKeys: Set(keys)))?.volumeIsBrowsable != false }
            let cards = volumes.filter(Engine.isCard)
            let drives = volumes.filter { url in
                let values = try? url.resourceValues(forKeys: Set(keys))
                return !cards.contains(url) && values?.volumeIsReadOnly == false && values?.volumeIsLocal == true && url.lastPathComponent != "Recovery"
            }
            DispatchQueue.main.async { self.update(cards, drives) }
        }
    }

    fileprivate func update(_ found: [URL], _ drives: [URL]) {
        cards.removeAll { card in !card.copying && !found.contains(card.url) }
        if started { drives.filter { !self.drives.contains($0) }.forEach(offerBackup) }
        if let offer = places[0].offer, !drives.contains(offer.drive) { places[0].offer = nil }
        self.drives = drives
        loadCustomers()
        if drive.map({ !drives.contains($0) }) ?? true {
            let saved = UserDefaults.standard.string(forKey: "drive")
            drive = drives.first { $0.lastPathComponent == saved } ?? drives.first { $0.lastPathComponent.contains("Enclosure") } ?? drives.first
        }
        let fresh = found.filter { url in !cards.contains { $0.url == url } }
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        for url in fresh {
            let card = Card(url: url)
            card.landed = !started || still
            watching[card.id] = card.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
            cards.append(card); check(card, first: true)
        }
        for card in cards where !card.copying && !fresh.contains(card.url) { check(card, first: false) }
        if started, !fresh.isEmpty { onArrival() }
        started = true
    }

    private func loadCustomers() {
        guard let drive else { return }
        // in the background: a drive that hangs, or macOS asking for permission, must not freeze the app
        DispatchQueue.global().async {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: drive.path) else { return }
            DispatchQueue.main.async {
                guard self.drive == drive else { return }
                self.folders = names.filter { !$0.hasPrefix(".") }.sorted()
                self.customers = self.folders.filter { Folders.number($0).map { $0 < 90 } ?? false }
                self.foldersOf = drive
            }
        }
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
                    if first { card.role = self.guessRole(files, name: card.name); self.suggestDay() }
                case .failure(let error): card.problem = error.localizedDescription
                }
            }
        }
    }

    /// Takes the date from the newest uncopied recording. A different day means a different event.
    private func suggestDay() {
        guard !cards.contains(where: \.copying), let last = cards.flatMap(\.open).map(\.modified).max() else { return }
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
        let taken = Set(cards.filter { $0.name != name && !$0.checking && !$0.files.isEmpty }.map(\.role))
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
        card.problem = nil; remember(card); card.copying = true; busy.isSet = true; card.done = 0; card.total = max(1, need); card.speed = 0; card.stopFlag.isSet = false
        let awake = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated], reason: "Copying a card")
        DispatchQueue.global(qos: .userInitiated).async {
            var shown = Date()
            let began = Date()
            let failures = Engine.copyAll(todo, to: folder, card: label, stop: card.stopFlag, ready: {
                // never create folders on the system disk when the drive is gone
                guard Engine.uuid(drive) == driveID, !driveID.isEmpty else { throw CopyError(message: "\(drive.lastPathComponent) is disconnected.") }
                try Folders.create(project)
            }) { moved in
                guard Date().timeIntervalSince(shown) > 0.5 else { return }
                shown = Date()
                let rate = Double(moved) / Date().timeIntervalSince(began)
                DispatchQueue.main.async { card.done = moved; card.speed = rate }
            }
            DispatchQueue.main.async {
                ProcessInfo.processInfo.endActivity(awake)
                card.copying = false
                self.busy.isSet = self.cards.contains(where: \.copying)
                if FileManager.default.fileExists(atPath: project.path) { self.places.forEach { $0.add(project) } }
                if !failures.isEmpty { card.problem = failures.joined(separator: "\n") }
                self.refresh()
                NSSound(named: failures.isEmpty ? "Glass" : "Basso")?.play()
            }
        }
    }

    func eject(_ url: URL) {
        do { try NSWorkspace.shared.unmountAndEjectDevice(at: url) } catch {
            cards.first { $0.url == url }?.problem = "Can't eject: \(error.localizedDescription)"
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = Model()
    var item: NSStatusItem!
    let popover = NSPopover()
    private lazy var notices = Notices()
    private var shown: [String: (state: CardIcon.State, since: Date)] = [:]
    private var frames: Timer?
    private var jobShown: (state: CardIcon.State, since: Date)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.imagePosition = .imageLeading
        item.button?.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)  // the icon must not jitter
        item.button?.target = self
        item.button?.action = #selector(toggle)
        popover.behavior = .transient
        let panel = NSHostingController(rootView: MainView(model: model))
        panel.sizingOptions = .preferredContentSize  // the panel is as tall as its content
        popover.contentViewController = panel
        let nas = model.places[0]
        notices.start()
        notices.backUp = { nas.accept() }
        notices.open = { [weak self] in self?.show() }
        nas.finished = { [weak self] in self?.notices.show("NAS backup", $0, offer: false) }
        model.onOffer = { [weak self] in
            self?.notices.show("Back up \($0.drive.lastPathComponent)?", $0.text, offer: true)
            if CommandLine.arguments.contains("--accept") { self?.show(); DispatchQueue.main.asyncAfter(deadline: .now() + 4) { nas.accept() } }  // test mode
        }
        model.onArrival = { [weak self] in self?.cardArrived() }
        // the panel opened itself without taking the keyboard, so a click elsewhere has to close it here
        NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in self?.popover.performClose(nil) }
        model.start()
        updateIcon()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.updateIcon() }
        RunLoop.main.add(timer, forMode: .common)
        // test mode: pretends that the given folders were just plugged in as cards
        if let flag = CommandLine.arguments.firstIndex(of: "--arrive") {
            model.update([], [])
            let cards = CommandLine.arguments.dropFirst(flag + 1).map { URL(fileURLWithPath: $0) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.model.update(cards, []) }
        }
        if let flag = CommandLine.arguments.firstIndex(of: "--demo") { demo(CommandLine.arguments[flag + 1]); DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.show() } }
    }

    /// Test mode: copies the cards with the given names (comma between them) through the real panel.
    private func demo(_ names: String) {
        let names = names.components(separatedBy: ",")
        var started = false, idle = 0
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [model] _ in
            let cards = model.cards.filter { names.contains($0.name) }
            guard cards.count == names.count, !cards.contains(where: \.checking) else { return }
            idle += 1
            if !started, idle == 3 { for (index, card) in cards.enumerated() { card.label = "SD \(index + 1)" }; model.event = "Test"; model.namedAt = Date() }
            if !started, idle > 6, model.missing(for: cards) == nil { cards.forEach(model.copy); started = true; idle = 0 }
            if started, cards.contains(where: \.copying) { idle = 0 }
            if started, idle > 6 { NSApp.terminate(nil) }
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

    /// The menu bar tells the state. The panel opens on a click, or when a card is plugged in.
    private func updateIcon() {
        let cards = model.cards, copying = cards.filter(\.copying), states = cards.map(\.state)
        var tip = "Card Safe", text = ""
        if states.contains(.problem) { tip = "A card has a problem. Click to see it." }
        else if states.contains(.copying) { tip = "Copying" }
        else if states.contains(.checking) { tip = "Looking for files that aren't copied yet" }
        else if states.contains(.waiting) { tip = "A card has files that aren't safe yet" }
        else if states.contains(.safe) { tip = "Everything is copied. Safe to eject." }
        let done = copying.reduce(0.0) { $0 + Double(max(0, $1.done)) }, total = copying.reduce(0.0) { $0 + Double($1.total) }
        let progress = total > 0 ? done / total : 0
        if !copying.isEmpty, cards.count == 1 { text = " \(Int(min(99, progress * 100)))%" }
        // copies and uploads outside the app show as one more card, after the real ones
        let jobs = model.transfers.filter { $0.running || $0.failed }, running = jobs.filter(\.running)
        let jobDone = running.reduce(0.0) { $0 + Double($1.done ?? 0) }, jobTotal = running.reduce(0.0) { $0 + Double($1.total ?? 0) }
        let jobProgress = jobTotal > 0 ? jobDone / jobTotal : 0
        let jobState: CardIcon.State? = jobs.contains(where: \.failed) ? .problem : running.isEmpty ? nil : .copying
        if cards.isEmpty, let jobState {
            tip = jobState == .problem ? "A transfer stopped. Click to see it." : running.map { "\($0.title): \($0.status)" }.joined(separator: "\n")
            if jobState == .copying, jobTotal > 0 { text = " \(Int(min(99, jobProgress * 100)))%" }
        }

        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        shown = Dictionary(uniqueKeysWithValues: cards.map { card in
            let old = shown[card.id]
            return (card.id, old?.state == card.state ? old! : (card.state, Date()))
        })
        // two small cards at most, cards with footage first: macOS hides an icon that gets too wide
        if let jobState, jobShown?.state != jobState { jobShown = (jobState, Date()) }
        var icons = (cards.filter { $0.state != .empty } + cards.filter { $0.state == .empty }).prefix(2).map { card in
            CardIcon.Look(state: card.state, age: still ? (card.copying ? 0.6 : 5) : Date().timeIntervalSince(shown[card.id]!.since), progress: card.progress,
                          arrival: still ? 5 : Date().timeIntervalSince(card.born))
        }
        if let jobState, icons.count < 2 {
            icons.append(CardIcon.Look(state: jobState, age: still ? 0.6 : Date().timeIntervalSince(jobShown!.since), progress: jobProgress))
        }
        let moving = !still && icons.contains { CardIcon.moves($0.state, age: $0.age) || $0.arrival < CardIcon.dropTime }
        item.button?.image = CardIcon.image(icons.isEmpty ? [CardIcon.Look(state: .empty)] : Array(icons))
        if item.button?.title != text { item.button?.title = text }
        if item.button?.toolTip != tip { item.button?.toolTip = tip; item.button?.setAccessibilityLabel(tip) }

        // extra frames only while something moves
        if moving, frames == nil {
            let timer = Timer(timeInterval: 1 / 15, repeats: true) { [weak self] _ in self?.updateIcon() }
            RunLoop.main.add(timer, forMode: .common); frames = timer
        } else if !moving { frames?.invalidate(); frames = nil }
    }

    @objc func toggle() { popover.isShown ? popover.performClose(nil) : show() }

    /// Opens the panel for a new card, but leaves the keyboard with the app in use.
    private func cardArrived() {
        updateIcon()
        guard UserDefaults.standard.object(forKey: "openOnCard") as? Bool ?? true else { model.land(); return }
        if let button = item.button, !popover.isShown {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.orderFrontRegardless()
            popover.contentViewController?.view.window?.makeFirstResponder(nil)  // no field may be overwritten by accident
        }
        model.land()
    }

    func show() {
        guard let button = item.button, !popover.isShown else { return }
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
        popover.contentViewController?.view.window?.makeFirstResponder(nil)  // no field grabs the cursor
    }
}

@main
enum Main {
    static func main() {
        let arguments = CommandLine.arguments
        // test entry points: --copy <card> <folder> and --status <card>
        if arguments.count >= 3, ["--copy", "--status", "--folders", "--name", "--whois", "--find", "--both", "--backup", "--unsaved"].contains(arguments[1]) { exit(commandLine(arguments)) }
        if arguments.count == 2, arguments[1] == "--nas" {
            // what the NAS section shows; asks the NAS itself on the first poll
            let nas = NAS(); nas.poll()
            RunLoop.main.run(until: Date().addingTimeInterval(4))
            print(nas.status); if let queue = nas.queue { print("\(queue.title) | \(queue.status)") }
            exit(nas.state == .connected ? 0 : 1)
        }
        if arguments.count == 4, arguments[1] == "--nas-copy" { let nas = NAS(); nas.copy(URL(fileURLWithPath: arguments[2]), to: arguments[3]); print(nas.problem ?? "started"); exit(nas.problem == nil ? 0 : 1) }
        if arguments.count == 4, arguments[1] == "--nas-path" { print(NAS.relative(arguments[2], in: arguments[3]) ?? "outside"); exit(0) }
        if arguments.count == 2, arguments[1] == "--jobs" { for job in Jobs.load() { print("\(job.title) | \(job.running ? "running" : job.failed ? "failed" : job.state) | \(job.status)") }; exit(0) }
        if arguments.count == 3, arguments[1] == "--icons" { do { try CardIcon.sheet(to: arguments[2]); exit(0) } catch { print(error); exit(1) } }
        if arguments.count >= 3, arguments[1] == "--panel" { panel(to: arguments[2]); exit(0) }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }

    /// Test mode: draws the panel into a picture after a few seconds, also while the screen is off.
    static func panel(to path: String) {
        NSApplication.shared.setActivationPolicy(.accessory)
        let model = Model()
        let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        let view = NSHostingView(rootView: MainView(model: model).background(Color(nsColor: .windowBackgroundColor)))
        window.contentView = view
        model.start()
        RunLoop.main.run(until: Date().addingTimeInterval(8))
        view.setFrameSize(view.fittingSize); view.layoutSubtreeIfNeeded()
        guard let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: image)
        try? image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    static func commandLine(_ arguments: [String]) -> Int32 {
        if arguments[1] == "--folders" {
            // <typed client> <ISO time of last recording> <event> <existing folders...>
            guard arguments.count > 4, let last = ISO8601DateFormatter().date(from: arguments[3]) else { return 1 }
            print(Folders.client(arguments[2], existing: Array(arguments.dropFirst(5))) + "/" + Folders.event(arguments[4], day: Folders.eventDay(last)))
            return 0
        }
        if arguments[1] == "--both" {
            // <folder> <card> <card>: copies both cards into one folder at the same time
            var failed = false
            DispatchQueue.concurrentPerform(iterations: 2) { index in
                do {
                    for file in try Engine.files(on: URL(fileURLWithPath: arguments[3 + index])) {
                        try Engine.copy(file, to: URL(fileURLWithPath: arguments[2]), card: "\(index)", cancelled: { false }) { _ in }
                    }
                } catch { print("ERROR \(error.localizedDescription)"); failed = true }
            }
            return failed ? 1 : 0
        }
        if arguments[1] == "--unsaved" {
            // <drive>: what the backup message would say
            print(Place(.nas) { false }.unsaved(on: URL(fileURLWithPath: arguments[2])).map { $0.text + " " + $0.shoots.map(\.lastPathComponent).joined(separator: ",") } ?? "nothing to offer")
            return 0
        }
        if arguments[1] == "--backup" {
            // <nas|drive> <folder> <event folder>
            let place = Place(Place.Kind(rawValue: arguments[2])!) { false }
            let left = place.save([arguments[4]], to: URL(fileURLWithPath: arguments[3]), stop: Flag()).isEmpty
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            print("saved \(place.saved) of \(place.files) \(place.problem ?? "")")
            return left ? 1 : 0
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
                let todo = try files.filter { try Engine.state(of: $0) == .new }
                let failures = Engine.copyAll(todo, to: URL(fileURLWithPath: arguments[3]), card: CardNames.shared.recognise(files) ?? "unnamed", attempts: 1, stop: Flag(), ready: {}) { moved = $0 }
                if let first = failures.first { throw CopyError(message: first) }
                print("moved \(moved)")
            }
            let states = try files.map(Engine.state)
            print("card \(Engine.isCard(card)) files \(files.count) new \(states.filter { $0 == .new }.count) safe \(states.filter { $0 == .safe }.count) missing \(states.filter { $0 == .driveMissing }.count)")
            return 0
        } catch { print("ERROR \(error.localizedDescription)"); return 1 }
    }
}

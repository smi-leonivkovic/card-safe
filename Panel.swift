import ServiceManagement
import SwiftUI

/// The outline of an SD card with its cut corner.
struct CardShape: Shape {
    func path(in r: CGRect) -> Path {
        let cut = r.width * 0.28, round = r.width * 0.1
        var path = Path()
        path.move(to: CGPoint(x: r.midX, y: r.minY))
        path.addLine(to: CGPoint(x: r.maxX - cut, y: r.minY))
        path.addLine(to: CGPoint(x: r.maxX, y: r.minY + cut))
        path.addArc(tangent1End: CGPoint(x: r.maxX, y: r.maxY), tangent2End: CGPoint(x: r.minX, y: r.maxY), radius: round)
        path.addArc(tangent1End: CGPoint(x: r.minX, y: r.maxY), tangent2End: CGPoint(x: r.minX, y: r.minY), radius: round)
        path.addArc(tangent1End: CGPoint(x: r.minX, y: r.minY), tangent2End: CGPoint(x: r.maxX, y: r.minY), radius: round)
        path.closeSubpath()
        return path
    }
}

/// The card as a picture: it fills up while copying and turns green when it is safe.
struct CardArt: View {
    let state: CardIcon.State
    let progress: Double

    private var tint: Color {
        switch state {
        case .empty, .checking: return .secondary
        case .waiting: return .orange
        case .copying: return .blue
        case .safe: return .green
        case .problem: return .red
        }
    }

    var body: some View {
        let level = state == .copying ? progress : state == .safe ? 1 : 0
        ZStack {
            CardShape().fill(tint.opacity(0.16))
            CardShape().fill(tint.gradient).mask {
                GeometryReader { space in
                    Rectangle().frame(height: space.size.height * level).frame(maxHeight: .infinity, alignment: .bottom)
                }
            }
            CardShape().stroke(tint.opacity(0.55), lineWidth: 1)
            HStack(spacing: 3) { ForEach(0..<4, id: \.self) { _ in Capsule().fill(.primary.opacity(0.22)).frame(width: 3, height: 9) } }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).padding(.leading, 8).padding(.top, 6)
            symbol.offset(y: 6)
        }
        .frame(width: 54, height: 68)
        .animation(.easeOut(duration: 0.5), value: progress)
        .animation(.easeInOut(duration: 0.3), value: state)
        .accessibilityHidden(true)
    }

    @ViewBuilder private var symbol: some View {
        switch state {
        case .empty: Image(systemName: "minus").foregroundStyle(.secondary)
        case .checking: ProgressView().controlSize(.small)
        case .waiting: Image(systemName: "arrow.down").font(.title3.bold()).foregroundStyle(tint)
        case .copying: Text("\(Int(min(99, progress * 100)))%").font(.callout.bold().monospacedDigit()).transaction { $0.animation = nil }
        case .safe: Image(systemName: "checkmark").font(.title2.bold()).foregroundStyle(.white)
        case .problem: Image(systemName: "exclamationmark").font(.title2.bold()).foregroundStyle(tint)
        }
    }
}

struct CardTile: View {
    @ObservedObject var card: Card
    @ObservedObject var model: Model

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                CardArt(state: card.state, progress: card.progress)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(card.label.isEmpty ? card.name : card.label).font(.headline).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                        if card.copying {
                            button("stop.fill", "Stop copying this card") { card.stopFlag.isSet = true }
                        } else {
                            button("eject.fill", "Eject this card") { model.eject(card.url) }
                        }
                    }
                    status.font(.callout).fixedSize(horizontal: false, vertical: true)
                }
            }
            if card.copying {
                Label(card.role, systemImage: "folder").font(.callout).foregroundStyle(.secondary)
            } else if !card.files.isEmpty {
                HStack(spacing: 4) {
                    TextField("Card name", text: $card.label, prompt: Text("Name on sticker")).textFieldStyle(.roundedBorder).labelsHidden()
                        .onSubmit { model.remember(card) }
                    if !model.cardNames.isEmpty {
                        Menu { ForEach(model.cardNames, id: \.self) { name in Button(name) { card.label = name; model.remember(card) } } }
                            label: { Image(systemName: "chevron.down") }
                            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Pick a known card")
                    }
                }
            }
            if !card.open.isEmpty, !card.copying {
                HStack {
                    Picker("Folder", selection: $card.role) { ForEach(Folders.cameras, id: \.self) { Text($0) } }.labelsHidden()
                    if model.pending.count > 1 {
                        Button("Copy") { model.copy(card) }.disabled(model.missing(for: [card]) != nil).help("Copy only this card")
                    }
                }
            }
            if let problem = card.problem {
                Text(problem).font(.caption).foregroundStyle(.red).textSelection(.enabled).lineLimit(6).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.primary.opacity(0.07)))
        .scaleEffect(card.landed ? 1 : 0.85, anchor: .top)
        .offset(y: card.landed ? 0 : -46)
        .opacity(card.landed ? 1 : 0)
    }

    private func button(_ symbol: String, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 20, height: 20).contentShape(Rectangle()) }
            .buttonStyle(.plain).help(help).accessibilityLabel(help)
    }

    @ViewBuilder private var status: some View {
        switch card.state {
        case .copying:
            Text("\(gigabytes(max(0, card.done))) of \(gigabytes(card.total))").monospacedDigit()
            Text(card.speed > 0 ? "\(card.minutesLeft) min left" : "Starting…").foregroundStyle(.secondary).monospacedDigit()
        case .checking: Text("Checking the card…").foregroundStyle(.secondary)
        case .safe:
            Text("Safe to eject").foregroundStyle(.green)
            Text("\(card.files.count) files copied and checked").foregroundStyle(.secondary)
        case .empty: Text("No footage on this card").foregroundStyle(.secondary)
        case .waiting, .problem:
            if !card.open.isEmpty {
                Text("\(card.open.count) files · \(gigabytes(card.openSize))")
                Text("Not copied yet").foregroundStyle(.orange)
            }
            if card.driveMissing > 0 { Text("\(card.driveMissing) files are on a drive that isn't connected").foregroundStyle(.secondary) }
        }
    }
}

/// A second copy on the NAS or in Google Drive, made in the background.
struct PlaceTile: View {
    @ObservedObject var place: Place
    @ObservedObject var model: Model

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: place.symbol).foregroundStyle(place.active ? Color.accentColor : .secondary)
                Text(place.name).font(.callout.weight(.medium)).lineLimit(1)
                Spacer(minLength: 0)
                Toggle(place.name, isOn: Binding(get: { place.active }, set: { place.turn($0, project: model.projectFolder) }))
                    .toggleStyle(.switch).controlSize(.mini).labelsHidden().help("Also save every event here")
            }
            if place.active, place.running, place.total > 0 { ProgressView(value: place.progress).controlSize(.small) }
            if let offer = place.offer {
                Text(offer.text).font(.caption).fixedSize(horizontal: false, vertical: true)
                Button("Back up \(offer.drive.lastPathComponent)") { place.accept() }.controlSize(.small)
            } else {
            Text(place.status).font(.caption).foregroundStyle(place.active && place.problem != nil ? .orange : .secondary).monospacedDigit()
                .lineLimit(2).fixedSize(horizontal: false, vertical: true).help(place.folder?.path ?? "")
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contextMenu { Button("Choose folder…") { place.choose() } }
    }
}

/// The office NAS: connection, free space, open it, copy something to it.
struct NASTile: View {
    @ObservedObject var nas: NAS

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "server.rack").foregroundStyle(tint)
                Text("SMI NAS").font(.callout.weight(.medium))
                Spacer(minLength: 0)
                Button("Copy to NAS…") { nas.copyTo() }.controlSize(.small).disabled(nas.state != .connected)
                    .help("Copies folders or files to the NAS with progress below. Use this for footage, not Finder.")
                Button("Open") { nas.open() }.controlSize(.small).help(nas.mount.path)
                Menu {
                    Button("Restart connection") { nas.restart() }
                    Button("Show log") { NSWorkspace.shared.open(nas.log) }
                } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("More for the NAS")
            }
            Text(nas.status).font(.caption).foregroundStyle(nas.state == .connected ? (nas.low ? .orange : .secondary) : .orange)
                .monospacedDigit().fixedSize(horizontal: false, vertical: true)
            if let problem = nas.problem { Text(problem).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var tint: Color { nas.state == .connected ? .green : nas.state == .checking ? .secondary : .orange }
}

/// A copy or upload that runs outside the app, reported through `cardsafe-job`.
struct JobTile: View {
    let job: Job
    let jobs: Jobs

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: icon).foregroundStyle(tint)
                Text(job.title).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if !job.running {
                    Button { jobs.dismiss(job) } label: { Image(systemName: "xmark").foregroundStyle(.secondary).frame(width: 18, height: 18).contentShape(Rectangle()) }
                        .buttonStyle(.plain).help("Hide this transfer").accessibilityLabel("Hide this transfer")
                }
            }
            if job.running, (job.total ?? 0) > 0 { ProgressView(value: job.progress).controlSize(.small) }
            Text(job.status).font(.caption).foregroundStyle(job.failed ? .orange : .secondary).monospacedDigit()
                .lineLimit(3).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            if job.running, let problem = job.problem {
                Text("Last error, retrying: \(problem)").font(.caption2).foregroundStyle(.orange).lineLimit(2).help(problem)
            }
            if let to = job.to { Label(to, systemImage: "arrow.right").font(.caption2).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle).help(to) }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contextMenu {
            if let log = job.log { Button("Show log") { NSWorkspace.shared.open(URL(fileURLWithPath: log)) } }
            if !job.running { Button("Hide") { jobs.dismiss(job) } }
        }
    }

    private var icon: String {
        job.failed ? "exclamationmark.triangle" : job.state == "done" ? "checkmark.circle" : (job.to ?? "").contains(":") ? "icloud.and.arrow.up" : "arrow.right.doc.on.clipboard"
    }
    private var tint: Color { job.failed ? .orange : job.state == "done" ? .green : .accentColor }
}

struct FindView: View {
    @Binding var shown: Bool
    @State var text = ""

    var body: some View {
        let rows = HistoryRow.search(text)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Find a file").font(.title3.bold())
                Spacer()
                Button("Done") { shown = false }.keyboardShortcut(.cancelAction)
            }
            TextField("Search", text: $text, prompt: Text("File, event, client or card")).textFieldStyle(.roundedBorder)
            if rows.isEmpty { Text("Nothing found.").foregroundStyle(.secondary) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(rows) { row in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.file).font(.headline)
                            Text("Copied from \(row.from)" + (row.copied.map { " on " + $0.formatted(date: .abbreviated, time: .shortened) } ?? ""))
                            Text(row.now).foregroundStyle(row.now.hasPrefix("Still") ? .green : .secondary)
                            Text(row.dest).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }
            }
        }.frame(height: 440)
    }
}

struct MainView: View {
    @ObservedObject var model: Model
    @State var finding = false
    @AppStorage("openOnCard") var openOnCard = true
    @State var atLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        Group { if finding { FindView(shown: $finding) } else { main } }
            .padding(16).frame(width: 480)
    }

    private var main: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            destination
            cards
            if !model.pending.isEmpty { copyButton }
            NASTile(nas: model.nas)
            if !model.transfers.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Transfers").font(.caption).foregroundStyle(.secondary)
                    ForEach(model.transfers) { JobTile(job: $0, jobs: model.jobs) }
                }
            }
            HStack(spacing: 10) { ForEach(model.places) { PlaceTile(place: $0, model: model) } }.fixedSize(horizontal: false, vertical: true)
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("Card Safe").font(.title3.bold())
            Spacer()
            Text(model.summary).font(.callout).foregroundStyle(.secondary).monospacedDigit()
            Menu {
                Button("Find a file…") { finding = true }
                ForEach(model.places) { place in Button("\(place.name) folder…") { place.choose() } }
                Toggle("Open when a card is plugged in", isOn: $openOnCard)
                Toggle("Open at login", isOn: Binding(get: { atLogin }, set: { on in
                    try? on ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister()
                    atLogin = SMAppService.mainApp.status == .enabled
                }))
                Divider()
                Button("Quit Card Safe") { NSApp.terminate(nil) }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("More")
        }
    }

    private var destination: some View {
        VStack(alignment: .leading, spacing: 10) {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    field("Client") {
                        HStack(spacing: 4) {
                            TextField("Client", text: $model.customer, prompt: Text("Pick or type")).textFieldStyle(.roundedBorder).labelsHidden()
                            Menu { ForEach(model.customers, id: \.self) { name in Button(name) { model.customer = name } } }
                                label: { Image(systemName: "chevron.down") }
                                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Clients on this drive")
                        }
                    }
                    field("Event") {
                        TextField("Event", text: Binding(get: { model.event }, set: { model.event = $0; model.namedAt = $0.isEmpty ? nil : Date() }), prompt: Text("e.g. Pacha"))
                            .textFieldStyle(.roundedBorder).labelsHidden()
                    }
                }
                GridRow {
                    field("Copy to") {
                        Picker("Copy to", selection: $model.drive) {
                            if model.drive == nil { Text("Connect a drive").tag(URL?.none) }
                            ForEach(model.drives, id: \.self) { Text($0.lastPathComponent).tag(URL?.some($0)) }
                        }.labelsHidden()
                    }
                    field("Recorded on") {
                        DatePicker("Recorded on", selection: Binding(get: { model.day }, set: { model.day = $0; model.namedAt = Date() }), displayedComponents: .date).labelsHidden()
                    }
                }
            }
            if model.ready {
                Label("\(model.client) / \(model.project)", systemImage: "folder").font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
        }
    }

    private func field<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Two cards sit side by side, like in the reader.
    @ViewBuilder private var cards: some View {
        if model.cards.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "sdcard").font(.system(size: 30)).foregroundStyle(.tertiary)
                Text("Plug in a card").foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity).padding(.vertical, 28)
        } else {
            let rows = stride(from: 0, to: model.cards.count, by: 2).map { Array(model.cards[$0..<min($0 + 2, model.cards.count)]) }
            VStack(spacing: 10) {
                ForEach(rows, id: \.first!.id) { row in
                    HStack(alignment: .top, spacing: 10) { ForEach(row) { CardTile(card: $0, model: model) } }.fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var copyButton: some View {
        let pending = model.pending, missing = model.missing(for: pending)
        let size = gigabytes(pending.reduce(0) { $0 + $1.openSize })
        let what = pending.count == 1 ? "Copy \(pending[0].open.count) files" : pending.count == 2 ? "Copy both cards" : "Copy all \(pending.count) cards"
        return VStack(spacing: 6) {
            Button { pending.forEach(model.copy) } label: { Text("\(what) · \(size)").frame(maxWidth: .infinity).padding(.vertical, 3) }
                .buttonStyle(.borderedProminent).controlSize(.large).disabled(missing != nil)
            if let missing { Text(missing).font(.caption).foregroundStyle(.secondary) }
        }
    }
}

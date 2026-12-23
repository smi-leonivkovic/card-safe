import AppKit

/// The menu bar card. It is drawn, not a picture, so it can show and animate what the app is doing.
enum CardIcon {
    enum State: String, CaseIterable { case empty, checking, waiting, copying, safe, problem }

    /// True while the icon still moves, `age` seconds after the state began.
    static func moves(_ state: State, age: Double) -> Bool {
        switch state {
        case .empty: return false
        case .checking, .copying: return true
        case .waiting: return age < 1.8
        case .safe: return age < 0.6
        case .problem: return age < 0.8
        }
    }

    struct Look { var state: State; var age = 5.0; var progress = 0.0; var arrival = 5.0 }
    static let dropTime = 0.5

    /// One card per look, side by side.
    static func image(_ looks: [Look]) -> NSImage {
        let image = NSImage(size: NSSize(width: 16 + 13 * (looks.count - 1), height: 18), flipped: false) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            for (index, look) in looks.enumerated() {
                context.saveGState()
                context.translateBy(x: Double(index) * 13, y: 0)
                context.beginTransparencyLayer(auxiliaryInfo: nil)
                if look.arrival < dropTime {  // a new card falls in from the top and bounces once
                    let t = look.arrival / dropTime
                    context.translateBy(x: 0, y: t < 0.55 ? 18 * (1 - pow(t / 0.55, 2)) : 3 * sin((t - 0.55) / 0.45 * .pi))
                }
                draw(look.state, look.age, look.progress, context)
                context.endTransparencyLayer()
                context.restoreGState()
            }
            return true
        }
        image.isTemplate = true  // macOS colours it for a light or dark menu bar
        return image
    }

    private static func draw(_ state: State, _ age: Double, _ progress: Double, _ context: CGContext) {
        if state == .waiting, age < 1.8 { context.translateBy(x: 0, y: 2 * abs(sin(age / 0.6 * .pi))) }  // three hops
        if state == .problem, age < 0.8 { context.translateBy(x: 1.6 * sin(age * 40) * (1 - age / 0.8), y: 0) }  // shake

        let card = CGMutablePath()
        card.addLines(between: [CGPoint(x: 3, y: 1.5), CGPoint(x: 3, y: 15), CGPoint(x: 10, y: 15), CGPoint(x: 13, y: 12), CGPoint(x: 13, y: 1.5)])
        card.closeSubpath()
        context.setLineWidth(1.3); context.setLineJoin(.round); context.setLineCap(.round)
        context.addPath(card)
        let filled = [.waiting, .safe, .problem].contains(state)
        context.drawPath(using: filled ? .fillStroke : .stroke)

        func line(_ points: [CGPoint], width: CGFloat, _ mode: CGBlendMode) {
            context.setBlendMode(mode); context.setLineWidth(width)
            context.addLines(between: points); context.strokePath()
            context.setBlendMode(.normal)
        }

        switch state {
        case .empty, .waiting:
            for x in [5.6, 7.6, 9.6] { line([CGPoint(x: x, y: 10.6), CGPoint(x: x, y: 12.4)], width: 1.1, filled ? .clear : .normal) }
        case .checking:  // a scan line runs up and down
            let y = 8.2 + 4.2 * sin(age * 3.5)
            line([CGPoint(x: 5.2, y: y), CGPoint(x: 10.8, y: y)], width: 1.5, .normal)
        case .copying:  // the card fills up while an arrow keeps falling into it
            context.saveGState()
            context.addPath(card); context.clip()
            context.fill(CGRect(x: 2, y: 1.5, width: 12, height: 13.5 * min(1, max(0, progress))))
            let y = 14.5 - 14 * age.truncatingRemainder(dividingBy: 1.2) / 1.2
            context.setBlendMode(.xor)
            context.addLines(between: [CGPoint(x: 7.2, y: y + 4), CGPoint(x: 8.8, y: y + 4), CGPoint(x: 8.8, y: y), CGPoint(x: 11, y: y),
                                       CGPoint(x: 8, y: y - 3.4), CGPoint(x: 5, y: y), CGPoint(x: 7.2, y: y)])
            context.fillPath()
            context.restoreGState()
        case .safe:  // the tick draws itself
            let a = CGPoint(x: 5.2, y: 7.6), b = CGPoint(x: 7.2, y: 5.4), c = CGPoint(x: 10.8, y: 10), t = min(1, age / 0.6)
            func part(_ p: CGPoint, _ q: CGPoint, _ f: Double) -> CGPoint { CGPoint(x: p.x + (q.x - p.x) * f, y: p.y + (q.y - p.y) * f) }
            line(t < 0.35 ? [a, part(a, b, t / 0.35)] : [a, b, part(b, c, (t - 0.35) / 0.65)], width: 1.7, .clear)
        case .problem:
            line([CGPoint(x: 8, y: 7.4), CGPoint(x: 8, y: 11.4)], width: 1.8, .clear)
            line([CGPoint(x: 8, y: 4.4), CGPoint(x: 8, y: 4.5)], width: 1.9, .clear)
        }
    }

    /// Test mode: every state over time, enlarged, on one sheet.
    static func sheet(to path: String) throws {
        let ages = [0, 0.15, 0.3, 0.45, 0.7, 1.0, 5.0], scale = 4.0
        let size = NSSize(width: Double(ages.count) * 20 * scale, height: Double(State.allCases.count) * 22 * scale)
        let sheet = NSImage(size: size, flipped: false) { _ in
            NSColor.white.setFill(); NSRect(origin: .zero, size: size).fill()
            for (row, state) in State.allCases.enumerated() {
                for (column, age) in ages.enumerated() {
                    let place = NSRect(x: (Double(column) * 20 + 2) * scale, y: size.height - (Double(row) * 22 + 20) * scale, width: 16 * scale, height: 18 * scale)
                    image([Look(state: state, age: age, progress: Double(column) / 6)]).draw(in: place)
                }
            }
            return true
        }
        guard let tiff = sheet.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { throw CopyError(message: "no picture") }
        try png.write(to: URL(fileURLWithPath: path))
    }
}

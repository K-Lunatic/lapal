import AppKit
import SwiftUI

enum InkTool: String, Hashable, CaseIterable {
    case type, pen, pencil, highlighter, shape, eraser, lasso

    var drawing: Bool { self == .pen || self == .pencil || self == .highlighter || self == .shape }

    /// Colours offered for the tool; the first is the default.
    var palette: [(name: String, hex: String)] {
        switch self {
        case .highlighter: [(String(localized: "Yellow"), "#FFE14D"), (String(localized: "Green"), "#8EF08A"), (String(localized: "Pink"), "#FF9ECF"), (String(localized: "Blue"), "#8CD3FF"), (String(localized: "Orange"), "#FFB86B")]
        default: [(String(localized: "Black"), "#111111"), (String(localized: "Blue"), "#1F5FD6"), (String(localized: "Red"), "#D93025"), (String(localized: "Green"), "#188038"), (String(localized: "Purple"), "#7B3FD1"), (String(localized: "Gray"), "#8A8A8A")]
        }
    }

    var widths: ClosedRange<Double> { self == .highlighter ? 8...40 : 1...8 }

    var defaultWidth: Double { self == .highlighter ? 16 : self == .pencil ? 2 : 2.5 }
}

/// Geometric paths are stored as ordinary ink points, so they remain editable, replayable and available to AI.
enum InkShape: String, CaseIterable, Hashable {
    case rectangle, ellipse, line, arrow

    var label: LocalizedStringKey {
        switch self {
        case .rectangle: "Rectangle"
        case .ellipse: "Ellipse"
        case .line: "Line"
        case .arrow: "Arrow"
        }
    }

    var symbol: String {
        switch self {
        case .rectangle: "rectangle"
        case .ellipse: "oval"
        case .line: "line.diagonal"
        case .arrow: "arrow.up.right"
        }
    }
}

/// The part of the page inside a lasso loop as a picture for text recognition: the PDF or image under it
/// (`pageHeight` tall, from the top) and the handwriting, with everything outside the loop left white.
/// shortcut: reads the page bitmap as shown (1400 px wide), so tiny print may blur; render the PDF itself if that bites.
func lassoPicture(_ loop: [InkPoint], ink: InkDocument, page: NSImage?, pageHeight: Double, asShown: Bool = false) -> CGImage? {
    let xs = loop.map(\.x), ys = loop.map(\.y)
    guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max(),
          maxX - minX > 4, maxY - minY > 4 else { return nil }
    // A white border: Vision misses lines that touch the picture's edge, as a tight loop's do.
    let scale = 3.0, margin = 16.0
    let width = Int((maxX - minX + 2 * margin) * scale), height = Int((maxY - minY + 2 * margin) * scale)
    guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { return nil }
    context.setFillColor(.white)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    // Page coordinates run downward from the top-left; flip, then put the loop's corner at the origin.
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: scale, y: -scale)
    context.translateBy(x: margin - minX, y: margin - minY)
    let loopPath = CGMutablePath()
    loopPath.addLines(between: loop.map { CGPoint(x: $0.x, y: $0.y) })
    loopPath.closeSubpath()
    context.addPath(loopPath)
    context.clip()
    if let picture = page?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
        context.saveGState()
        context.translateBy(x: 0, y: pageHeight) // images draw upright only in unflipped space
        context.scaleBy(x: 1, y: -1)
        context.draw(picture, in: CGRect(x: 0, y: 0, width: ink.width, height: pageHeight))
        context.restoreGState()
    }
    context.setLineCap(.round)
    context.setLineJoin(.round)
    // For reading text, highlighter is left out (it hides print); a picture of the area keeps it, as on screen.
    let strokes = ink.strokes.filter { $0.erasedAt == nil && !$0.points.isEmpty && (asShown || $0.style != "highlighter") }
    for stroke in strokes.filter({ $0.style == "highlighter" }) + strokes.filter({ $0.style != "highlighter" }) {
        let colour = rgb(stroke.color) ?? (red: 0, green: 0, blue: 0)
        let alpha = !asShown ? 1 : stroke.style == "highlighter" ? 0.35 : stroke.style == "pencil" ? 0.75 : 1
        context.setStrokeColor(CGColor(red: colour.red, green: colour.green, blue: colour.blue, alpha: alpha))
        context.setLineCap(stroke.style == "highlighter" ? .butt : .round)
        context.setLineWidth(stroke.width)
        context.addLines(between: stroke.points.map { CGPoint(x: $0.x, y: $0.y) })
        context.strokePath()
    }
    return context.makeImage()
}

/// What can be done with the area a lasso loop closes around; moving and deleting the writing inside happen on the page.
enum LassoAction { case readText, copyPicture, addPicture }

/// Whether `point` is inside the closed loop (even-odd rule).
func loopContains(_ loop: [InkPoint], _ point: InkPoint) -> Bool {
    var inside = false
    var previous = loop.last
    for current in loop {
        if let previous, (current.y > point.y) != (previous.y > point.y),
           point.x < (previous.x - current.x) * (point.y - current.y) / (previous.y - current.y) + current.x {
            inside.toggle()
        }
        previous = current
    }
    return inside
}

/// How a stroke is painted: highlighter see-through and wide, pencil a little lighter than pen.
func strokeShading(_ stroke: InkStroke) -> Color {
    let base = rgb(stroke.color).map { Color(red: $0.red, green: $0.green, blue: $0.blue) } ?? .black
    switch stroke.style {
    case "highlighter": return base.opacity(0.35)
    case "pencil": return base.opacity(0.75)
    default: return base
    }
}

/// Ink over one page, in page coordinates scaled to the page width. While a recording runs, every point keeps its
/// time in that recording; during replay only what existed at the playing moment is drawn, growing stroke by point.
struct InkLayer: View {
    @Binding var document: InkDocument
    let tool: InkTool
    let lineWidth: Double
    let color: String
    var shape: InkShape = .rectangle
    /// Read, copy or add as a picture the area inside a lasso loop (page coordinates).
    var onLasso: (LassoAction, [InkPoint]) -> Void = { _, _ in }
    var editingTextIndex: Int? = nil
    @EnvironmentObject private var recording: RecordingController
    /// The stroke being drawn; committed to `document` when the drag ends so the page is not rebuilt per point.
    @State private var current: InkStroke?
    @State private var shapeStart: InkPoint?
    @State private var history: [[InkStroke]] = []
    @State private var lasso: [InkPoint] = []
    /// The closed lasso loop and the strokes inside it, which can then be dragged elsewhere or deleted.
    @State private var picked: (loop: [InkPoint], strokes: [Int])?
    /// While picked strokes are dragged: where the drag began, and how far it has gone, in page coordinates.
    @State private var moveStart: InkPoint?
    @State private var moveBy = InkPoint(x: 0, y: 0)
    /// True during any drag; a drag the system cancels never reaches `onEnded`, so a move is finished from here too.
    @GestureState private var dragging = false

    var body: some View {
        GeometryReader { geometry in
            let scale = geometry.size.width / document.width
            let replay = recording.replaySession.map { _ in recording.replayMoment ?? .distantPast }
            Canvas { context, _ in
                // Highlighter first, so pen and pencil lines stay crisp on top of it.
                let moving = Set(picked?.strokes ?? [])
                let placed = document.strokes.indices.map { moving.contains($0) ? shifted(document.strokes[$0]) : document.strokes[$0] }
                let all = placed + (current.map { [$0] } ?? [])
                let ordered = all.filter({ $0.style == "highlighter" }) + all.filter({ $0.style != "highlighter" })
                func draw(_ stroke: InkStroke, _ points: [InkPoint], faint: Bool) {
                    guard let first = points.first else { return }
                    var path = Path()
                    path.move(to: CGPoint(x: first.x * scale, y: first.y * scale))
                    for point in points.dropFirst() { path.addLine(to: CGPoint(x: point.x * scale, y: point.y * scale)) }
                    if points.count == 1 { path.addLine(to: CGPoint(x: first.x * scale + 0.1, y: first.y * scale)) }
                    let highlighter = stroke.style == "highlighter"
                    context.stroke(path, with: .color(strokeShading(stroke).opacity(faint ? 0.22 : 1)),
                                   style: StrokeStyle(lineWidth: stroke.width * scale, lineCap: highlighter ? .butt : .round, lineJoin: .round))
                }
                if let replay {
                    // Writing still to come shows faintly underneath and is traced over as the replay reaches it;
                    // strokes erased by now don't.
                    for stroke in ordered where (stroke.erasedAt.map({ $0 > replay }) ?? true)
                        && replayPoints(stroke, at: replay).count < stroke.points.count {
                        draw(stroke, stroke.points, faint: true)
                    }
                }
                for stroke in ordered {
                    draw(stroke, replay.map { replayPoints(stroke, at: $0) } ?? (stroke.erasedAt == nil ? stroke.points : []), faint: false)
                }
                if lasso.count > 1 {
                    var loop = Path()
                    loop.addLines(lasso.map { CGPoint(x: $0.x * scale, y: $0.y * scale) })
                    context.stroke(loop, with: .color(.accentColor), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                }
                if let picked {
                    var loop = Path()
                    loop.addLines(picked.loop.map { CGPoint(x: ($0.x + moveBy.x) * scale, y: ($0.y + moveBy.y) * scale) })
                    loop.closeSubpath()
                    context.fill(loop, with: .color(.accentColor.opacity(0.06)))
                    context.stroke(loop, with: .color(.accentColor), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                }
                // Typed text anchored on PDF and image pages, replayed at its recorded character times.
                for (index, event) in document.textEvents.enumerated() where index != editingTextIndex {
                    let text = replay.flatMap { moment in
                        event.charTimes.count == event.text.count
                            ? String(zip(event.text, event.charTimes).filter { $0.1 <= moment.timeIntervalSince1970 }.map(\.0))
                            : nil
                    } ?? event.text
                    context.draw(Text(text).font(.system(size: 24 * scale)).foregroundColor(.black),
                                 at: CGPoint(x: event.x * scale, y: event.y * scale), anchor: .topLeading)
                }
            }
            // In Type mode only faint (still to come) writing takes clicks, which play from there; everywhere else
            // clicks reach the text underneath. Drawing during replay is allowed: strokes join the recording then.
            .contentShape(tool == .type ? upcomingArea(replay, scale: scale) : Path(CGRect(origin: .zero, size: geometry.size)))
            .gesture(drag(scale: scale))
            .allowsHitTesting(tool != .type || replay != nil)
            .overlay(alignment: .topLeading) {
                if let picked, moveStart == nil { lassoBar(picked, scale: scale) }
            }
            .onChange(of: tool) { picked = nil }
            .onChange(of: dragging) { if !dragging { finishMove() } }
            .overlay(alignment: .bottomTrailing) {
                if tool != .type, !history.isEmpty {
                    Button("Undo", systemImage: "arrow.uturn.backward") { undo() }
                        .labelStyle(.iconOnly)
                        .padding(8)
                }
            }
        }
    }

    /// Strokes not yet fully drawn at `moment` (and not erased by then).
    private func upcoming(_ moment: Date?) -> [InkStroke] {
        guard let moment else { return [] }
        return document.strokes.filter { stroke in
            (stroke.erasedAt.map { $0 > moment } ?? true) && replayPoints(stroke, at: moment).count < stroke.points.count
        }
    }

    /// Where faint strokes can be clicked: around each one's bounds.
    private func upcomingArea(_ moment: Date?, scale: CGFloat) -> Path {
        var area = Path()
        for stroke in upcoming(moment) {
            let xs = stroke.points.map(\.x), ys = stroke.points.map(\.y)
            guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() else { continue }
            area.addRect(CGRect(x: minX * scale, y: minY * scale, width: (maxX - minX) * scale, height: (maxY - minY) * scale).insetBy(dx: -8, dy: -8))
        }
        return area
    }

    /// Plays from when the faint stroke nearest to a click was written.
    private func jumpToStroke(near location: CGPoint, scale: CGFloat) {
        let point = InkPoint(x: location.x / scale, y: location.y / scale)
        let nearest = upcoming(recording.replayMoment).map { stroke in (stroke, stroke.points.map { distance($0, point) }.min() ?? .infinity) }
            .min { $0.1 < $1.1 }
        guard let (stroke, gap) = nearest, gap * scale < 24,
              let start = stroke.pointTimes.first ?? stroke.createdAt?.timeIntervalSince1970 else { return }
        recording.jump(toClock: start, noteID: nil)
    }

    private func drag(scale: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($dragging) { _, state, _ in state = true }
            .onChanged { value in
                let point = InkPoint(x: value.location.x / scale, y: value.location.y / scale)
                // Clock time from the recorder or player while one runs, so every recording can replay this stroke.
                let time = recording.timelineNow()
                switch tool {
                case .pen, .pencil, .highlighter:
                    if current == nil {
                        current = InkStroke(points: [], width: lineWidth, color: color, createdAt: time,
                                            style: tool == .pen ? nil : tool.rawValue)
                    }
                    current?.points.append(point)
                    current?.pointTimes.append(time.timeIntervalSince1970)
                case .shape:
                    if shapeStart == nil { shapeStart = point }
                    guard let start = shapeStart else { return }
                    let points = shapePoints(shape, from: start, to: point)
                    current = InkStroke(points: points, width: lineWidth, color: color,
                                        pointTimes: Array(repeating: time.timeIntervalSince1970, count: points.count),
                                        createdAt: time, style: nil)
                case .eraser:
                    if current == nil { current = InkStroke(points: [], width: 0, color: "") ; checkpoint() }
                    // Marked, not deleted: replays of earlier recordings still show the stroke, this one shows it erased.
                    for index in document.strokes.indices where document.strokes[index].erasedAt == nil
                        && document.strokes[index].points.contains(where: { distance($0, point) < max(lineWidth, 2) * 5 }) {
                        document.strokes[index].erasedAt = time
                    }
                case .lasso:
                    let start = InkPoint(x: value.startLocation.x / scale, y: value.startLocation.y / scale)
                    if lasso.isEmpty, let picked, !picked.strokes.isEmpty, moveStart != nil || loopContains(picked.loop, start) {
                        // Dragging inside the loop moves the writing in it, as in GoodNotes.
                        moveStart = start
                        moveBy = InkPoint(x: point.x - start.x, y: point.y - start.y)
                    } else {
                        picked = nil
                        lasso.append(point)
                    }
                case .type:
                    break
                }
            }
            .onEnded { value in
                if tool == .type {
                    jumpToStroke(near: value.location, scale: scale)
                    return
                }
                if tool == .lasso {
                    if moveStart != nil {
                        finishMove()
                        return
                    }
                    let loop = lasso
                    lasso = []
                    guard loop.count > 2 else { return }
                    // A stroke is picked when most of it lies inside the loop.
                    let inside = document.strokes.indices.filter { index in
                        let stroke = document.strokes[index]
                        guard stroke.erasedAt == nil, !stroke.points.isEmpty else { return false }
                        return stroke.points.filter { loopContains(loop, $0) }.count * 2 > stroke.points.count
                    }
                    picked = (loop, inside)
                    return
                }
                defer { current = nil; shapeStart = nil }
                guard tool.drawing, let stroke = current, !stroke.points.isEmpty else { return }
                checkpoint()
                document.strokes.append(stroke)
                // Writing near the bottom makes the page longer.
                if let lowest = stroke.points.map(\.y).max(), lowest > document.height - 80 {
                    document.height = lowest + 400
                }
            }
    }

    /// Puts the dragged writing down where it was let go.
    private func finishMove() {
        guard moveStart != nil, let chosen = picked else { return }
        if moveBy.x != 0 || moveBy.y != 0 {
            checkpoint()
            for index in chosen.strokes where document.strokes.indices.contains(index) {
                document.strokes[index] = shifted(document.strokes[index])
            }
            picked = (chosen.loop.map { InkPoint(x: $0.x + moveBy.x, y: $0.y + moveBy.y) }, chosen.strokes)
        }
        (moveStart, moveBy) = (nil, InkPoint(x: 0, y: 0))
    }

    private func shifted(_ stroke: InkStroke) -> InkStroke {
        guard moveBy.x != 0 || moveBy.y != 0 else { return stroke }
        var moved = stroke
        moved.points = stroke.points.map { InkPoint(x: $0.x + moveBy.x, y: $0.y + moveBy.y) }
        return moved
    }

    /// What to do with the lasso's area: read its text, copy or add it as a picture, or delete the writing in it.
    private func lassoBar(_ chosen: (loop: [InkPoint], strokes: [Int]), scale: CGFloat) -> some View {
        let top = (chosen.loop.map(\.y).min() ?? 0) * scale, left = (chosen.loop.map(\.x).min() ?? 0) * scale
        return HStack(spacing: 2) {
            barButton("text.viewfinder", "Read Text") { onLasso(.readText, chosen.loop); picked = nil }
            barButton("doc.on.doc", "Copy as Picture") { onLasso(.copyPicture, chosen.loop); picked = nil }
            barButton("photo.badge.plus", "Add as Picture Below") { onLasso(.addPicture, chosen.loop); picked = nil }
            if !chosen.strokes.isEmpty {
                Divider().frame(height: 16)
                Image(systemName: "arrow.up.and.down.and.arrow.left.and.right").foregroundStyle(.secondary)
                    .frame(width: 26).help("Drag inside the loop to move the writing")
                barButton("trash", "Delete Writing") {
                    checkpoint()
                    let now = recording.timelineNow()
                    for index in chosen.strokes where document.strokes.indices.contains(index) { document.strokes[index].erasedAt = now }
                    picked = nil
                }
            }
            Divider().frame(height: 16)
            barButton("xmark", "Done") { picked = nil }
        }
        .padding(4)
        .background(.regularMaterial, in: Capsule())
        .shadow(color: .black.opacity(0.15), radius: 4, y: 1)
        .environment(\.colorScheme, .light)
        .offset(x: max(0, left), y: max(0, top - 40))
    }

    private func barButton(_ symbol: String, _ name: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 26, height: 22).contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .help(name)
            .accessibilityLabel(Text(name))
    }

    private func checkpoint() {
        history.append(document.strokes)
        if history.count > 50 { history.removeFirst() }
    }

    private func undo() {
        guard let previous = history.popLast() else { return }
        document.strokes = previous
    }

    private func distance(_ lhs: InkPoint, _ rhs: InkPoint) -> Double {
        ((lhs.x - rhs.x) * (lhs.x - rhs.x) + (lhs.y - rhs.y) * (lhs.y - rhs.y)).squareRoot()
    }

    private func shapePoints(_ kind: InkShape, from start: InkPoint, to end: InkPoint) -> [InkPoint] {
        let left = min(start.x, end.x), right = max(start.x, end.x)
        let top = min(start.y, end.y), bottom = max(start.y, end.y)
        switch kind {
        case .line: return [start, end]
        case .arrow:
            let angle = atan2(end.y - start.y, end.x - start.x)
            let size = max(10, min(28, distance(start, end) * 0.18))
            let a = InkPoint(x: end.x - cos(angle - .pi / 6) * size, y: end.y - sin(angle - .pi / 6) * size)
            let b = InkPoint(x: end.x - cos(angle + .pi / 6) * size, y: end.y - sin(angle + .pi / 6) * size)
            return [start, end, a, end, b]
        case .rectangle:
            return [InkPoint(x: left, y: top), InkPoint(x: right, y: top), InkPoint(x: right, y: bottom),
                    InkPoint(x: left, y: bottom), InkPoint(x: left, y: top)]
        case .ellipse:
            let center = InkPoint(x: (left + right) / 2, y: (top + bottom) / 2)
            let rx = max(0.5, (right - left) / 2), ry = max(0.5, (bottom - top) / 2)
            return (0...40).map { step in
                let angle = Double(step) / 40 * 2 * .pi
                return InkPoint(x: center.x + cos(angle) * rx, y: center.y + sin(angle) * ry)
            }
        }
    }
}

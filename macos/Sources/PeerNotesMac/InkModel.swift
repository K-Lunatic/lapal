import Foundation

struct InkPoint: Codable, Hashable { let x: Double; let y: Double }

/// One pen stroke in page coordinates. `pointTimes` are the clock times (seconds since 1970) each point was drawn,
/// so any recording running then replays the line growing in the direction and at the speed it was written.
/// Erasing marks `erasedAt` instead of deleting, so earlier replays still show the stroke and later ones show it go.
struct InkStroke: Codable, Hashable {
    var points: [InkPoint]
    var pointTimes: [Double]
    var width: Double
    var color: String
    /// Only on strokes saved when times were seconds into one recording; cleared by `InkDocument.movedOntoClock`.
    var session: UUID?
    var createdAt: Date?
    var erasedAt: Date?
    /// `pen` (nil), `pencil` or `highlighter`.
    var style: String?

    init(points: [InkPoint], width: Double, color: String, pointTimes: [Double] = [], session: UUID? = nil,
         createdAt: Date? = nil, erasedAt: Date? = nil, style: String? = nil) {
        self.points = points; self.pointTimes = pointTimes; self.width = width; self.color = color
        self.session = session; self.createdAt = createdAt; self.erasedAt = erasedAt; self.style = style
    }

    private enum CodingKeys: String, CodingKey { case points, pointTimes, timeBase, width, color, session, createdAt, erasedAt, style }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        points = try values.decode([InkPoint].self, forKey: .points)
        pointTimes = try values.decodeIfPresent([Double].self, forKey: .pointTimes) ?? []
        if let base = try values.decodeIfPresent(Double.self, forKey: .timeBase) { pointTimes = pointTimes.map { $0 + base } }
        width = try values.decode(Double.self, forKey: .width)
        color = try values.decode(String.self, forKey: .color)
        session = try values.decodeIfPresent(UUID.self, forKey: .session)
        createdAt = try values.decodeIfPresent(Date.self, forKey: .createdAt)
        erasedAt = try values.decodeIfPresent(Date.self, forKey: .erasedAt)
        style = try values.decodeIfPresent(String.self, forKey: .style)
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(points, forKey: .points)
        // Hundredths of a second after the first point keep long strokes small.
        if let base = pointTimes.first {
            try values.encode(base, forKey: .timeBase)
            try values.encode(pointTimes.map { (($0 - base) * 100).rounded() / 100 }, forKey: .pointTimes)
        }
        try values.encode(width, forKey: .width)
        try values.encode(color, forKey: .color)
        try values.encodeIfPresent(session, forKey: .session)
        try values.encodeIfPresent(createdAt, forKey: .createdAt)
        try values.encodeIfPresent(erasedAt, forKey: .erasedAt)
        try values.encodeIfPresent(style, forKey: .style)
    }
}

struct InkTextEvent: Codable, Hashable {
    let text: String
    let x: Double
    let y: Double
    let charTimes: [Double]
}

/// Ink for one page. Stored as the page itself for blank pages, or as an `ink` block over PDF and image pages.
struct InkDocument: Codable, Hashable {
    let version: Int
    let kind: String
    let width: Double
    var height: Double
    var strokes: [InkStroke]
    var textEvents: [InkTextEvent]

    private enum CodingKeys: String, CodingKey { case version, kind, width, height, strokes, textEvents }
    init(version: Int = 1, kind: String = "ink", width: Double, height: Double, strokes: [InkStroke] = [], textEvents: [InkTextEvent] = []) {
        self.version = version; self.kind = kind; self.width = width; self.height = height; self.strokes = strokes; self.textEvents = textEvents
    }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decode(Int.self, forKey: .version)
        kind = try values.decode(String.self, forKey: .kind)
        width = try values.decode(Double.self, forKey: .width)
        height = try values.decode(Double.self, forKey: .height)
        strokes = try values.decode([InkStroke].self, forKey: .strokes)
        textEvents = try values.decodeIfPresent([InkTextEvent].self, forKey: .textEvents) ?? []
    }
}

extension InkDocument {
    /// Moves strokes saved with times as seconds into one recording onto the clock, using when it began.
    func movedOntoClock(sessionStart: (UUID) -> Date?) -> InkDocument {
        var document = self
        for index in document.strokes.indices {
            guard let session = document.strokes[index].session else { continue }
            let begin = sessionStart(session)
            document.strokes[index].pointTimes = begin.map { start in
                document.strokes[index].pointTimes.map { start.timeIntervalSince1970 + $0 }
            } ?? []
            if document.strokes[index].createdAt == nil { document.strokes[index].createdAt = begin }
            document.strokes[index].session = nil
        }
        return document
    }
}

/// The part of a stroke on the page at `moment` of a replay: points drawn by then, nothing once erased.
func replayPoints(_ stroke: InkStroke, at moment: Date) -> [InkPoint] {
    if let erasedAt = stroke.erasedAt, erasedAt <= moment { return [] }
    if !stroke.pointTimes.isEmpty, stroke.pointTimes.count == stroke.points.count {
        let seconds = moment.timeIntervalSince1970
        return zip(stroke.points, stroke.pointTimes).prefix { $0.1 <= seconds }.map(\.0)
    }
    if let createdAt = stroke.createdAt, createdAt > moment { return [] }
    return stroke.points
}

extension InkDocument {
    /// Drops erased strokes for good (replays no longer show them); returns how many went.
    mutating func purgeErased() -> Int {
        let before = strokes.count
        strokes.removeAll { $0.erasedAt != nil }
        return before - strokes.count
    }
}

/// Red, green, blue from "#RRGGBB" (0…1), or nil if it isn't one.
func rgb(_ hex: String) -> (red: Double, green: Double, blue: Double)? {
    guard hex.hasPrefix("#"), hex.count == 7, let value = UInt32(hex.dropFirst(), radix: 16) else { return nil }
    return (Double(value >> 16 & 0xFF) / 255, Double(value >> 8 & 0xFF) / 255, Double(value & 0xFF) / 255)
}

/// The on-curve points of an SVG path made of M, L and C commands (as Notability strokes are): each move/line point
/// and each curve's end point. Curves in handwriting are short, so their end points trace the line closely.
func svgPathPoints(_ path: String) -> [InkPoint] {
    var points: [InkPoint] = []
    var command: Character = "M"
    var numbers: [Double] = []
    func flush() {
        let pairs = stride(from: 0, to: numbers.count - 1, by: 2).map { InkPoint(x: numbers[$0], y: numbers[$0 + 1]) }
        points += command == "C" ? stride(from: 2, to: pairs.count, by: 3).map { pairs[$0] } : pairs
        numbers = []
    }
    var token = ""
    for character in path + " " {
        if character.isLetter, character != "e", character != "E" {
            if let value = Double(token) { numbers.append(value) }
            token = ""
            flush()
            command = character
        } else if character == "," || character.isWhitespace || (character == "-" && !token.isEmpty && token.last != "e" && token.last != "E") {
            if let value = Double(token) { numbers.append(value) }
            token = character == "-" ? "-" : ""
        } else {
            token.append(character)
        }
    }
    flush()
    return points
}

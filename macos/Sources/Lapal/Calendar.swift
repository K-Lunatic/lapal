import SwiftUI

/// One cell of a month grid, after Logistics' `computeCalendarWeeks` (packages/engine/src/schedule/calendarCore.ts).
struct CalendarDay: Hashable {
    let date: Date
    let day: Int
    let inMonth: Bool
}

/// The weeks of `month` (1–12) of `year`, Sunday first, padded with the days around it, as Logistics lays them out.
func calendarWeeks(year: Int, month: Int, calendar: Calendar = .current) -> [[CalendarDay]] {
    guard let first = calendar.date(from: DateComponents(year: year, month: month, day: 1)),
          let days = calendar.range(of: .day, in: .month, for: first)?.count else { return [] }
    let lead = calendar.component(.weekday, from: first) - 1 // Sunday = 1
    let cells = lead + days
    let count = Int((Double(cells) / 7).rounded(.up)) * 7
    let grid = (0..<count).compactMap { index -> CalendarDay? in
        guard let date = calendar.date(byAdding: .day, value: index - lead, to: first) else { return nil }
        return CalendarDay(date: date, day: calendar.component(.day, from: date), inMonth: index >= lead && index < cells)
    }
    return stride(from: 0, to: grid.count, by: 7).map { Array(grid[$0..<min($0 + 7, grid.count)]) }
}

/// What `calendar-list` returns: Turtleneck's assignments and the events the user or an AI added.
struct CalendarListing: Decodable {
    struct Assignment: Decodable {
        let id: String
        let course: String
        let title: String
        let dueAt: String?
        let status: String?
        let handled: Bool?
        let handledReason: String?
    }

    struct Event: Decodable {
        let id: String
        let title: String
        let date: String
        /// Last day of an event spanning several days.
        let endDate: String?
        let time: String?
        let detail: String?
        let source: String?
    }

    let assignments: [Assignment]
    let events: [Event]
    let turtleneckProblem: String?
}

/// Anything on the calendar, assignment or event, in one shape.
struct CalendarItem: Identifiable {
    enum State { case submitted, handled, overdue, soon, open, unknown, event, aiEvent, found }

    let id: String
    let title: String
    let subtitle: String
    let date: Date?
    let allDay: Bool
    let state: State
    let isAssignment: Bool
    let note: String
    /// Start of the last day, for an event spanning several days.
    var endDate: Date?

    /// The days it covers: its own day, or every day from its first to its last.
    func covers(_ day: Date) -> Bool {
        guard let date else { return false }
        let calendar = Calendar.current
        guard let endDate else { return calendar.isDate(date, inSameDayAs: day) }
        return calendar.startOfDay(for: date) <= day && day <= endDate
    }

    var spansDays: Bool { endDate != nil }

    init(_ a: CalendarListing.Assignment, now: Date = Date()) {
        id = a.id
        title = a.title.replacingOccurrences(of: "(과제) ", with: "")
        subtitle = a.course.replacingOccurrences(of: #"\s*\(\d+\)$"#, with: "", options: .regularExpression)
        date = a.dueAt.flatMap { CalendarItem.dueParser.date(from: $0) }
        allDay = false
        isAssignment = true
        note = a.handledReason ?? ""
        // UNKNOWN stays unknown: Turtleneck could not tell, which is not the same as not submitted.
        state = switch a.status {
        case "SUBMITTED", "LATE": .submitted
        case _ where a.handled == true: .handled
        case "NOT_SUBMITTED":
            date.map { $0 < now ? .overdue : $0.timeIntervalSince(now) < 3 * 86_400 ? .soon : .open } ?? .open
        default: .unknown
        }
    }

    init(_ e: CalendarListing.Event) {
        id = e.id
        title = e.title
        subtitle = e.source == "auto" ? String(localized: "Found in a notice or lecture") : e.source == "ai" ? String(localized: "Added by AI") : String(localized: "My event")
        let time = e.time ?? ""
        date = CalendarItem.eventParser.date(from: "\(e.date) \(time.isEmpty ? "00:00" : time)")
        allDay = time.isEmpty
        state = e.source == "auto" ? .found : e.source == "ai" ? .aiEvent : .event
        isAssignment = false
        note = e.detail ?? ""
        endDate = e.endDate.flatMap { CalendarItem.eventParser.date(from: "\($0) 00:00") }
    }

    /// Still needs the user: an assignment not submitted nor handled, or an event still ahead.
    var needsAttention: Bool {
        switch state {
        case .overdue, .soon, .open, .unknown: true
        case .event, .aiEvent, .found: (date ?? .distantPast) >= Calendar.current.startOfDay(for: Date())
        case .submitted, .handled: false
        }
    }

    /// "D-3", "D-day", "D+12" by calendar days, as Korean school calendars write it.
    var dDay: String? {
        guard let date else { return nil }
        let calendar = Calendar.current
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: Date()), to: calendar.startOfDay(for: date)).day ?? 0
        return days == 0 ? "D-day" : days > 0 ? "D-\(days)" : "D+\(-days)"
    }

    static let dueParser: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ssXXXXX"
        return formatter
    }()

    static let eventParser: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()
}

extension CalendarItem.State {
    var color: Color {
        switch self {
        case .submitted: .green
        case .handled: .teal
        case .overdue: .red
        case .soon: .orange
        case .open: .ink
        case .unknown: .gray
        case .event: .indigo
        case .aiEvent: .purple
        case .found: .brass
        }
    }

    var label: String {
        switch self {
        case .submitted: String(localized: "Submitted")
        case .handled: String(localized: "Handled")
        case .overdue: String(localized: "Past due")
        case .soon: String(localized: "Due soon")
        case .open: String(localized: "Not submitted")
        case .unknown: String(localized: "Unknown")
        case .event: String(localized: "My event")
        case .aiEvent: String(localized: "Added by AI")
        case .found: String(localized: "Found for you")
        }
    }

    var done: Bool { self == .submitted || self == .handled }
}

/// The calendar, in the look of Logistics' schedule: a month grid with coloured chips, and beside it what still needs
/// doing and the chosen day. Turtleneck's assignments come in by themselves; the user adds events here, an AI with
/// add_calendar_event (from a notice, say). An assignment TLS shows wrongly can be marked handled.
struct AssignmentCalendar: View {
    @State private var items: [CalendarItem] = []
    @State private var month = Calendar.current.dateComponents([.year, .month], from: Date())
    @State private var chosen = Calendar.current.startOfDay(for: Date())
    @State private var checking = false
    @State private var loaded = false
    @State private var report: String?
    @State private var problem: String?
    @State private var adding = false
    @State private var marking: CalendarItem?
    /// Dragging across days: each cell's frame in the grid, the days dragged over, and the last day for the new event.
    @State private var cellFrames: [Date: CGRect] = [:]
    @State private var dragged: ClosedRange<Date>?
    @State private var addingUntil: Date?

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                header
                grid
                legend
            }
            .padding(16)
            .frame(minWidth: 0)
            Divider()
            sidePanel.frame(width: 250)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .task { await load() }
        .sheet(isPresented: $adding) {
            AddEventSheet(date: chosen, until: addingUntil) { title, date, time, detail in
                await run(["calendar-add", title, date, time, detail])
            }
        }
        .sheet(item: $marking) { item in
            HandledSheet(item: item) { reason in
                await run(["calendar-mark", item.id, "handled", reason])
            }
        }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("CALENDAR").font(.caption2.weight(.black)).tracking(1.5).foregroundStyle(.secondary)
                Text(monthTitle).font(.title.weight(.black)).lineLimit(1).fixedSize()
            }
            Spacer()
            Button { shift(-1) } label: { Image(systemName: "chevron.left") }
            Button("Today") {
                month = Calendar.current.dateComponents([.year, .month], from: Date())
                chosen = Calendar.current.startOfDay(for: Date())
            }
            .fixedSize()
            Button { shift(1) } label: { Image(systemName: "chevron.right") }
            Button { addingUntil = nil; adding = true } label: { Image(systemName: "plus") }.help("Add Event (or drag across days)")
            Button {
                Task { await check() }
            } label: {
                if checking { ProgressView().controlSize(.small) } else { Image(systemName: "arrow.clockwise") }
            }
            .buttonStyle(.borderedProminent)
            .disabled(checking)
            .help("Ask TLS for current submission status through Turtleneck (up to two minutes)")
        }
    }

    private var grid: some View {
        let weeks = calendarWeeks(year: month.year ?? 2026, month: month.month ?? 1)
        return VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(Array(Calendar.current.veryShortWeekdaySymbols.enumerated()), id: \.offset) { index, name in
                    Text(name).font(.caption.weight(.bold))
                        .foregroundStyle(index == 0 ? Color.red : index == 6 ? Color.blue : Color.secondary)
                        .frame(maxWidth: .infinity)
                }
            }
            .padding(.vertical, 6)
            ForEach(weeks, id: \.self) { week in
                HStack(spacing: 0) {
                    ForEach(week, id: \.self) { day in cell(day) }
                }
            }
        }
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 16))
        .coordinateSpace(.named("calendarGrid"))
        .simultaneousGesture(
            DragGesture(minimumDistance: 6, coordinateSpace: .named("calendarGrid"))
                .onChanged { drag in
                    guard let a = day(at: drag.startLocation), let b = day(at: drag.location) else { return }
                    dragged = min(a, b)...max(a, b)
                }
                .onEnded { _ in
                    guard let range = dragged else { return }
                    dragged = nil
                    chosen = range.lowerBound
                    addingUntil = range.upperBound
                    adding = true
                }
        )
    }

    private func day(at point: CGPoint) -> Date? {
        cellFrames.first { $0.value.contains(point) }?.key
    }

    private func cell(_ day: CalendarDay) -> some View {
        let due = on(day.date)
        let isChosen = Calendar.current.isDate(day.date, inSameDayAs: chosen)
        let today = Calendar.current.isDateInToday(day.date)
        return VStack(alignment: .leading, spacing: 3) {
            Text("\(day.day)")
                .font(.caption.weight(today ? .black : .semibold))
                .foregroundStyle(today ? Color.white : day.inMonth ? Color.primary : Color.secondary.opacity(0.5))
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(today ? Color.ink : .clear, in: Capsule())
            ForEach(due.prefix(3)) { item in
                if item.spansDays { span(item, on: day.date) } else { chip(item) }
            }
            if due.count > 3 { Text("+\(due.count - 3)").font(.system(size: 10, weight: .bold)).foregroundStyle(.secondary) }
            Spacer(minLength: 0)
        }
        .padding(5)
        .frame(maxWidth: .infinity, minHeight: 84, alignment: .topLeading)
        .background(dragged?.contains(Calendar.current.startOfDay(for: day.date)) == true ? Color.ink.opacity(0.25)
                    : isChosen ? Color.ink.opacity(0.1) : .clear)
        .overlay(Rectangle().stroke(Color.primary.opacity(0.06), lineWidth: 0.5))
        .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named("calendarGrid")) }) {
            cellFrames[Calendar.current.startOfDay(for: day.date)] = $0
        }
        .contentShape(Rectangle())
        .onTapGesture { chosen = Calendar.current.startOfDay(for: day.date) }
    }

    /// One day of an event spanning several: drawn edge to edge so the days read as one bar, named on its first day
    /// and again at the start of each week.
    private func span(_ item: CalendarItem, on day: Date) -> some View {
        let calendar = Calendar.current
        let first = item.date.map { calendar.isDate($0, inSameDayAs: day) } ?? true
        let last = item.endDate.map { calendar.isDate($0, inSameDayAs: day) } ?? true
        let weekStart = calendar.component(.weekday, from: day) == calendar.firstWeekday
        let color = item.state.color
        return Text(first || weekStart ? item.title : " ")
            .font(.system(size: 10, weight: .bold)).lineLimit(1)
            .padding(.leading, first ? 6 : 4).padding(.vertical, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(color.opacity(0.22))
            .overlay(alignment: .leading) { if first { Rectangle().fill(color).frame(width: 2) } }
            .clipShape(UnevenRoundedRectangle(topLeadingRadius: first ? 5 : 0, bottomLeadingRadius: first ? 5 : 0,
                                              bottomTrailingRadius: last ? 5 : 0, topTrailingRadius: last ? 5 : 0))
            .foregroundStyle(color)
            // Reach over the cell's padding into the next day, so the bar is unbroken.
            .padding(.leading, first ? 0 : -5).padding(.trailing, last ? 0 : -5)
            .help(item.title)
    }

    private func chip(_ item: CalendarItem) -> some View {
        let color = item.state.color
        return VStack(alignment: .leading, spacing: 0) {
            Text(item.isAssignment ? item.subtitle : (item.allDay ? String(localized: "All day") : item.date?.formatted(date: .omitted, time: .shortened) ?? ""))
                .font(.system(size: 9, weight: .semibold)).lineLimit(1).opacity(0.8)
            Text(item.title).font(.system(size: 10, weight: .bold)).lineLimit(1).strikethrough(item.state.done)
        }
        .padding(.leading, 6).padding(.trailing, 4).padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(item.state.done ? 0.08 : 0.2))
        .overlay(alignment: .leading) { Rectangle().fill(color).frame(width: 2) }
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .foregroundStyle(item.state.done ? color.opacity(0.6) : color)
    }

    private var legend: some View {
        ScrollView(.horizontal, showsIndicators: false) { legendRow }
    }

    private var legendRow: some View {
        HStack(spacing: 10) {
            ForEach([CalendarItem.State.overdue, .soon, .open, .unknown, .submitted, .handled, .event, .aiEvent, .found], id: \.self) { state in
                HStack(spacing: 4) {
                    Circle().fill(state.color).frame(width: 8, height: 8)
                    Text(state.label).font(.caption2).foregroundStyle(.secondary).fixedSize()
                }
            }
        }
    }

    private var sidePanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text("TO DO LIST").font(.caption2.weight(.black)).tracking(1.5).foregroundStyle(.secondary)
                DailyReportToggle()
                if !loaded {
                    HStack { ProgressView().controlSize(.small); Text("Loading the calendar…").font(.caption) }
                        .foregroundStyle(.secondary)
                } else if todo.isEmpty {
                    Label("Nothing left to do.", systemImage: "checkmark.circle.fill")
                        .font(.callout.weight(.semibold)).foregroundStyle(.green)
                }
                ForEach(todo) { item in card(item, showDate: true) }
                if let problem {
                    Text(problem).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                }
                Divider().padding(.vertical, 4)
                Text(chosen.formatted(date: .complete, time: .omitted)).font(.headline.weight(.black))
                let items = on(chosen)
                if items.isEmpty {
                    Text("Nothing on this day.").font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity).padding(.vertical, 8)
                }
                ForEach(items) { item in card(item, showDate: false) }
                if let report, !report.isEmpty {
                    Divider()
                    Text("Latest check").font(.caption2.weight(.black)).foregroundStyle(.secondary)
                    Text(report).font(.caption).textSelection(.enabled)
                }
            }
            .padding(16)
        }
    }

    private func card(_ item: CalendarItem, showDate: Bool) -> some View {
        let state = item.state
        return HStack(alignment: .top, spacing: 10) {
            if let dDay = item.dDay, showDate {
                Text(dDay).font(.caption.weight(.black).monospacedDigit())
                    .foregroundStyle(.white)
                    .frame(minWidth: 46).padding(.vertical, 4)
                    .background(state.color, in: RoundedRectangle(cornerRadius: 6))
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title).font(.callout.weight(.bold)).lineLimit(2).strikethrough(state.done)
                Text(item.subtitle).font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    Text(state.label).font(.caption2.weight(.black)).foregroundStyle(state.color)
                    if let date = item.date {
                        Text(item.allDay ? date.formatted(.dateTime.month().day().weekday())
                             : showDate ? date.formatted(.dateTime.month().day().weekday().hour().minute())
                             : date.formatted(date: .omitted, time: .shortened))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
                if !item.note.isEmpty { Text(item.note).font(.caption2).foregroundStyle(.secondary).lineLimit(3) }
            }
            Spacer(minLength: 0)
            Menu {
                if item.isAssignment {
                    if state == .handled {
                        Button("Clear Handled Mark") { Task { await run(["calendar-mark", item.id, "clear"]) } }
                    } else if state != .submitted {
                        Button("Mark as Handled…") { marking = item }
                    }
                } else {
                    Button("Delete Event", role: .destructive) { Task { await run(["calendar-remove", item.id]) } }
                }
            } label: { Image(systemName: "ellipsis") }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .foregroundStyle(.secondary)
                .opacity(state == .submitted ? 0 : 1)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(state.color.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        .contentShape(Rectangle())
        .onTapGesture {
            guard let date = item.date else { return }
            chosen = Calendar.current.startOfDay(for: date)
            month = Calendar.current.dateComponents([.year, .month], from: date)
        }
    }

    /// What still needs the user: upcoming first (soonest first), then past due (latest first).
    private var todo: [CalendarItem] {
        let now = Date()
        let open = items.filter(\.needsAttention)
        let upcoming = open.filter { ($0.date ?? .distantFuture) >= Calendar.current.startOfDay(for: now) }
            .sorted { ($0.date ?? .distantFuture) < ($1.date ?? .distantFuture) }
        let past = open.filter { ($0.date ?? .distantFuture) < Calendar.current.startOfDay(for: now) }
            .sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
        return upcoming + past
    }

    private var monthTitle: String {
        (Calendar.current.date(from: month) ?? Date()).formatted(.dateTime.year().month(.wide))
    }

    private func shift(_ by: Int) {
        let date = Calendar.current.date(from: month) ?? Date()
        if let next = Calendar.current.date(byAdding: .month, value: by, to: date) {
            month = Calendar.current.dateComponents([.year, .month], from: next)
        }
    }

    private func on(_ day: Date) -> [CalendarItem] {
        let start = Calendar.current.startOfDay(for: day)
        // Periods first and longest first, so a bar keeps its row from day to day.
        return items.filter { $0.covers(start) }
            .sorted { a, b in
                if a.spansDays != b.spansDays { return a.spansDays }
                return (a.date ?? .distantPast) < (b.date ?? .distantPast)
            }
    }

    private func load() async {
        // Deadlines in TLS notices and lecture transcripts, added once each (see core/src/mcp/calendar.rs `scan`).
        _ = try? await core(["calendar-scan"])
        do {
            let listing = try JSONDecoder().decode(CalendarListing.self, from: Data(await core(["calendar-list"]).utf8))
            items = listing.assignments.map { CalendarItem($0) } + listing.events.map { CalendarItem($0) }
            problem = listing.turtleneckProblem.map { String(localized: "Turtleneck did not answer: \($0)") }
        } catch {
            problem = error.localizedDescription
        }
        loaded = true
    }

    private func run(_ arguments: [String]) async {
        do { _ = try await core(arguments) } catch { problem = error.localizedDescription }
        await load()
    }

    private func check() async {
        struct Checked: Decodable { let report: String }
        checking = true
        defer { checking = false }
        do {
            report = try JSONDecoder().decode(Checked.self, from: Data(await core(["turtleneck-check-assignments"]).utf8)).report
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
        await load()
    }
}

private struct AddEventSheet: View {
    let save: (String, String, String, String) async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var date: Date
    @State private var allDay = true
    @State private var detail = ""
    @State private var severalDays = false
    @State private var endDate: Date

    /// `until`: the last day dragged over; a different day from `date` opens it as a several-day event.
    init(date: Date, until: Date? = nil, save: @escaping (String, String, String, String) async -> Void) {
        self.save = save
        _date = State(initialValue: Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: date) ?? date)
        _endDate = State(initialValue: until ?? Calendar.current.date(byAdding: .day, value: 4, to: date) ?? date)
        _severalDays = State(initialValue: until.map { !Calendar.current.isDate($0, inSameDayAs: date) } ?? false)
    }

    var body: some View {
        Form {
            TextField("Title", text: $title)
            Toggle("Several days", isOn: $severalDays)
            if severalDays {
                DatePicker("From", selection: $date, displayedComponents: [.date])
                DatePicker("To", selection: $endDate, in: date..., displayedComponents: [.date])
            } else {
                Toggle("All day", isOn: $allDay)
                DatePicker("Date", selection: $date, displayedComponents: allDay ? [.date] : [.date, .hourAndMinute])
            }
            TextField("Memo", text: $detail, axis: .vertical).lineLimit(2...4)
        }
        .formStyle(.grouped)
        .frame(width: 380)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Add") {
                    let day = CalendarItem.eventParser.string(from: date)
                    var (d, t) = (String(day.prefix(10)), allDay ? "" : String(day.suffix(5)))
                    if severalDays {
                        // The core takes a period as "first..last", all day.
                        d += ".." + String(CalendarItem.eventParser.string(from: max(endDate, date)).prefix(10))
                        t = ""
                    }
                    Task { await save(title, d, t, detail); dismiss() }
                }
                .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }
}

/// Why an assignment TLS shows as not submitted is fine anyway.
private struct HandledSheet: View {
    let item: CalendarItem
    let save: (String) async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var reason = String(localized: "A teammate submitted for the team")

    var body: some View {
        Form {
            Text(item.title).font(.headline)
            Picker("Reason", selection: $reason) {
                Text("A teammate submitted for the team").tag(String(localized: "A teammate submitted for the team"))
                Text("Submitted; TLS shows it wrongly").tag(String(localized: "Submitted; TLS shows it wrongly"))
                Text("Not needed").tag(String(localized: "Not needed"))
            }
            .pickerStyle(.radioGroup)
        }
        .formStyle(.grouped)
        .frame(width: 380)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Mark as Handled") { Task { await save(reason); dismiss() } }
            }
        }
    }
}

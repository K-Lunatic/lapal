import AppKit
import SwiftUI
import UserNotifications

/// The morning report: once a day after 8 o'clock, while Lapal is open, a notification with what needs the student
/// today: past-due and soon-due assignments, today's and tomorrow's exams and events, lectures whose viewing ends soon.
/// Built from what is already on this Mac (`daily-report` in the core), so it uses no AI and no school request.
/// Nothing urgent, no notification. Clicking it opens the calendar.
@MainActor enum DailyReport {
    static let enabledKey = "dailyReport"
    static let dayKey = "dailyReportDay"
    static let hour = 8
    static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }

    struct Report: Decodable {
        struct Item: Decodable { let kind: String; let title: String; let course: String?; let date: String; let time: String? }
        let date: String
        let items: [Item]
    }

    static func follow(open: @escaping () -> Void) async {
        Delegate.shared.open = open
        UNUserNotificationCenter.current().delegate = Delegate.shared
        while !Task.isCancelled {
            await sendIfDue()
            try? await Task.sleep(for: .seconds(15 * 60))
        }
    }

    static func sendIfDue(force: Bool = false) async {
        let now = Date()
        let today = ISO8601DateFormatter.string(from: now, timeZone: .current, formatOptions: [.withFullDate])
        guard force || (enabled && Calendar.current.component(.hour, from: now) >= hour
                        && UserDefaults.standard.string(forKey: dayKey) != today) else { return }
        guard let report = try? JSONDecoder().decode(Report.self, from: Data(await core(["daily-report"]).utf8)) else { return }
        UserDefaults.standard.set(today, forKey: dayKey)
        guard !report.items.isEmpty else { return }
        let center = UNUserNotificationCenter.current()
        guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
        let content = UNMutableNotificationContent()
        content.title = String(localized: "Today: \(report.items.count) to look at")
        content.body = report.items.prefix(4).map(line).joined(separator: "\n")
            + (report.items.count > 4 ? "\n" + String(localized: "and \(report.items.count - 4) more") : "")
        content.sound = .default
        try? await center.add(UNNotificationRequest(identifier: "daily-report-\(today)", content: content, trigger: nil))
    }

    static func line(_ item: Report.Item) -> String {
        let course = item.course.map { $0.isEmpty ? "" : "\($0) · " } ?? ""
        let when = item.time.map { " \($0)" } ?? ""
        let what = "\(course)\(item.title)"
        switch item.kind {
        case "overdue": return String(localized: "Past due: \(what)")
        case "today": return String(localized: "Due today\(when): \(what)")
        case "soon": return String(localized: "Due \(shortDate(item.date))\(when): \(what)")
        case "lecture": return String(localized: "Watch by \(shortDate(item.date)): \(what)")
        default: return String(localized: "\(shortDate(item.date))\(when): \(what)")
        }
    }

    private static func shortDate(_ iso: String) -> String {
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.dateFormat = "yyyy-MM-dd"
        guard let date = parser.date(from: iso) else { return iso }
        if Calendar.current.isDateInToday(date) { return String(localized: "today") }
        if Calendar.current.isDateInTomorrow(date) { return String(localized: "tomorrow") }
        return date.formatted(.dateTime.month().day().weekday(.abbreviated))
    }

    final class Delegate: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
        static let shared = Delegate()
        var open: (() -> Void)?

        func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
            await MainActor.run {
                NSApp.activate()
                open?()
            }
        }

        func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
            [.banner, .sound]
        }
    }
}

/// The calendar's switch for the morning report, with a way to see it now.
struct DailyReportToggle: View {
    @AppStorage(DailyReport.enabledKey) private var enabled = true

    var body: some View {
        HStack {
            Toggle("Morning report at 8", isOn: $enabled).toggleStyle(.switch).controlSize(.small)
            Spacer()
            Button("Show Now") { Task { await DailyReport.sendIfDue(force: true) } }
                .buttonStyle(.link).font(.caption)
        }
        .font(.caption)
        .help("A notification each morning with what is due, from what is already on this Mac. It uses no AI.")
    }
}

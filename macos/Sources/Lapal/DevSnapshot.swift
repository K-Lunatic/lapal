import AppKit

/// Development only: with `LAPAL_SNAPSHOT=<folder>` the app saves each visible window as a PNG a few seconds after
/// launch and quits, so the design can be looked at without screen-recording permission. Run it on a copy of the data
/// (`LAPAL_DATA_DIR`) and a preview bundle id; it does nothing otherwise.
enum DevSnapshot {
    /// `LAPAL_SNAPSHOT_SELECT`: `calendar`, `tls`, `devices` or `note:<id>`, shown before the picture is taken.
    @MainActor static func runIfAsked(select: (SidebarItem) -> Void) async {
        let env = ProcessInfo.processInfo.environment
        guard let folder = env["LAPAL_SNAPSHOT"], env["LAPAL_DATA_DIR"] != nil else { return }
        // After the library has loaded and reopened the last note, which would otherwise win.
        try? await Task.sleep(for: .seconds(3))
        switch env["LAPAL_SNAPSHOT_SELECT"] ?? "" {
        case "calendar": select(.calendar)
        case "tls": select(.tls)
        case "devices": select(.devices)
        case let value where value.hasPrefix("note:"): if let id = Int64(value.dropFirst(5)) { select(.note(id)) }
        default: break
        }
        try? await Task.sleep(for: .seconds(Double(env["LAPAL_SNAPSHOT_DELAY"] ?? "") ?? 6))
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        for (index, window) in NSApp.windows.enumerated() where window.isVisible {
            guard let view = window.contentView?.superview ?? window.contentView,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            view.cacheDisplay(in: view.bounds, to: rep)
            let name = (window.title.isEmpty ? "window" : window.title).replacingOccurrences(of: "/", with: "-")
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(index)-\(name).png"))
        }
        NSApp.terminate(nil)
    }
}

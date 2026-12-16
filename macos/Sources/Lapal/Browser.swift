import AppKit
import SwiftUI
import WebKit

// Notes and web pages as tabs and windows. A note opens in its own window or as a tab of the current one (macOS
// window tabs, so a tab drags out into a window and back), and a web page opens in Lapal's own browser, which
// the AI can see and use through the browser_* MCP tools (see core/src/mcp/browser.rs).

/// What a browser window shows first.
struct BrowserStart: Codable, Hashable {
    var id = UUID().uuidString
    var url: String
}

/// Puts the next window that appears into the window that was in front, as a tab; else it opens on its own.
@MainActor enum WindowPlacement {
    static var tabHost: NSWindow?

    static func asTab() {
        // MCP/browser commands can arrive when AppKit has no key window. Prefer the
        // visible main window so opening a URL becomes a native tab instead of a
        // detached blank browser window.
        tabHost = NSApp.keyWindow
            ?? NSApp.mainWindow
            ?? NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain })
    }

    fileprivate static func place(_ window: NSWindow) {
        window.tabbingIdentifier = "Lapal"
        window.tabbingMode = .automatic
        guard let host = tabHost, host != window, host.isVisible else { tabHost = nil; return }
        tabHost = nil
        host.addTabbedWindow(window, ordered: .above)
        window.makeKeyAndOrderFront(nil)
    }
}

/// Hands the hosting NSWindow to WindowPlacement once the view is in one.
private struct WindowReader: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { if let window = view.window { WindowPlacement.place(window) } }
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
}

extension View {
    /// Lets this window join the app's tab group (see WindowPlacement).
    func joinsWindowTabs() -> some View { background(WindowReader()) }
}

/// One note on its own, in a window or tab: no sidebar.
struct NoteWindow: View {
    let noteID: Int64
    @StateObject private var library = NoteLibrary()
    @EnvironmentObject private var recording: RecordingController

    var body: some View {
        Group {
            if library.notes.isEmpty {
                ProgressView()
            } else if library.title(of: noteID) == nil {
                Text("This note was deleted.").foregroundStyle(.secondary)
            } else {
                NoteView(noteID: noteID, title: library.title(of: noteID) ?? "").id(noteID)
            }
        }
        .frame(minWidth: 560, minHeight: 480)
        .navigationTitle(library.title(of: noteID) ?? "Lapal")
        .environmentObject(library)
        .joinsWindowTabs()
        .task { await library.reload() }
        .task { await library.followAssistantEdits() }
    }
}

/// A web page in a Lapal tab, with its WKWebView, so the AI can read and use it.
@MainActor final class BrowserTab: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, Identifiable {
    let id: String
    let web: WKWebView
    @Published var title = ""
    @Published var url: URL?
    @Published var loading = false
    @Published var canGoBack = false
    @Published var canGoForward = false

    init(id: String, start: String) {
        self.id = id
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        web = WKWebView(frame: .zero, configuration: configuration)
        web.allowsBackForwardNavigationGestures = true
        web.allowsMagnification = true
        super.init()
        web.navigationDelegate = self
        web.uiDelegate = self
        if let url = BrowserTab.address(start) { web.load(URLRequest(url: url)) }
    }

    /// What the address field means: a web address (https added when missing), else a web search.
    static func address(_ typed: String) -> URL? {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if let url = URL(string: text), let scheme = url.scheme?.lowercased(), ["http", "https", "about"].contains(scheme) { return url }
        if !text.contains(" "), text.contains("."), let url = URL(string: "https://" + text) { return url }
        var search = URLComponents(string: "https://www.google.com/search")!
        search.queryItems = [URLQueryItem(name: "q", value: text)]
        return search.url
    }

    private func sync() {
        title = web.title ?? ""
        url = web.url
        loading = web.isLoading
        canGoBack = web.canGoBack
        canGoForward = web.canGoForward
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { sync() }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { sync() }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { sync() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { sync() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { sync() }

    /// Links that open a new window (target=_blank) open in a new tab here.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url { BrowserHub.shared.open(url.absoluteString, asTab: true) }
        return nil
    }
}

/// Every open browser tab, and the AI's commands to them.
@MainActor final class BrowserHub: ObservableObject {
    static let shared = BrowserHub()
    @Published private(set) var tabs: [String: BrowserTab] = [:]
    /// Opens windows for code outside views; set by the main window.
    var openWindow: OpenWindowAction?

    func tab(for start: BrowserStart) -> BrowserTab {
        if let tab = tabs[start.id] { return tab }
        let tab = BrowserTab(id: start.id, start: start.url)
        tabs[start.id] = tab
        return tab
    }

    func closed(_ id: String) { tabs[id] = nil }

    /// A compact state snapshot used to make one browser mutation self-verifying.
    /// The MCP client should not need a second blind read after every click/fill/back.
    private func snapshot(_ tab: BrowserTab) async -> [String: Any] {
        let text = (try? await tab.web.evaluateJavaScript("document.body ? document.body.innerText : ''")) as? String ?? ""
        let excerpt = String(text.prefix(8_000))
        return [
            "title": tab.title,
            "url": tab.url?.absoluteString ?? "",
            "text": excerpt,
            "truncated": text.count > excerpt.count,
        ]
    }

    private func settle(_ tab: BrowserTab) async {
        // A click can schedule navigation after JavaScript returns. Give WebKit a
        // chance to flip `isLoading` before taking the post-action snapshot.
        try? await Task.sleep(for: .milliseconds(250))
        for _ in 0..<30 {
            if !tab.loading { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Opens a page in a new browser tab (in the front window) or window. Returns the new tab's id.
    @discardableResult func open(_ address: String, asTab: Bool) -> String {
        let start = BrowserStart(url: address)
        if asTab { WindowPlacement.asTab() }
        openWindow?(id: "browser", value: start)
        return start.id
    }

    /// The school site's pages stay the student's: Turtleneck is the way the AI reads TLS.
    private static func offLimits(_ url: URL?) -> Bool { url?.host?.lowercased().hasSuffix("kku.ac.kr") == true }

    /// Follows `notes/mcp-browser-commands`, where the MCP server leaves the AI's browser commands, answering each.
    func followAssistantCommands() async {
        let folder = URL(fileURLWithPath: lapalDirectory).appendingPathComponent("notes/mcp-browser-commands", isDirectory: true)
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(300))
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { continue }
            for name in names.sorted() where name.hasSuffix(".command") {
                let source = folder.appendingPathComponent(name)
                let claimed = folder.appendingPathComponent(String(name.dropLast(8)) + ".processing")
                guard (try? FileManager.default.moveItem(at: source, to: claimed)) != nil else { continue }
                let object = (try? Data(contentsOf: claimed)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
                try? FileManager.default.removeItem(at: claimed)
                var reply: [String: Any]
                if let created = object["created_ms"] as? Int64 ?? (object["created_ms"] as? NSNumber)?.int64Value,
                   abs(Int64(Date().timeIntervalSince1970 * 1000) - created) <= 30_000 {
                    reply = await run(object)
                } else {
                    reply = ["ok": false, "error": "Browser command expired or malformed"]
                }
                let result = folder.appendingPathComponent(String(name.dropLast(8)) + ".result")
                if let bytes = try? JSONSerialization.data(withJSONObject: reply) {
                    let partial = result.appendingPathExtension("partial")
                    if (try? bytes.write(to: partial)) != nil { try? FileManager.default.moveItem(at: partial, to: result) }
                }
            }
        }
    }

    private func run(_ command: [String: Any]) async -> [String: Any] {
        let action = command["action"] as? String ?? ""
        if action == "tabs" {
            return ["ok": true, "tabs": tabs.values.map { ["tab": $0.id, "title": $0.title, "url": $0.url?.absoluteString ?? ""] }]
        }
        if action == "open" {
            guard let address = command["url"] as? String, let url = BrowserTab.address(address), ["http", "https"].contains(url.scheme ?? "") else {
                return ["ok": false, "error": "url must be a web address"]
            }
            if Self.offLimits(url) { return ["ok": false, "error": "TLS pages are the student's; use the Turtleneck tools for TLS data"] }
            let id = open(url.absoluteString, asTab: command["new_window"] as? Bool != true)
            // Wait for the page so a read right after sees it.
            for _ in 0..<100 {
                try? await Task.sleep(for: .milliseconds(100))
                if let tab = tabs[id], !tab.loading, tab.url != nil { break }
            }
            if let tab = tabs[id] {
                return ["ok": true, "tab": id, "state": await snapshot(tab)]
            }
            return ["ok": true, "tab": id, "title": "", "url": url.absoluteString]
        }
        guard let id = command["tab"] as? String, let tab = tabs[id] else { return ["ok": false, "error": "No such tab; list them with browser_tabs"] }
        if Self.offLimits(tab.url) { return ["ok": false, "error": "TLS pages are the student's; use the Turtleneck tools for TLS data"] }
        switch action {
        case "read":
            let text = (try? await tab.web.evaluateJavaScript("document.body ? document.body.innerText : ''")) as? String ?? ""
            let limit = 30_000
            return ["ok": true, "title": tab.title, "url": tab.url?.absoluteString ?? "", "text": String(text.prefix(limit)), "truncated": text.count > limit]
        case "click":
            guard let target = command["text"] as? String, !target.isEmpty else { return ["ok": false, "error": "text is required"] }
            let before = await snapshot(tab)
            let found = (try? await tab.web.callAsyncJavaScript(Self.clickScript, arguments: ["target": target], contentWorld: .defaultClient)) as? Bool ?? false
            guard found else { return ["ok": false, "error": "Nothing clickable shows that text", "before": before] }
            await settle(tab)
            return ["ok": true, "verified": true, "before": before, "after": await snapshot(tab)]
        case "fill":
            guard let field = command["field"] as? String, let value = command["value"] as? String else { return ["ok": false, "error": "field and value are required"] }
            let before = await snapshot(tab)
            let outcome = (try? await tab.web.callAsyncJavaScript(Self.fillScript, arguments: ["field": field, "value": value], contentWorld: .defaultClient)) as? String ?? "missing"
            switch outcome {
            case "ok":
                await settle(tab)
                return ["ok": true, "verified": true, "before": before, "after": await snapshot(tab)]
            case "password": return ["ok": false, "error": "Password fields are for the student to type"]
            default: return ["ok": false, "error": "No field matches that label, placeholder or name", "before": before]
            }
        case "back":
            let before = await snapshot(tab)
            tab.web.goBack()
            await settle(tab)
            return ["ok": true, "verified": true, "before": before, "after": await snapshot(tab)]
        case "close":
            let before = await snapshot(tab)
            NSApp.windows.first { $0.contentView?.firstSubview(of: WKWebView.self) === tab.web }?.close()
            closed(id)
            return ["ok": true, "verified": true, "before": before, "remaining_tabs": tabs.values.map { ["tab": $0.id, "title": $0.title, "url": $0.url?.absoluteString ?? ""] }]
        default:
            return ["ok": false, "error": "Unknown browser action"]
        }
    }

    /// Clicks the first visible link, button or control whose text (or aria-label/value) contains `target`.
    private static let clickScript = """
        const want = target.trim().toLowerCase();
        const items = [...document.querySelectorAll('a, button, [role=button], input[type=submit], input[type=button], summary, label')];
        const label = e => (e.innerText || e.value || e.getAttribute('aria-label') || '').trim().toLowerCase();
        const shown = e => { const r = e.getBoundingClientRect(); return r.width > 0 && r.height > 0; };
        const hit = items.find(e => shown(e) && label(e) === want) || items.find(e => shown(e) && label(e).includes(want));
        if (!hit) return false;
        hit.scrollIntoView({block: 'center'});
        hit.click();
        return true;
        """

    /// Types into the field whose label, placeholder, aria-label or name matches `field`; never a password field.
    private static let fillScript = """
        const want = field.trim().toLowerCase();
        const fields = [...document.querySelectorAll('input, textarea, select, [contenteditable=true]')];
        const names = e => [e.labels && e.labels[0] ? e.labels[0].innerText : '', e.placeholder, e.getAttribute('aria-label'), e.name, e.id]
            .filter(Boolean).map(s => s.trim().toLowerCase());
        const hit = fields.find(e => names(e).some(n => n === want)) || fields.find(e => names(e).some(n => n.includes(want)));
        if (!hit) return 'missing';
        if ((hit.type || '').toLowerCase() === 'password' || (hit.autocomplete || '').includes('password')) return 'password';
        hit.focus();
        if (hit.isContentEditable) { hit.innerText = value; }
        else {
            const setter = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(hit), 'value');
            setter && setter.set ? setter.set.call(hit, value) : (hit.value = value);
        }
        hit.dispatchEvent(new Event('input', {bubbles: true}));
        hit.dispatchEvent(new Event('change', {bubbles: true}));
        return 'ok';
        """

    /// Adds the page to the end of a note as a web embed, through the same MCP tools the AI uses.
    func addToNote(_ url: URL, note: Int64) async throws {
        func call(_ name: String, _ arguments: [String: Any]) async throws -> Any {
            let body: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": name, "arguments": arguments]]
            let text = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
            let reply = try await core(["mcp"], stdin: text + "\n")
            guard let line = reply.split(separator: "\n").last,
                  let result = (try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])?["result"] as? [String: Any],
                  let content = (result["content"] as? [[String: Any]])?.first?["text"] as? String else { throw CocoaError(.fileReadCorruptFile) }
            if result["isError"] as? Bool == true { throw NSError(domain: "Lapal", code: 1, userInfo: [NSLocalizedDescriptionKey: content]) }
            return try JSONSerialization.jsonObject(with: Data(content.utf8))
        }
        let pages = try await call("list_pages", ["note_id": note]) as? [[String: Any]] ?? []
        guard let page = pages.last(where: { $0["deleted_at"] is NSNull })?["id"] as? Int64 ?? (pages.last?["id"] as? NSNumber)?.int64Value else {
            throw NSError(domain: "Lapal", code: 2, userInfo: [NSLocalizedDescriptionKey: String(localized: "The note has no page to add it to.")])
        }
        _ = try await call("add_web_embed", ["note_id": note, "page_id": page, "url": url.absoluteString])
    }
}

private extension NSView {
    func firstSubview<T: NSView>(of type: T.Type) -> T? {
        for view in subviews {
            if let match = view as? T ?? view.firstSubview(of: type) { return match }
        }
        return nil
    }
}

/// A browser window or tab: back, forward, reload, the address, and adding the page to a note.
struct BrowserView: View {
    let start: BrowserStart
    @StateObject private var tab: BrowserTab
    @EnvironmentObject private var recording: RecordingController
    @StateObject private var library = NoteLibrary()
    @State private var typed = ""
    @State private var problem: String?
    @State private var added = false

    init(start: BrowserStart) {
        self.start = start
        _tab = StateObject(wrappedValue: BrowserHub.shared.tab(for: start))
    }

    var body: some View {
        BrowserWebView(web: tab.web)
            .frame(minWidth: 560, minHeight: 420)
            .navigationTitle(tab.title.isEmpty ? String(localized: "New Tab") : tab.title)
            .toolbar {
                ToolbarItemGroup(placement: .navigation) {
                    Button("Back", systemImage: "chevron.left") { tab.web.goBack() }.disabled(!tab.canGoBack)
                    Button("Forward", systemImage: "chevron.right") { tab.web.goForward() }.disabled(!tab.canGoForward)
                    Button(tab.loading ? "Stop" : "Reload", systemImage: tab.loading ? "xmark" : "arrow.clockwise") {
                        if tab.loading { tab.web.stopLoading() } else { tab.web.reload() }
                    }
                }
                ToolbarItem(placement: .principal) {
                    TextField("Search or enter address", text: $typed)
                        .textFieldStyle(.roundedBorder)
                        .frame(minWidth: 280, idealWidth: 520)
                        .onSubmit { if let url = BrowserTab.address(typed) { tab.web.load(URLRequest(url: url)) } }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Menu {
                        ForEach(library.notes.filter { $0.deleted_at == nil }.prefix(40), id: \.id) { note in
                            Button(note.title) { add(to: note.id) }
                        }
                    } label: { Label(added ? "Added" : "Add to Note", systemImage: added ? "checkmark" : "note.text.badge.plus") }
                        .disabled(tab.url == nil)
                        .help("Add this page to the end of a note")
                    Button("New Tab", systemImage: "plus") { BrowserHub.shared.open("", asTab: true) }
                }
            }
            .onChange(of: tab.url) { typed = tab.url?.absoluteString ?? "" }
            .alert("Couldn't add the page", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {} message: { Text(problem ?? "") }
            .joinsWindowTabs()
            .task { await library.reload() }
            .id(start.id)
            .onDisappear { BrowserHub.shared.closed(start.id) }
    }

    private func add(to note: Int64) {
        guard let url = tab.url else { return }
        Task {
            do {
                try await BrowserHub.shared.addToNote(url, note: note)
                added = true
                try? await Task.sleep(for: .seconds(2))
                added = false
            } catch { problem = error.localizedDescription }
        }
    }
}

private struct BrowserWebView: NSViewRepresentable {
    let web: WKWebView
    func makeNSView(context: Context) -> WKWebView { web }
    func updateNSView(_ view: WKWebView, context: Context) {}
}

import AppKit
import ApplicationServices
import Foundation

/// Reads the frontmost window title and, for browsers, the active URL via Accessibility.
struct BrowserInspector: Sendable {
    private let mozillaSessionReader = MozillaSessionReader()

    struct Snapshot: Sendable, Equatable {
        var appName: String
        var bundleIdentifier: String
        var windowTitle: String
        var urlString: String?
        var pid: pid_t
        var isPrivate: Bool = false
    }

    struct FrontmostApp: Sendable {
        var pid: pid_t
        var appName: String
        var bundleIdentifier: String
    }

    private static let nonDomainFileExtensions: Set<String> = [
        "swift", "ts", "tsx", "js", "jsx", "mjs", "cjs", "py", "rb", "rs", "go", "java", "kt", "c", "cc", "cpp", "h", "hpp",
        "m", "mm", "md", "txt", "json", "yaml", "yml", "toml", "xml", "plist", "csv", "tsv", "sql", "sh", "zsh", "bash",
        "env", "lock", "log", "png", "jpg", "jpeg", "gif", "webp", "svg", "ico", "icns", "pdf", "zip", "tar", "gz", "dmg",
        "pkg", "app", "xcworkspace", "xcodeproj", "storyboard", "xib", "css", "scss", "less", "html", "htm",
    ]

    /// Captures the frontmost app on the main actor; heavy Accessibility IPC and
    /// Firefox session decoding run asynchronously off the main thread.
    @MainActor
    static func currentFrontmostApp() -> FrontmostApp? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return FrontmostApp(
            pid: app.processIdentifier,
            appName: app.localizedName ?? "Unknown",
            bundleIdentifier: app.bundleIdentifier ?? "unknown"
        )
    }

    func captureFrontmost() -> Snapshot? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let frontmost = FrontmostApp(
            pid: app.processIdentifier,
            appName: app.localizedName ?? "Unknown",
            bundleIdentifier: app.bundleIdentifier ?? "unknown"
        )
        return capture(frontmost: frontmost)
    }

    /// Runs Accessibility inspection for an already-identified frontmost app.
    /// Safe to execute on a background thread so slow/hung apps cannot stall the UI.
    func capture(frontmost: FrontmostApp) -> Snapshot {
        guard AXIsProcessTrusted() else {
            return Snapshot(
                appName: frontmost.appName,
                bundleIdentifier: frontmost.bundleIdentifier,
                windowTitle: "",
                urlString: nil,
                pid: frontmost.pid,
                isPrivate: false
            )
        }

        let axApp = AXUIElementCreateApplication(frontmost.pid)
        // Bound cross-process AX IPC so an unresponsive app never blocks sampling.
        AXUIElementSetMessagingTimeout(axApp, 0.25)

        let focusedWindow = copyElement(axApp, kAXFocusedWindowAttribute as String)
        let windowTitle = focusedWindow.flatMap { copyString($0, kAXTitleAttribute as String) }
            ?? firstWindowTitle(axApp: axApp)
            ?? frontmost.appName

        let isBrowser = CategoryClassifier.isBrowser(bundleIdentifier: frontmost.bundleIdentifier)
        if isBrowser, Self.isPrivateBrowserWindow(
            windowTitle: windowTitle,
            windowElement: focusedWindow,
            bundleIdentifier: frontmost.bundleIdentifier
        ) {
            // Keep app-level time only; never record private window titles or URLs.
            return Snapshot(
                appName: frontmost.appName,
                bundleIdentifier: frontmost.bundleIdentifier,
                windowTitle: "",
                urlString: nil,
                pid: frontmost.pid,
                isPrivate: true
            )
        }

        var urlString: String?
        if isBrowser {
            if let focusedWindow {
                urlString = extractFocusedWindowURL(window: focusedWindow, bundleID: frontmost.bundleIdentifier)
            }
            // Fall back to Firefox-family session data only when AX yielded no URL
            // AND the session file has an exact title match (never a random recent tab).
            if urlString == nil {
                urlString = mozillaSessionReader.activeURL(
                    bundleIdentifier: frontmost.bundleIdentifier,
                    windowTitle: windowTitle
                )
            }
        }

        return Snapshot(
            appName: frontmost.appName,
            bundleIdentifier: frontmost.bundleIdentifier,
            windowTitle: windowTitle,
            urlString: urlString,
            pid: frontmost.pid,
            isPrivate: false
        )
    }

    // MARK: - Private-window detection

    static func isPrivateWindowTitle(_ title: String, bundleIdentifier: String? = nil) -> Bool {
        let lower = title.lowercased()
        let markers = [
            "private browsing",
            "(private)",
            "— private",
            "- private",
            "incognito",
            "inprivate",
        ]
        if markers.contains(where: { lower.contains($0) }) {
            return true
        }
        // Safari marks private windows with "Private" in the window title or AX description.
        if bundleIdentifier == "com.apple.Safari" || bundleIdentifier == "com.apple.SafariTechnologyPreview" {
            if lower == "private" || lower.hasPrefix("private —") || lower.hasPrefix("private -")
                || lower.hasSuffix(" — private") || lower.hasSuffix(" - private") {
                return true
            }
        }
        return false
    }

    private static func isPrivateBrowserWindow(
        windowTitle: String,
        windowElement: AXUIElement?,
        bundleIdentifier: String
    ) -> Bool {
        if isPrivateWindowTitle(windowTitle, bundleIdentifier: bundleIdentifier) {
            return true
        }
        guard let windowElement else { return false }
        let attrs = [
            kAXDescriptionAttribute as String,
            kAXHelpAttribute as String,
            "AXIdentifier",
            kAXSubroleAttribute as String,
        ]
        for attr in attrs {
            if let value = copyStringStatic(windowElement, attr),
               isPrivateWindowTitle(value, bundleIdentifier: bundleIdentifier) {
                return true
            }
        }
        return false
    }

    // MARK: - Private

    private func firstWindowTitle(axApp: AXUIElement) -> String? {
        guard let windows = copyElements(axApp, kAXWindowsAttribute as String),
              let first = windows.first
        else { return nil }
        return copyString(first, kAXTitleAttribute as String)
    }

    /// Inspects ONLY the focused window. Never steals URLs from background windows
    /// or fabricates URLs from page titles.
    private func extractFocusedWindowURL(window: AXUIElement, bundleID: String) -> String? {
        if let doc = copyString(window, kAXDocumentAttribute as String), Self.looksLikeWebURL(doc) {
            return Self.normalizeWebURL(doc)
        }
        if let url = findAddressBarURL(in: window, bundleID: bundleID) {
            return url
        }
        return nil
    }

    private func findAddressBarURL(in root: AXUIElement, bundleID: String) -> String? {
        let keywords = addressBarKeywords(for: bundleID)
        var stack: [AXUIElement] = [root]
        var visited = 0
        let limit = 250

        while let current = stack.popLast(), visited < limit {
            visited += 1

            let role = copyString(current, kAXRoleAttribute as String) ?? ""
            let subrole = copyString(current, kAXSubroleAttribute as String) ?? ""
            let title = copyString(current, kAXTitleAttribute as String) ?? ""
            let description = copyString(current, kAXDescriptionAttribute as String) ?? ""
            let identifier = copyString(current, "AXIdentifier") ?? ""

            // Avoid descending into the web content viewport: page links and inputs
            // inside AXWebArea are never the browser address bar.
            if role == "AXWebArea" { continue }

            let haystack = [title, description, identifier, subrole].joined(separator: " ").lowercased()
            let isTextish = role == (kAXTextFieldRole as String)
                || role == (kAXComboBoxRole as String)
                || subrole.lowercased().contains("search")

            if isTextish {
                let matched = keywords.contains { haystack.contains($0) }
                    || haystack.contains("address")
                    || haystack.contains("url")
                    || haystack.contains("location")
                if matched {
                    if let value = copyString(current, kAXValueAttribute as String),
                       Self.looksLikeWebURL(value) {
                        return Self.normalizeWebURL(value)
                    }
                    if let urlValue = copyString(current, "AXURL"),
                       Self.looksLikeWebURL(urlValue) {
                        return Self.normalizeWebURL(urlValue)
                    }
                }
            }

            if let children = copyElements(current, kAXChildrenAttribute as String) {
                stack.append(contentsOf: children.reversed())
            }
        }
        return nil
    }

    private func addressBarKeywords(for bundleID: String) -> [String] {
        switch bundleID {
        case "com.apple.Safari", "com.apple.SafariTechnologyPreview":
            return ["address", "search", "url", "location"]
        case "com.google.Chrome", "com.google.Chrome.canary", "com.brave.Browser",
             "com.microsoft.edgemac", "com.vivaldi.Vivaldi", "com.operasoftware.Opera":
            return ["address", "search", "omnibox", "url"]
        case "company.thebrowser.Browser", "company.thebrowser.dia":
            return ["address", "search", "url", "command"]
        case "org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition":
            return ["search", "address", "url"]
        case "app.zen-browser.zen":
            return ["search", "address", "url", "location"]
        default:
            return ["address", "url", "search", "location"]
        }
    }

    private func copyElement(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        var ref: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, attribute as CFString, &ref)
        guard result == .success, let ref else { return nil }
        let typeID = CFGetTypeID(ref)
        guard typeID == AXUIElementGetTypeID() else { return nil }
        return (ref as! AXUIElement)
    }

    private func copyElements(_ element: AXUIElement, _ attribute: String) -> [AXUIElement]? {
        var ref: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, attribute as CFString, &ref)
        guard result == .success, let ref else { return nil }
        return ref as? [AXUIElement]
    }

    private func copyString(_ element: AXUIElement, _ attribute: String) -> String? {
        Self.copyStringStatic(element, attribute)
    }

    private static func copyStringStatic(_ element: AXUIElement, _ attribute: String) -> String? {
        var ref: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, attribute as CFString, &ref)
        guard result == .success, let ref else { return nil }

        if let string = ref as? String {
            return string
        }
        if let attributedString = ref as? NSAttributedString {
            return attributedString.string
        }
        if CFGetTypeID(ref) == CFURLGetTypeID() {
            let cfURL = unsafeDowncast(ref as AnyObject, to: NSURL.self)
            return cfURL.absoluteString
        }
        return nil
    }

    /// Only accepts http/https URLs or unambiguous bare web domains (never file://,
    /// internal browser schemes, version strings like `v1.2.3`, or filenames like `README.md`).
    static func looksLikeWebURL(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(" ") else { return false }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            guard let url = URL(string: trimmed), let host = url.host, !host.isEmpty else {
                return false
            }
            return true
        }
        // Reject explicit non-HTTP schemes such as file://, about:, chrome:, javascript:.
        if lower.contains("://") || lower.hasPrefix("file:") || lower.hasPrefix("about:")
            || lower.hasPrefix("chrome:") || lower.hasPrefix("javascript:") || lower.hasPrefix("data:") {
            return false
        }
        // Bare host/path from browser address bars (e.g., "github.com/apple/swift").
        guard let candidate = URL(string: "https://\(trimmed)"),
              let host = candidate.host?.lowercased(),
              host.contains(".")
        else { return false }
        let labels = host.split(separator: ".").map(String.init)
        guard labels.count >= 2,
              let tld = labels.last,
              tld.count >= 2,
              tld.allSatisfy({ $0.isLetter && $0.isASCII }),
              !nonDomainFileExtensions.contains(tld),
              labels.allSatisfy({ !$0.isEmpty && $0.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) })
        else { return false }
        return true
    }

    static func normalizeWebURL(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            return trimmed
        }
        return "https://\(trimmed)"
    }
}

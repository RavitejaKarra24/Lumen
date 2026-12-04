import Compression
import Foundation
@testable import LumenKit

/// Regression tests covering all findings from both audit reports
/// (`report_by_gemini.md` and `report_by_oai.md`).
@MainActor
func runAuditFixesTests() async {
    // MARK: - Privacy & browser attribution

    await runTest("privacy: private/incognito browser windows are detected") {
        check(BrowserInspector.isPrivateWindowTitle("Private Browsing — Safari", bundleIdentifier: "com.apple.Safari"), "Safari private")
        check(BrowserInspector.isPrivateWindowTitle("Private", bundleIdentifier: "com.apple.Safari"), "Safari bare private")
        check(BrowserInspector.isPrivateWindowTitle("New Tab - Google Chrome (Incognito)", bundleIdentifier: "com.google.Chrome"), "Chrome incognito")
        check(BrowserInspector.isPrivateWindowTitle("Docs - InPrivate - Microsoft Edge", bundleIdentifier: "com.microsoft.edgemac"), "Edge InPrivate")
        check(BrowserInspector.isPrivateWindowTitle("Docs — Mozilla Firefox (Private Browsing)", bundleIdentifier: "org.mozilla.firefox"), "Firefox private")
        check(!BrowserInspector.isPrivateWindowTitle("GitHub — Safari", bundleIdentifier: "com.apple.Safari"), "normal Safari window not flagged")
    }

    await runTest("browser: URL heuristics reject file://, internal schemes, and filenames") {
        check(BrowserInspector.looksLikeWebURL("https://example.com/docs"), "https accepted")
        check(BrowserInspector.looksLikeWebURL("github.com/apple/swift"), "bare web domain accepted")
        check(!BrowserInspector.looksLikeWebURL("file:///Users/me/secret.html"), "file:// rejected")
        check(!BrowserInspector.looksLikeWebURL("about:blank"), "about: rejected")
        check(!BrowserInspector.looksLikeWebURL("README.md"), "markdown filename rejected")
        check(!BrowserInspector.looksLikeWebURL("AppState.swift"), "swift filename rejected")
        check(!BrowserInspector.looksLikeWebURL("v1.2.3"), "version string rejected")
    }

    await runTest("classifier: file:// URLs never produce a domain named file:") {
        check(CategoryClassifier.domain(from: "file:///Users/me/index.html") == nil, "file URL has no web domain")
        check(CategoryClassifier.domain(from: "about:blank") == nil, "about: has no web domain")
        check(CategoryClassifier.domain(from: "chrome://settings") == nil, "chrome:// has no web domain")
        checkEqual(CategoryClassifier.domain(from: "https://Docs.Swift.org/guide"), "docs.swift.org", "https host lowercased")
    }

    await runTest("mozilla: unmatched titles return nil instead of stealing a background tab") {
        let tabs = [
            MozillaSessionReader.Tab(title: "Swift Docs", urlString: "https://swift.org", lastAccessed: 200),
            MozillaSessionReader.Tab(title: "Mail", urlString: "https://mail.example.com", lastAccessed: 300),
        ]
        checkEqual(
            MozillaSessionReader.selectMatchingTabURL(windowTitle: "Swift Docs — Zen Browser", tabs: tabs),
            "https://swift.org",
            "Zen suffix stripped and matched"
        )
        checkEqual(
            MozillaSessionReader.selectMatchingTabURL(windowTitle: "Swift Docs — Firefox Developer Edition", tabs: tabs),
            "https://swift.org",
            "Firefox Dev Edition suffix stripped and matched"
        )
        check(
            MozillaSessionReader.selectMatchingTabURL(windowTitle: "New Tab — Mozilla Firefox", tabs: tabs) == nil,
            "unmatched new tab returns nil"
        )
        check(
            MozillaSessionReader.selectMatchingTabURL(windowTitle: "Private Page — Mozilla Firefox (Private Browsing)", tabs: tabs) == nil,
            "unmatched private window returns nil"
        )
        check(!MozillaSessionReader.isTrackableURL("file:///Users/me/notes.html"), "file:// excluded from session store")
    }

    await runTest("mozilla: LZ4 decompression decodes mozLz40 payloads accurately") {
        let original = Data("{\"windows\":[{\"tabs\":[{\"entries\":[{\"url\":\"https://swift.org\",\"title\":\"Swift\"}]}]}]}".utf8)
        var compressed = Data(count: original.count * 2 + 64)
        let compressedSize = compressed.withUnsafeMutableBytes { dst in
            original.withUnsafeBytes { src in
                compression_encode_buffer(
                    dst.bindMemory(to: UInt8.self).baseAddress!,
                    dst.count,
                    src.bindMemory(to: UInt8.self).baseAddress!,
                    src.count,
                    nil,
                    COMPRESSION_LZ4_RAW
                )
            }
        }
        check(compressedSize > 0, "encoded LZ4 block")
        var moz = Data("mozLz40\0".utf8)
        var len = UInt32(original.count).littleEndian
        withUnsafeBytes(of: &len) { moz.append(contentsOf: $0) }
        moz.append(compressed.prefix(compressedSize))

        let decoded = MozillaSessionReader.decompressMozillaLZ4(moz)
        checkEqual(decoded, original, "round-trips mozLz40 payload")
    }

    // MARK: - Content capture opt-in, SSRF, redirects, pause, HTML decoding

    await runTest("intelligence: auto-capture defaults off and pause suppresses automatic fetches") {
        let defaults = UserDefaults(suiteName: "lumen-audit-\(UUID().uuidString)")!
        let store = TestSupport.makeStore()
        let mock = MockCapture()
        let service = IntelligenceService(store: store, defaults: defaults, capture: mock)
        defer { service.stop() }

        checkEqual(service.autoCaptureEnabled, false, "auto-capture is opt-in (off by default)")

        let seg = TestSupport.segment(
            from: Date().addingTimeInterval(-600),
            to: Date(),
            appName: "Safari",
            bundleIdentifier: "com.apple.Safari",
            windowTitle: "Article",
            urlString: "https://example.com/post",
            domain: "example.com",
            category: .browsing,
            sessionKind: .research
        )
        try await store.insert(seg)
        await service.runNow(mode: .automatic)
        check(await mock.calls.isEmpty, "default-off preference makes no network requests")

        service.autoCaptureEnabled = true
        service.setTrackingPaused(true)
        await service.runNow(mode: .automatic)
        check(await mock.calls.isEmpty, "paused tracking blocks automatic background fetching")
    }

    await runTest("capture: local, private IP, and tokenized URLs are skipped without network requests") {
        var hitCount = 0
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        MockURLProtocol.handler = { _ in
            hitCount += 1
            let response = HTTPURLResponse(url: URL(string: "https://example.com")!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/html"])!
            return (response, Data("<p>should not fetch</p>".utf8))
        }
        defer { MockURLProtocol.handler = nil }
        let service = ContentCaptureService(session: URLSession(configuration: config))

        let blockedURLs = [
            "http://localhost:3000/admin/reset",
            "http://127.0.0.1:8080/api",
            "http://10.0.0.1/internal",
            "http://192.168.1.10/router",
            "http://169.254.169.254/latest/meta-data/",
            "http://[::1]:8000/",
            "http://printer.local/status",
            "http://intranet/dashboard",
            "https://example.com/magic?token=secret123",
            "https://example.com/reset?api_key=abc",
        ]
        for raw in blockedURLs {
            let seg = TestSupport.segment(
                from: Date().addingTimeInterval(-600),
                to: Date(),
                appName: "Safari",
                bundleIdentifier: "com.apple.Safari",
                windowTitle: "Blocked",
                urlString: raw,
                domain: URL(string: raw)?.host
            )
            let artifact = await service.capture(for: seg)
            checkEqual(artifact.status, ContentStatus.skipped, "blocked destination skipped: \(raw)")
        }
        checkEqual(hitCount, 0, "no blocked URL ever touched the network")
    }

    await runTest("capture: HTML stripping is case-insensitive and entity decoding avoids double decode") {
        let html = "<HTML><SCRIPT>var secret = 1;</SCRIPT><STYLE>body{}</STYLE><DIV>Hello &mdash; don&#x2019;t &amp;lt;script&amp;gt;</DIV></HTML>"
        let text = ContentCaptureService.htmlToText(html)
        check(!text.contains("secret"), "uppercase SCRIPT stripped")
        check(!text.contains("body"), "uppercase STYLE stripped")
        check(text.contains("—"), "named entity decoded")
        check(text.contains("’"), "hex numeric entity decoded")
        check(text.contains("&lt;script&gt;"), "&amp;lt; not double-decoded into raw tag")
    }

    // MARK: - Classification, clipping, metrics & exports

    await runTest("classifier: product page body words do not misclassify browsing as coding") {
        let segment = TestSupport.segment(
            from: Date().addingTimeInterval(-600),
            to: Date(),
            appName: "Safari",
            bundleIdentifier: "com.apple.Safari",
            windowTitle: "Handcrafted Oak Tables — Woodshop",
            urlString: "https://woodshop.example/tables",
            domain: "woodshop.example",
            category: .browsing,
            sessionKind: .research
        )
        let result = SessionClassifier.classify(
            segment,
            contentText: "We build every table by hand and test each joint for strength.",
            extractTopics: false
        )
        checkEqual(result.category, ActivityCategory.browsing, "product page stays browsing")
        checkEqual(result.kind, SessionKind.research, "product page does not become coding/deepWork")
    }

    await runTest("classifier: Finder and App Store are system, Linear and Notion are productivity") {
        checkEqual(CategoryClassifier.classify(bundleIdentifier: "com.apple.finder", appName: "Finder", domain: nil), .system, "Finder is system")
        checkEqual(CategoryClassifier.classify(bundleIdentifier: "com.apple.AppStore", appName: "App Store", domain: nil), .system, "App Store is system")
        checkEqual(CategoryClassifier.classify(bundleIdentifier: "com.linear", appName: "Linear", domain: nil), .productivity, "Linear is productivity")
        checkEqual(CategoryClassifier.classify(bundleIdentifier: "com.notion.id", appName: "Notion", domain: nil), .productivity, "Notion is productivity")
    }

    await runTest("clipping & exports: midnight boundary emits no 0s CSV row and labels carried-over domains") {
        let cal = Calendar.current
        let day1 = cal.startOfDay(for: TestSupport.date(2026, 9, 1))
        let day2 = cal.date(byAdding: .day, value: 1, to: day1)!
        let endedAtMidnight = TestSupport.segment(
            from: day1.addingTimeInterval(23 * 3600),
            to: day2,
            appName: "Xcode",
            bundleIdentifier: "com.apple.dt.Xcode",
            windowTitle: "Yesterday.swift"
        )
        let crossing = TestSupport.segment(
            from: day1.addingTimeInterval(23 * 3600 + 50 * 60),
            to: day2.addingTimeInterval(15 * 60),
            appName: "Safari",
            bundleIdentifier: "com.apple.Safari",
            windowTitle: "Home | GitHub",
            urlString: "https://github.com/apple/swift",
            domain: "github.com"
        )
        let analytics = AnalyticsService.analyze(day: day2, segments: [endedAtMidnight, crossing], calendar: cal, now: day2.addingTimeInterval(3600))
        checkEqual(analytics.segments.count, 1, "midnight-ending segment excluded from next day")
        checkEqual(analytics.domainUsages.first?.visitsLabel, "carried over", "carried-over domain labeled cleanly")

        let csv = ReportGenerator.csv(for: analytics, now: day2.addingTimeInterval(3600))
        let lines = csv.split(separator: "\n")
        checkEqual(lines.count, 2, "CSV contains header + 1 overlapping row only")
    }

    await runTest("exports: CSV neutralizes formula injection and Markdown escapes pipes in tables") {
        let cal = Calendar.current
        let day = cal.startOfDay(for: TestSupport.date(2026, 9, 2))
        let malicious = TestSupport.segment(
            from: day.addingTimeInterval(3600),
            to: day.addingTimeInterval(4200),
            appName: "Pipe | App",
            bundleIdentifier: "com.example.pipe",
            windowTitle: "=HYPERLINK(\"https://evil.example\",\"click\")",
            notes: " +1+1"
        )
        let analytics = AnalyticsService.analyze(day: day, segments: [malicious], calendar: cal, now: day.addingTimeInterval(7200))
        let csv = ReportGenerator.csv(for: analytics, now: day.addingTimeInterval(7200))
        check(csv.contains("\"'=HYPERLINK"), "formula prefix neutralized in CSV")
        check(csv.contains("\"' +1+1\""), "leading-space formula prefix neutralized in CSV")

        let md = ReportGenerator.markdown(for: analytics, now: day.addingTimeInterval(7200))
        check(md.contains("Pipe \\| App"), "pipe escaped in Markdown table cell")
    }

    await runTest("projects: inferred tag projects do not invent 40% deep work and use token matching") {
        let now = TestSupport.date(2026, 9, 10, 12)
        let tagged = TestSupport.segment(
            from: now.addingTimeInterval(-3600),
            to: now,
            appName: "Safari",
            bundleIdentifier: "com.apple.Safari",
            windowTitle: "Google search",
            domain: "google.com",
            category: .browsing,
            sessionKind: .research,
            tags: ["writing"]
        )
        let inferred = ProjectScorer.score(projects: [], segments: [tagged], now: now)
        checkEqual(inferred.first?.isInferred, true, "synthesized tag project")
        checkEqual(inferred.first?.deepWorkDuration, 0, "does not fabricate 40% deep work")
        checkEqual(inferred.first?.momentum, 0, "does not fabricate 40% momentum")
        checkEqual(inferred.first?.sessionCount, 1, "counts real tagged sessions")

        let goProject = ProjectDefinition(name: "Go", keywords: ["go"])
        check(!ProjectScorer.matches(goProject, segment: tagged), "token boundary stops 'Go' matching 'Google'")
    }

    // MARK: - Store durability, multi-day idle, focus sessions, report overwrite

    await runTest("store: valid 36-hour closed idle segment survives reload") {
        let dir = TestSupport.makeStoreDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ActivityStore(directory: dir)
        let start = TestSupport.date(2026, 9, 4, 18)
        let idle = ActivitySegment(
            startAt: start,
            endAt: start.addingTimeInterval(36 * 3600),
            lastObservedAt: start.addingTimeInterval(36 * 3600),
            appName: "Idle",
            bundleIdentifier: "lumen.idle",
            windowTitle: "Away",
            isIdle: true,
            category: .other,
            sessionKind: .idle
        )
        try await store.insert(idle)
        try await store.flush()

        let reloaded = ActivityStore(directory: dir)
        let loaded = try await reloaded.allSegments()
        checkEqual(loaded.map(\.id), [idle.id], "36-hour closed idle row preserved across reload")
    }

    await runTest("store: healthy file flushes independently while another file is failing") {
        let dir = TestSupport.makeStoreDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ActivityStore(directory: dir)
        try await store.loadIfNeeded()
        // Block segments.json with a directory so flushing segments fails and enters retry backoff.
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("segments.json"), withIntermediateDirectories: true)
        try await store.insert(TestSupport.segment(from: Date().addingTimeInterval(-60), to: Date()))
        do { try await store.flush() } catch {}

        // Now write a healthy file (tags.json); it must flush on the 3s healthy schedule, not wait 60s.
        try await store.upsertTag(name: "urgent")
        let deadline = Date().addingTimeInterval(6)
        var tagSaved = false
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: dir.appendingPathComponent("tags.json").path) {
                tagSaved = true
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        check(tagSaved, "healthy file flushes without waiting behind failing file retry backoff")
    }

    await runTest("focus & goals: atomic single active focus session and clamped goal target") {
        let store = TestSupport.makeStore()
        let defaults = UserDefaults(suiteName: "lumen-focus-\(UUID().uuidString)")!
        let engine = BehaviourEngine(store: store, defaults: defaults)
        defer { engine.stop() }

        async let first: Void = engine.startFocusSession(title: "One", durationMinutes: 25)
        async let second: Void = engine.startFocusSession(title: "Two", durationMinutes: 25)
        _ = await (first, second)

        let activeSessions = try await store.allFocusSessions().filter { $0.status == .active }
        checkEqual(activeSessions.count, 1, "concurrent starts produce at most one active session")

        await engine.endFocusSession()
        let remainingActive = try await store.allFocusSessions().filter { $0.status == .active }
        check(remainingActive.isEmpty, "ending focus leaves no hidden active session")

        let outOfRangeGoal = CreationGoal(title: "Focus", metric: .focusScore, targetValue: 180)
        await engine.saveGoal(outOfRangeGoal)
        let savedGoal = try await store.allGoals().first { $0.id == outOfRangeGoal.id }
        checkEqual(savedGoal?.targetValue, 100, "out-of-range focus score target clamped to 100")
    }

    await runTest("reports: generateReport refuses to overwrite saved snapshot after retention prunes sessions") {
        let dir = TestSupport.makeStoreDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ActivityStore(directory: dir)
        let defaults = UserDefaults(suiteName: "lumen-reports-\(UUID().uuidString)")!
        let appState = AppState(store: store, defaults: defaults)

        let oldDay = Calendar.current.date(byAdding: .day, value: -45, to: Calendar.current.startOfDay(for: .now))!
        try await store.insert(TestSupport.segment(from: oldDay.addingTimeInterval(3600), to: oldDay.addingTimeInterval(4500)))
        let initial = await appState.generateReport(for: oldDay)
        checkEqual(initial?.activeSeconds, 900, "initial saved report records 900s")

        _ = try await store.pruneSegments(olderThan: 30)
        let afterPrune = await appState.generateReport(for: oldDay)
        checkEqual(afterPrune?.activeSeconds, 900, "saved report preserved instead of overwritten with 0s")
        let persisted = try await store.snapshot(on: oldDay)
        checkEqual(persisted?.activeSeconds, 900, "stored snapshot still has 900s")
    }

    await runTest("dates: DayPickerBar shifts yesterday to today regardless of launch time-of-day and AppState rolls over midnight") {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let yesterdayEvening = TestSupport.date(2026, 9, 1, 19, 30, calendar: cal)
        let todayMorning = TestSupport.date(2026, 9, 2, 8, 15, calendar: cal)
        let shifted = DayPickerBar.shiftedDay(from: yesterdayEvening, by: 1, now: todayMorning, calendar: cal)
        check(shifted != nil && cal.isDate(shifted!, inSameDayAs: todayMorning), "next arrow advances from yesterday evening to today morning")
        check(DayPickerBar.shiftedDay(from: todayMorning, by: 1, now: todayMorning, calendar: cal) == nil, "next arrow blocks future date")

        let store = TestSupport.makeStore()
        let defaults = UserDefaults(suiteName: "lumen-dates-\(UUID().uuidString)")!
        let appState = AppState(store: store, defaults: defaults)
        appState.selectDay(yesterdayEvening, calendar: cal, now: yesterdayEvening)
        check(appState.followsToday, "selecting today enables follow-today")
        appState.rolloverDayIfNeeded(calendar: cal, now: todayMorning)
        check(cal.isDate(appState.selectedDay, inSameDayAs: todayMorning), "followsToday rolls over at midnight")
    }

    // MARK: - Backup allowlist, multi-Mac isolation, rotation rollback, gate isolation, DST

    await runTest("backup: extra subdirectories and corrupt files in live dir do not break self-restore") {
        let root = TestSupport.makeStoreDirectory()
        let live = root.appendingPathComponent("live")
        let target = root.appendingPathComponent("drive")
        let fm = FileManager.default
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let store = ActivityStore(directory: live)
        try await store.insert(TestSupport.segment(from: .now.addingTimeInterval(-120), to: .now, notes: "clean"))
        try await store.flush()
        // Plant an extraneous subdirectory and a quarantined corrupt file inside live dir.
        try fm.createDirectory(at: live.appendingPathComponent("extraneous-dir"), withIntermediateDirectories: true)
        try Data("garbage".utf8).write(to: live.appendingPathComponent("segments.json.corrupt-123"))

        let archive = try await BackupService().createBackup(store: store, destination: target, liveDirectory: live)
        let extracted = root.appendingPathComponent("extracted")
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", archive.path, extracted.path]
        try unzip.run()
        unzip.waitUntilExit()
        checkEqual(unzip.terminationStatus, 0, "archive extracts")
        let snapshot = extracted.appendingPathComponent("Lumen")
        try ActivityStore.validateBackup(at: snapshot)
        let entries = Set(try fm.contentsOfDirectory(atPath: snapshot.path))
        check(!entries.contains("extraneous-dir"), "extraneous subdirectory excluded from backup")
        check(!entries.contains("segments.json.corrupt-123"), "corrupt quarantine file excluded from backup")
    }

    await runTest("backup: two independent Macs sharing one destination never overwrite each other") {
        let root = TestSupport.makeStoreDirectory()
        let liveA = root.appendingPathComponent("liveA")
        let liveB = root.appendingPathComponent("liveB")
        let sharedDrive = root.appendingPathComponent("drive")
        let fm = FileManager.default
        try fm.createDirectory(at: sharedDrive, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let storeA = ActivityStore(directory: liveA)
        let storeB = ActivityStore(directory: liveB)
        try await storeA.insert(TestSupport.segment(from: .now.addingTimeInterval(-300), to: .now, notes: "from Mac A"))
        try await storeB.insert(TestSupport.segment(from: .now.addingTimeInterval(-300), to: .now, notes: "from Mac B"))

        let serviceA = BackupService()
        let serviceB = BackupService()
        let archiveA = try await serviceA.createBackup(store: storeA, destination: sharedDrive, liveDirectory: liveA)
        _ = try await serviceB.createBackup(store: storeB, destination: sharedDrive, liveDirectory: liveB)
        let archiveB2 = try await serviceB.createBackup(store: storeB, destination: sharedDrive, liveDirectory: liveB)

        check(archiveA.deletingLastPathComponent() != archiveB2.deletingLastPathComponent(), "distinct series folders per store")
        check(fm.fileExists(atPath: archiveA.path), "Mac A backup survives two rotations from Mac B")
        check(fm.fileExists(atPath: archiveB2.path), "Mac B backup exists")
    }

    await runTest("backup: rotation rollback preserves current and previous on move failure") {
        let root = TestSupport.makeStoreDirectory()
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let current = root.appendingPathComponent(BackupService.currentName)
        let previous = root.appendingPathComponent(BackupService.previousName)
        let stagedOld = root.appendingPathComponent(".previous.old")
        let missingPartial = root.appendingPathComponent(".missing.partial")
        try Data("current-v2".utf8).write(to: current)
        try Data("previous-v1".utf8).write(to: previous)

        var threw = false
        do {
            try BackupService.rotateInPlace(
                partial: missingPartial,
                current: current,
                previous: previous,
                stagedOldPrevious: stagedOld,
                fileManager: fm
            )
        } catch {
            threw = true
        }
        check(threw, "missing partial triggers rollback")
        checkEqual(try Data(contentsOf: current), Data("current-v2".utf8), "current rolled back intact")
        checkEqual(try Data(contentsOf: previous), Data("previous-v1".utf8), "previous rolled back intact")
        check(!fm.fileExists(atPath: stagedOld.path), "staged old previous restored")
    }

    await runTest("backup: destination-scoped gate lets local work proceed while Drive key is hung") {
        let gate = BlockingWorkGate()
        do {
            _ = try await gate.run(key: "drive:GoogleDrive-stuck@example.com", timeout: 0.15) {
                Thread.sleep(forTimeInterval: 0.8)
            }
            check(false, "hung Drive call times out")
        } catch BackupError.destinationUnresponsive {
            check(true, "hung Drive call timed out")
        }
        // Unrelated destination key must NOT be blocked by the hung Drive key.
        let localResult = try await gate.run(key: "path:/tmp/local", timeout: 2.0) { 99 }
        checkEqual(localResult, 99, "unrelated destination succeeds while another key is hung")
    }

    await runTest("backup: daily nextBackupDate respects 25-hour DST fall-back day and cancelPending removes restore") {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        // Nov 1, 2026 is a 25-hour fall-back day in Los Angeles.
        let dstDay = TestSupport.date(2026, 11, 1, 10, 0, calendar: cal)
        let next = BackupController.nextBackupDate(
            automaticEnabled: true,
            hasFolder: true,
            lastBackup: dstDay,
            frequency: .daily,
            calendar: cal
        )
        let expectedMidnight = TestSupport.date(2026, 11, 2, 0, 0, calendar: cal)
        checkEqual(next, expectedMidnight, "daily next backup lands on next calendar midnight, not 23:00")

        let root = TestSupport.makeStoreDirectory()
        let live = root.appendingPathComponent("Lumen")
        let snapshot = root.appendingPathComponent("snap")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ActivityStore(directory: live)
        try await store.insert(TestSupport.segment(from: .now.addingTimeInterval(-60), to: .now))
        try await store.copyBackupSnapshot(to: snapshot)
        try BackupRestore.stage(from: snapshot, live: live)
        check(FileManager.default.fileExists(atPath: BackupRestore.pendingDirectory(for: live).path), "restore staged")
        try BackupRestore.cancelPending(live: live)
        check(!FileManager.default.fileExists(atPath: BackupRestore.pendingDirectory(for: live).path), "pending restore cancelled cleanly")
    }
}

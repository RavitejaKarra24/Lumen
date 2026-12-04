import Foundation
@testable import LumenKit

@MainActor
func runFeatureUpgradeTests() async {
    await runTest("custom classification rules override heuristics and reclassify segments") {
        let store = TestSupport.makeStore()
        let start = TestSupport.date(2026, 12, 4, 10, 0)
        let end = TestSupport.date(2026, 12, 4, 10, 30)

        let ytSegment = TestSupport.segment(
            from: start,
            to: end,
            appName: "Safari",
            bundleIdentifier: "com.apple.Safari",
            windowTitle: "Funny cat compilation",
            urlString: "https://youtube.com/watch?v=abc",
            domain: "youtube.com",
            category: .entertainment,
            sessionKind: .distraction
        )
        try await store.insert(ytSegment)

        let rule = ClassificationRule(
            name: "Work YouTube",
            target: .domain,
            pattern: "youtube.com",
            category: .learning,
            sessionKind: .learning
        )
        try await store.upsertClassificationRule(rule)

        let classified = SessionClassifier.classify(ytSegment, extractTopics: false, rules: [rule])
        checkEqual(classified.category, .learning, "rule overrides category")
        checkEqual(classified.kind, .learning, "rule overrides session kind")

        // Disabled rule must not match.
        var disabledRule = rule
        disabledRule.isEnabled = false
        let fallback = SessionClassifier.classify(ytSegment, extractTopics: false, rules: [disabledRule])
        checkEqual(fallback.kind, .distraction, "disabled rule falls back to heuristics")

        // Reclassify persisted day segments.
        let (dayStart, dayEnd) = AnalyticsService.dayInterval(for: start)
        let count = try await store.reclassifySegments(from: dayStart, to: dayEnd)
        checkEqual(count, 1, "reclassify updated 1 segment")
        let updated = try await store.segment(id: ytSegment.id)
        checkEqual(updated?.category, .learning, "persisted category updated")
        checkEqual(updated?.sessionKind, .learning, "persisted sessionKind updated")
    }

    await runTest("privacy exclusion rules match apps/domains and prioritize ignoreCompletely") {
        let store = TestSupport.makeStore()
        try await store.upsertExclusionRule(
            PrivacyExclusionRule(target: .domain, pattern: "bank.example.com", mode: .appOnly)
        )
        try await store.upsertExclusionRule(
            PrivacyExclusionRule(target: .app, pattern: "1Password", mode: .ignoreCompletely)
        )

        let mode1 = try await store.matchingExclusion(
            bundleIdentifier: "com.apple.Safari",
            appName: "Safari",
            domain: "portal.bank.example.com"
        )
        checkEqual(mode1, .appOnly, "subdomain matches appOnly rule")

        let mode2 = try await store.matchingExclusion(
            bundleIdentifier: "com.1password.1password",
            appName: "1Password",
            domain: nil
        )
        checkEqual(mode2, .ignoreCompletely, "app matches ignoreCompletely")

        let mode3 = try await store.matchingExclusion(
            bundleIdentifier: "com.apple.dt.Xcode",
            appName: "Xcode",
            domain: nil
        )
        check(mode3 == nil, "non-matching app has nil exclusion")
    }

    await runTest("timeline editing: manual blocks, merge, bulk tag, delete, and tag rename") {
        let store = TestSupport.makeStore()
        let t1 = TestSupport.date(2026, 12, 4, 9, 0)
        let t2 = TestSupport.date(2026, 12, 4, 9, 20)
        let t3 = TestSupport.date(2026, 12, 4, 9, 25)
        let t4 = TestSupport.date(2026, 12, 4, 9, 45)

        let s1 = TestSupport.segment(from: t1, to: t2, appName: "Xcode", tags: ["alpha"], notes: "Part 1")
        let s2 = TestSupport.segment(from: t3, to: t4, appName: "Xcode", tags: ["beta"], notes: "Part 2")
        try await store.insert(s1)
        try await store.insert(s2)

        try await store.addTag("sprint", toSegmentIDs: [s1.id, s2.id])
        let merged = try await store.mergeSegments(ids: [s1.id, s2.id])
        check(merged != nil, "merge returns combined segment")
        checkEqual(merged?.startAt, t1, "merged start is earliest start")
        checkEqual(merged?.endAt, t4, "merged end is latest end")
        check(merged?.tags.contains("alpha") == true && merged?.tags.contains("beta") == true && merged?.tags.contains("sprint") == true, "merged preserves all tags")
        check(merged?.notes.contains("Part 1") == true && merged?.notes.contains("Part 2") == true, "merged combines notes")

        // Rename tag propagates to segments.
        let sprintTag = try await store.allTags().first { $0.name == "sprint" }
        check(sprintTag != nil, "bulk tag created TagDefinition")
        if let sprintTag {
            try await store.updateTag(id: sprintTag.id, name: "q4-sprint", colorHex: "#34C759")
            let refreshed = try await store.segment(id: merged!.id)
            check(refreshed?.tags.contains("q4-sprint") == true, "tag rename propagated to segment")
            check(refreshed?.tags.contains("sprint") == false, "old tag name removed from segment")
        }

        // Insert manual block.
        let manual = try await store.insertManualSegment(
            title: "Whiteboard architecture",
            startAt: TestSupport.date(2026, 12, 4, 14, 0),
            endAt: TestSupport.date(2026, 12, 4, 14, 45),
            category: .design,
            sessionKind: .creation,
            tags: ["planning"],
            notes: "Mapped modules"
        )
        check(manual.isManual, "manual block flagged isManual")
        checkEqual(manual.bundleIdentifier, "lumen.manual", "manual block bundle id")

        // Append quick note.
        try await store.appendNote("Follow up tomorrow", to: manual.id)
        let noted = try await store.segment(id: manual.id)
        check(noted?.notes.contains("Follow up tomorrow") == true, "quick note appended")

        // Delete segment.
        try await store.deleteSegments(ids: [manual.id])
        let afterDelete = try await store.segment(id: manual.id)
        check(afterDelete == nil, "deleted segment removed")
    }

    await runTest("multi-day period analytics, 7-day baseline, weekly digest, and global search") {
        let store = TestSupport.makeStore()
        // Populate 3 days: Dec 2, Dec 3, Dec 4
        let d2Start = TestSupport.date(2026, 12, 2, 10, 0)
        let d2End = TestSupport.date(2026, 12, 2, 11, 0)
        let d3Start = TestSupport.date(2026, 12, 3, 10, 0)
        let d3End = TestSupport.date(2026, 12, 3, 11, 0)
        let d4Start = TestSupport.date(2026, 12, 4, 10, 0)
        let d4End = TestSupport.date(2026, 12, 4, 12, 0)

        try await store.insert(TestSupport.segment(from: d2Start, to: d2End, appName: "Xcode", notes: "Initial setup"))
        try await store.insert(TestSupport.segment(from: d3Start, to: d3End, appName: "Xcode", notes: "Deep work session"))
        try await store.insert(TestSupport.segment(from: d4Start, to: d4End, appName: "Xcode", notes: "Shipped Charts & Search"))

        let week = try await store.periodAnalytics(range: .week, anchorDay: d4Start)
        checkEqual(week.dayCount, 7, "week range has 7 days")
        checkEqual(week.dailyRollups.count, 7, "daily rollups populated for all 7 days")
        checkEqual(Int(week.activeDuration), 4 * 3600, "week sums all 4 active hours")

        let dayPeriod = try await store.periodAnalytics(range: .day, anchorDay: d4Start)
        check(dayPeriod.sevenDayBaseline != nil, "day period computes 7-day baseline")
        checkEqual(dayPeriod.sevenDayBaseline?.sampleDays, 2, "baseline uses 2 prior active days")
        checkEqual(dayPeriod.sevenDayBaseline?.activeDeltaPercent(current: 2 * 3600), 100, "2h vs 1h baseline is +100%")

        let digest = ReportGenerator.periodMarkdown(for: week)
        check(digest.contains("# Lumen 7-Day Digest"), "weekly digest heading present")
        check(digest.contains("## Day-by-Day"), "weekly digest table present")

        let searchHits = try await store.search(query: "Charts Search")
        checkEqual(searchHits.segments.count, 1, "multi-token search finds matching note across days")
        checkEqual(searchHits.segments.first?.notes, "Shipped Charts & Search", "matched exact segment")
    }

    await runTest("timed pause expiry, localhost LLM validation, and semver update check") {
        let suiteName = "lumen.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = AppState(store: TestSupport.makeStore(), defaults: defaults)
        state.pauseTracking(for: 600)
        check(state.isTrackingPaused, "timed pause sets isTrackingPaused")
        check(state.pausedUntil != nil, "timed pause stores pausedUntil")

        // Before expiry: stays paused.
        state.checkTimedPauseExpiry(now: Date.now.addingTimeInterval(60))
        check(state.isTrackingPaused, "still paused before expiry")

        // After expiry: auto-resumes.
        state.checkTimedPauseExpiry(now: Date.now.addingTimeInterval(700))
        check(!state.isTrackingPaused, "auto-resumes after expiry")
        check(state.pausedUntil == nil, "clears pausedUntil after resume")
        state.shutdownServices()

        // Local LLM endpoint validator rejects non-localhost hosts.
        check(LocalLLMService.validatedLocalEndpoint("http://127.0.0.1:11434") != nil, "accepts 127.0.0.1")
        check(LocalLLMService.validatedLocalEndpoint("http://localhost:11434") != nil, "accepts localhost")
        check(LocalLLMService.validatedLocalEndpoint("https://api.openai.com") == nil, "rejects remote host")
        check(LocalLLMService.validatedLocalEndpoint("http://192.168.1.5:11434") == nil, "rejects LAN host")

        // Semver checks.
        check(UpdateChecker.isNewer("0.8.0", than: "0.7.0"), "0.8.0 > 0.7.0")
        check(UpdateChecker.isNewer("1.0.0", than: "0.9.9"), "1.0.0 > 0.9.9")
        check(!UpdateChecker.isNewer("0.7.0", than: "0.7.0"), "equal versions not newer")
        check(!UpdateChecker.isNewer("0.6.9", than: "0.7.0"), "older version not newer")
    }

    await runTest("encrypted backup round-trip and restore staging") {
        let secret = "correct-horse-battery-staple"
        let sample = Data("Lumen private history payload".utf8)
        let encrypted = try BackupCrypto.encrypt(sample, passphrase: secret)
        let decrypted = try BackupCrypto.decrypt(encrypted, passphrase: secret)
        checkEqual(decrypted, sample, "AES-GCM encrypt/decrypt round-trip matches")

        var wrongPassThrew = false
        do {
            _ = try BackupCrypto.decrypt(encrypted, passphrase: "wrong-passphrase")
        } catch {
            wrongPassThrew = true
        }
        check(wrongPassThrew, "wrong passphrase fails decryption")

        // End-to-end encrypted backup & stageEncrypted restore.
        let store = TestSupport.makeStore()
        try await store.insert(TestSupport.segment(
            from: TestSupport.date(2026, 12, 4, 10, 0),
            to: TestSupport.date(2026, 12, 4, 10, 30),
            appName: "Xcode"
        ))
        let backupDest = TestSupport.makeStoreDirectory()
        try FileManager.default.createDirectory(at: backupDest, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: backupDest) }

        let service = BackupService()
        let published = try await service.createBackup(
            store: store,
            destination: backupDest,
            passphrase: secret
        )
        check(published.pathExtension == BackupCrypto.fileExtension, "encrypted backup uses .lumenbackup extension")
        check(BackupCrypto.isEncryptedFile(published), "published file has encrypted magic header")

        let restoreTarget = TestSupport.makeStoreDirectory().appendingPathComponent("LiveLumen", isDirectory: true)
        try FileManager.default.createDirectory(at: restoreTarget.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: restoreTarget.deletingLastPathComponent()) }

        try BackupRestore.stageEncrypted(from: published, passphrase: secret, live: restoreTarget)
        _ = try BackupRestore.applyIfPending(live: restoreTarget)

        let restoredStore = ActivityStore(directory: restoreTarget)
        let restoredSegments = try await restoredStore.allSegments()
        checkEqual(restoredSegments.count, 1, "restored encrypted backup preserves segments")
        checkEqual(restoredSegments.first?.appName, "Xcode", "restored segment matches")
    }
}

import Foundation

/// On-disk Codable store (no SwiftData — works with Command Line Tools only).
actor ActivityStore {
    static let shared = ActivityStore()

    private(set) var segments: [ActivitySegment] = []
    private(set) var tags: [TagDefinition] = []
    private(set) var snapshots: [DailySnapshot] = []
    private(set) var contents: [ContentArtifact] = []
    private(set) var insightRecords: [InsightRecord] = []
    private(set) var goals: [CreationGoal] = []
    private(set) var projects: [ProjectDefinition] = []
    private(set) var warnings: [BehaviourWarning] = []
    private(set) var focusSessions: [FocusSession] = []
    private var dismissedInsightKeys: Set<String> = []
    private(set) var mutedTopics: Set<String> = []
    private(set) var classificationRules: [ClassificationRule] = []
    private(set) var exclusionRules: [PrivacyExclusionRule] = []
    private(set) var installationID: String = ""

    static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Lumen", isDirectory: true)
    }

    /// Files the store owns. Writes are coalesced per file and backups only
    /// copy this allowlist plus `store-meta.json`.
    private enum StoreFile: String, CaseIterable {
        case segments = "segments.json"
        case tags = "tags.json"
        case snapshots = "snapshots.json"
        case contents = "content.json"
        case insights = "insights.json"
        case goals = "goals.json"
        case projects = "projects.json"
        case warnings = "warnings.json"
        case focusSessions = "focus-sessions.json"
        case dismissedInsights = "dismissed-insights.json"
        case mutedTopics = "muted-topics.json"
        case rules = "rules.json"
        case exclusions = "exclusions.json"
    }

    /// Bumped on every mutation of a segment. Callers that derive a write from an
    /// earlier read pass the revision they saw, and the store drops the write when
    /// the row has changed since — analysis results never clobber fresher data.
    private var segmentRevisions: [UUID: Int] = [:]

    struct SegmentSnapshot: Sendable {
        var segment: ActivitySegment
        var revision: Int
    }

    /// Classifier-owned fields, applied without touching tags, notes, or timestamps.
    struct ClassificationPatch: Sendable {
        var id: UUID
        var category: ActivityCategory
        var sessionKind: SessionKind
        var topics: [String]
    }

    /// How well saving to disk is doing, for surfacing in the UI.
    struct PersistenceHealth: Sendable, Equatable {
        var lastError: String?
        var lastErrorAt: Date?
        var failedFileNames: [String]
        var lastSuccessfulFlushAt: Date?
        var quarantineNotices: [String] = []
    }

    struct RetentionImpact: Sendable, Equatable {
        var segmentsCount: Int
        var contentCount: Int
        var insightsCount: Int
        var focusSessionsCount: Int
        var warningsCount: Int

        var totalAffected: Int {
            segmentsCount + contentCount + insightsCount + focusSessionsCount + warningsCount
        }
    }

    /// The recorder touches the open segment periodically. Rewriting the whole
    /// history on each touch makes long-lived installs crawl, so writes are
    /// batched and flushed on a short delay instead.
    private static let flushDelay: Duration = .seconds(3)

    nonisolated let directory: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private var loaded = false
    private var dirtyFiles: Set<StoreFile> = []
    private var failedFiles: Set<StoreFile> = []
    private var healthyFlushTask: Task<Void, Never>?
    private var retryFlushTask: Task<Void, Never>?
    private var flushRetryCount = 0
    private(set) var persistenceHealth = PersistenceHealth(
        lastError: nil,
        lastErrorAt: nil,
        failedFileNames: [],
        lastSuccessfulFlushAt: nil,
        quarantineNotices: []
    )

    /// Bump when the on-disk layout changes. A store written by a newer Lumen is
    /// refused instead of misdecoded into garbage.
    private static let schemaVersion = 1
    private static let metaFileName = "store-meta.json"

    private struct StoreMeta: Codable {
        var schemaVersion: Int
        var writtenAt: Date
        var installationID: String?
    }

    init(directory: URL? = nil) {
        if let directory {
            self.directory = directory
        } else {
            self.directory = Self.defaultDirectory
        }
        encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
    }

    func loadIfNeeded() throws {
        guard !loaded else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try checkSchemaVersion()
        // Each file is read independently: one malformed file is quarantined for
        // inspection instead of preventing recording and analytics from starting.
        segments = try read([ActivitySegment].self, from: .segments) ?? []
        tags = try read([TagDefinition].self, from: .tags) ?? []
        snapshots = try read([DailySnapshot].self, from: .snapshots) ?? []
        contents = try read([ContentArtifact].self, from: .contents) ?? []
        insightRecords = try read([InsightRecord].self, from: .insights) ?? []
        goals = try read([CreationGoal].self, from: .goals) ?? []
        projects = try read([ProjectDefinition].self, from: .projects) ?? []
        warnings = try read([BehaviourWarning].self, from: .warnings) ?? []
        focusSessions = try read([FocusSession].self, from: .focusSessions) ?? []
        dismissedInsightKeys = try read(Set<String>.self, from: .dismissedInsights) ?? []
        mutedTopics = try read(Set<String>.self, from: .mutedTopics) ?? []
        classificationRules = try read([ClassificationRule].self, from: .rules) ?? []
        exclusionRules = try read([PrivacyExclusionRule].self, from: .exclusions) ?? []
        segmentRevisions = [:]
        for segment in segments { segmentRevisions[segment.id] = 1 }

        var mutatedSegments = false
        // Preserve valid multi-day idle history instead of deleting closed rows >24h.
        // Only repair impossible inverted timestamps and close crash-orphaned open rows.
        for index in segments.indices {
            if let endAt = segments[index].endAt {
                if endAt < segments[index].startAt {
                    segments[index].endAt = segments[index].startAt
                    mutatedSegments = true
                }
            } else {
                let observed = segments[index].lastObservedAt ?? segments[index].startAt
                segments[index].endAt = max(segments[index].startAt, observed)
                mutatedSegments = true
            }
        }
        if mutatedSegments { persistSegments() }

        // Recover legacy duplicate active focus sessions: keep only the newest active row.
        let activeIndices = focusSessions.indices.filter { focusSessions[$0].status == .active }
        if activeIndices.count > 1 {
            let sorted = activeIndices.sorted { focusSessions[$0].startAt < focusSessions[$1].startAt }
            let newestIndex = sorted.last!
            let newestStart = focusSessions[newestIndex].startAt
            for index in sorted.dropLast() {
                focusSessions[index].status = .endedEarly
                let fallbackEnd = min(focusSessions[index].scheduledEndAt, newestStart)
                focusSessions[index].endAt = max(focusSessions[index].startAt, fallbackEnd)
            }
            persistFocusSessions()
        }

        loaded = true
    }

    /// Stable per-store identifier used to isolate each Mac's backup series.
    func storeInstallationID() throws -> String {
        try loadIfNeeded()
        return installationID
    }

    /// Refuses to open a store written by a newer schema instead of misreading it.
    private func checkSchemaVersion() throws {
        let url = directory.appendingPathComponent(Self.metaFileName)
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            let newID = UUID().uuidString.lowercased()
            let meta = StoreMeta(schemaVersion: Self.schemaVersion, writtenAt: .now, installationID: newID)
            try encoder.encode(meta).write(to: url, options: [.atomic])
            installationID = newID
            return
        }
        var meta = try decoder.decode(StoreMeta.self, from: data)
        guard meta.schemaVersion <= Self.schemaVersion else {
            throw StoreError.newerSchema(
                onDisk: meta.schemaVersion,
                supported: Self.schemaVersion
            )
        }
        if let existing = meta.installationID, !existing.isEmpty {
            installationID = existing
        } else {
            let newID = UUID().uuidString.lowercased()
            meta.installationID = newID
            meta.writtenAt = .now
            // Best-effort upgrade of legacy metadata without breaking read-only fixtures.
            try? encoder.encode(meta).write(to: url, options: [.atomic])
            installationID = newID
        }
    }

    enum StoreError: LocalizedError {
        case newerSchema(onDisk: Int, supported: Int)

        var errorDescription: String? {
            switch self {
            case let .newerSchema(onDisk, supported):
                "This data folder was written by a newer version of Lumen (schema \(onDisk), supported \(supported)). Update the app instead of editing these files."
            }
        }
    }

    // MARK: - Segments

    func allSegments() throws -> [ActivitySegment] {
        try loadIfNeeded()
        return segments
    }

    func openSegment() throws -> ActivitySegment? {
        try loadIfNeeded()
        return segments.last(where: { $0.endAt == nil })
    }

    /// Half-open interval `[start, end)`: a closed segment ending at exact
    /// midnight (`endAt == start`) has zero overlap and is excluded.
    func segments(from start: Date, to end: Date, now: Date = .now) throws -> [ActivitySegment] {
        try loadIfNeeded()
        return segments
            .filter { Self.overlaps($0, start: start, end: end, now: now) }
            .sorted { $0.startAt < $1.startAt }
    }

    nonisolated static func overlaps(_ segment: ActivitySegment, start: Date, end: Date, now: Date = .now) -> Bool {
        guard segment.startAt < end else { return false }
        if let segEnd = segment.endAt {
            return segEnd > start
        }
        // Open segment overlaps [start, end) when its active span reaches past `start`
        // (or it just started at `start`).
        return max(segment.startAt, now) > start || segment.startAt >= start
    }

    func insert(_ segment: ActivitySegment) throws {
        try loadIfNeeded()
        segments.append(segment)
        segmentRevisions[segment.id] = 1
        persistSegments()
    }

    func segment(id: UUID) throws -> ActivitySegment? {
        try loadIfNeeded()
        return segments.first(where: { $0.id == id })
    }

    /// The segment together with its mutation counter, so a later write derived
    /// from this snapshot can be dropped when the row has moved on.
    func segmentSnapshot(id: UUID) throws -> SegmentSnapshot? {
        try loadIfNeeded()
        guard let segment = segments.first(where: { $0.id == id }) else { return nil }
        return SegmentSnapshot(segment: segment, revision: segmentRevisions[id] ?? 0)
    }

    func allSegmentRevisions() throws -> [UUID: Int] {
        try loadIfNeeded()
        return segmentRevisions
    }

    /// Recorder-owned fields only: window title/URL drift, the crash-recovery
    /// heartbeat, and the live reclassification. Tags, notes, and recording
    /// timestamps are never touched, so a concurrent edit cannot be overwritten.
    func applyRecordingTouch(
        id: UUID,
        windowTitle: String,
        urlString: String?,
        domain: String?,
        lastObservedAt: Date?,
        category: ActivityCategory,
        sessionKind: SessionKind,
        topics: [String]
    ) throws {
        try loadIfNeeded()
        guard let index = segments.firstIndex(where: { $0.id == id }) else { return }
        var segment = segments[index]
        var changed = false
        if segment.windowTitle != windowTitle { segment.windowTitle = windowTitle; changed = true }
        if segment.urlString != urlString { segment.urlString = urlString; changed = true }
        if segment.domain != domain { segment.domain = domain; changed = true }
        if let lastObservedAt, segment.lastObservedAt != lastObservedAt {
            segment.lastObservedAt = lastObservedAt
            changed = true
        }
        if segment.category != category { segment.category = category; changed = true }
        if segment.sessionKind != sessionKind { segment.sessionKind = sessionKind; changed = true }
        if segment.topics != topics { segment.topics = topics; changed = true }
        guard changed else { return }
        segments[index] = segment
        bumpRevision(id)
        persistSegments()
    }

    /// Heartbeat for an already-idle or unchanged open row. Deliberately does not
    /// bump the revision: polling adds no classification evidence.
    func updateObservation(id: UUID, at date: Date) throws {
        try loadIfNeeded()
        guard let index = segments.firstIndex(where: { $0.id == id }) else { return }
        guard segments[index].lastObservedAt != date else { return }
        segments[index].lastObservedAt = date
        persistSegments()
    }

    /// Applies classifier-owned fields in bulk. Patches whose segment changed
    /// since the caller's snapshot (revision mismatch) are skipped so stale
    /// analysis cannot overwrite fresher data; the next cycle recomputes them.
    func applyClassificationPatches(
        _ patches: [ClassificationPatch],
        expectedRevisions: [UUID: Int]
    ) throws {
        try loadIfNeeded()
        guard !patches.isEmpty else { return }
        var changed = false
        for patch in patches {
            guard let expected = expectedRevisions[patch.id],
                  segmentRevisions[patch.id] == expected,
                  let index = segments.firstIndex(where: { $0.id == patch.id })
            else { continue }
            var segment = segments[index]
            if segment.category != patch.category { segment.category = patch.category }
            if segment.sessionKind != patch.sessionKind { segment.sessionKind = patch.sessionKind }
            if segment.topics != patch.topics { segment.topics = patch.topics }
            if segment != segments[index] {
                segments[index] = segment
                bumpRevision(patch.id)
                changed = true
            }
        }
        if changed { persistSegments() }
    }

    /// Marks a capture attempt started. A no-op when the segment no longer exists.
    func setContentStatus(id: UUID, status: ContentStatus) throws {
        try loadIfNeeded()
        guard let index = segments.firstIndex(where: { $0.id == id }) else { return }
        guard segments[index].contentStatus != status else { return }
        segments[index].contentStatus = status
        bumpRevision(id)
        persistSegments()
    }

    /// Stores the outcome of a capture. Content status/summary are applied
    /// whenever the segment still exists; the reclassification is applied only
    /// when nothing changed while the request ran. Returns false when the
    /// segment was deleted meanwhile so the caller drops the captured content.
    func applyCaptureResult(
        id: UUID,
        contentStatus: ContentStatus,
        contentSummary: String?,
        classification: ClassificationPatch?,
        expectedRevision: Int
    ) throws -> Bool {
        try loadIfNeeded()
        guard let index = segments.firstIndex(where: { $0.id == id }) else { return false }
        var segment = segments[index]
        if segment.contentStatus != contentStatus { segment.contentStatus = contentStatus }
        if segment.contentSummary != contentSummary { segment.contentSummary = contentSummary }
        if let classification, segmentRevisions[id] == expectedRevision {
            segment.category = classification.category
            segment.sessionKind = classification.sessionKind
            segment.topics = classification.topics
        }
        if segment != segments[index] {
            segments[index] = segment
            bumpRevision(id)
            persistSegments()
        }
        return true
    }

    func closeSegment(id: UUID, at date: Date, minimumDuration: TimeInterval) throws {
        try loadIfNeeded()
        guard let index = segments.firstIndex(where: { $0.id == id }) else { return }
        let clampedEnd = max(segments[index].startAt, date)
        segments[index].endAt = clampedEnd
        segments[index].lastObservedAt = clampedEnd
        bumpRevision(id)
        if segments[index].duration < minimumDuration {
            let removedID = segments[index].id
            segments.remove(at: index)
            segmentRevisions[removedID] = nil
            let beforeCount = contents.count
            contents.removeAll { $0.segmentID == removedID }
            if contents.count != beforeCount {
                persistContents()
            }
        }
        persistSegments()
    }

    /// Reconciles closed active rows with the real inactivity boundary. Polling
    /// can close several rows after input stopped (for example as apps quit),
    /// so trimming only the latest one would still credit inactivity as work.
    func trimLastClosedSegment(to idleStart: Date) throws {
        try loadIfNeeded()
        var changed = false
        var removedIDs: Set<UUID> = []
        for index in segments.indices.reversed() {
            guard let endAt = segments[index].endAt,
                  !segments[index].isIdle, endAt > idleStart else { continue }
            if idleStart > segments[index].startAt {
                segments[index].endAt = idleStart
                segments[index].lastObservedAt = min(segments[index].lastObservedAt ?? idleStart, idleStart)
                bumpRevision(segments[index].id)
            } else {
                let removedID = segments[index].id
                segments.remove(at: index)
                segmentRevisions[removedID] = nil
                removedIDs.insert(removedID)
            }
            changed = true
        }
        if !removedIDs.isEmpty {
            let before = contents.count
            contents.removeAll { removedIDs.contains($0.segmentID) }
            if contents.count != before {
                persistContents()
            }
        }
        if changed { persistSegments() }
    }

    func deleteSegment(id: UUID) throws {
        try loadIfNeeded()
        let segBefore = segments.count
        segments.removeAll { $0.id == id }
        segmentRevisions[id] = nil
        if segments.count != segBefore { persistSegments() }
        let contentBefore = contents.count
        contents.removeAll { $0.segmentID == id }
        if contents.count != contentBefore { persistContents() }
    }

    /// Closes whatever segment is still open. Safe to call off the main actor,
    /// which matters during app termination.
    func closeOpenSegment(at date: Date, minimumDuration: TimeInterval) throws {
        try loadIfNeeded()
        guard let open = segments.last(where: { $0.endAt == nil }) else { return }
        try closeSegment(id: open.id, at: date, minimumDuration: minimumDuration)
    }

    // MARK: - Analysis

    /// Analyses one day off the main thread using a consistent half-open day interval.
    func analytics(for day: Date, calendar: Calendar = .current, now: Date = .now) throws -> DayAnalytics {
        try loadIfNeeded()
        let (start, end) = AnalyticsService.dayInterval(for: day, calendar: calendar)
        let daySegments = segments
            .filter { Self.overlaps($0, start: start, end: end, now: now) }
            .sorted { $0.startAt < $1.startAt }
        let daySessions = focusSessions.filter { session in
            let sessionEnd = min(session.endAt ?? now, session.scheduledEndAt)
            return session.startAt < end && sessionEnd > start
        }
        return AnalyticsService.analyze(
            segments: daySegments,
            focusSessions: daySessions,
            dayStart: start,
            dayEnd: end,
            now: now
        )
    }

    func periodAnalytics(
        range: AnalyticsRange,
        anchorDay: Date,
        customStart: Date? = nil,
        customEnd: Date? = nil,
        calendar: Calendar = .current,
        now: Date = .now
    ) throws -> PeriodAnalytics {
        try loadIfNeeded()
        return AnalyticsService.analyzePeriod(
            range: range,
            anchorDay: anchorDay,
            customStart: customStart,
            customEnd: customEnd,
            segments: segments,
            focusSessions: focusSessions,
            calendar: calendar,
            now: now
        )
    }

    struct BehaviourInputs: Sendable {
        var todayAnalytics: DayAnalytics
        var interests: [InterestSignal]
        var weekly: WeeklyPatternReport
        var projectScores: [ProjectScore]
        var recommendations: [BuildRecommendation]
        var deepWorkByDay: [Date: TimeInterval]
        var todayCreationMinutes: Double
        var todayLearningMinutes: Double
        var todayDistractionMinutes: Double
        var openSegment: ActivitySegment?
        var goals: [CreationGoal]
        var projects: [ProjectDefinition]
        var recentWarnings: [BehaviourWarning]
    }

    /// Lightweight immutable copy taken on the store actor so heavy analysis
    /// runs outside the actor without blocking recorder writes.
    struct BehaviourSourceSnapshot: Sendable {
        var segments: [ActivitySegment]
        var focusSessions: [FocusSession]
        var insightRecords: [InsightRecord]
        var goals: [CreationGoal]
        var projects: [ProjectDefinition]
        var recentWarnings: [BehaviourWarning]
    }

    func behaviourSourceSnapshot() throws -> BehaviourSourceSnapshot {
        try loadIfNeeded()
        return BehaviourSourceSnapshot(
            segments: segments,
            focusSessions: focusSessions,
            insightRecords: insightRecords,
            goals: goals.sorted { $0.createdAt < $1.createdAt },
            projects: projects.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending },
            recentWarnings: Array(warnings.sorted { $0.createdAt > $1.createdAt }.prefix(20))
        )
    }

    /// Snapshots raw state inside the store actor, then performs all weekly,
    /// project, interest, and streak computations off the actor.
    nonisolated func behaviourInputs(now: Date = .now, calendar: Calendar = .current) async throws -> BehaviourInputs {
        let source = try await behaviourSourceSnapshot()
        return await Task.detached(priority: .utility) {
            Self.computeBehaviourInputs(from: source, now: now, calendar: calendar)
        }.value
    }

    private nonisolated static func computeBehaviourInputs(
        from source: BehaviourSourceSnapshot,
        now: Date,
        calendar: Calendar
    ) -> BehaviourInputs {
        let (dayStart, dayEnd) = AnalyticsService.dayInterval(for: now, calendar: calendar)
        let todaySegments = source.segments
            .filter { overlaps($0, start: dayStart, end: dayEnd, now: now) }
            .sorted { $0.startAt < $1.startAt }
        let todaySessions = source.focusSessions.filter { session in
            let sessionEnd = min(session.endAt ?? now, session.scheduledEndAt)
            return session.startAt < dayEnd && sessionEnd > dayStart
        }
        let todayAnalytics = AnalyticsService.analyze(
            segments: todaySegments,
            focusSessions: todaySessions,
            dayStart: dayStart,
            dayEnd: dayEnd,
            now: now
        )

        func minutes(where predicate: (ActivitySegment) -> Bool) -> Double {
            todaySegments
                .filter(predicate)
                .reduce(0.0) {
                    $0 + AnalyticsService.clippedDuration(
                        $1,
                        dayStart: todayAnalytics.dayStart,
                        dayEnd: todayAnalytics.dayEnd,
                        now: now
                    )
                } / 60.0
        }

        let weekStart = calendar.date(byAdding: .day, value: -6, to: dayStart) ?? dayStart.addingTimeInterval(-6 * 86400)
        let weekSegments = source.segments.filter { overlaps($0, start: weekStart, end: dayEnd, now: now) }
        let interests = InterestDetector.detect(segments: weekSegments)

        let insightCutoff = calendar.date(byAdding: .day, value: -30, to: now) ?? .distantPast
        let openActions = source.insightRecords.filter {
            $0.kind == .actionItem && !$0.isCompleted && $0.createdAt >= insightCutoff
        }
        let openIdeas = source.insightRecords.filter {
            $0.kind == .idea && !$0.isCompleted && $0.createdAt >= insightCutoff
        }

        let deepWorkByDay = AnalyticsService.deepWorkSecondsByDay(
            segments: source.segments,
            focusSessions: source.focusSessions,
            calendar: calendar,
            now: now
        )

        let weekly = WeeklyPatternAnalyzer.analyze(
            segments: weekSegments,
            focusSessions: source.focusSessions,
            endingOn: now,
            interests: interests,
            calendar: calendar,
            now: now
        )
        let projectScores = ProjectScorer.score(
            projects: source.projects,
            segments: weekSegments,
            insights: source.insightRecords,
            now: now,
            calendar: calendar
        )
        let recommendations = NextBuildEngine.recommend(
            projectScores: projectScores,
            interests: interests,
            ideas: openIdeas,
            actions: openActions,
            weekly: weekly
        )

        return BehaviourInputs(
            todayAnalytics: todayAnalytics,
            interests: interests,
            weekly: weekly,
            projectScores: projectScores,
            recommendations: recommendations,
            deepWorkByDay: deepWorkByDay,
            todayCreationMinutes: minutes { $0.sessionKind == .creation || $0.sessionKind == .deepWork },
            todayLearningMinutes: minutes { $0.sessionKind == .learning || $0.sessionKind == .research },
            todayDistractionMinutes: minutes { $0.sessionKind == .distraction },
            openSegment: todaySegments.last(where: { $0.endAt == nil }),
            goals: source.goals,
            projects: source.projects,
            recentWarnings: source.recentWarnings
        )
    }

    func deepWorkSecondsByDay(calendar: Calendar = .current) throws -> [Date: TimeInterval] {
        try loadIfNeeded()
        return AnalyticsService.deepWorkSecondsByDay(
            segments: segments,
            focusSessions: focusSessions,
            calendar: calendar
        )
    }

    // MARK: - Retention

    /// Counts records that a retention window would remove, so the UI can ask
    /// for confirmation before deleting historical data.
    func retentionImpact(olderThan days: Int, calendar: Calendar = .current, now: Date = .now) throws -> RetentionImpact {
        try loadIfNeeded()
        guard days > 0 else {
            return RetentionImpact(segmentsCount: 0, contentCount: 0, insightsCount: 0, focusSessionsCount: 0, warningsCount: 0)
        }
        let cutoff = calendar.date(byAdding: .day, value: -days, to: calendar.startOfDay(for: now)) ?? Date.distantPast
        let doomedSegments = segments.filter { ($0.endAt ?? now) < cutoff }
        let doomedSegIDs = Set(doomedSegments.map(\.id))
        let liveIDs = Set(segments.map(\.id)).subtracting(doomedSegIDs)
        let doomedContentCount = contents.filter { !liveIDs.contains($0.segmentID) }.count
        let doomedInsightsCount = insightRecords.filter { $0.dayStart < cutoff && !$0.isPinned }.count
        let doomedSessionsCount = focusSessions.filter { session in
            guard session.status != .active else { return false }
            return (session.endAt ?? session.scheduledEndAt) < cutoff
        }.count
        let doomedWarningsCount = warnings.filter { $0.createdAt < cutoff }.count
        return RetentionImpact(
            segmentsCount: doomedSegments.count,
            contentCount: doomedContentCount,
            insightsCount: doomedInsightsCount,
            focusSessionsCount: doomedSessionsCount,
            warningsCount: doomedWarningsCount
        )
    }

    /// Deletes raw activity older than `days`. Saved reports are always kept so
    /// history stays readable after the raw segments are gone. Content,
    /// unpinned insights, finished focus sessions, warnings, and old dismissed
    /// insight keys for the removed window are cleaned up too — including orphans
    /// left by earlier deletes, even when no raw segment currently qualifies.
    @discardableResult
    func pruneSegments(olderThan days: Int, calendar: Calendar = .current, now: Date = .now) throws -> Int {
        try loadIfNeeded()
        guard days > 0 else { return 0 }
        let cutoff = calendar.date(byAdding: .day, value: -days, to: calendar.startOfDay(for: now))
            ?? Date.distantPast

        let doomed = segments.filter { ($0.endAt ?? now) < cutoff }
        if !doomed.isEmpty {
            let doomedIDs = Set(doomed.map(\.id))
            segments.removeAll { doomedIDs.contains($0.id) }
            for id in doomedIDs { segmentRevisions[id] = nil }
            persistSegments()
        }

        let liveIDs = Set(segments.map(\.id))
        let doomedContentIDs = Set(
            contents.filter { !liveIDs.contains($0.segmentID) }.map(\.id)
        )
        if !doomedContentIDs.isEmpty {
            contents.removeAll { doomedContentIDs.contains($0.id) }
            persistContents()
        }

        let doomedInsights = insightRecords.filter { $0.dayStart < cutoff && !$0.isPinned }
        if !doomedInsights.isEmpty {
            let doomedInsightIDs = Set(doomedInsights.map(\.id))
            insightRecords.removeAll { doomedInsightIDs.contains($0.id) }
            persistInsights()
        }

        let doomedSessions = focusSessions.filter { session in
            guard session.status != .active else { return false }
            return (session.endAt ?? session.scheduledEndAt) < cutoff
        }
        if !doomedSessions.isEmpty {
            let doomedSessionIDs = Set(doomedSessions.map(\.id))
            focusSessions.removeAll { doomedSessionIDs.contains($0.id) }
            persistFocusSessions()
        }

        let doomedWarnings = warnings.filter { $0.createdAt < cutoff }
        if !doomedWarnings.isEmpty {
            let doomedWarningIDs = Set(doomedWarnings.map(\.id))
            warnings.removeAll { doomedWarningIDs.contains($0.id) }
            persistWarnings()
        }

        let cutoffEpoch = Int(cutoff.timeIntervalSince1970)
        let beforeDismissed = dismissedInsightKeys.count
        dismissedInsightKeys = dismissedInsightKeys.filter { key in
            let parts = key.split(separator: "|")
            guard parts.count >= 3, let epoch = Int(parts[1]) else { return true }
            return epoch >= cutoffEpoch
        }
        if dismissedInsightKeys.count != beforeDismissed {
            persistDismissedInsightKeys()
        }

        return doomed.count
    }

    // MARK: - Tags

    func allTags() throws -> [TagDefinition] {
        try loadIfNeeded()
        return tags.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func upsertTag(name: String, colorHex: String = "#5B8DEF") throws {
        try loadIfNeeded()
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        if tags.contains(where: { $0.name.caseInsensitiveCompare(cleaned) == .orderedSame }) {
            return
        }
        tags.append(TagDefinition(name: cleaned, colorHex: colorHex))
        persistTags()
    }

    /// Atomic add: the tag is applied to the live row, never to a stale copy.
    func addTag(_ name: String, to segmentID: UUID) throws {
        try loadIfNeeded()
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        if let index = segments.firstIndex(where: { $0.id == segmentID }),
           !segments[index].tags.contains(where: { $0.caseInsensitiveCompare(cleaned) == .orderedSame }) {
            segments[index].tags.append(cleaned)
            bumpRevision(segmentID)
            persistSegments()
        }
        try upsertTag(name: cleaned)
    }

    /// Atomic remove, so an analysis write racing the removal cannot resurrect it.
    func removeTag(_ name: String, from segmentID: UUID) throws {
        try loadIfNeeded()
        guard let index = segments.firstIndex(where: { $0.id == segmentID }) else { return }
        let before = segments[index].tags
        segments[index].tags.removeAll { $0.caseInsensitiveCompare(name) == .orderedSame }
        if segments[index].tags != before {
            bumpRevision(segmentID)
            persistSegments()
        }
    }

    /// Sets the whole tag list on the live row (used by the timeline editor).
    func setTags(id: UUID, tags: [String]) throws {
        try loadIfNeeded()
        guard let index = segments.firstIndex(where: { $0.id == id }) else { return }
        guard segments[index].tags != tags else { return }
        segments[index].tags = tags
        bumpRevision(id)
        persistSegments()
    }

    func setNotes(id: UUID, notes: String) throws {
        try loadIfNeeded()
        guard let index = segments.firstIndex(where: { $0.id == id }) else { return }
        guard segments[index].notes != notes else { return }
        segments[index].notes = notes
        bumpRevision(id)
        persistSegments()
    }

    func deleteTag(id: UUID) throws {
        try loadIfNeeded()
        guard let tag = tags.first(where: { $0.id == id }) else { return }
        tags.removeAll { $0.id == id }
        var segmentsMutated = false
        for index in segments.indices {
            let before = segments[index].tags
            segments[index].tags.removeAll {
                $0.caseInsensitiveCompare(tag.name) == .orderedSame
            }
            if segments[index].tags != before {
                bumpRevision(segments[index].id)
                segmentsMutated = true
            }
        }
        persistTags()
        if segmentsMutated { persistSegments() }
    }

    func updateTag(id: UUID, name: String, colorHex: String) throws {
        try loadIfNeeded()
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        guard let index = tags.firstIndex(where: { $0.id == id }) else { return }
        let oldName = tags[index].name
        // Avoid duplicate tag names (other than self).
        if tags.enumerated().contains(where: { $0.offset != index && $0.element.name.caseInsensitiveCompare(cleaned) == .orderedSame }) {
            return
        }
        tags[index].name = cleaned
        tags[index].colorHex = colorHex
        persistTags()

        if oldName != cleaned {
            var segmentsMutated = false
            for segIdx in segments.indices {
                var replaced = false
                var nextTags: [String] = []
                for existing in segments[segIdx].tags {
                    if existing.caseInsensitiveCompare(oldName) == .orderedSame {
                        replaced = true
                        if !nextTags.contains(where: { $0.caseInsensitiveCompare(cleaned) == .orderedSame }) {
                            nextTags.append(cleaned)
                        }
                    } else if !nextTags.contains(where: { $0.caseInsensitiveCompare(existing) == .orderedSame }) {
                        nextTags.append(existing)
                    }
                }
                if replaced {
                    segments[segIdx].tags = nextTags
                    bumpRevision(segments[segIdx].id)
                    segmentsMutated = true
                }
            }
            if segmentsMutated { persistSegments() }
        }
    }

    // MARK: - Timeline Editing & Manual Blocks

    func deleteSegments(ids: Set<UUID>) throws {
        try loadIfNeeded()
        guard !ids.isEmpty else { return }
        let beforeCount = segments.count
        segments.removeAll { ids.contains($0.id) }
        guard segments.count != beforeCount else { return }
        for id in ids { segmentRevisions.removeValue(forKey: id) }
        persistSegments()

        let contentBefore = contents.count
        contents.removeAll { ids.contains($0.segmentID) }
        if contents.count != contentBefore { persistContents() }
    }

    /// Merges selected segments into a single combined segment spanning earliest start
    /// to latest end, combining tags, topics, and notes.
    @discardableResult
    func mergeSegments(ids: Set<UUID>) throws -> ActivitySegment? {
        try loadIfNeeded()
        let matching = segments
            .filter { ids.contains($0.id) && !$0.isIdle }
            .sorted { $0.startAt < $1.startAt }
        guard matching.count >= 2 else { return nil }

        // Pick dominant segment by longest duration for primary metadata.
        let primary = matching.max(by: { $0.duration < $1.duration }) ?? matching[0]
        let earliestStart = matching.map(\.startAt).min() ?? primary.startAt
        let hasOpen = matching.contains { $0.endAt == nil }
        let latestEnd: Date? = hasOpen ? nil : matching.compactMap(\.endAt).max()
        let latestObserved = matching.compactMap(\.lastObservedAt).max() ?? latestEnd ?? earliestStart

        var combinedTags: [String] = []
        for seg in matching {
            for tag in seg.tags where !combinedTags.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) {
                combinedTags.append(tag)
            }
        }
        var combinedTopics: [String] = []
        for seg in matching {
            for topic in seg.topics where !combinedTopics.contains(where: { $0.caseInsensitiveCompare(topic) == .orderedSame }) {
                combinedTopics.append(topic)
            }
        }
        let combinedNotes = matching
            .map { $0.notes.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")

        var merged = ActivitySegment(
            startAt: earliestStart,
            endAt: latestEnd,
            lastObservedAt: latestObserved,
            appName: primary.appName,
            bundleIdentifier: primary.bundleIdentifier,
            windowTitle: primary.windowTitle,
            urlString: primary.urlString,
            domain: primary.domain,
            isIdle: false,
            category: primary.category,
            notes: combinedNotes,
            tags: combinedTags,
            sessionKind: primary.sessionKind,
            topics: Array(combinedTopics.prefix(8)),
            contentStatus: primary.contentStatus,
            contentSummary: primary.contentSummary,
            isManual: matching.allSatisfy(\.isManual)
        )
        let classified = SessionClassifier.classify(merged, extractTopics: false, rules: classificationRules)
        merged.category = classified.category
        merged.sessionKind = classified.kind

        let removedIDs = Set(matching.map(\.id))
        segments.removeAll { removedIDs.contains($0.id) }
        for id in removedIDs { segmentRevisions.removeValue(forKey: id) }
        segments.append(merged)
        segments.sort { $0.startAt < $1.startAt }
        segmentRevisions[merged.id] = 1
        persistSegments()
        return merged
    }

    func addTag(_ name: String, toSegmentIDs ids: Set<UUID>) throws {
        try loadIfNeeded()
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, !ids.isEmpty else { return }
        var mutated = false
        for index in segments.indices where ids.contains(segments[index].id) {
            if !segments[index].tags.contains(where: { $0.caseInsensitiveCompare(cleaned) == .orderedSame }) {
                segments[index].tags.append(cleaned)
                bumpRevision(segments[index].id)
                mutated = true
            }
        }
        if mutated { persistSegments() }
        try upsertTag(name: cleaned)
    }

    @discardableResult
    func insertManualSegment(
        title: String,
        startAt: Date,
        endAt: Date,
        category: ActivityCategory,
        sessionKind: SessionKind,
        tags: [String] = [],
        notes: String = ""
    ) throws -> ActivitySegment {
        try loadIfNeeded()
        let safeEnd = max(endAt, startAt.addingTimeInterval(60))
        let cleanedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedTags = tags
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let segment = ActivitySegment(
            startAt: startAt,
            endAt: safeEnd,
            lastObservedAt: safeEnd,
            appName: cleanedTitle.isEmpty ? "Offline Block" : cleanedTitle,
            bundleIdentifier: "lumen.manual",
            windowTitle: cleanedTitle,
            isIdle: false,
            category: category,
            notes: notes.trimmingCharacters(in: .whitespacesAndNewlines),
            tags: cleanedTags,
            sessionKind: sessionKind,
            isManual: true
        )
        segments.append(segment)
        segments.sort { $0.startAt < $1.startAt }
        segmentRevisions[segment.id] = 1
        persistSegments()
        for tag in cleanedTags {
            try upsertTag(name: tag)
        }
        return segment
    }

    func appendNote(_ note: String, to segmentID: UUID) throws {
        try loadIfNeeded()
        let cleaned = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty,
              let index = segments.firstIndex(where: { $0.id == segmentID })
        else { return }
        let existing = segments[index].notes.trimmingCharacters(in: .whitespacesAndNewlines)
        segments[index].notes = existing.isEmpty ? cleaned : "\(existing)\n\(cleaned)"
        bumpRevision(segmentID)
        persistSegments()
    }

    // MARK: - Classification & Privacy Rules

    func allClassificationRules() throws -> [ClassificationRule] {
        try loadIfNeeded()
        return classificationRules
    }

    func upsertClassificationRule(_ rule: ClassificationRule) throws {
        try loadIfNeeded()
        if let index = classificationRules.firstIndex(where: { $0.id == rule.id }) {
            classificationRules[index] = rule
        } else {
            classificationRules.insert(rule, at: 0)
        }
        persistRules()
    }

    func deleteClassificationRule(id: UUID) throws {
        try loadIfNeeded()
        classificationRules.removeAll { $0.id == id }
        persistRules()
    }

    func allExclusionRules() throws -> [PrivacyExclusionRule] {
        try loadIfNeeded()
        return exclusionRules
    }

    func upsertExclusionRule(_ rule: PrivacyExclusionRule) throws {
        try loadIfNeeded()
        if let index = exclusionRules.firstIndex(where: { $0.id == rule.id }) {
            exclusionRules[index] = rule
        } else {
            exclusionRules.insert(rule, at: 0)
        }
        persistExclusions()
    }

    func deleteExclusionRule(id: UUID) throws {
        try loadIfNeeded()
        exclusionRules.removeAll { $0.id == id }
        persistExclusions()
    }

    func matchingExclusion(bundleIdentifier: String, appName: String, domain: String?) throws -> ExclusionMode? {
        try loadIfNeeded()
        // If any enabled rule says ignoreCompletely, that takes precedence over appOnly.
        var matchedAppOnly = false
        for rule in exclusionRules where rule.matches(bundleIdentifier: bundleIdentifier, appName: appName, domain: domain) {
            if rule.mode == .ignoreCompletely { return .ignoreCompletely }
            matchedAppOnly = true
        }
        return matchedAppOnly ? .appOnly : nil
    }

    /// Re-applies classification rules to segments in a time range.
    @discardableResult
    func reclassifySegments(from start: Date, to end: Date) throws -> Int {
        try loadIfNeeded()
        let contentBySeg = try contentMap(for: segments.map(\.id))
        var updatedCount = 0
        for index in segments.indices {
            let seg = segments[index]
            guard !seg.isIdle, !seg.isManual, Self.overlaps(seg, start: start, end: end) else { continue }
            let result = SessionClassifier.classify(
                seg,
                contentText: contentBySeg[seg.id]?.text,
                extractTopics: false,
                rules: classificationRules
            )
            if seg.category != result.category || seg.sessionKind != result.kind {
                segments[index].category = result.category
                segments[index].sessionKind = result.kind
                bumpRevision(seg.id)
                updatedCount += 1
            }
        }
        if updatedCount > 0 { persistSegments() }
        return updatedCount
    }

    // MARK: - Global Cross-Day Search

    func search(query: String, limit: Int = 120) throws -> GlobalSearchResults {
        try loadIfNeeded()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return GlobalSearchResults(query: "", segments: [], insights: [], captures: [])
        }
        let tokens = trimmed.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        func matchesAll(_ fields: [String]) -> Bool {
            let blob = fields.joined(separator: " ").lowercased()
            return tokens.allSatisfy { blob.contains($0) }
        }

        let matchedSegments = segments
            .filter { seg in
                guard !seg.isIdle else { return false }
                return matchesAll([
                    seg.appName,
                    seg.bundleIdentifier,
                    seg.windowTitle,
                    seg.domain ?? "",
                    seg.urlString ?? "",
                    seg.notes,
                    seg.contentSummary ?? "",
                    seg.tags.joined(separator: " "),
                    seg.topics.joined(separator: " "),
                    seg.category.displayName,
                ])
            }
            .sorted { $0.startAt > $1.startAt }
            .prefix(limit)

        let matchedInsights = insightRecords
            .filter { insight in
                matchesAll([
                    insight.title,
                    insight.body,
                    insight.topics.joined(separator: " "),
                ])
            }
            .sorted { $0.dayStart > $1.dayStart }
            .prefix(max(30, limit / 2))

        let matchedCaptures = contents
            .filter { artifact in
                matchesAll([
                    artifact.title,
                    artifact.urlString ?? "",
                    artifact.text,
                ])
            }
            .sorted { $0.fetchedAt > $1.fetchedAt }
            .prefix(max(30, limit / 2))

        return GlobalSearchResults(
            query: trimmed,
            segments: Array(matchedSegments),
            insights: Array(matchedInsights),
            captures: Array(matchedCaptures)
        )
    }

    // MARK: - Snapshots

    func allSnapshots() throws -> [DailySnapshot] {
        try loadIfNeeded()
        return snapshots.sorted { $0.dayStart > $1.dayStart }
    }

    func upsertSnapshot(_ snapshot: DailySnapshot) throws {
        try loadIfNeeded()
        if let index = snapshots.firstIndex(where: { Calendar.current.isDate($0.dayStart, inSameDayAs: snapshot.dayStart) }) {
            snapshots[index] = snapshot
        } else {
            snapshots.append(snapshot)
        }
        persistSnapshots()
    }

    func snapshot(on day: Date) throws -> DailySnapshot? {
        try loadIfNeeded()
        return snapshots.first { Calendar.current.isDate($0.dayStart, inSameDayAs: day) }
    }

    // MARK: - Content

    func allContent() throws -> [ContentArtifact] {
        try loadIfNeeded()
        return contents
    }

    func content(for segmentID: UUID) throws -> ContentArtifact? {
        try loadIfNeeded()
        return contents
            .filter { $0.segmentID == segmentID }
            .sorted { $0.fetchedAt > $1.fetchedAt }
            .first
    }

    func contentMap(for segmentIDs: [UUID]) throws -> [UUID: ContentArtifact] {
        try loadIfNeeded()
        let wanted = Set(segmentIDs)
        var map: [UUID: ContentArtifact] = [:]
        for artifact in contents where wanted.contains(artifact.segmentID) {
            if let existing = map[artifact.segmentID] {
                if artifact.fetchedAt > existing.fetchedAt {
                    map[artifact.segmentID] = artifact
                }
            } else {
                map[artifact.segmentID] = artifact
            }
        }
        return map
    }

    func upsertContent(_ artifact: ContentArtifact) throws {
        try loadIfNeeded()
        if let index = contents.firstIndex(where: { $0.segmentID == artifact.segmentID && $0.kind == artifact.kind }) {
            contents[index] = artifact
        } else if let index = contents.firstIndex(where: { $0.id == artifact.id }) {
            contents[index] = artifact
        } else {
            contents.append(artifact)
        }
        // Bound growth by eviction of oldest artifacts, keeping segment status in sync.
        if contents.count > 5000 {
            let sorted = contents.sorted { $0.fetchedAt > $1.fetchedAt }
            let kept = Array(sorted.prefix(4000))
            let evictedSegmentIDs = Set(sorted.dropFirst(4000).map(\.segmentID))
            let remainingSegmentIDs = Set(kept.map(\.segmentID))
            let orphanedSegmentIDs = evictedSegmentIDs.subtracting(remainingSegmentIDs)
            contents = kept
            if !orphanedSegmentIDs.isEmpty {
                var segmentsMutated = false
                for index in segments.indices where orphanedSegmentIDs.contains(segments[index].id) {
                    if segments[index].contentStatus == .ready {
                        segments[index].contentStatus = .none
                        segments[index].contentSummary = nil
                        bumpRevision(segments[index].id)
                        segmentsMutated = true
                    }
                }
                if segmentsMutated { persistSegments() }
            }
        }
        persistContents()
    }

    // MARK: - Insights

    func allInsights() throws -> [InsightRecord] {
        try loadIfNeeded()
        return insightRecords.sorted { $0.createdAt > $1.createdAt }
    }

    func insights(on day: Date) throws -> [InsightRecord] {
        try loadIfNeeded()
        return insightRecords
            .filter { Calendar.current.isDate($0.dayStart, inSameDayAs: day) }
            .sorted { lhs, rhs in
                if lhs.isPinned != rhs.isPinned { return lhs.isPinned && !rhs.isPinned }
                if lhs.kind != rhs.kind {
                    return kindRank(lhs.kind) < kindRank(rhs.kind)
                }
                return lhs.confidence > rhs.confidence
            }
    }

    func replaceGeneratedInsights(dayStart: Date, with insights: [InsightRecord]) throws {
        try loadIfNeeded()
        let kept = insightRecords.filter { record in
            if !Calendar.current.isDate(record.dayStart, inSameDayAs: dayStart) { return true }
            return record.isPinned || record.isCompleted
        }
        let keptKeys = Set(kept.filter { Calendar.current.isDate($0.dayStart, inSameDayAs: dayStart) }.map {
            insightKey($0)
        })
        let fresh = insights.filter { insight in
            let key = insightKey(insight)
            return !keptKeys.contains(key)
                && !dismissedInsightKeys.contains(key)
                && !isMuted(insight)
        }
        insightRecords = kept + fresh
        persistInsights()
    }

    /// Deleting an insight dismisses that occurrence: the key includes the day,
    /// so tomorrow's summary with the same title still appears.
    func deleteInsight(id: UUID) throws {
        try loadIfNeeded()
        if let record = insightRecords.first(where: { $0.id == id }) {
            dismissedInsightKeys.insert(insightKey(record))
        }
        insightRecords.removeAll { $0.id == id }
        persistInsights()
        persistDismissedInsightKeys()
    }

    // MARK: - Muted insight topics

    func upsertInsight(_ insight: InsightRecord) throws {
        try loadIfNeeded()
        if let index = insightRecords.firstIndex(where: { $0.id == insight.id }) {
            insightRecords[index] = insight
        } else {
            insightRecords.append(insight)
        }
        persistInsights()
    }

    func muteTopic(_ topic: String) throws {
        try loadIfNeeded()
        let cleaned = topic.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleaned.isEmpty else { return }
        guard !mutedTopics.contains(cleaned) else { return }
        mutedTopics.insert(cleaned)
        persistMutedTopics()
    }

    func unmuteTopic(_ topic: String) throws {
        try loadIfNeeded()
        let cleaned = topic.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard mutedTopics.contains(cleaned) else { return }
        mutedTopics.remove(cleaned)
        persistMutedTopics()
    }

    func unmuteAllTopics() throws {
        try loadIfNeeded()
        guard !mutedTopics.isEmpty else { return }
        mutedTopics = []
        persistMutedTopics()
    }

    func dismissedInsightCount() throws -> Int {
        try loadIfNeeded()
        return dismissedInsightKeys.count
    }

    func resetDismissedInsights() throws {
        try loadIfNeeded()
        guard !dismissedInsightKeys.isEmpty else { return }
        dismissedInsightKeys = []
        persistDismissedInsightKeys()
    }

    private func isMuted(_ insight: InsightRecord) -> Bool {
        let title = insight.title.lowercased()
        if mutedTopics.contains(title) { return true }
        return insight.topics.contains { mutedTopics.contains($0.lowercased()) }
    }

    // MARK: - Goals

    func allGoals() throws -> [CreationGoal] {
        try loadIfNeeded()
        return goals.sorted { $0.createdAt < $1.createdAt }
    }

    func upsertGoal(_ goal: CreationGoal) throws {
        try loadIfNeeded()
        var validated = goal
        validated.targetValue = goal.metric.clamped(goal.targetValue)
        if let index = goals.firstIndex(where: { $0.id == validated.id }) {
            goals[index] = validated
        } else {
            goals.append(validated)
        }
        persistGoals()
    }

    func deleteGoal(id: UUID) throws {
        try loadIfNeeded()
        goals.removeAll { $0.id == id }
        persistGoals()
    }

    // MARK: - Projects

    func allProjects() throws -> [ProjectDefinition] {
        try loadIfNeeded()
        return projects.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func upsertProject(_ project: ProjectDefinition) throws {
        try loadIfNeeded()
        if let index = projects.firstIndex(where: { $0.id == project.id }) {
            projects[index] = project
        } else {
            projects.append(project)
        }
        persistProjects()
    }

    func deleteProject(id: UUID) throws {
        try loadIfNeeded()
        projects.removeAll { $0.id == id }
        persistProjects()
    }

    // MARK: - Focus sessions

    func allFocusSessions() throws -> [FocusSession] {
        try loadIfNeeded()
        return focusSessions.sorted { $0.startAt > $1.startAt }
    }

    func activeFocusSession() throws -> FocusSession? {
        try loadIfNeeded()
        return focusSessions.first { $0.status == .active }
    }

    /// Atomically starts `session` only if no other focus session is currently active.
    /// Returns the newly inserted session, or `nil` if one is already active.
    func startFocusSessionIfNoneActive(_ session: FocusSession) throws -> FocusSession? {
        try loadIfNeeded()
        guard !focusSessions.contains(where: { $0.status == .active }) else {
            return nil
        }
        var active = session
        active.status = .active
        focusSessions.append(active)
        trimFocusSessionsIfNeeded()
        persistFocusSessions()
        return active
    }

    func upsertFocusSession(_ session: FocusSession) throws {
        try loadIfNeeded()
        if let index = focusSessions.firstIndex(where: { $0.id == session.id }) {
            focusSessions[index] = session
        } else {
            focusSessions.append(session)
        }
        trimFocusSessionsIfNeeded()
        persistFocusSessions()
    }

    private func trimFocusSessionsIfNeeded() {
        if focusSessions.count > 1000 {
            let active = focusSessions.filter { $0.status == .active }
            let finished = focusSessions
                .filter { $0.status != .active }
                .sorted { $0.startAt > $1.startAt }
                .prefix(max(0, 800 - active.count))
            focusSessions = active + finished
        }
    }

    // MARK: - Warnings

    func recentWarnings(limit: Int = 30) throws -> [BehaviourWarning] {
        try loadIfNeeded()
        return Array(warnings.sorted { $0.createdAt > $1.createdAt }.prefix(limit))
    }

    func upsertWarning(_ warning: BehaviourWarning) throws {
        try loadIfNeeded()
        if let index = warnings.firstIndex(where: { $0.id == warning.id }) {
            warnings[index] = warning
        } else {
            warnings.append(warning)
        }
        if warnings.count > 300 {
            warnings = Array(warnings.sorted { $0.createdAt > $1.createdAt }.prefix(200))
        }
        persistWarnings()
    }

    private func insightKey(_ insight: InsightRecord) -> String {
        let day = Calendar.current.startOfDay(for: insight.dayStart).timeIntervalSince1970
        return "\(insight.kind.rawValue)|\(Int(day))|\(insight.title.lowercased())"
    }

    private func kindRank(_ kind: InsightKind) -> Int {
        switch kind {
        case .learningSummary: 0
        case .actionItem: 1
        case .idea: 2
        case .interest: 3
        case .sessionNote: 4
        }
    }

    // MARK: - Persistence & Backup Snapshots

    /// Flush and copy ONLY store-owned files in one actor turn, with no suspension
    /// between files. Extraneous files, `.corrupt-*` quarantine copies, or
    /// subdirectories in Application Support are never leaked into backups and can
    /// never cause a self-generated backup to fail restore validation.
    func copyBackupSnapshot(to destination: URL) throws {
        try loadIfNeeded()
        try flush()
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)

        let allowlist = StoreFile.allCases.map(\.rawValue) + [Self.metaFileName]
        for filename in allowlist {
            let source = directory.appendingPathComponent(filename)
            guard fm.fileExists(atPath: source.path) else { continue }
            let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            try fm.copyItem(at: source, to: destination.appendingPathComponent(filename))
        }

        let segmentFile = destination.appendingPathComponent(StoreFile.segments.rawValue)
        if !fm.fileExists(atPath: segmentFile.path) {
            try encoder.encode(segments).write(to: segmentFile, options: [.atomic])
        }
        let metaFile = destination.appendingPathComponent(Self.metaFileName)
        if !fm.fileExists(atPath: metaFile.path) {
            let meta = StoreMeta(schemaVersion: Self.schemaVersion, writtenAt: .now, installationID: installationID)
            try encoder.encode(meta).write(to: metaFile, options: [.atomic])
        }
    }

    /// Strict validation for restore. Unlike normal startup, this never repairs
    /// or quarantines malformed files and never accepts an empty directory.
    static func validateBackup(at directory: URL) throws {
        let fm = FileManager.default
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let entries = try fm.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]
        )
        for entry in entries {
            let values = try entry.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                throw BackupError.invalidBackup
            }
        }
        func decode<T: Decodable>(_ type: T.Type, _ name: String, required: Bool = false) throws {
            let file = directory.appendingPathComponent(name)
            guard required || fm.fileExists(atPath: file.path) else { return }
            _ = try decoder.decode(type, from: Data(contentsOf: file))
        }
        try decode([ActivitySegment].self, StoreFile.segments.rawValue, required: true)
        try decode([TagDefinition].self, StoreFile.tags.rawValue)
        try decode([DailySnapshot].self, StoreFile.snapshots.rawValue)
        try decode([ContentArtifact].self, StoreFile.contents.rawValue)
        try decode([InsightRecord].self, StoreFile.insights.rawValue)
        try decode([CreationGoal].self, StoreFile.goals.rawValue)
        try decode([ProjectDefinition].self, StoreFile.projects.rawValue)
        try decode([BehaviourWarning].self, StoreFile.warnings.rawValue)
        try decode([FocusSession].self, StoreFile.focusSessions.rawValue)
        try decode(Set<String>.self, StoreFile.dismissedInsights.rawValue)
        try decode(Set<String>.self, StoreFile.mutedTopics.rawValue)
        try decode([ClassificationRule].self, StoreFile.rules.rawValue)
        try decode([PrivacyExclusionRule].self, StoreFile.exclusions.rawValue)
        let meta = directory.appendingPathComponent(metaFileName)
        if fm.fileExists(atPath: meta.path) {
            let version = try decoder.decode(StoreMeta.self, from: Data(contentsOf: meta)).schemaVersion
            guard version <= schemaVersion else {
                throw StoreError.newerSchema(onDisk: version, supported: schemaVersion)
            }
        }
    }

    private func persistSegments() { markDirty(.segments) }
    private func persistTags() { markDirty(.tags) }
    private func persistSnapshots() { markDirty(.snapshots) }
    private func persistContents() { markDirty(.contents) }
    private func persistInsights() { markDirty(.insights) }
    private func persistGoals() { markDirty(.goals) }
    private func persistProjects() { markDirty(.projects) }
    private func persistWarnings() { markDirty(.warnings) }
    private func persistFocusSessions() { markDirty(.focusSessions) }
    private func persistDismissedInsightKeys() { markDirty(.dismissedInsights) }
    private func persistMutedTopics() { markDirty(.mutedTopics) }
    private func persistRules() { markDirty(.rules) }
    private func persistExclusions() { markDirty(.exclusions) }

    private func bumpRevision(_ id: UUID) {
        segmentRevisions[id, default: 0] += 1
    }

    private func markDirty(_ file: StoreFile) {
        dirtyFiles.insert(file)
        if failedFiles.contains(file) {
            scheduleRetryFlush(delay: retryBackoffDelay())
        } else {
            // Healthy files flush on the short 3s delay without stalling behind
            // an unrelated failing file's retry backoff.
            scheduleHealthyFlush(delay: Self.flushDelay)
        }
    }

    private func retryBackoffDelay() -> Duration {
        let seconds = min(
            60.0,
            Double(Self.flushDelay.components.seconds) * pow(2.0, Double(max(1, flushRetryCount)))
        )
        return .seconds(max(1, seconds))
    }

    private func scheduleHealthyFlush(delay: Duration) {
        guard healthyFlushTask == nil else { return }
        healthyFlushTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            try? await self?.performFlush(onlyHealthy: true)
        }
    }

    private func scheduleRetryFlush(delay: Duration) {
        guard retryFlushTask == nil else { return }
        retryFlushTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            try? await self?.performFlush(onlyHealthy: false)
        }
    }

    /// Writes every pending change immediately, throwing the last write error so
    /// callers can tell the user their data is not saved yet. Failed files stay
    /// dirty and keep retrying on the normal schedule.
    func flush() throws {
        healthyFlushTask?.cancel()
        healthyFlushTask = nil
        retryFlushTask?.cancel()
        retryFlushTask = nil
        try performFlush(onlyHealthy: false)
    }

    private func performFlush(onlyHealthy: Bool) throws {
        if onlyHealthy {
            healthyFlushTask = nil
        } else {
            healthyFlushTask = nil
            retryFlushTask = nil
        }
        let candidates = onlyHealthy
            ? dirtyFiles.subtracting(failedFiles)
            : dirtyFiles
        dirtyFiles.subtract(candidates)

        var newlyFailed: Set<StoreFile> = []
        var lastError: Error?
        var wroteAny = false

        for file in candidates {
            do {
                try write(file)
                failedFiles.remove(file)
                wroteAny = true
            } catch {
                newlyFailed.insert(file)
                recordWriteFailure("Saving \(file.rawValue) failed: \(error.localizedDescription)", file: file)
                lastError = error
            }
        }

        persistenceHealth.failedFileNames = failedFiles.map(\.rawValue).sorted()
        if failedFiles.isEmpty {
            persistenceHealth.lastError = nil
            persistenceHealth.lastErrorAt = nil
            flushRetryCount = 0
        }
        if wroteAny && newlyFailed.isEmpty {
            persistenceHealth.lastSuccessfulFlushAt = .now
        }
        if !newlyFailed.isEmpty {
            dirtyFiles.formUnion(newlyFailed)
            flushRetryCount = min(flushRetryCount + 1, 5)
            scheduleRetryFlush(delay: retryBackoffDelay())
        }
        if let lastError { throw lastError }
    }

    private func recordWriteFailure(_ message: String, file: StoreFile) {
        failedFiles.insert(file)
        persistenceHealth.lastError = message
        persistenceHealth.lastErrorAt = .now
        persistenceHealth.failedFileNames = failedFiles.map(\.rawValue).sorted()
    }

    /// Records a startup quarantine recovery notice without permanently poisoning
    /// `failedFiles` once normal saving is healthy.
    private func recordQuarantineNotice(_ message: String) {
        persistenceHealth.quarantineNotices.append(message)
        persistenceHealth.lastError = message
        persistenceHealth.lastErrorAt = .now
    }

    private func write(_ file: StoreFile) throws {
        switch file {
        case .segments: try write(segments, to: file.rawValue)
        case .tags: try write(tags, to: file.rawValue)
        case .snapshots: try write(snapshots, to: file.rawValue)
        case .contents: try write(contents, to: file.rawValue)
        case .insights: try write(insightRecords, to: file.rawValue)
        case .goals: try write(goals, to: file.rawValue)
        case .projects: try write(projects, to: file.rawValue)
        case .warnings: try write(warnings, to: file.rawValue)
        case .focusSessions: try write(focusSessions, to: file.rawValue)
        case .dismissedInsights: try write(dismissedInsightKeys, to: file.rawValue)
        case .mutedTopics: try write(mutedTopics, to: file.rawValue)
        case .rules: try write(classificationRules, to: file.rawValue)
        case .exclusions: try write(exclusionRules, to: file.rawValue)
        }
    }

    private func write<T: Encodable>(_ value: T, to name: String) throws {
        let url = directory.appendingPathComponent(name)
        let data = try encoder.encode(value)
        try data.write(to: url, options: [.atomic])
    }

    /// Reads one file independently. A malformed file is moved aside under a
    /// `.corrupt-` name so the original stays available for inspection — the
    /// store never silently resets user history — and the rest of the store
    /// still loads.
    private func read<T: Decodable>(_ type: T.Type, from file: StoreFile) throws -> T? {
        let url = directory.appendingPathComponent(file.rawValue)
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        } catch {
            recordWriteFailure("Reading \(file.rawValue) failed: \(error.localizedDescription)", file: file)
            throw error
        }
        do {
            return try decoder.decode(T.self, from: data)
        } catch let error as DecodingError {
            let backup = directory.appendingPathComponent(
                "\(file.rawValue).corrupt-\(UUID().uuidString)"
            )
            do {
                try FileManager.default.moveItem(at: url, to: backup)
            } catch {
                recordWriteFailure("Preserving \(file.rawValue) failed: \(error.localizedDescription)", file: file)
                throw error
            }
            recordQuarantineNotice(
                "\(file.rawValue) could not be decoded (\(error.localizedDescription)); kept a copy as \(backup.lastPathComponent)."
            )
            return nil
        }
    }
}

import AppKit
import Foundation
import SwiftUI

enum SidebarItem: String, CaseIterable, Identifiable, Hashable {
    case today
    case timeline
    case apps
    case websites
    case intelligence
    case behaviour
    case tags
    case reports
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .today: "Today"
        case .timeline: "Timeline"
        case .apps: "Apps"
        case .websites: "Websites"
        case .intelligence: "Intelligence"
        case .behaviour: "Behaviour"
        case .tags: "Tags"
        case .reports: "Reports"
        case .settings: "Settings"
        }
    }

    var symbolName: String {
        switch self {
        case .today: "sun.max.fill"
        case .timeline: "timeline.selection"
        case .apps: "square.grid.2x2.fill"
        case .websites: "globe"
        case .intelligence: "sparkles"
        case .behaviour: "flame.fill"
        case .tags: "tag.fill"
        case .reports: "doc.richtext"
        case .settings: "gearshape.fill"
        }
    }
}

@MainActor
@Observable
final class AppState {
    let recorder: ActivityRecorder
    let permissions = PermissionManager()
    let store: ActivityStore
    let intelligence: IntelligenceService
    let behaviour: BehaviourEngine
    let loginItem = LoginItemController()
    let noteDrafts = NoteDrafts()
    let backups: BackupController

    var selectedSidebar: SidebarItem = .today
    /// Normalized to start-of-day so day picker arithmetic never gets tripped
    /// up by the launch time-of-day.
    var selectedDay: Date = Calendar.current.startOfDay(for: .now)
    /// True while the user is viewing today; automatically rolls `selectedDay`
    /// forward when the calendar day crosses midnight.
    private(set) var followsToday = true
    var isDashboardVisible = false
    var analytics: DayAnalytics?
    private(set) var analyticsRevision = 0
    var tagDefinitions: [TagDefinition] = []
    var snapshots: [DailySnapshot] = []
    var insights: [InsightRecord] = []
    var isRefreshing = false
    var statusMessage: String?
    var showOnboarding: Bool
    var didBootstrap = false
    /// Persisted so Pause Tracking survives relaunch and pauses automatic capture.
    private(set) var isTrackingPaused: Bool

    var idleThresholdMinutes: Double {
        didSet {
            defaults.set(idleThresholdMinutes, forKey: "idleThresholdMinutes")
            recorder.updateIdleThreshold(idleThresholdMinutes * 60)
        }
    }

    var showMenuBarTitle: Bool {
        didSet { defaults.set(showMenuBarTitle, forKey: "showMenuBarTitle") }
    }

    /// Days of raw activity to keep. 0 keeps everything.
    var retentionDays: Int {
        didSet {
            defaults.set(retentionDays, forKey: "retentionDays")
            applyRetentionPolicy()
        }
    }

    @ObservationIgnored private let defaults: UserDefaults
    private var refreshTask: Task<Void, Never>?
    private var analyticsRefreshTask: Task<Void, Never>?
    private var statusClearTask: Task<Void, Never>?
    private var lastRetentionRunAt: Date?
    private var isApplyingRetention = false
    private var surfacedPersistenceError: String?
    private var surfacedRecorderError: String?
    @ObservationIgnored private var dayChangeObserver: NSObjectProtocol?

    init(store: ActivityStore = .shared, defaults: UserDefaults = .standard) {
        self.store = store
        self.defaults = defaults
        self.recorder = ActivityRecorder(store: store)
        self.intelligence = IntelligenceService(store: store, defaults: defaults)
        self.behaviour = BehaviourEngine(store: store, defaults: defaults)
        self.backups = BackupController(defaults: defaults, store: store)

        let storedIdle = defaults.object(forKey: "idleThresholdMinutes") as? Double
        idleThresholdMinutes = storedIdle ?? 2
        showMenuBarTitle = defaults.bool(forKey: "showMenuBarTitle")
        retentionDays = (defaults.object(forKey: "retentionDays") as? Int) ?? 0
        showOnboarding = !defaults.bool(forKey: "didCompleteOnboarding")
        isTrackingPaused = defaults.bool(forKey: "trackingPaused")

        intelligence.setTrackingPaused(isTrackingPaused)
        intelligence.shouldSkipAutomaticCycle = { [weak self] in
            guard let self else { return true }
            return self.isTrackingPaused || self.recorder.isCurrentlyIdle || self.recorder.isSuspended
        }
        behaviour.shouldSkipBackgroundEvaluation = { [weak self] in
            guard let self else { return true }
            return self.isTrackingPaused || self.recorder.isCurrentlyIdle || self.recorder.isSuspended
        }
    }

    /// App-level bootstrap called from `NSApplicationDelegate.applicationDidFinishLaunching`
    /// so tracking, retention, and backups run even if the dashboard window stays closed.
    func bootstrap() {
        guard !didBootstrap else {
            refreshAnalytics()
            return
        }
        didBootstrap = true
        recorder.updateIdleThreshold(idleThresholdMinutes * 60)
        permissions.refresh()
        loginItem.refresh()
        installDayChangeObserver()

        // Defer all recording, network capture, notifications, and backups
        // until the user finishes onboarding and confirms their privacy choices.
        if !showOnboarding {
            startBackgroundServices(requestNotificationAuthorization: true)
        } else {
            refreshAnalytics()
        }
    }

    func completeOnboarding() {
        defaults.set(true, forKey: "didCompleteOnboarding")
        showOnboarding = false
        permissions.refresh()
        startBackgroundServices(requestNotificationAuthorization: true)
        refreshAnalytics()
    }

    private func startBackgroundServices(requestNotificationAuthorization: Bool) {
        if !isTrackingPaused {
            recorder.start()
        }
        intelligence.setTrackingPaused(isTrackingPaused)
        intelligence.start()
        behaviour.start(requestNotificationAuthorization: requestNotificationAuthorization)
        backups.start()
        startPeriodicRefresh()
        refreshAnalytics()
        applyRetentionPolicy()
    }

    func startRecordingIfPossible() {
        isTrackingPaused = false
        defaults.set(false, forKey: "trackingPaused")
        intelligence.setTrackingPaused(false)
        permissions.refresh()
        recorder.start()
        refreshAnalytics()
    }

    func stopRecording() {
        isTrackingPaused = true
        defaults.set(true, forKey: "trackingPaused")
        intelligence.setTrackingPaused(true)
        recorder.stop()
    }

    /// Stops all timers, observers, and background loops before termination.
    func shutdownServices() {
        refreshTask?.cancel()
        refreshTask = nil
        analyticsRefreshTask?.cancel()
        analyticsRefreshTask = nil
        if let dayChangeObserver {
            NotificationCenter.default.removeObserver(dayChangeObserver)
            self.dayChangeObserver = nil
        }
        recorder.stopSynchronously()
        intelligence.stop()
        behaviour.stop()
        backups.stop()
    }

    func refreshAnalytics(showsProgress: Bool = true) {
        analyticsRefreshTask?.cancel()
        if showsProgress { isRefreshing = true }
        let day = selectedDay
        analyticsRefreshTask = Task {
            do {
                let result = try await store.analytics(for: day)
                let tags = try await store.allTags()
                let snaps = try await store.allSnapshots()
                let dayInsights = try await store.insights(on: day)
                guard !Task.isCancelled,
                      Calendar.current.isDate(day, inSameDayAs: selectedDay)
                else { return }
                analytics = result
                analyticsRevision += 1
                tagDefinitions = tags
                snapshots = snaps
                insights = dayInsights
                surfacePersistenceHealth()
                if statusMessage?.hasPrefix("Failed to load analytics") == true {
                    statusMessage = nil
                }
            } catch {
                guard !Task.isCancelled else { return }
                statusMessage = "Failed to load analytics: \(error.localizedDescription)"
            }
            if !Task.isCancelled {
                isRefreshing = false
            }
        }
    }

    private func surfacePersistenceHealth() {
        if let error = recorder.lastError {
            if surfacedRecorderError != error {
                surfacedRecorderError = error
                setStatus("Recording failed: \(error)")
            }
        } else {
            surfacedRecorderError = nil
        }
        Task {
            let health = await store.persistenceHealth
            guard let error = health.lastError else {
                surfacedPersistenceError = nil
                return
            }
            guard error != surfacedPersistenceError else { return }
            surfacedPersistenceError = error
            if health.failedFileNames.isEmpty {
                setStatus(error)
            } else {
                setStatus("Data may not be saved — \(error)")
            }
        }
    }

    func selectDay(_ date: Date, calendar: Calendar = .current, now: Date = .now) {
        let normalized = calendar.startOfDay(for: date)
        let todayStart = calendar.startOfDay(for: now)
        let clamped = min(normalized, todayStart)
        selectedDay = clamped
        followsToday = calendar.isDate(clamped, inSameDayAs: todayStart)
        refreshAnalytics()
    }

    /// Advances `selectedDay` when the user is following today and the calendar
    /// day rolls over midnight.
    func rolloverDayIfNeeded(calendar: Calendar = .current, now: Date = .now) {
        guard followsToday else { return }
        let todayStart = calendar.startOfDay(for: now)
        if !calendar.isDate(selectedDay, inSameDayAs: todayStart) {
            selectedDay = todayStart
            refreshAnalytics(showsProgress: false)
        }
    }

    private func installDayChangeObserver() {
        if let dayChangeObserver {
            NotificationCenter.default.removeObserver(dayChangeObserver)
        }
        dayChangeObserver = NotificationCenter.default.addObserver(
            forName: .NSCalendarDayChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.rolloverDayIfNeeded()
            }
        }
    }

    func runIntelligence(for day: Date? = nil, mode: IntelligenceRunMode = .automatic) async {
        let target = day ?? selectedDay
        await intelligence.runNow(for: target, mode: mode)
        await behaviour.refresh(triggerWarnings: false)
        refreshAnalytics()
        setStatus(intelligence.lastError == nil ? "Intelligence updated" : intelligence.lastError)
    }

    func refreshBehaviour(triggerWarnings: Bool = false) async {
        await behaviour.refresh(triggerWarnings: triggerWarnings)
    }

    var actionInsights: [InsightRecord] {
        insights.filter { $0.kind == .actionItem }
    }

    var ideaInsights: [InsightRecord] {
        insights.filter { $0.kind == .idea }
    }

    func toggleInsightCompleted(_ insight: InsightRecord) {
        Task {
            do {
                var updated = insight
                updated.isCompleted.toggle()
                updated.updatedAt = .now
                try await store.upsertInsight(updated)
                insights = try await store.insights(on: selectedDay)
            } catch {
                setStatus("Could not update insight: \(error.localizedDescription)")
            }
        }
    }

    func toggleInsightPinned(_ insight: InsightRecord) {
        Task {
            do {
                var updated = insight
                updated.isPinned.toggle()
                updated.updatedAt = .now
                try await store.upsertInsight(updated)
                insights = try await store.insights(on: selectedDay)
            } catch {
                setStatus("Could not update insight: \(error.localizedDescription)")
            }
        }
    }

    func deleteInsight(_ insight: InsightRecord) {
        Task {
            do {
                try await store.deleteInsight(id: insight.id)
                insights = try await store.insights(on: selectedDay)
            } catch {
                setStatus("Could not delete insight: \(error.localizedDescription)")
            }
        }
    }

    func content(for segmentID: UUID) async -> ContentArtifact? {
        try? await store.content(for: segmentID)
    }

    /// Generates and persists a daily snapshot. Refuses to overwrite a non-empty
    /// saved report with an empty regeneration (for example after retention has
    /// removed raw sessions and the user triggers ⌘⇧R).
    @discardableResult
    func generateReport(for day: Date? = nil) async -> DailySnapshot? {
        let targetDay = day ?? selectedDay
        do {
            let reportAnalytics = try await store.analytics(for: targetDay)
            if reportAnalytics.segments.isEmpty,
               let existing = try await store.snapshot(on: reportAnalytics.dayStart),
               existing.activeSeconds > 0 || !existing.markdown.isEmpty {
                setStatus("Saved report preserved — raw sessions for this day are no longer present.")
                return existing
            }
            let behaviourSnapshot = Calendar.current.isDateInToday(reportAnalytics.dayStart)
                ? behaviour.snapshot
                : nil
            let snapshot = ReportGenerator.makeSnapshot(
                from: reportAnalytics,
                behaviour: behaviourSnapshot
            )
            try await store.upsertSnapshot(snapshot)
            snapshots = try await store.allSnapshots()
            setStatus("Report generated")
            return snapshot
        } catch {
            setStatus("Report failed: \(error.localizedDescription)")
            return nil
        }
    }

    enum ExportFormat: String, CaseIterable, Identifiable, Sendable {
        case markdown
        case csv

        var id: String { rawValue }
        var fileExtension: String { self == .markdown ? "md" : "csv" }
        var displayName: String { self == .markdown ? "Markdown" : "CSV" }
    }

    /// Exports the report for the selected day, regenerated from raw activity.
    func exportReportToDownloads(format: ExportFormat = .markdown) {
        let targetDay = selectedDay
        Task {
            do {
                let analytics = try await store.analytics(for: targetDay)
                if analytics.segments.isEmpty {
                    if format == .markdown, let existing = try await store.snapshot(on: analytics.dayStart) {
                        exportSavedReport(existing, format: .markdown)
                        return
                    }
                    setStatus("No raw sessions for this day to export.")
                    return
                }
                let behaviourSnapshot = Calendar.current.isDateInToday(analytics.dayStart)
                    ? behaviour.snapshot
                    : nil
                let body: String
                switch format {
                case .markdown:
                    body = ReportGenerator.markdown(for: analytics, behaviour: behaviourSnapshot)
                case .csv:
                    body = ReportGenerator.csv(for: analytics)
                }

                let filename = "lumen-\(Self.isoDayString(analytics.dayStart)).\(format.fileExtension)"
                let url = try writeExport(body, filename: filename)
                NSWorkspace.shared.activateFileViewerSelecting([url])
                setStatus("Exported \(url.lastPathComponent)")
            } catch {
                setStatus("Export failed: \(error.localizedDescription)")
            }
        }
    }

    /// Exports the stored Markdown of a saved report verbatim.
    func exportSavedReport(_ snapshot: DailySnapshot, format: ExportFormat = .markdown) {
        Task {
            do {
                switch format {
                case .markdown:
                    let filename = "lumen-saved-\(Self.isoDayString(snapshot.dayStart)).md"
                    let url = try writeExport(snapshot.markdown, filename: filename)
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                    setStatus("Exported \(url.lastPathComponent)")
                case .csv:
                    setStatus("CSV is unavailable for this day — its raw sessions are gone. Export the saved Markdown instead.")
                }
            } catch {
                setStatus("Export failed: \(error.localizedDescription)")
            }
        }
    }

    private static func isoDayString(_ date: Date) -> String {
        let comps = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 0, comps.month ?? 0, comps.day ?? 0)
    }

    private func writeExport(_ body: String, filename: String) throws -> URL {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let proposed = downloads.appendingPathComponent(filename)
        let url: URL
        if FileManager.default.fileExists(atPath: proposed.path) {
            let base = proposed.deletingPathExtension().lastPathComponent
            let ext = proposed.pathExtension
            var counter = 2
            var candidate = downloads.appendingPathComponent("\(base)-\(counter).\(ext)")
            while FileManager.default.fileExists(atPath: candidate.path) {
                counter += 1
                candidate = downloads.appendingPathComponent("\(base)-\(counter).\(ext)")
            }
            url = candidate
        } else {
            url = proposed
        }
        try body.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    func addTag(_ tag: String, to segmentID: UUID) {
        Task {
            do {
                try await store.addTag(tag, to: segmentID)
                refreshAnalytics()
            } catch {
                setStatus(error.localizedDescription)
            }
        }
    }

    func removeTag(_ tag: String, from segmentID: UUID) {
        Task {
            do {
                try await store.removeTag(tag, from: segmentID)
                refreshAnalytics()
            } catch {
                setStatus(error.localizedDescription)
            }
        }
    }

    @discardableResult
    func setNotes(_ notes: String, for segmentID: UUID) async -> Bool {
        do {
            try await store.setNotes(id: segmentID, notes: notes)
            refreshAnalytics()
            return true
        } catch {
            setStatus("Note not saved: \(error.localizedDescription)")
            return false
        }
    }

    func revealDataFolder() {
        let directory = store.directory
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            NSWorkspace.shared.activateFileViewerSelecting([directory])
        } catch {
            setStatus("Could not open data folder: \(error.localizedDescription)")
        }
    }

    func createTagDefinition(name: String, colorHex: String = "#5B8DEF") {
        Task {
            do {
                try await store.upsertTag(name: name, colorHex: colorHex)
                tagDefinitions = try await store.allTags()
            } catch {
                setStatus(error.localizedDescription)
            }
        }
    }

    func deleteTagDefinition(_ tag: TagDefinition) {
        Task {
            do {
                try await store.deleteTag(id: tag.id)
                tagDefinitions = try await store.allTags()
                refreshAnalytics()
            } catch {
                setStatus(error.localizedDescription)
            }
        }
    }

    func previewRetentionImpact(olderThan days: Int) async -> ActivityStore.RetentionImpact? {
        try? await store.retentionImpact(olderThan: days)
    }

    var menuBarTitle: String {
        if behaviour.activeFocusSession != nil {
            return DurationFormat.clock(behaviour.focusRemainingSeconds)
        }
        guard showMenuBarTitle else { return "" }
        if let warning = behaviour.activeWarning, warning.isActive {
            return short(warning.title)
        }
        if recorder.isCurrentlyIdle {
            return "Idle"
        }
        if let snap = recorder.currentSnapshot {
            if !snap.isPrivate, let url = snap.urlString, let host = CategoryClassifier.domain(from: url) {
                return short(host)
            }
            return short(snap.appName)
        }
        return "Lumen"
    }

    var menuBarSymbol: String {
        if behaviour.activeFocusSession != nil { return "timer" }
        if let warning = behaviour.activeWarning, warning.isActive {
            return warning.severity == .critical ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill"
        }
        if !permissions.hasAccessibility { return "exclamationmark.triangle" }
        if !recorder.isRunning { return "pause.circle" }
        if recorder.isCurrentlyIdle { return "moon.zzz" }
        return "circle.fill"
    }

    private func short(_ text: String) -> String {
        if text.count <= 18 { return text }
        return String(text.prefix(16)) + "…"
    }

    func setStatus(_ message: String?) {
        statusMessage = message
        statusClearTask?.cancel()
        guard message != nil else { return }
        statusClearTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            self?.statusMessage = nil
        }
    }

    private func startPeriodicRefresh() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled, let self else { return }
                self.permissions.refresh()
                self.rolloverDayIfNeeded()
                // Only refresh dashboard analytics periodically when the window
                // is open and showing today (or while active).
                if self.isDashboardVisible && self.followsToday && !self.isTrackingPaused {
                    self.refreshAnalytics(showsProgress: false)
                } else {
                    self.surfacePersistenceHealth()
                }
                if self.retentionDue() {
                    self.applyRetentionPolicy()
                }
            }
        }
    }

    private func retentionDue() -> Bool {
        guard let last = lastRetentionRunAt else { return true }
        return !Calendar.current.isDate(last, inSameDayAs: .now)
    }

    private func applyRetentionPolicy() {
        guard retentionDays > 0, !isApplyingRetention else { return }
        let days = retentionDays
        isApplyingRetention = true
        Task {
            defer { isApplyingRetention = false }
            do {
                let removed = try await store.pruneSegments(olderThan: days)
                if retentionDays == days { lastRetentionRunAt = .now }
                else { lastRetentionRunAt = nil }
                if removed > 0 {
                    intelligence.invalidateCache()
                    refreshAnalytics(showsProgress: false)
                }
            } catch {
                setStatus("Retention failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Insight muting (F14)

    func muteTopic(of insight: InsightRecord) {
        Task {
            do {
                try await store.muteTopic(insight.title)
                for topic in insight.topics {
                    try await store.muteTopic(topic)
                }
                insights = try await store.insights(on: selectedDay)
                setStatus("Muted “\(insight.title)” — it will not regenerate. Reset in Settings.")
            } catch {
                setStatus(error.localizedDescription)
            }
        }
    }

    func resetMutedTopics() async {
        do {
            try await store.unmuteAllTopics()
            insights = try await store.insights(on: selectedDay)
            setStatus("Muted topics reset")
        } catch {
            setStatus(error.localizedDescription)
        }
    }

    func resetDismissedInsights() async {
        do {
            try await store.resetDismissedInsights()
            insights = try await store.insights(on: selectedDay)
            setStatus("Dismissed insights restored; run intelligence to regenerate them")
        } catch {
            setStatus(error.localizedDescription)
        }
    }
}

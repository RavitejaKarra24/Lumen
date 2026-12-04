import AppKit
import Foundation
import UserNotifications

/// Goalpost 3 orchestrator: goals, warnings, projects, weekly patterns, next-build picks.
@MainActor
@Observable
final class BehaviourEngine {
    private(set) var snapshot: BehaviourSnapshot?
    private(set) var activeWarning: BehaviourWarning?
    private(set) var recentWarnings: [BehaviourWarning] = []
    private(set) var goals: [CreationGoal] = []
    private(set) var projects: [ProjectDefinition] = []
    private(set) var lastEvaluatedAt: Date?
    private(set) var isEvaluating = false
    private(set) var lastError: String?
    private(set) var activeFocusSession: FocusSession?
    private(set) var focusElapsedSeconds: TimeInterval = 0

    /// Optional predicate used by the periodic loop to skip background
    /// evaluations while tracking is paused or idle.
    @ObservationIgnored var shouldSkipBackgroundEvaluation: (() -> Bool)?
    /// Optional predicate indicating an active scheduled calendar meeting.
    @ObservationIgnored var isInScheduledMeeting: (() -> Bool)?

    // Settings
    var warningsEnabled: Bool {
        didSet {
            defaults.set(warningsEnabled, forKey: "behaviour.warningsEnabled")
            if !warningsEnabled { activeWarning = nil }
        }
    }

    var distractionWarningMinutes: Double {
        didSet { defaults.set(distractionWarningMinutes, forKey: "behaviour.distractWarnMin") }
    }

    var notificationsEnabled: Bool {
        didSet {
            defaults.set(notificationsEnabled, forKey: "behaviour.notifications")
            if notificationsEnabled { requestNotificationPermissionIfNeeded() }
        }
    }

    var snoozeMinutes: Double {
        didSet { defaults.set(snoozeMinutes, forKey: "behaviour.snoozeMinutes") }
    }

    var defaultFocusMinutes: Double {
        didSet { defaults.set(defaultFocusMinutes, forKey: "behaviour.focusMinutes") }
    }

    var focusRemainingSeconds: TimeInterval {
        guard let session = activeFocusSession else { return 0 }
        return max(0, session.plannedDuration - focusElapsedSeconds)
    }

    var focusProgress: Double {
        guard let session = activeFocusSession, session.plannedDuration > 0 else { return 0 }
        return min(1, focusElapsedSeconds / session.plannedDuration)
    }

    /// `UNUserNotificationCenter.current()` aborts with an Objective-C exception
    /// (`bundleProxyForCurrentProcess is nil`) when invoked from an unbundled
    /// executable such as `swift run`. Gate every call behind this check.
    static var canUseUserNotifications: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    private let store: ActivityStore
    private let defaults: UserDefaults
    private var loopTask: Task<Void, Never>?
    private var focusClockTask: Task<Void, Never>?
    private var lastWarningSegmentID: UUID?
    private var lastNotificationAt: Date?
    private var didSeedDefaults = false
    private var isStartingFocusSession = false
    private var isFinishingFocusSession = false

    init(store: ActivityStore = .shared, defaults: UserDefaults = .standard) {
        self.store = store
        self.defaults = defaults
        warningsEnabled = (defaults.object(forKey: "behaviour.warningsEnabled") as? Bool) ?? true
        distractionWarningMinutes = (defaults.object(forKey: "behaviour.distractWarnMin") as? Double) ?? 8
        notificationsEnabled = (defaults.object(forKey: "behaviour.notifications") as? Bool) ?? true
        snoozeMinutes = (defaults.object(forKey: "behaviour.snoozeMinutes") as? Double) ?? 20
        defaultFocusMinutes = (defaults.object(forKey: "behaviour.focusMinutes") as? Double) ?? 25
    }

    func start(requestNotificationAuthorization: Bool = true) {
        if requestNotificationAuthorization {
            requestNotificationPermissionIfNeeded()
        }
        Task { await restoreFocusSession() }
        guard loopTask == nil else { return }
        loopTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            while !Task.isCancelled {
                if let self {
                    let hasLiveWork = self.activeFocusSession != nil || self.activeWarning != nil
                    if hasLiveWork || self.shouldSkipBackgroundEvaluation?() != true {
                        await self.evaluate(triggerWarnings: true)
                    }
                }
                try? await Task.sleep(for: .seconds(12))
            }
        }
    }

    func stop() {
        loopTask?.cancel()
        loopTask = nil
        focusClockTask?.cancel()
        focusClockTask = nil
    }

    func refresh(triggerWarnings: Bool = false) async {
        await evaluate(triggerWarnings: triggerWarnings)
    }

    // MARK: - Focus sessions

    func startFocusSession(
        title: String? = nil,
        durationMinutes: Double? = nil,
        projectName: String? = nil,
        tag: String? = nil
    ) async {
        guard activeFocusSession == nil, !isStartingFocusSession else { return }
        isStartingFocusSession = true
        defer { isStartingFocusSession = false }

        let minutes = max(1, durationMinutes ?? defaultFocusMinutes)
        let cleanedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let sessionTitle = cleanedTitle.flatMap { $0.isEmpty ? nil : $0 } ?? "Focus session"
        let cleanedProject = projectName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedTag = tag?.trimmingCharacters(in: .whitespacesAndNewlines)
        let session = FocusSession(
            title: sessionTitle,
            plannedDuration: minutes * 60,
            projectName: cleanedProject?.isEmpty == true ? nil : cleanedProject,
            tag: cleanedTag?.isEmpty == true ? nil : cleanedTag
        )

        do {
            lastError = nil
            // Atomically enforce single active focus session inside the store.
            guard let started = try await store.startFocusSessionIfNoneActive(session) else {
                activeFocusSession = try await store.activeFocusSession()
                if let existing = activeFocusSession {
                    focusElapsedSeconds = existing.duration()
                    startFocusClock()
                }
                return
            }
            activeFocusSession = started
            focusElapsedSeconds = 0
            startFocusClock()
            if let warning = activeWarning {
                await dismissWarning(warning)
            }
            await evaluate(triggerWarnings: false)
        } catch {
            lastError = "Could not start focus session: \(error.localizedDescription)"
        }
    }

    func endFocusSession() async {
        await finishFocusSession(status: .endedEarly, endAt: .now)
    }

    func completeRecommendation(_ recommendation: BuildRecommendation) async {
        do {
            let sourceIDs = Set(recommendation.sourceActionIDs + recommendation.sourceIdeaIDs)
            guard !sourceIDs.isEmpty else { return }
            let records = try await store.allInsights()
            for var record in records where sourceIDs.contains(record.id) {
                record.isCompleted = true
                record.updatedAt = .now
                try await store.upsertInsight(record)
            }
            await evaluate(triggerWarnings: false)
        } catch {
            lastError = "Could not complete recommendation: \(error.localizedDescription)"
        }
    }

    private func restoreFocusSession() async {
        do {
            guard let session = try await store.activeFocusSession() else { return }
            if session.scheduledEndAt <= .now {
                activeFocusSession = session
                await finishFocusSession(status: .completed, endAt: session.scheduledEndAt)
            } else {
                activeFocusSession = session
                focusElapsedSeconds = session.duration()
                startFocusClock()
            }
        } catch {
            lastError = "Could not restore focus session: \(error.localizedDescription)"
        }
    }

    private func startFocusClock() {
        focusClockTask?.cancel()
        focusClockTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let session = self.activeFocusSession else { return }
                self.focusElapsedSeconds = session.duration()
                if self.focusRemainingSeconds <= 0 {
                    await self.finishFocusSession(status: .completed, endAt: session.scheduledEndAt)
                    return
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func finishFocusSession(status: FocusSessionStatus, endAt: Date) async {
        guard !isFinishingFocusSession, var session = activeFocusSession else { return }
        isFinishingFocusSession = true
        defer { isFinishingFocusSession = false }

        session.endAt = max(session.startAt, min(endAt, session.scheduledEndAt))
        session.status = status
        do {
            try await store.upsertFocusSession(session)
        } catch {
            lastError = "Could not save focus session: \(error.localizedDescription)"
            return
        }
        focusClockTask?.cancel()
        focusClockTask = nil
        activeFocusSession = nil
        focusElapsedSeconds = 0
        if status == .completed {
            postFocusCompletionNotification(session)
        }
        await evaluate(triggerWarnings: false)
    }

    // MARK: - CRUD helpers

    func saveGoal(_ goal: CreationGoal) async {
        do {
            var validated = goal
            validated.targetValue = goal.metric.clamped(goal.targetValue)
            try await store.upsertGoal(validated)
            goals = try await store.allGoals()
            lastError = nil
            await evaluate(triggerWarnings: false)
        } catch {
            lastError = "Could not save goal: \(error.localizedDescription)"
        }
    }

    func deleteGoal(_ goal: CreationGoal) async {
        do {
            try await store.deleteGoal(id: goal.id)
            goals = try await store.allGoals()
            lastError = nil
            await evaluate(triggerWarnings: false)
        } catch {
            lastError = "Could not delete goal: \(error.localizedDescription)"
        }
    }

    func saveProject(_ project: ProjectDefinition) async {
        do {
            try await store.upsertProject(project)
            projects = try await store.allProjects()
            lastError = nil
            await evaluate(triggerWarnings: false)
        } catch {
            lastError = "Could not save project: \(error.localizedDescription)"
        }
    }

    func deleteProject(_ project: ProjectDefinition) async {
        do {
            try await store.deleteProject(id: project.id)
            projects = try await store.allProjects()
            lastError = nil
            await evaluate(triggerWarnings: false)
        } catch {
            lastError = "Could not delete project: \(error.localizedDescription)"
        }
    }

    func dismissWarning(_ warning: BehaviourWarning) async {
        var updated = warning
        updated.dismissed = true
        do {
            try await store.upsertWarning(updated)
            if activeWarning?.id == warning.id { activeWarning = nil }
            recentWarnings = try await store.recentWarnings(limit: 20)
        } catch {
            lastError = "Could not dismiss warning: \(error.localizedDescription)"
        }
    }

    func snoozeWarning(_ warning: BehaviourWarning) async {
        var updated = warning
        updated.snoozedUntil = Date().addingTimeInterval(snoozeMinutes * 60)
        do {
            try await store.upsertWarning(updated)
            if activeWarning?.id == warning.id { activeWarning = nil }
            recentWarnings = try await store.recentWarnings(limit: 20)
        } catch {
            lastError = "Could not snooze warning: \(error.localizedDescription)"
        }
    }

    func seedDefaultsIfNeeded() async throws {
        guard !didSeedDefaults else { return }
        try await store.loadIfNeeded()
        let existingGoals = try await store.allGoals()
        let defaultsSeededKey = "behaviour.defaultGoalsSeeded"
        if !defaults.bool(forKey: defaultsSeededKey) {
            if existingGoals.isEmpty {
                let defaultGoals = [
                    CreationGoal(title: "Deep work", metric: .deepWorkMinutes, targetValue: 120),
                    CreationGoal(title: "Creation time", metric: .creationMinutes, targetValue: 90),
                    CreationGoal(title: "Distraction cap", metric: .maxDistractionMinutes, targetValue: 45),
                    CreationGoal(title: "Focus score", metric: .focusScore, targetValue: 65),
                ]
                for goal in defaultGoals {
                    try await store.upsertGoal(goal)
                }
            }
            defaults.set(true, forKey: defaultsSeededKey)
        }
        goals = try await store.allGoals()
        projects = try await store.allProjects()
        didSeedDefaults = true
    }

    // MARK: - Core evaluation

    private func evaluate(triggerWarnings: Bool) async {
        guard !isEvaluating else { return }
        isEvaluating = true
        defer {
            isEvaluating = false
            lastEvaluatedAt = .now
        }

        do {
            try await seedDefaultsIfNeeded()

            let inputs = try await store.behaviourInputs()

            goals = inputs.goals
            projects = inputs.projects
            recentWarnings = inputs.recentWarnings

            let todayDeep = inputs.todayAnalytics.deepWorkDuration / 60
            let todayDistract = inputs.todayDistractionMinutes

            let goalProgress = goals.map { goal -> GoalProgress in
                let current: Double
                switch goal.metric {
                case .deepWorkMinutes: current = todayDeep
                case .creationMinutes: current = inputs.todayCreationMinutes
                case .learningMinutes: current = inputs.todayLearningMinutes
                case .focusScore: current = inputs.todayAnalytics.focusScore
                case .maxDistractionMinutes: current = todayDistract
                }
                return GoalProgress(goal: goal, currentValue: current, unitLabel: goal.metric.unitLabel)
            }

            let streak = focusStreakDays(deepWorkByDay: inputs.deepWorkByDay)

            if triggerWarnings && isInScheduledMeeting?() != true {
                await maybeEmitDistractionWarning(
                    openSegment: inputs.openSegment,
                    todayDistractMinutes: todayDistract,
                    goalProgress: goalProgress
                )
            }

            let active = displayableWarning(from: recentWarnings)
            activeWarning = active

            snapshot = BehaviourSnapshot(
                generatedAt: .now,
                goalProgress: goalProgress,
                projectScores: inputs.projectScores,
                weekly: inputs.weekly,
                recommendations: inputs.recommendations,
                activeWarning: active,
                todayDistractionMinutes: todayDistract,
                todayDeepWorkMinutes: todayDeep,
                todayCreationMinutes: inputs.todayCreationMinutes,
                focusStreakDays: streak
            )
            lastError = nil
        } catch {
            lastError = "Behaviour evaluation failed: \(error.localizedDescription)"
        }
    }

    private func displayableWarning(from warnings: [BehaviourWarning]) -> BehaviourWarning? {
        guard warningsEnabled else { return nil }
        if warnings.contains(where: { ($0.snoozedUntil ?? .distantPast) > .now }) { return nil }
        return warnings.first(where: \.isActive)
    }

    struct WarningCandidate: Sendable {
        var priority: Int
        var severity: WarningSeverity
        var title: String
        var message: String
        var domain: String?
        var appName: String?
        var segmentID: UUID?
    }

    static func selectWarningCandidate(
        openSegment open: ActivitySegment?,
        distractionWarningMinutes: Double,
        todayDistractMinutes: Double,
        goalProgress: [GoalProgress],
        hasActiveFocusSession: Bool,
        now: Date = .now,
        calendar: Calendar = .current
    ) -> WarningCandidate? {
        var candidates: [WarningCandidate] = []

        // 1) Daily distraction cap exceeded (highest priority, day-scoped — no segmentID).
        if let cap = goalProgress.first(where: { $0.goal.metric == .maxDistractionMinutes && $0.goal.isEnabled }),
           !cap.isMet {
            candidates.append(
                WarningCandidate(
                    priority: 300,
                    severity: .critical,
                    title: "Distraction cap exceeded",
                    message: String(
                        format: "Today’s distraction is %.0f min (cap %.0f). Time to switch to deep work.",
                        cap.currentValue,
                        cap.goal.targetValue
                    ),
                    domain: nil,
                    appName: nil,
                    segmentID: nil
                )
            )
        }

        // 2) Active distraction segment exceeding threshold (segment-scoped).
        if let open, open.sessionKind == .distraction || open.category == .entertainment {
            let (dayStart, dayEnd) = AnalyticsService.dayInterval(for: now, calendar: calendar)
            let minutes = AnalyticsService.clippedDuration(open, dayStart: dayStart, dayEnd: dayEnd, now: now) / 60
            if minutes >= distractionWarningMinutes {
                let severity: WarningSeverity = minutes >= distractionWarningMinutes * 2 ? .critical : .caution
                let label = open.domain ?? open.appName
                candidates.append(
                    WarningCandidate(
                        priority: severity == .critical ? 250 : 200,
                        severity: severity,
                        title: "Still on \(label)?",
                        message: "You've been in a distraction session for \(Int(minutes)) minutes. Return to a creation block?",
                        domain: open.domain,
                        appName: open.appName,
                        segmentID: open.id
                    )
                )
            }
        }

        // 3) Deep work goal lagging late in the day (day-scoped — no segmentID).
        let hour = calendar.component(.hour, from: now)
        if hour >= 16,
           !hasActiveFocusSession,
           let deepGoal = goalProgress.first(where: { $0.goal.metric == .deepWorkMinutes && $0.goal.isEnabled }),
           deepGoal.ratio < 0.4,
           todayDistractMinutes > deepGoal.currentValue {
            candidates.append(
                WarningCandidate(
                    priority: 100,
                    severity: .caution,
                    title: "Deep work behind",
                    message: String(
                        format: "Deep work %.0f/%.0f min and distraction is winning. Start a focus block now.",
                        deepGoal.currentValue,
                        deepGoal.goal.targetValue
                    ),
                    domain: nil,
                    appName: nil,
                    segmentID: nil
                )
            )
        }

        return candidates.max { $0.priority < $1.priority }
    }

    private func maybeEmitDistractionWarning(
        openSegment open: ActivitySegment?,
        todayDistractMinutes: Double,
        goalProgress: [GoalProgress]
    ) async {
        guard warningsEnabled else { return }

        if recentWarnings.contains(where: { ($0.snoozedUntil ?? .distantPast) > .now }) {
            return
        }

        guard let candidate = Self.selectWarningCandidate(
            openSegment: open,
            distractionWarningMinutes: distractionWarningMinutes,
            todayDistractMinutes: todayDistractMinutes,
            goalProgress: goalProgress,
            hasActiveFocusSession: activeFocusSession != nil
        ) else {
            if let shown = displayableWarning(from: recentWarnings), shown.segmentID != nil {
                await dismissWarning(shown)
            }
            return
        }

        if recentWarnings.contains(where: {
            $0.title == candidate.title && $0.isActive && Date().timeIntervalSince($0.createdAt) < 60 * 60
        }) {
            return
        }

        if let segmentID = candidate.segmentID, segmentID == lastWarningSegmentID,
           let last = recentWarnings.first,
           Date().timeIntervalSince(last.createdAt) < 10 * 60 {
            return
        }

        let warning = BehaviourWarning(
            severity: candidate.severity,
            title: candidate.title,
            message: candidate.message,
            domain: candidate.domain,
            appName: candidate.appName,
            segmentID: candidate.segmentID
        )
        do {
            try await store.upsertWarning(warning)
            recentWarnings = try await store.recentWarnings(limit: 20)
            lastWarningSegmentID = candidate.segmentID
            postNotification(warning)
        } catch {
            lastError = "Could not save warning: \(error.localizedDescription)"
        }
    }

    private func focusStreakDays(deepWorkByDay: [Date: TimeInterval]) -> Int {
        let cal = Calendar.current
        var streak = 0
        var day = cal.startOfDay(for: .now)
        for _ in 0..<365 {
            if (deepWorkByDay[day] ?? 0) >= 30 * 60 {
                streak += 1
            } else if streak == 0 && cal.isDateInToday(day) {
                // Today may simply not be finished yet; don't break the streak on it.
            } else {
                break
            }
            guard let previous = cal.date(byAdding: .day, value: -1, to: day) else { break }
            day = previous
        }
        return streak
    }

    func requestNotificationPermissionIfNeeded() {
        guard notificationsEnabled, Self.canUseUserNotifications else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func postFocusCompletionNotification(_ session: FocusSession) {
        guard notificationsEnabled, Self.canUseUserNotifications else { return }
        let content = UNMutableNotificationContent()
        content.title = "Focus session complete"
        content.body = "You completed \(Int(session.plannedDuration / 60)) minutes on \(session.title)."
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "focus-\(session.id.uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }

    private func postNotification(_ warning: BehaviourWarning) {
        guard notificationsEnabled, Self.canUseUserNotifications else { return }
        if let lastNotificationAt, Date().timeIntervalSince(lastNotificationAt) < 15 * 60 {
            return
        }
        lastNotificationAt = .now

        let content = UNMutableNotificationContent()
        content.title = warning.title
        content.body = warning.message
        content.sound = .default
        let req = UNNotificationRequest(
            identifier: warning.id.uuidString,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }
}

import Foundation

/// What a cycle is allowed to fetch. Local analysis and page capture are
/// separate concerns so a view appearing can never trigger network requests
/// unless the capture preference (or an explicit user action) allows it.
enum IntelligenceRunMode: Sendable {
    /// Background cycle: fetch only when auto-capture is enabled and tracking is active.
    case automatic
    /// Classification + insights only; never touches the network.
    case localOnly
    /// An explicitly chosen fetch/retry action: fetch even when auto-capture is off.
    case full
}

protocol ContentCapturing: Sendable {
    func capture(for segment: ActivitySegment) async -> ContentArtifact
}

/// Orchestrates content capture, classification, and insight generation.
/// Heavy NLP classification and insight analysis run off `@MainActor`.
@MainActor
@Observable
final class IntelligenceService {
    private(set) var isRunning = false
    private(set) var lastRunAt: Date?
    private(set) var lastError: String?
    private(set) var progressLabel: String = ""
    private(set) var report: IntelligenceReport?
    private(set) var insights: [InsightRecord] = []
    private(set) var recentArtifacts: [ContentArtifact] = []
    private(set) var isTrackingPaused = false
    private var reportsByDay: [Date: IntelligenceReport] = [:]
    private var artifactsByDay: [Date: [ContentArtifact]] = [:]
    private var cacheOrder: [Date] = []
    private static let maxCachedDays = 14

    var autoCaptureEnabled: Bool {
        didSet {
            defaults.set(autoCaptureEnabled, forKey: "intel.autoCapture")
            if !autoCaptureEnabled, activeCaptureIsAutomatic { activeCaptureTask?.cancel() }
        }
    }

    /// Minimum segment duration before we bother fetching content.
    var minimumCaptureDuration: TimeInterval {
        didSet { defaults.set(minimumCaptureDuration, forKey: "intel.minCaptureDuration") }
    }

    /// Optional predicate used by the periodic loop to skip background cycles
    /// when tracking is paused or the user is idle.
    @ObservationIgnored var shouldSkipAutomaticCycle: (() -> Bool)?

    private let store: ActivityStore
    private let capture: any ContentCapturing
    private let defaults: UserDefaults
    private var loopTask: Task<Void, Never>?
    private var activeCaptureTask: Task<ContentArtifact, Never>?
    private var activeCaptureIsAutomatic = false
    private var cycleWaiters: [(id: UUID, continuation: CheckedContinuation<Void, Never>)] = []

    init(
        store: ActivityStore = .shared,
        defaults: UserDefaults = .standard,
        capture: any ContentCapturing = ContentCaptureService.shared
    ) {
        self.store = store
        self.defaults = defaults
        self.capture = capture
        // Explicit opt-in: never send background network requests to visited URLs
        // unless the user enables page capture.
        let auto = defaults.object(forKey: "intel.autoCapture") as? Bool
        autoCaptureEnabled = auto ?? false
        let minDur = defaults.object(forKey: "intel.minCaptureDuration") as? Double
        minimumCaptureDuration = minDur ?? 45
    }

    func start() {
        guard loopTask == nil else { return }
        loopTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            while !Task.isCancelled {
                if let self, !self.isTrackingPaused, self.shouldSkipAutomaticCycle?() != true {
                    await self.runCycle()
                }
                try? await Task.sleep(for: .seconds(45))
            }
        }
    }

    func stop() {
        loopTask?.cancel()
        loopTask = nil
        activeCaptureTask?.cancel()
    }

    /// Pausing tracking cancels any in-flight automatic network fetch and
    /// prevents background fetching until resumed.
    func setTrackingPaused(_ paused: Bool) {
        isTrackingPaused = paused
        if paused, activeCaptureIsAutomatic {
            activeCaptureTask?.cancel()
        }
    }

    func invalidateCache(for day: Date? = nil) {
        if let day {
            let key = Calendar.current.startOfDay(for: day)
            reportsByDay.removeValue(forKey: key)
            artifactsByDay.removeValue(forKey: key)
            cacheOrder.removeAll { $0 == key }
        } else {
            reportsByDay.removeAll()
            artifactsByDay.removeAll()
            cacheOrder.removeAll()
        }
    }

    /// Explicit analysis. Waits cleanly via continuations (no polling loop)
    /// when another cycle is already running, and exits immediately if cancelled.
    func runNow(for day: Date = .now, mode: IntelligenceRunMode = .automatic) async {
        while isRunning {
            guard !Task.isCancelled else { return }
            let waiterID = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if !isRunning || Task.isCancelled {
                        continuation.resume()
                    } else {
                        cycleWaiters.append((id: waiterID, continuation: continuation))
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.resumeWaiter(id: waiterID)
                }
            }
            guard !Task.isCancelled else { return }
        }
        guard !Task.isCancelled else { return }
        await runCycle(forceDay: day, mode: mode)
    }

    private func resumeWaiter(id: UUID) {
        if let idx = cycleWaiters.firstIndex(where: { $0.id == id }) {
            let entry = cycleWaiters.remove(at: idx)
            entry.continuation.resume()
        }
    }

    private func resumeNextWaiter() {
        guard !cycleWaiters.isEmpty else { return }
        let next = cycleWaiters.removeFirst()
        next.continuation.resume()
    }

    func report(for day: Date) -> IntelligenceReport? {
        reportsByDay[Calendar.current.startOfDay(for: day)]
    }

    func artifacts(for day: Date) -> [ContentArtifact] {
        artifactsByDay[Calendar.current.startOfDay(for: day)] ?? []
    }

    private func runCycle(forceDay: Date? = nil, mode: IntelligenceRunMode = .automatic) async {
        guard !isRunning, !Task.isCancelled else { return }
        isRunning = true
        lastError = nil
        progressLabel = "Classifying sessions…"
        defer {
            isRunning = false
            progressLabel = ""
            lastRunAt = .now
            resumeNextWaiter()
        }

        do {
            try await store.loadIfNeeded()
            let day = forceDay ?? .now
            let (dayStart, dayEnd) = AnalyticsService.dayInterval(for: day)
            // Read revisions first, then only the target day's segments (not all history).
            let revisions = try await store.allSegmentRevisions()
            let daySegments = try await store.segments(from: dayStart, to: dayEnd)
            try Task.checkCancellation()

            // 1) Classify day segments off the main actor.
            progressLabel = "Updating classifications…"
            let contentByID = try await store.contentMap(for: daySegments.map(\.id))
            let patches = await Task.detached(priority: .utility) {
                var resultPatches: [ActivityStore.ClassificationPatch] = []
                for segment in daySegments where !segment.isIdle {
                    if Task.isCancelled { break }
                    let result = SessionClassifier.classify(segment, contentText: contentByID[segment.id]?.text)
                    if segment.category != result.category
                        || segment.sessionKind != result.kind
                        || segment.topics != result.topics {
                        resultPatches.append(
                            ActivityStore.ClassificationPatch(
                                id: segment.id,
                                category: result.category,
                                sessionKind: result.kind,
                                topics: result.topics
                            )
                        )
                    }
                }
                return resultPatches
            }.value
            try Task.checkCancellation()
            try await store.applyClassificationPatches(patches, expectedRevisions: revisions)

            // 2) Capture content for eligible browser segments.
            if mode == .full || (mode == .automatic && autoCaptureEnabled && !isTrackingPaused) {
                progressLabel = "Capturing page content…"
                let candidates = daySegments.filter {
                    Self.shouldCapture($0, mode: mode, minimumDuration: minimumCaptureDuration)
                }
                let batch = candidates.sorted { $0.duration > $1.duration }.prefix(mode == .full ? 25 : 6)
                for candidate in batch {
                    try Task.checkCancellation()
                    if mode == .automatic && (!autoCaptureEnabled || isTrackingPaused) { break }
                    guard let segment = try await Self.prepareCapture(
                        id: candidate.id, mode: mode,
                        minimumDuration: minimumCaptureDuration, store: store
                    ) else { continue }
                    guard !Task.isCancelled, mode != .automatic || (autoCaptureEnabled && !isTrackingPaused) else {
                        try await Self.restoreCaptureStatus(for: segment, store: store)
                        break
                    }
                    progressLabel = "Fetching \(segment.domain ?? segment.appName)…"
                    let captureTask = Task { await capture.capture(for: segment) }
                    activeCaptureTask = captureTask
                    activeCaptureIsAutomatic = mode == .automatic
                    let artifact = await withTaskCancellationHandler {
                        await captureTask.value
                    } onCancel: {
                        captureTask.cancel()
                    }
                    activeCaptureTask = nil
                    activeCaptureIsAutomatic = false
                    if captureTask.isCancelled {
                        try await Self.restoreCaptureStatus(for: segment, store: store)
                        break
                    } else {
                        try await Self.persistCapture(artifact, for: segment, store: store)
                    }
                }
            }

            // 3) Build insights for the day off the main actor.
            try Task.checkCancellation()
            progressLabel = "Generating insights…"
            let refreshed = try await store.segments(from: dayStart, to: dayEnd)
            let contentMap = try await store.contentMap(for: refreshed.map(\.id))
            let analysis = await Task.detached(priority: .utility) {
                InsightEngine.analyze(
                    dayStart: dayStart,
                    dayEnd: dayEnd,
                    segments: refreshed,
                    contentBySegment: contentMap
                )
            }.value
            try Task.checkCancellation()

            try await store.replaceGeneratedInsights(dayStart: dayStart, with: analysis.insights)

            let artifacts = Array(
                contentMap.values
                    .sorted { $0.fetchedAt > $1.fetchedAt }
                    .prefix(12)
            )
            self.report = analysis.report
            self.insights = try await store.insights(on: dayStart)
            self.recentArtifacts = artifacts
            storeCachedDay(dayStart, report: analysis.report, artifacts: artifacts)
        } catch is CancellationError {
            // A cancelled view/background task is not an analysis failure.
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func storeCachedDay(_ dayStart: Date, report: IntelligenceReport, artifacts: [ContentArtifact]) {
        reportsByDay[dayStart] = report
        artifactsByDay[dayStart] = artifacts
        cacheOrder.removeAll { $0 == dayStart }
        cacheOrder.append(dayStart)
        while cacheOrder.count > Self.maxCachedDays {
            let evicted = cacheOrder.removeFirst()
            reportsByDay.removeValue(forKey: evicted)
            artifactsByDay.removeValue(forKey: evicted)
        }
    }

    private nonisolated static func shouldCapture(
        _ segment: ActivitySegment, mode: IntelligenceRunMode, minimumDuration: TimeInterval
    ) -> Bool {
        guard !segment.isIdle, segment.duration >= minimumDuration,
              segment.urlString != nil || CategoryClassifier.isBrowser(bundleIdentifier: segment.bundleIdentifier)
        else { return false }
        if segment.contentStatus == .ready { return false }
        if segment.contentStatus == .skipped || segment.contentStatus == .failed { return mode == .full }
        return true
    }

    private static func prepareCapture(
        id: UUID, mode: IntelligenceRunMode, minimumDuration: TimeInterval, store: isolated ActivityStore
    ) throws -> ActivitySegment? {
        guard !Task.isCancelled,
              let segment = try store.segment(id: id),
              shouldCapture(segment, mode: mode, minimumDuration: minimumDuration)
        else { return nil }
        try store.setContentStatus(id: id, status: .pending)
        return segment
    }

    private static func restoreCaptureStatus(
        for captured: ActivitySegment, store: isolated ActivityStore
    ) throws {
        guard let current = try store.segment(id: captured.id), current.contentStatus == .pending else { return }
        let status = current.urlString == captured.urlString ? captured.contentStatus : .none
        try store.setContentStatus(id: captured.id, status: status)
    }

    private static func persistCapture(
        _ artifact: ContentArtifact, for captured: ActivitySegment, store: isolated ActivityStore
    ) throws {
        guard let current = try store.segmentSnapshot(id: captured.id) else { return }
        guard !Task.isCancelled, current.segment.urlString == captured.urlString, !current.segment.isIdle else {
            try restoreCaptureStatus(for: captured, store: store)
            return
        }
        var updated = current.segment
        updated.contentStatus = artifact.status
        if artifact.status == .ready {
            updated.contentSummary = InsightEngine.summarizeText(artifact.text, maxSentences: 2)
            let result = SessionClassifier.classify(updated, contentText: artifact.text)
            updated.sessionKind = result.kind
            updated.topics = result.topics
            updated.category = result.category
        }
        let applied = try store.applyCaptureResult(
            id: captured.id,
            contentStatus: updated.contentStatus,
            contentSummary: updated.contentSummary,
            classification: ActivityStore.ClassificationPatch(
                id: captured.id, category: updated.category,
                sessionKind: updated.sessionKind, topics: updated.topics
            ),
            expectedRevision: current.revision
        )
        if applied { try store.upsertContent(artifact) }
    }
}

extension ContentCaptureService: ContentCapturing {}

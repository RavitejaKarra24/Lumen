import AppKit
import Foundation

/// Polls the frontmost app/URL and writes continuous ActivitySegment rows.
@MainActor
@Observable
final class ActivityRecorder {
    private(set) var isRunning = false
    private(set) var isSuspended = false
    private(set) var currentSnapshot: BrowserInspector.Snapshot?
    private(set) var isCurrentlyIdle = false
    private(set) var lastTickAt: Date?
    private(set) var secondsIdle: TimeInterval = 0
    private(set) var openSegmentID: UUID?
    /// Last recording error, for surfacing in the UI instead of failing silently.
    private(set) var lastError: String?

    var pollInterval: TimeInterval = 2.0
    var idleThreshold: TimeInterval = 120
    /// Minimum duration before a segment is kept when it ends (filters flicker).
    var minimumSegmentDuration: TimeInterval = 1.5
    /// How often the open segment's heartbeat is written. Every heartbeat rewrites
    /// the segment file, so this trades crash-recovery precision for far less disk
    /// churn on a tracker that runs all day.
    var observationInterval: TimeInterval = 30

    /// Optional provider returning the active Calendar meeting title when
    /// opt-in Calendar awareness is enabled.
    @ObservationIgnored var activeMeetingTitleProvider: (() -> String?)?

    private let store: ActivityStore
    private var timer: Timer?
    private var transitionTask: Task<Void, Never>?
    private var recordingSince: Date = .now
    private let inspector = BrowserInspector()
    private var idleDetector = IdleDetector(threshold: 120)
    private var workspaceObservers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []

    init(store: ActivityStore = .shared) {
        self.store = store
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        isSuspended = false
        recordingSince = .now
        idleDetector = IdleDetector(threshold: idleThreshold)
        installSystemObservers()
        startTimer()
        tick()
    }

    /// Stops polling immediately so rapid Pause -> Resume cannot race, then
    /// closes the open segment asynchronously.
    func stop() {
        stopSynchronously()
        Task { await closeAfterPendingTransition(at: .now, flush: false) }
    }

    func stopAndClose() async {
        stopSynchronously()
        await closeAfterPendingTransition(at: .now, flush: true)
    }

    /// Synchronously halts timers and observers without awaiting async I/O.
    /// Used by `applicationWillTerminate` before its final store close/flush.
    func stopSynchronously() {
        isRunning = false
        isSuspended = false
        timer?.invalidate()
        timer = nil
        removeSystemObservers()
    }

    func updateIdleThreshold(_ value: TimeInterval) {
        idleThreshold = value
        idleDetector = IdleDetector(threshold: value)
    }

    private func startTimer() {
        timer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func suspendForSystemEvent() {
        guard isRunning, !isSuspended else { return }
        isSuspended = true
        timer?.invalidate()
        timer = nil
        Task { [weak self] in
            await self?.closeAfterPendingTransition(at: .now, flush: true)
        }
    }

    private func resumeFromSystemEvent() {
        guard isRunning, isSuspended else { return }
        isSuspended = false
        recordingSince = .now
        startTimer()
        tick()
    }

    // MARK: - Tick

    private func tick() {
        guard isRunning, !isSuspended, transitionTask == nil else { return }
        lastTickAt = .now

        secondsIdle = idleDetector.secondsIdle()
        let idle = secondsIdle >= idleThreshold
        isCurrentlyIdle = idle

        let now = Date.now
        let lastInputAt = now.addingTimeInterval(-secondsIdle)
        // Skip Accessibility IPC completely when idle. When active, identify
        // the frontmost PID on MainActor and run all AX / Mozilla I/O off-main.
        let frontmost = idle ? nil : BrowserInspector.currentFrontmostApp()
        let inspector = self.inspector

        transitionTask = Task { [weak self] in
            guard let self else { return }
            defer { self.transitionTask = nil }
            do {
                let snapshot: BrowserInspector.Snapshot?
                if !idle, let frontmost {
                    snapshot = await Task.detached(priority: .userInitiated) {
                        inspector.capture(frontmost: frontmost)
                    }.value
                } else {
                    snapshot = nil
                }

                // Re-check lifecycle after the off-main AX hop: do not write
                // new observations if paused, suspended, or sleeping.
                guard self.isRunning, !self.isSuspended else { return }
                if let snapshot {
                    self.currentSnapshot = snapshot
                }

                try await self.store.loadIfNeeded()
                let open = try await self.store.openSegment()
                if idle {
                    try await Self.recordIdle(
                        now: now,
                        idleSince: lastInputAt,
                        recordingSince: self.recordingSince,
                        minimumDuration: self.minimumSegmentDuration,
                        observationInterval: self.observationInterval,
                        store: self.store
                    )
                } else if let snapshot {
                    try await self.handleActive(snapshot: snapshot, now: now, lastInputAt: lastInputAt, open: open)
                }
                self.openSegmentID = try await self.store.openSegment()?.id
                self.lastError = nil
            } catch {
                self.lastError = error.localizedDescription
            }
        }
    }

    nonisolated static func idleCloseStart(openStart: Date, idleSince: Date, now: Date) -> Date {
        max(openStart, min(idleSince, now))
    }

    /// Reconcile in one store turn: no recorder/editor operation can interleave
    /// between trimming active rows and inserting the replacement idle interval.
    static func recordIdle(
        now: Date,
        idleSince: Date,
        recordingSince: Date,
        minimumDuration: TimeInterval,
        observationInterval: TimeInterval,
        store: isolated ActivityStore
    ) throws {
        let idleStart = max(min(recordingSince, now), min(idleSince, now))
        if let open = try store.openSegment() {
            if open.isIdle {
                if now.timeIntervalSince(open.lastObservedAt ?? open.startAt) >= observationInterval {
                    try store.updateObservation(id: open.id, at: now)
                }
                return
            }
            let closeAt = Self.idleCloseStart(openStart: open.startAt, idleSince: idleStart, now: now)
            try store.closeSegment(id: open.id, at: closeAt, minimumDuration: minimumDuration)
        }

        try store.trimLastClosedSegment(to: idleStart)
        try store.insert(ActivitySegment(
            startAt: idleStart,
            lastObservedAt: now,
            appName: "Idle",
            bundleIdentifier: "lumen.idle",
            windowTitle: "Away",
            isIdle: true,
            category: .other,
            sessionKind: .idle
        ))
    }

    private func handleActive(
        snapshot: BrowserInspector.Snapshot,
        now: Date,
        lastInputAt: Date,
        open: ActivitySegment?
    ) async throws {
        let rawDomain = snapshot.isPrivate ? nil : CategoryClassifier.domain(from: snapshot.urlString)
        let exclusion = try await store.matchingExclusion(
            bundleIdentifier: snapshot.bundleIdentifier,
            appName: snapshot.appName,
            domain: rawDomain
        )
        if exclusion == .ignoreCompletely {
            if let open {
                try await store.closeSegment(id: open.id, at: now, minimumDuration: minimumSegmentDuration)
            }
            return
        }

        var effectiveSnapshot = snapshot
        if exclusion == .appOnly {
            effectiveSnapshot.isPrivate = true
            effectiveSnapshot.windowTitle = ""
            effectiveSnapshot.urlString = nil
        }

        let domain = effectiveSnapshot.isPrivate ? nil : CategoryClassifier.domain(from: effectiveSnapshot.urlString)
        let rules = try await store.allClassificationRules()
        let activeMeeting = activeMeetingTitleProvider?()
        let baseCategory = CategoryClassifier.classify(
            bundleIdentifier: effectiveSnapshot.bundleIdentifier,
            appName: effectiveSnapshot.appName,
            domain: domain,
            windowTitle: effectiveSnapshot.windowTitle,
            rules: rules
        )

        if let open {
            if open.isIdle {
                let resumeAt = max(open.startAt, min(lastInputAt, now))
                try await store.closeSegment(id: open.id, at: resumeAt, minimumDuration: minimumSegmentDuration)
                try await insertSegment(
                    snapshot: effectiveSnapshot,
                    domain: domain,
                    baseCategory: baseCategory,
                    rules: rules,
                    activeMeeting: activeMeeting,
                    startAt: resumeAt
                )
                return
            } else if sameContext(open, snapshot: effectiveSnapshot) {
                try await Self.recordObservation(
                    id: open.id, snapshot: effectiveSnapshot, now: now,
                    observationInterval: observationInterval,
                    activeMeeting: activeMeeting,
                    store: store
                )
                return
            } else {
                try await store.closeSegment(id: open.id, at: now, minimumDuration: minimumSegmentDuration)
            }
        }

        try await insertSegment(
            snapshot: effectiveSnapshot,
            domain: domain,
            baseCategory: baseCategory,
            rules: rules,
            activeMeeting: activeMeeting,
            startAt: now
        )
    }

    /// Read live enrichment and apply the touch without an intervening actor
    /// hop. A heartbeat is not new classification evidence.
    static func recordObservation(
        id: UUID,
        snapshot: BrowserInspector.Snapshot,
        now: Date,
        observationInterval: TimeInterval,
        activeMeeting: String? = nil,
        store: isolated ActivityStore
    ) throws {
        guard var current = try store.segment(id: id), current.isOpen, !current.isIdle else { return }
        let heartbeatDue = now.timeIntervalSince(current.lastObservedAt ?? current.startAt) >= observationInterval
        let effectiveTitle = snapshot.isPrivate ? "" : snapshot.windowTitle
        let effectiveURL = snapshot.isPrivate ? nil : snapshot.urlString
        guard current.windowTitle != effectiveTitle || current.urlString != effectiveURL else {
            if heartbeatDue { try store.updateObservation(id: id, at: now) }
            return
        }
        current.windowTitle = effectiveTitle
        current.urlString = effectiveURL
        current.domain = CategoryClassifier.domain(from: effectiveURL)
        if heartbeatDue { current.lastObservedAt = now }
        let rules = try store.allClassificationRules()
        current.category = CategoryClassifier.classify(
            bundleIdentifier: snapshot.bundleIdentifier,
            appName: snapshot.appName,
            domain: current.domain,
            windowTitle: current.windowTitle,
            rules: rules
        )
        let artifact = try store.content(for: id)
        // Compare normalized URLs so fragment/UTM changes do not discard
        // already-captured content and revert classification.
        let urlsMatch = Self.normalizedTrackingURL(artifact?.urlString) == Self.normalizedTrackingURL(effectiveURL)
        let contentText = artifact?.status == .ready && urlsMatch ? artifact?.text : nil
        var classified = SessionClassifier.classify(current, contentText: contentText, extractTopics: false, rules: rules)
        if activeMeeting != nil {
            classified.kind = .meeting
            classified.category = .communication
        }
        try store.applyRecordingTouch(
            id: id, windowTitle: current.windowTitle, urlString: current.urlString,
            domain: current.domain, lastObservedAt: current.lastObservedAt,
            category: classified.category, sessionKind: classified.kind, topics: classified.topics
        )
    }

    private func insertSegment(
        snapshot: BrowserInspector.Snapshot,
        domain: String?,
        baseCategory: ActivityCategory,
        rules: [ClassificationRule],
        activeMeeting: String?,
        startAt: Date
    ) async throws {
        var segment = ActivitySegment(
            startAt: startAt,
            appName: snapshot.appName,
            bundleIdentifier: snapshot.bundleIdentifier,
            windowTitle: snapshot.isPrivate ? "" : snapshot.windowTitle,
            urlString: snapshot.isPrivate ? nil : snapshot.urlString,
            domain: domain,
            isIdle: false,
            category: baseCategory
        )
        var classified = SessionClassifier.classify(segment, extractTopics: false, rules: rules)
        if let activeMeeting, !activeMeeting.isEmpty {
            classified.kind = .meeting
            classified.category = .communication
            if !segment.tags.contains("meeting") {
                segment.tags.append("meeting")
            }
            if segment.notes.isEmpty {
                segment.notes = "Calendar: \(activeMeeting)"
            }
        }
        segment.category = classified.category
        segment.sessionKind = classified.kind
        segment.topics = classified.topics
        try await store.insert(segment)
    }

    private func sameContext(
        _ segment: ActivitySegment,
        snapshot: BrowserInspector.Snapshot
    ) -> Bool {
        if segment.bundleIdentifier != snapshot.bundleIdentifier {
            return false
        }
        if snapshot.isPrivate {
            return segment.urlString == nil && segment.windowTitle.isEmpty
        }
        if CategoryClassifier.isBrowser(bundleIdentifier: snapshot.bundleIdentifier) {
            // If neither has a URL (e.g. missing AX or ambiguous tab), split on title.
            if segment.urlString == nil && snapshot.urlString == nil {
                return normalizedTitle(segment.windowTitle) == normalizedTitle(snapshot.windowTitle)
            }
            return Self.normalizedTrackingURL(segment.urlString) == Self.normalizedTrackingURL(snapshot.urlString)
        }
        return normalizedTitle(segment.windowTitle) == normalizedTitle(snapshot.windowTitle)
    }

    nonisolated static func normalizedTrackingURL(_ value: String?) -> String? {
        guard let value, var components = URLComponents(string: value) else { return value }
        components.fragment = nil
        components.host = components.host?.lowercased()
        components.queryItems = components.queryItems?
            .filter {
                let name = $0.name.lowercased()
                return !name.hasPrefix("utm_") && name != "fbclid" && name != "gclid"
            }
            .sorted { $0.name < $1.name }
        if components.queryItems?.isEmpty == true { components.queryItems = nil }
        return components.string
    }

    private func normalizedTitle(_ title: String) -> String {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func closeAfterPendingTransition(at date: Date, flush: Bool) async {
        let pending = transitionTask
        await pending?.value
        await closeOpenSegment(at: date, flush: flush)
    }

    private func closeOpenSegment(at date: Date, flush: Bool) async {
        do {
            if let open = try await store.openSegment() {
                try await store.closeSegment(id: open.id, at: date, minimumDuration: minimumSegmentDuration)
            }
            if flush {
                try await store.flush()
            }
            openSegmentID = nil
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: - Workspace & Screen Lock Observers

    private func installSystemObservers() {
        removeSystemObservers()
        let workspace = NSWorkspace.shared.notificationCenter

        workspaceObservers.append(workspace.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        })

        workspaceObservers.append(workspace.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.suspendForSystemEvent() }
        })

        workspaceObservers.append(workspace.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.resumeFromSystemEvent() }
        })

        workspaceObservers.append(workspace.addObserver(
            forName: NSWorkspace.sessionDidResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.suspendForSystemEvent() }
        })

        workspaceObservers.append(workspace.addObserver(
            forName: NSWorkspace.sessionDidBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.resumeFromSystemEvent() }
        })

        let distributed = DistributedNotificationCenter.default()
        distributedObservers.append(distributed.addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.suspendForSystemEvent() }
        })

        distributedObservers.append(distributed.addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.resumeFromSystemEvent() }
        })
    }

    private func removeSystemObservers() {
        let workspace = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers { workspace.removeObserver(obs) }
        workspaceObservers.removeAll()

        let distributed = DistributedNotificationCenter.default()
        for obs in distributedObservers { distributed.removeObserver(obs) }
        distributedObservers.removeAll()
    }
}

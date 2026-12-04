import Foundation

struct AppUsage: Identifiable, Sendable {
    var id: String { bundleIdentifier }
    var appName: String
    var bundleIdentifier: String
    var duration: TimeInterval
    var category: ActivityCategory
}

struct DomainUsage: Identifiable, Sendable {
    var id: String { domain }
    var domain: String
    var duration: TimeInterval
    var visitCount: Int
    var carriedOver: Bool = false

    var visitsLabel: String {
        if visitCount == 0 && carriedOver {
            return "carried over"
        }
        return "\(visitCount) visit\(visitCount == 1 ? "" : "s")"
    }
}

struct CategoryUsage: Identifiable, Sendable {
    var id: String { category.rawValue }
    var category: ActivityCategory
    var duration: TimeInterval
}

/// A stretch of sustained focused work, merged across the many short segments the
/// recorder emits when a window title changes.
struct DeepWorkBlock: Identifiable, Sendable, Hashable {
    var id: Date { start }
    var start: Date
    var end: Date
    /// Wall-clock span, including any brief interruptions bridged into the block.
    var span: TimeInterval { max(0, end.timeIntervalSince(start)) }
    /// Time actually spent on focused work inside the span.
    var focusedDuration: TimeInterval
    /// The merged covered intervals behind `focusedDuration`, excluding the
    /// brief interruptions bridged into the block's wall-clock span.
    var focusedIntervals: [DateInterval]
    var dominantCategory: ActivityCategory
    var appNames: [String]
    /// True when an explicit focus session anchors the block.
    var isFocusSession: Bool
}

struct DayAnalytics: Sendable {
    var dayStart: Date
    var dayEnd: Date
    var activeDuration: TimeInterval
    var idleDuration: TimeInterval
    var focusScore: Double
    var appUsages: [AppUsage]
    var domainUsages: [DomainUsage]
    var categoryUsages: [CategoryUsage]
    var segments: [ActivitySegment]
    var topAppName: String
    var topDomain: String
    var deepWorkDuration: TimeInterval
    var deepWorkBlocks: [DeepWorkBlock]
    var contextSwitches: Int
}

enum AnalyticsService {
    /// A block survives interruptions shorter than this (an app switch, a quick
    /// Slack reply) without being torn in two.
    static let deepWorkGapTolerance: TimeInterval = 2 * 60
    /// Minimum wall-clock span before a run of focused work counts as deep work.
    static let deepWorkMinimumBlock: TimeInterval = 25 * 60

    static func dayInterval(for date: Date, calendar: Calendar = .current) -> (start: Date, end: Date) {
        let start = calendar.startOfDay(for: date)
        let end = calendar.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86400)
        return (start, end)
    }

    /// Focused work is high-weight categories plus anything the classifier already
    /// judged to be deep work or creation.
    static func isFocusedWork(_ segment: ActivitySegment) -> Bool {
        guard !segment.isIdle else { return false }
        if segment.sessionKind == .deepWork || segment.sessionKind == .creation { return true }
        if segment.sessionKind == .distraction { return false }
        return segment.category.focusWeight >= 0.9
    }

    static func analyze(
        day: Date,
        segments all: [ActivitySegment],
        focusSessions: [FocusSession] = [],
        calendar: Calendar = .current,
        now: Date = .now
    ) -> DayAnalytics {
        let (start, end) = dayInterval(for: day, calendar: calendar)
        let segments = all
            .filter { ActivityStore.overlaps($0, start: start, end: end, now: now) }
            .sorted { $0.startAt < $1.startAt }
        return analyze(
            segments: segments,
            focusSessions: focusSessions,
            dayStart: start,
            dayEnd: end,
            now: now
        )
    }

    static func analyze(
        segments: [ActivitySegment],
        focusSessions: [FocusSession] = [],
        dayStart: Date,
        dayEnd: Date,
        now: Date = .now
    ) -> DayAnalytics {
        var appDurations: [String: (name: String, duration: TimeInterval)] = [:]
        var appCategoryDurations: [String: [ActivityCategory: TimeInterval]] = [:]
        var domainDurations: [String: (duration: TimeInterval, visits: Int, carriedOver: Bool)] = [:]
        var categoryDurations: [ActivityCategory: TimeInterval] = [:]

        var active: TimeInterval = 0
        var idle: TimeInterval = 0
        var weightedFocus: TimeInterval = 0
        var activeIntervals: [(start: Date, end: Date)] = []
        var focusedSpans: [FocusedSpan] = []
        var switches = 0
        var previousBundle: String?
        var overlappingSegments: [ActivitySegment] = []

        for segment in segments {
            let clipped = clippedDuration(segment, dayStart: dayStart, dayEnd: dayEnd, now: now)
            guard clipped > 0 else { continue }
            overlappingSegments.append(segment)

            if segment.isIdle {
                idle += clipped
                continue
            }

            active += clipped
            weightedFocus += clipped * segment.category.focusWeight
            let clippedStart = max(segment.startAt, dayStart)
            let clippedEnd = min(segment.endAt ?? now, dayEnd)
            activeIntervals.append((start: clippedStart, end: clippedEnd))

            if isFocusedWork(segment) {
                focusedSpans.append(
                    FocusedSpan(
                        start: clippedStart,
                        end: clippedEnd,
                        category: segment.category,
                        appName: segment.appName,
                        isFocusSession: false
                    )
                )
            }

            let key = segment.bundleIdentifier
            let existing = appDurations[key]
            appDurations[key] = (
                name: segment.appName,
                duration: (existing?.duration ?? 0) + clipped
            )
            appCategoryDurations[key, default: [:]][segment.category, default: 0] += clipped

            categoryDurations[segment.category, default: 0] += clipped

            if let domain = segment.domain, !domain.isEmpty {
                let prior = domainDurations[domain] ?? (0, 0, false)
                let startedToday = segment.startAt >= dayStart && segment.startAt < dayEnd
                let visitBump = startedToday ? 1 : 0
                domainDurations[domain] = (
                    prior.duration + clipped,
                    prior.visits + visitBump,
                    prior.carriedOver || !startedToday
                )
            }

            if let previousBundle, previousBundle != key {
                switches += 1
            }
            previousBundle = key
        }

        let apps = appDurations
            .map { bundleIdentifier, usage in
                let category = appCategoryDurations[bundleIdentifier]?
                    .max(by: { $0.value < $1.value })?
                    .key ?? .other
                return AppUsage(
                    appName: usage.name,
                    bundleIdentifier: bundleIdentifier,
                    duration: usage.duration,
                    category: category
                )
            }
            .sorted { $0.duration > $1.duration }

        let domains = domainDurations
            .map {
                DomainUsage(
                    domain: $0.key,
                    duration: $0.value.duration,
                    visitCount: $0.value.visits,
                    carriedOver: $0.value.carriedOver
                )
            }
            .sorted { $0.duration > $1.duration }

        let categories = categoryDurations
            .map { CategoryUsage(category: $0.key, duration: $0.value) }
            .sorted { $0.duration > $1.duration }

        // Any active time inside an explicit focus session is focused work by
        // definition, whatever the app happened to be.
        let sortedActive = activeIntervals.sorted { $0.start < $1.start }
        for session in focusSessions {
            let focusStart = max(session.startAt, dayStart)
            let focusEnd = min(session.endAt ?? now, min(session.scheduledEndAt, dayEnd))
            guard focusEnd > focusStart else { continue }
            for activeInterval in sortedActive {
                if activeInterval.start >= focusEnd { break }
                if activeInterval.end <= focusStart { continue }
                let start = max(focusStart, activeInterval.start)
                let end = min(focusEnd, activeInterval.end)
                if end > start {
                    focusedSpans.append(
                        FocusedSpan(
                            start: start,
                            end: end,
                            category: .productivity,
                            appName: session.title,
                            isFocusSession: true
                        )
                    )
                }
            }
        }

        let blocks = deepWorkBlocks(from: focusedSpans)
        let deepWork = blocks.reduce(0) { $0 + $1.focusedDuration }

        let focusScore: Double
        if active > 0 {
            focusScore = min(100, max(0, (weightedFocus / active) * 100))
        } else {
            focusScore = 0
        }

        return DayAnalytics(
            dayStart: dayStart,
            dayEnd: dayEnd,
            activeDuration: active,
            idleDuration: idle,
            focusScore: focusScore,
            appUsages: apps,
            domainUsages: domains,
            categoryUsages: categories,
            segments: overlappingSegments,
            topAppName: apps.first?.appName ?? "—",
            topDomain: domains.first?.domain ?? "—",
            deepWorkDuration: deepWork,
            deepWorkBlocks: blocks,
            contextSwitches: switches
        )
    }

    // MARK: - Deep work blocks

    struct FocusedSpan: Sendable {
        var start: Date
        var end: Date
        var category: ActivityCategory
        var appName: String
        var isFocusSession: Bool
    }

    static func deepWorkBlocks(
        from spans: [FocusedSpan],
        gapTolerance: TimeInterval = deepWorkGapTolerance,
        minimumBlock: TimeInterval = deepWorkMinimumBlock
    ) -> [DeepWorkBlock] {
        let sorted = spans.filter { $0.end > $0.start }.sorted { $0.start < $1.start }
        guard !sorted.isEmpty else { return [] }

        struct Run {
            var start: Date
            var end: Date
            var covered: [(start: Date, end: Date)]
            var categoryTime: [ActivityCategory: TimeInterval]
            var appTime: [String: TimeInterval]
            var isFocusSession: Bool
        }

        var runs: [Run] = []
        for span in sorted {
            let duration = span.end.timeIntervalSince(span.start)
            if var current = runs.last, span.start <= current.end.addingTimeInterval(gapTolerance) {
                current.end = max(current.end, span.end)
                current.covered.append((span.start, span.end))
                current.categoryTime[span.category, default: 0] += duration
                current.appTime[span.appName, default: 0] += duration
                current.isFocusSession = current.isFocusSession || span.isFocusSession
                runs[runs.count - 1] = current
            } else {
                runs.append(
                    Run(
                        start: span.start,
                        end: span.end,
                        covered: [(span.start, span.end)],
                        categoryTime: [span.category: duration],
                        appTime: [span.appName: duration],
                        isFocusSession: span.isFocusSession
                    )
                )
            }
        }

        return runs.compactMap { run -> DeepWorkBlock? in
            guard run.isFocusSession || run.end.timeIntervalSince(run.start) >= minimumBlock else {
                return nil
            }
            let intervals = mergedIntervals(run.covered)
            return DeepWorkBlock(
                start: run.start,
                end: run.end,
                focusedDuration: intervals.reduce(0) { $0 + $1.duration },
                focusedIntervals: intervals,
                dominantCategory: run.categoryTime.max(by: { $0.value < $1.value })?.key ?? .other,
                appNames: run.appTime
                    .sorted { $0.value > $1.value }
                    .prefix(3)
                    .map(\.key),
                isFocusSession: run.isFocusSession
            )
        }
    }

    static func mergedIntervals(_ intervals: [(start: Date, end: Date)]) -> [DateInterval] {
        let sorted = intervals.sorted { $0.start < $1.start }
        guard var current = sorted.first else { return [] }
        var merged: [DateInterval] = []

        for interval in sorted.dropFirst() {
            if interval.start <= current.end {
                current.end = max(current.end, interval.end)
            } else {
                merged.append(DateInterval(start: current.start, end: current.end))
                current = interval
            }
        }
        merged.append(DateInterval(start: current.start, end: current.end))
        return merged.filter { $0.duration > 0 }
    }

    static func mergedDuration(_ intervals: [(start: Date, end: Date)]) -> TimeInterval {
        mergedIntervals(intervals).reduce(0) { $0 + $1.duration }
    }

    /// Deep-work blocks per calendar day across a set of segments and focus sessions.
    /// Uses a sorted two-pointer sweep over merged active intervals ($O((S+F)\log(S+F))$)
    /// instead of an $O(F \times S)$ nested loop.
    static func deepWorkBlocksByDay(
        segments: [ActivitySegment],
        focusSessions: [FocusSession],
        calendar: Calendar = .current,
        now: Date = .now
    ) -> [Date: [DeepWorkBlock]] {
        var spans: [FocusedSpan] = []
        var rawActiveIntervals: [(start: Date, end: Date)] = []

        for segment in segments where !segment.isIdle {
            let end = segment.endAt ?? now
            guard end > segment.startAt else { continue }
            rawActiveIntervals.append((segment.startAt, end))
            if isFocusedWork(segment) {
                spans.append(
                    FocusedSpan(
                        start: segment.startAt,
                        end: end,
                        category: segment.category,
                        appName: segment.appName,
                        isFocusSession: false
                    )
                )
            }
        }

        let activeMerged = mergedIntervals(rawActiveIntervals)
        let sortedSessions = focusSessions
            .compactMap { session -> (start: Date, end: Date, title: String)? in
                let end = min(session.endAt ?? now, session.scheduledEndAt)
                guard end > session.startAt else { return nil }
                return (session.startAt, end, session.title)
            }
            .sorted { $0.start < $1.start }

        var activeIdx = 0
        for session in sortedSessions {
            while activeIdx < activeMerged.count && activeMerged[activeIdx].end <= session.start {
                activeIdx += 1
            }
            var scan = activeIdx
            while scan < activeMerged.count && activeMerged[scan].start < session.end {
                let overlapStart = max(session.start, activeMerged[scan].start)
                let overlapEnd = min(session.end, activeMerged[scan].end)
                if overlapEnd > overlapStart {
                    spans.append(
                        FocusedSpan(
                            start: overlapStart,
                            end: overlapEnd,
                            category: .productivity,
                            appName: session.title,
                            isFocusSession: true
                        )
                    )
                }
                scan += 1
            }
        }

        var spansByDay: [Date: [FocusedSpan]] = [:]
        for span in spans {
            var cursor = span.start
            while cursor < span.end {
                let dayStart = calendar.startOfDay(for: cursor)
                let nextDay = calendar.date(byAdding: .day, value: 1, to: dayStart) ?? span.end
                let chunkEnd = min(span.end, nextDay)
                guard chunkEnd > cursor else { break }
                spansByDay[dayStart, default: []].append(
                    FocusedSpan(
                        start: cursor,
                        end: chunkEnd,
                        category: span.category,
                        appName: span.appName,
                        isFocusSession: span.isFocusSession
                    )
                )
                cursor = chunkEnd
            }
        }

        var result: [Date: [DeepWorkBlock]] = [:]
        for (day, daySpans) in spansByDay {
            result[day] = deepWorkBlocks(from: daySpans)
        }
        return result
    }

    static func deepWorkSecondsByDay(
        segments: [ActivitySegment],
        focusSessions: [FocusSession],
        calendar: Calendar = .current,
        now: Date = .now
    ) -> [Date: TimeInterval] {
        let blocksByDay = deepWorkBlocksByDay(
            segments: segments,
            focusSessions: focusSessions,
            calendar: calendar,
            now: now
        )
        var totals: [Date: TimeInterval] = [:]
        for (day, blocks) in blocksByDay {
            totals[day] = blocks.reduce(0) { $0 + $1.focusedDuration }
        }
        return totals
    }

    static func clippedDuration(
        _ segment: ActivitySegment,
        dayStart: Date,
        dayEnd: Date,
        now: Date = .now
    ) -> TimeInterval {
        let start = max(segment.startAt, dayStart)
        let end = min(segment.endAt ?? now, dayEnd)
        return max(0, end.timeIntervalSince(start))
    }

    /// Hourly active, deep work, and distraction totals for a single day (for Swift Charts).
    static func hourlyRollups(
        for analytics: DayAnalytics,
        calendar: Calendar = .current,
        now: Date = .now
    ) -> [HourlyRollup] {
        var active = Array(repeating: 0.0, count: 24)
        var focused = Array(repeating: 0.0, count: 24)
        var distraction = Array(repeating: 0.0, count: 24)

        for segment in analytics.segments where !segment.isIdle {
            let start = max(segment.startAt, analytics.dayStart)
            let end = min(segment.endAt ?? now, analytics.dayEnd)
            guard end > start else { continue }
            var cursor = start
            while cursor < end {
                let hour = calendar.component(.hour, from: cursor)
                let nextHour = calendar.date(byAdding: .hour, value: 1, to: calendar.dateInterval(of: .hour, for: cursor)?.start ?? cursor)
                    ?? cursor.addingTimeInterval(3600)
                let chunkEnd = min(end, nextHour)
                let dur = max(0, chunkEnd.timeIntervalSince(cursor))
                if (0..<24).contains(hour) {
                    active[hour] += dur
                    if isFocusedWork(segment) {
                        focused[hour] += dur
                    } else if segment.sessionKind == .distraction || segment.category == .entertainment {
                        distraction[hour] += dur
                    }
                }
                if chunkEnd <= cursor { break }
                cursor = chunkEnd
            }
        }
        return (0..<24).map { hour in
            HourlyRollup(
                hour: hour,
                activeDuration: active[hour],
                focusedDuration: focused[hour],
                distractionDuration: distraction[hour]
            )
        }
    }

    static func analyzePeriod(
        range: AnalyticsRange,
        anchorDay: Date,
        customStart: Date? = nil,
        customEnd: Date? = nil,
        segments all: [ActivitySegment],
        focusSessions: [FocusSession] = [],
        calendar: Calendar = .current,
        now: Date = .now
    ) -> PeriodAnalytics {
        let endDay = calendar.startOfDay(for: customEnd ?? anchorDay)
        let dayCount: Int
        let startDay: Date
        switch range {
        case .day:
            dayCount = 1
            startDay = calendar.startOfDay(for: anchorDay)
        case .week:
            dayCount = 7
            startDay = calendar.date(byAdding: .day, value: -6, to: endDay) ?? endDay
        case .month:
            dayCount = 30
            startDay = calendar.date(byAdding: .day, value: -29, to: endDay) ?? endDay
        case .custom:
            let s = calendar.startOfDay(for: customStart ?? endDay)
            let clampedStart = min(s, endDay)
            startDay = clampedStart
            let diff = calendar.dateComponents([.day], from: clampedStart, to: endDay).day ?? 0
            dayCount = max(1, min(365, diff + 1))
        }

        let rangeEnd = calendar.date(byAdding: .day, value: dayCount, to: startDay) ?? startDay.addingTimeInterval(86400 * Double(dayCount))
        let inRangeSegments = all
            .filter { ActivityStore.overlaps($0, start: startDay, end: rangeEnd, now: now) }
            .sorted { $0.startAt < $1.startAt }

        var dailyRollups: [DailyRollup] = []
        var totalActive: TimeInterval = 0
        var totalIdle: TimeInterval = 0
        var totalDeepWork: TimeInterval = 0
        var totalDistraction: TimeInterval = 0
        var totalSwitches = 0
        var focusWeightedSum = 0.0
        var focusWeightDays = 0.0

        var appDurations: [String: (name: String, duration: TimeInterval, categoryDurations: [ActivityCategory: TimeInterval])] = [:]
        var domainDurations: [String: (duration: TimeInterval, visits: Int)] = [:]
        var categoryDurations: [ActivityCategory: TimeInterval] = [:]

        for offset in 0..<dayCount {
            guard let day = calendar.date(byAdding: .day, value: offset, to: startDay) else { continue }
            let dayResult = analyze(
                day: day,
                segments: inRangeSegments,
                focusSessions: focusSessions,
                calendar: calendar,
                now: now
            )
            let dayDistraction = dayResult.segments
                .filter { !$0.isIdle && ($0.sessionKind == .distraction || $0.category == .entertainment) }
                .reduce(0.0) { $0 + clippedDuration($1, dayStart: dayResult.dayStart, dayEnd: dayResult.dayEnd, now: now) }

            dailyRollups.append(
                DailyRollup(
                    dayStart: dayResult.dayStart,
                    activeDuration: dayResult.activeDuration,
                    idleDuration: dayResult.idleDuration,
                    deepWorkDuration: dayResult.deepWorkDuration,
                    distractionDuration: dayDistraction,
                    focusScore: dayResult.focusScore,
                    contextSwitches: dayResult.contextSwitches
                )
            )
            totalActive += dayResult.activeDuration
            totalIdle += dayResult.idleDuration
            totalDeepWork += dayResult.deepWorkDuration
            totalDistraction += dayDistraction
            totalSwitches += dayResult.contextSwitches
            if dayResult.activeDuration > 0 {
                focusWeightedSum += dayResult.focusScore
                focusWeightDays += 1
            }

            for app in dayResult.appUsages {
                var entry = appDurations[app.bundleIdentifier] ?? (app.appName, 0, [:])
                entry.name = app.appName
                entry.duration += app.duration
                entry.categoryDurations[app.category, default: 0] += app.duration
                appDurations[app.bundleIdentifier] = entry
            }
            for site in dayResult.domainUsages {
                var entry = domainDurations[site.domain] ?? (0, 0)
                entry.duration += site.duration
                entry.visits += site.visitCount
                domainDurations[site.domain] = entry
            }
            for cat in dayResult.categoryUsages {
                categoryDurations[cat.category, default: 0] += cat.duration
            }
        }

        let apps = appDurations.map { bundle, info -> AppUsage in
            let dominant = info.categoryDurations.max { $0.value < $1.value }?.key ?? .other
            return AppUsage(appName: info.name, bundleIdentifier: bundle, duration: info.duration, category: dominant)
        }.sorted { $0.duration > $1.duration }

        let domains = domainDurations.map { domain, info in
            DomainUsage(domain: domain, duration: info.duration, visitCount: info.visits)
        }.sorted { $0.duration > $1.duration }

        let categories = categoryDurations.map { CategoryUsage(category: $0.key, duration: $0.value) }
            .sorted { $0.duration > $1.duration }

        let avgFocus = focusWeightDays > 0 ? focusWeightedSum / focusWeightDays : 0

        // Compute trailing 7-day baseline before `startDay` for single-day comparison.
        var baseline: BaselineComparison?
        if range == .day {
            var baseActive = 0.0
            var baseDeep = 0.0
            var baseFocus = 0.0
            var activeDays = 0
            for back in 1...7 {
                guard let prevDay = calendar.date(byAdding: .day, value: -back, to: startDay) else { continue }
                let prev = analyze(
                    day: prevDay,
                    segments: all,
                    focusSessions: focusSessions,
                    calendar: calendar,
                    now: now
                )
                if prev.activeDuration > 60 {
                    baseActive += prev.activeDuration
                    baseDeep += prev.deepWorkDuration
                    baseFocus += prev.focusScore
                    activeDays += 1
                }
            }
            if activeDays > 0 {
                let d = Double(activeDays)
                baseline = BaselineComparison(
                    sampleDays: activeDays,
                    averageActiveDuration: baseActive / d,
                    averageDeepWorkDuration: baseDeep / d,
                    averageFocusScore: baseFocus / d
                )
            }
        }

        return PeriodAnalytics(
            range: range,
            rangeStart: startDay,
            rangeEnd: rangeEnd,
            dayCount: dayCount,
            activeDuration: totalActive,
            idleDuration: totalIdle,
            deepWorkDuration: totalDeepWork,
            distractionDuration: totalDistraction,
            averageFocusScore: avgFocus,
            contextSwitches: totalSwitches,
            appUsages: apps,
            domainUsages: domains,
            categoryUsages: categories,
            dailyRollups: dailyRollups,
            segments: inRangeSegments,
            topAppName: apps.first?.appName ?? "—",
            topDomain: domains.first?.domain ?? "—",
            sevenDayBaseline: baseline
        )
    }
}

enum AnalyticsRange: String, CaseIterable, Identifiable, Sendable {
    case day
    case week
    case month
    case custom

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .day: "Day"
        case .week: "7 Days"
        case .month: "30 Days"
        case .custom: "Custom"
        }
    }
}

struct HourlyRollup: Identifiable, Sendable {
    var id: Int { hour }
    var hour: Int
    var activeDuration: TimeInterval
    var focusedDuration: TimeInterval
    var distractionDuration: TimeInterval
}

struct DailyRollup: Identifiable, Sendable {
    var id: Date { dayStart }
    var dayStart: Date
    var activeDuration: TimeInterval
    var idleDuration: TimeInterval
    var deepWorkDuration: TimeInterval
    var distractionDuration: TimeInterval
    var focusScore: Double
    var contextSwitches: Int
}

struct BaselineComparison: Sendable {
    var sampleDays: Int
    var averageActiveDuration: TimeInterval
    var averageDeepWorkDuration: TimeInterval
    var averageFocusScore: Double

    func activeDeltaPercent(current: TimeInterval) -> Int? {
        guard averageActiveDuration > 60 else { return nil }
        return Int(((current - averageActiveDuration) / averageActiveDuration * 100).rounded())
    }

    func deepWorkDeltaPercent(current: TimeInterval) -> Int? {
        guard averageDeepWorkDuration > 60 else { return nil }
        return Int(((current - averageDeepWorkDuration) / averageDeepWorkDuration * 100).rounded())
    }

    func focusScoreDelta(current: Double) -> Int {
        Int((current - averageFocusScore).rounded())
    }
}

struct PeriodAnalytics: Sendable {
    var range: AnalyticsRange
    var rangeStart: Date
    var rangeEnd: Date
    var dayCount: Int
    var activeDuration: TimeInterval
    var idleDuration: TimeInterval
    var deepWorkDuration: TimeInterval
    var distractionDuration: TimeInterval
    var averageFocusScore: Double
    var contextSwitches: Int
    var appUsages: [AppUsage]
    var domainUsages: [DomainUsage]
    var categoryUsages: [CategoryUsage]
    var dailyRollups: [DailyRollup]
    var segments: [ActivitySegment]
    var topAppName: String
    var topDomain: String
    var sevenDayBaseline: BaselineComparison?
}

enum DurationFormat {
    static func compact(_ interval: TimeInterval) -> String {
        let total = max(0, Int(interval.rounded()))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 {
            return String(format: "%dh %02dm", hours, minutes)
        }
        if minutes > 0 {
            return String(format: "%dm %02ds", minutes, seconds)
        }
        return String(format: "%ds", seconds)
    }

    static func clock(_ interval: TimeInterval) -> String {
        let total = max(0, Int(interval.rounded()))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }
}

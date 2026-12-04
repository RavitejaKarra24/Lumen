import Foundation

enum WeeklyPatternAnalyzer {
    /// Uses the same merged deep-work block definition as `AnalyticsService`
    /// (qualifying >=25m focused blocks + explicit focus sessions) so Today,
    /// Streaks, and Weekly Patterns all agree on what "deep work" means.
    static func analyze(
        segments: [ActivitySegment],
        focusSessions: [FocusSession] = [],
        endingOn day: Date = .now,
        interests: [InterestSignal] = [],
        calendar: Calendar = .current,
        now: Date = .now
    ) -> WeeklyPatternReport {
        let endDay = calendar.startOfDay(for: day)
        let endExclusive = calendar.date(byAdding: .day, value: 1, to: endDay) ?? endDay.addingTimeInterval(86400)
        let start = calendar.date(byAdding: .day, value: -6, to: endDay) ?? endDay.addingTimeInterval(-6 * 86400)

        let window = segments.filter { segment in
            guard !segment.isIdle else { return false }
            return ActivityStore.overlaps(segment, start: start, end: endExclusive, now: now)
        }

        var hourActive = Array(repeating: 0.0, count: 24)
        var hourDeep = Array(repeating: 0.0, count: 24)
        var hourDistract = Array(repeating: 0.0, count: 24)

        // weekday: 1=Sun ... 7=Sat (Calendar)
        var dayActive: [Int: TimeInterval] = [:]
        var dayDeep: [Int: TimeInterval] = [:]
        var dayDistract: [Int: TimeInterval] = [:]
        var dayFocusWeighted: [Int: (weighted: TimeInterval, active: TimeInterval)] = [:]

        var totalActive: TimeInterval = 0
        var totalDeep: TimeInterval = 0
        var totalDistract: TimeInterval = 0
        var totalWeighted: TimeInterval = 0

        for segment in window {
            var cursor = max(segment.startAt, start)
            let segmentEnd = min(segment.endAt ?? now, endExclusive)
            while cursor < segmentEnd {
                let hourStart = calendar.dateInterval(of: .hour, for: cursor)?.start ?? cursor
                let nextHour = calendar.date(byAdding: .hour, value: 1, to: hourStart) ?? segmentEnd
                let chunkEnd = min(segmentEnd, nextHour)
                let duration = chunkEnd.timeIntervalSince(cursor)
                guard duration > 0 else { break }

                totalActive += duration
                totalWeighted += duration * segment.category.focusWeight
                let isDistraction = segment.sessionKind == .distraction
                if isDistraction { totalDistract += duration }

                let hour = calendar.component(.hour, from: cursor)
                hourActive[hour] += duration
                if isDistraction { hourDistract[hour] += duration }

                let weekday = calendar.component(.weekday, from: cursor)
                dayActive[weekday, default: 0] += duration
                if isDistraction { dayDistract[weekday, default: 0] += duration }
                var focus = dayFocusWeighted[weekday] ?? (0, 0)
                focus.active += duration
                focus.weighted += duration * segment.category.focusWeight
                dayFocusWeighted[weekday] = focus

                cursor = chunkEnd
            }
        }

        // Attribute true deep-work covered intervals (matching daily analytics & streaks)
        // to the hours and weekdays within this 7-day window.
        let blocksByDay = AnalyticsService.deepWorkBlocksByDay(
            segments: window,
            focusSessions: focusSessions,
            calendar: calendar,
            now: now
        )
        for (dayStart, blocks) in blocksByDay where dayStart >= start && dayStart < endExclusive {
            for block in blocks {
                for interval in block.focusedIntervals {
                    var cursor = max(interval.start, start)
                    let intervalEnd = min(interval.end, endExclusive)
                    while cursor < intervalEnd {
                        let hourStart = calendar.dateInterval(of: .hour, for: cursor)?.start ?? cursor
                        let nextHour = calendar.date(byAdding: .hour, value: 1, to: hourStart) ?? intervalEnd
                        let chunkEnd = min(intervalEnd, nextHour)
                        let duration = chunkEnd.timeIntervalSince(cursor)
                        guard duration > 0 else { break }

                        totalDeep += duration
                        let hour = calendar.component(.hour, from: cursor)
                        hourDeep[hour] += duration
                        let weekday = calendar.component(.weekday, from: cursor)
                        dayDeep[weekday, default: 0] += duration

                        cursor = chunkEnd
                    }
                }
            }
        }

        let hourBuckets = (0..<24).map { hour in
            HourBucket(
                hour: hour,
                activeDuration: hourActive[hour],
                deepWorkDuration: hourDeep[hour],
                distractionDuration: hourDistract[hour]
            )
        }

        let weekdaySymbols = calendar.shortWeekdaySymbols // Sun...Sat
        let weekdayBuckets: [WeekdayBucket] = (1...7).map { wd in
            let focusPair = dayFocusWeighted[wd] ?? (0, 0)
            let focus = focusPair.active > 0 ? (focusPair.weighted / focusPair.active) * 100 : 0
            return WeekdayBucket(
                weekday: wd,
                label: weekdaySymbols[wd - 1],
                activeDuration: dayActive[wd] ?? 0,
                focusScore: focus,
                deepWorkDuration: dayDeep[wd] ?? 0,
                distractionDuration: dayDistract[wd] ?? 0
            )
        }

        let bestFocusHour = hourBuckets
            .filter { $0.deepWorkDuration > 60 }
            .max(by: { $0.deepWorkDuration < $1.deepWorkDuration })?
            .hour

        let worstDistractHour = hourBuckets
            .filter { $0.distractionDuration > 60 }
            .max(by: { $0.distractionDuration < $1.distractionDuration })?
            .hour

        let bestWeekday = weekdayBuckets
            .filter { $0.activeDuration > 15 * 60 }
            .max(by: { $0.focusScore < $1.focusScore })?
            .label

        let avgFocus = totalActive > 0 ? (totalWeighted / totalActive) * 100 : 0

        let narrative = buildNarrative(
            totalActive: totalActive,
            totalDeep: totalDeep,
            totalDistract: totalDistract,
            avgFocus: avgFocus,
            bestFocusHour: bestFocusHour,
            worstDistractionHour: worstDistractHour,
            bestWeekday: bestWeekday,
            interests: interests
        )

        return WeeklyPatternReport(
            generatedAt: now,
            rangeStart: start,
            rangeEnd: endDay,
            totalActive: totalActive,
            totalDeepWork: totalDeep,
            totalDistraction: totalDistract,
            averageFocusScore: avgFocus,
            bestFocusHour: bestFocusHour,
            worstDistractionHour: worstDistractHour,
            bestWeekday: bestWeekday,
            hourBuckets: hourBuckets,
            weekdayBuckets: weekdayBuckets,
            topInterests: Array(interests.prefix(8)),
            narrative: narrative
        )
    }

    private static func buildNarrative(
        totalActive: TimeInterval,
        totalDeep: TimeInterval,
        totalDistract: TimeInterval,
        avgFocus: Double,
        bestFocusHour: Int?,
        worstDistractionHour: Int?,
        bestWeekday: String?,
        interests: [InterestSignal]
    ) -> String {
        var lines: [String] = []
        lines.append(
            "Last 7 days: \(DurationFormat.compact(totalActive)) active · \(DurationFormat.compact(totalDeep)) deep work · \(DurationFormat.compact(totalDistract)) distraction · focus \(Int(avgFocus.rounded()))."
        )
        if let hour = bestFocusHour {
            lines.append("Deep work peaks around \(formatHour(hour)).")
        }
        if let hour = worstDistractionHour {
            lines.append("Distractions cluster near \(formatHour(hour)).")
        }
        if let day = bestWeekday {
            lines.append("\(day) tends to be your highest-focus day.")
        }
        if let top = interests.first {
            lines.append("Strongest recurring interest: \(top.topic).")
        }
        if totalDeep > totalDistract * 1.5 {
            lines.append("Deep work is beating distraction — protect the streak.")
        } else if totalDistract > totalDeep {
            lines.append("Distraction is outpacing deep work. Set a creation goal and a distraction cap.")
        }
        return lines.joined(separator: " ")
    }

    static func formatHour(_ hour: Int) -> String {
        let normalized = ((hour % 24) + 24) % 24
        switch normalized {
        case 0: return "12am"
        case 1..<12: return "\(normalized)am"
        case 12: return "12pm"
        default: return "\(normalized - 12)pm"
        }
    }
}

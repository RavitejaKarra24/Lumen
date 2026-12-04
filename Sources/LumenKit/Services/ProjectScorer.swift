import Foundation

enum ProjectScorer {
    /// Score projects from recent 7-day clipped segments + insights.
    static func score(
        projects: [ProjectDefinition],
        segments: [ActivitySegment],
        insights: [InsightRecord] = [],
        now: Date = .now,
        calendar: Calendar = .current
    ) -> [ProjectScore] {
        let endDay = calendar.startOfDay(for: now)
        let windowEnd = calendar.date(byAdding: .day, value: 1, to: endDay) ?? endDay.addingTimeInterval(86400)
        let windowStart = calendar.date(byAdding: .day, value: -6, to: endDay) ?? endDay.addingTimeInterval(-6 * 86400)

        let recent = segments.filter {
            !$0.isIdle && ActivityStore.overlaps($0, start: windowStart, end: windowEnd, now: now)
        }

        let activeProjects = projects.filter { !$0.isArchived }
        guard !activeProjects.isEmpty else {
            return synthesizeFromActivity(
                segments: recent,
                windowStart: windowStart,
                windowEnd: windowEnd,
                now: now
            )
        }

        return activeProjects.map { project in
            let regexes = compiledKeyRegexes(for: project)
            let matched = recent.filter { matches(regexes: regexes, segment: $0) }
            var active: TimeInterval = 0
            var deep: TimeInterval = 0
            var learn: TimeInterval = 0
            var distract: TimeInterval = 0
            var topics: [String: Int] = [:]

            for segment in matched {
                let d = AnalyticsService.clippedDuration(segment, dayStart: windowStart, dayEnd: windowEnd, now: now)
                guard d > 0 else { continue }
                active += d
                switch segment.sessionKind {
                case .deepWork, .creation: deep += d
                case .learning, .research: learn += d
                case .distraction: distract += d
                default: break
                }
                for t in segment.topics { topics[t, default: 0] += 1 }
            }

            let relatedInsights = insights.filter { insight in
                let blob = (insight.title + " " + insight.body + " " + insight.topics.joined(separator: " ")).lowercased()
                let range = NSRange(blob.startIndex..<blob.endIndex, in: blob)
                return regexes.contains { $0.firstMatch(in: blob, options: [], range: range) != nil }
            }

            let deepRatio = active > 0 ? deep / active : 0
            let openInsightCount = relatedInsights.filter { !$0.isCompleted }.count
            let insightBoost = Double(openInsightCount) * 8
            let momentum = computeMomentum(matched: matched, now: now, calendar: calendar)

            let timeScore = min(40, (active / 3600) * 12)
            let qualityScore = deepRatio * 30
            let learnScore = min(15, (learn / 3600) * 10)
            let distractPenalty = min(20, (distract / 3600) * 15)
            let score = max(0, min(100, timeScore + qualityScore + learnScore + insightBoost + momentum * 10 - distractPenalty))

            let topTopics = topics
                .sorted { lhs, rhs in
                    if lhs.value == rhs.value { return lhs.key < rhs.key }
                    return lhs.value > rhs.value
                }
                .prefix(5)
                .map(\.key)
            let rationale = buildRationale(
                active: active,
                deepRatio: deepRatio,
                momentum: momentum,
                openInsights: openInsightCount
            )

            return ProjectScore(
                project: project,
                score: score,
                activeDuration: active,
                deepWorkDuration: deep,
                learningDuration: learn,
                distractionDuration: distract,
                sessionCount: matched.count,
                relatedTopics: topTopics,
                momentum: momentum,
                rationale: rationale
            )
        }
        .sorted { lhs, rhs in
            if lhs.score == rhs.score { return lhs.project.name < rhs.project.name }
            return lhs.score > rhs.score
        }
    }

    static func matches(_ project: ProjectDefinition, segment: ActivitySegment) -> Bool {
        matches(regexes: compiledKeyRegexes(for: project), segment: segment)
    }

    private static func compiledKeyRegexes(for project: ProjectDefinition) -> [NSRegularExpression] {
        ([project.name] + project.keywords)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
            .compactMap(SessionClassifier.compilePhrase)
    }

    private static func matches(regexes: [NSRegularExpression], segment: ActivitySegment) -> Bool {
        guard !regexes.isEmpty else { return false }
        let blob = [
            segment.appName,
            segment.windowTitle,
            segment.domain ?? "",
            segment.urlString ?? "",
            segment.notes,
            segment.tags.joined(separator: " "),
            segment.topics.joined(separator: " "),
        ]
        .joined(separator: " ")
        .lowercased()
        let range = NSRange(blob.startIndex..<blob.endIndex, in: blob)
        return regexes.contains { $0.firstMatch(in: blob, options: [], range: range) != nil }
    }

    private static func computeMomentum(matched: [ActivitySegment], now: Date, calendar: Calendar) -> Double {
        guard let last = matched.map({ $0.endAt ?? now }).max() else { return 0 }
        let hoursSince = max(0, now.timeIntervalSince(last) / 3600)
        let recency = max(0, 1 - hoursSince / 72)

        var daysWithWork = Set<Date>()
        for segment in matched {
            daysWithWork.insert(calendar.startOfDay(for: segment.startAt))
        }
        let consistency = min(1, Double(daysWithWork.count) / 3.0)
        return (recency * 0.6) + (consistency * 0.4)
    }

    private static func buildRationale(active: TimeInterval, deepRatio: Double, momentum: Double, openInsights: Int) -> String {
        var parts: [String] = []
        if active < 10 * 60 {
            parts.append("Little recent time logged.")
        } else {
            parts.append("\(DurationFormat.compact(active)) in the last 7 days.")
        }
        if deepRatio >= 0.5 {
            parts.append("Strong creation/deep-work share.")
        } else if deepRatio > 0 {
            parts.append("Some creation work, room to focus more.")
        }
        if momentum >= 0.6 {
            parts.append("Momentum is warm.")
        } else if momentum <= 0.25 {
            parts.append("Cooling off — needs a restart.")
        }
        if openInsights > 0 {
            parts.append("\(openInsights) open idea/action link\(openInsights == 1 ? "" : "s").")
        }
        return parts.joined(separator: " ")
    }

    /// Suggests projects from recent tagged sessions without fabricating fake
    /// deep-work percentages or momentum values.
    private static func synthesizeFromActivity(
        segments: [ActivitySegment],
        windowStart: Date,
        windowEnd: Date,
        now: Date
    ) -> [ProjectScore] {
        var tagStats: [String: (duration: TimeInterval, count: Int)] = [:]
        for segment in segments where !segment.isIdle {
            let d = AnalyticsService.clippedDuration(segment, dayStart: windowStart, dayEnd: windowEnd, now: now)
            guard d > 0 else { continue }
            for tag in segment.tags {
                var stat = tagStats[tag] ?? (0, 0)
                stat.duration += d
                stat.count += 1
                tagStats[tag] = stat
            }
        }
        let top = tagStats
            .sorted { lhs, rhs in
                if lhs.value.duration == rhs.value.duration { return lhs.key < rhs.key }
                return lhs.value.duration > rhs.value.duration
            }
            .prefix(5)
        return top.enumerated().map { index, pair in
            let def = ProjectDefinition(name: pair.key, keywords: [pair.key], colorHex: "#8B5CF6")
            return ProjectScore(
                project: def,
                score: max(10, 70 - Double(index) * 8),
                activeDuration: pair.value.duration,
                deepWorkDuration: 0,
                learningDuration: 0,
                distractionDuration: 0,
                sessionCount: pair.value.count,
                relatedTopics: [pair.key],
                momentum: 0,
                rationale: "Inferred from tag “\(pair.key)” (\(pair.value.count) session\(pair.value.count == 1 ? "" : "s") in the last 7 days). Save as a project to track creation share and momentum.",
                isInferred: true
            )
        }
    }
}

import Foundation

enum ReportGenerator {
    static func markdown(for analytics: DayAnalytics, now: Date = .now) -> String {
        let day = analytics.dayStart
        let fullDay = day.formatted(date: .complete, time: .omitted)

        var lines: [String] = []
        lines.append("# Lumen Daily Report")
        lines.append("")
        lines.append("**\(fullDay)**")
        lines.append("")
        lines.append("Generated \(now.formatted(.iso8601))")
        lines.append("")

        lines.append("## Summary")
        lines.append("")
        lines.append("| Metric | Value |")
        lines.append("| --- | --- |")
        lines.append("| Active time | \(DurationFormat.compact(analytics.activeDuration)) |")
        lines.append("| Idle time | \(DurationFormat.compact(analytics.idleDuration)) |")
        lines.append("| Focus score | \(String(format: "%.0f", analytics.focusScore))/100 |")
        lines.append("| Deep work (≥25m focus blocks) | \(DurationFormat.compact(analytics.deepWorkDuration)) |")
        lines.append("| Context switches | \(analytics.contextSwitches) |")
        lines.append("| Top app | \(escapeMarkdownTableCell(analytics.topAppName)) |")
        lines.append("| Top website | \(escapeMarkdownTableCell(analytics.topDomain)) |")
        lines.append("")

        if !analytics.deepWorkBlocks.isEmpty {
            lines.append("## Deep work blocks")
            lines.append("")
            lines.append("| Window | Focused | Focus | Apps |")
            lines.append("| --- | --- | --- | --- |")
            for block in analytics.deepWorkBlocks {
                let window = "\(formatHM(block.start))–\(formatHM(block.end))"
                let source = block.isFocusSession ? "Focus session" : block.dominantCategory.displayName
                let apps = escapeMarkdownTableCell(block.appNames.joined(separator: ", "))
                lines.append(
                    "| \(window) | \(DurationFormat.compact(block.focusedDuration)) | \(escapeMarkdownTableCell(source)) | \(apps) |"
                )
            }
            lines.append("")
        }

        lines.append("## Categories")
        lines.append("")
        if analytics.categoryUsages.isEmpty {
            lines.append("_No active categories recorded._")
        } else {
            lines.append("| Category | Time | Share |")
            lines.append("| --- | --- | --- |")
            for item in analytics.categoryUsages {
                let share = analytics.activeDuration > 0
                    ? (item.duration / analytics.activeDuration) * 100
                    : 0
                lines.append(
                    "| \(item.category.displayName) | \(DurationFormat.compact(item.duration)) | \(String(format: "%.0f%%", share)) |"
                )
            }
        }
        lines.append("")

        let overlappingSegments = analytics.segments.filter {
            AnalyticsService.clippedDuration($0, dayStart: analytics.dayStart, dayEnd: analytics.dayEnd, now: now) > 0
        }

        var kindDurations: [SessionKind: TimeInterval] = [:]
        for segment in overlappingSegments where !segment.isIdle {
            kindDurations[segment.sessionKind, default: 0] += AnalyticsService.clippedDuration(
                segment,
                dayStart: analytics.dayStart,
                dayEnd: analytics.dayEnd,
                now: now
            )
        }
        if !kindDurations.isEmpty {
            lines.append("## Session types")
            lines.append("")
            lines.append("| Type | Time |")
            lines.append("| --- | --- |")
            for (kind, duration) in kindDurations.sorted(by: { $0.value > $1.value }) {
                lines.append("| \(kind.displayName) | \(DurationFormat.compact(duration)) |")
            }
            lines.append("")
        }

        let topical = overlappingSegments.flatMap(\.topics)
        if !topical.isEmpty {
            var counts: [String: Int] = [:]
            for t in topical { counts[t, default: 0] += 1 }
            let top = counts.sorted {
                if $0.value == $1.value { return $0.key < $1.key }
                return $0.value > $1.value
            }.prefix(12)
            lines.append("## Topics")
            lines.append("")
            lines.append(top.map { "\(escapeMarkdownInline($0.key)) (\($0.value))" }.joined(separator: " · "))
            lines.append("")
        }

        lines.append("## Apps")
        lines.append("")
        if analytics.appUsages.isEmpty {
            lines.append("_No apps recorded._")
        } else {
            lines.append("| App | Category | Time |")
            lines.append("| --- | --- | --- |")
            for app in analytics.appUsages.prefix(20) {
                lines.append(
                    "| \(escapeMarkdownTableCell(app.appName)) | \(app.category.displayName) | \(DurationFormat.compact(app.duration)) |"
                )
            }
        }
        lines.append("")

        lines.append("## Websites")
        lines.append("")
        if analytics.domainUsages.isEmpty {
            lines.append("_No websites recorded (grant Accessibility to capture browser URLs)._")
        } else {
            lines.append("| Domain | Visits | Time |")
            lines.append("| --- | --- | --- |")
            for site in analytics.domainUsages.prefix(25) {
                lines.append(
                    "| \(escapeMarkdownTableCell(site.domain)) | \(site.visitsLabel) | \(DurationFormat.compact(site.duration)) |"
                )
            }
        }
        lines.append("")

        lines.append("## Timeline")
        lines.append("")
        let activeSegments = overlappingSegments.filter { !$0.isIdle }
        if activeSegments.isEmpty {
            lines.append("_No timeline segments._")
        } else {
            for segment in activeSegments {
                let clippedStart = max(segment.startAt, analytics.dayStart)
                let clippedEnd = min(segment.endAt ?? now, analytics.dayEnd)
                let clippedDuration = max(0, clippedEnd.timeIntervalSince(clippedStart))
                guard clippedDuration > 0 else { continue }
                let start = formatHM(clippedStart)
                let end = formatHM(clippedEnd)
                let rawLabel: String
                if let domain = segment.domain, !domain.isEmpty {
                    rawLabel = "\(domain) · \(segment.appName)"
                } else if !segment.windowTitle.isEmpty {
                    rawLabel = "\(segment.windowTitle) · \(segment.appName)"
                } else {
                    rawLabel = segment.appName
                }
                let label = escapeMarkdownInline(rawLabel)
                let tags = segment.tags.isEmpty
                    ? ""
                    : " " + segment.tags.map { "`\(escapeInlineCode($0))`" }.joined(separator: ", ")
                lines.append(
                    "- **\(start)–\(end)** (\(DurationFormat.compact(clippedDuration))) — \(label) · _\(segment.category.displayName)_\(tags)"
                )
            }
        }
        lines.append("")

        let tagged = overlappingSegments.filter { !$0.tags.isEmpty || !$0.notes.isEmpty }
        if !tagged.isEmpty {
            lines.append("## Tagged sessions")
            lines.append("")
            for segment in tagged {
                let tagList = segment.tags.map(escapeMarkdownInline).joined(separator: ", ")
                lines.append("### \(escapeMarkdownInline(segment.displayTitle))")
                if !tagList.isEmpty {
                    lines.append("- Tags: \(tagList)")
                }
                if !segment.notes.isEmpty {
                    lines.append("- Notes: \(escapeMarkdownInline(segment.notes))")
                }
                lines.append("")
            }
        }

        lines.append("---")
        lines.append("_Report generated by Lumen_")
        lines.append("")
        return lines.joined(separator: "\n")
    }

    static func markdown(for analytics: DayAnalytics, behaviour: BehaviourSnapshot?, now: Date = .now) -> String {
        var base = markdown(for: analytics, now: now)
        guard let behaviour else { return base }

        var extra: [String] = []
        extra.append("## Behaviour")
        extra.append("")
        if let next = behaviour.recommendations.first {
            extra.append("**Build next:** \(escapeMarkdownInline(next.title))")
            extra.append("")
            extra.append(escapeMarkdownInline(next.summary))
            extra.append("")
            extra.append("_First step:_ \(escapeMarkdownInline(next.suggestedFirstStep))")
            extra.append("")
        }
        if !behaviour.goalProgress.isEmpty {
            extra.append("### Goals")
            extra.append("")
            extra.append("| Goal | Progress | Status |")
            extra.append("| --- | --- | --- |")
            for item in behaviour.goalProgress {
                let progress = String(format: "%.0f / %.0f %@", item.currentValue, item.goal.targetValue, item.unitLabel)
                extra.append("| \(escapeMarkdownTableCell(item.goal.title)) | \(progress) | \(item.statusLabel) |")
            }
            extra.append("")
        }
        if !behaviour.projectScores.isEmpty {
            extra.append("### Projects")
            extra.append("")
            for project in behaviour.projectScores.prefix(8) {
                extra.append(
                    "- **\(escapeMarkdownInline(project.project.name))** — score \(String(format: "%.0f", project.score))/100 · \(escapeMarkdownInline(project.rationale))"
                )
            }
            extra.append("")
        }
        if let weekly = behaviour.weekly {
            extra.append("### Weekly patterns")
            extra.append("")
            extra.append(escapeMarkdownInline(weekly.narrative))
            extra.append("")
        }

        if let range = base.range(of: "---\n_Report generated by Lumen_") {
            base.replaceSubrange(range, with: extra.joined(separator: "\n") + "\n---\n_Report generated by Lumen_")
        } else {
            base += "\n" + extra.joined(separator: "\n")
        }
        return base
    }

    /// One row per overlapping session, safe for spreadsheets (Excel/Sheets/Numbers).
    static func csv(for analytics: DayAnalytics, now: Date = .now) -> String {
        let stamp = ISO8601DateFormatter()
        stamp.formatOptions = [.withInternetDateTime]

        var rows = [
            "start,end,duration_seconds,app,bundle_id,window_title,domain,url,category,session_kind,is_idle,tags,notes",
        ]
        for segment in analytics.segments {
            let start = max(segment.startAt, analytics.dayStart)
            let end = min(segment.endAt ?? now, analytics.dayEnd)
            let duration = max(0, end.timeIntervalSince(start))
            guard duration > 0 else { continue }
            let fields = [
                stamp.string(from: start),
                stamp.string(from: end),
                String(format: "%.0f", duration),
                segment.appName,
                segment.bundleIdentifier,
                segment.windowTitle,
                segment.domain ?? "",
                segment.urlString ?? "",
                segment.category.displayName,
                segment.sessionKind.displayName,
                segment.isIdle ? "true" : "false",
                segment.tags.joined(separator: "; "),
                segment.notes,
            ]
            rows.append(fields.map(escapeCSV).joined(separator: ","))
        }
        return rows.joined(separator: "\n") + "\n"
    }

    /// Quotes CSV fields, flattens line breaks, and neutralizes spreadsheet
    /// formula injection (`=`, `+`, `-`, `@`, tab, or CR prefixes, even after
    /// leading whitespace).
    static func escapeCSV(_ value: String) -> String {
        let flattened = value
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        let trimmedLeading = flattened.drop { $0 == " " || $0 == "\t" }
        let needsNeutralizing: Bool
        if let first = flattened.first, first == "\t" || first == "=" || first == "+" || first == "-" || first == "@" {
            needsNeutralizing = true
        } else if let firstNonSpace = trimmedLeading.first,
                  firstNonSpace == "=" || firstNonSpace == "+" || firstNonSpace == "-" || firstNonSpace == "@" {
            needsNeutralizing = true
        } else {
            needsNeutralizing = false
        }
        let safe = needsNeutralizing ? "'\(flattened)" : flattened
        return "\"\(safe.replacingOccurrences(of: "\"", with: "\"\""))\""
    }

    static func escapeMarkdownTableCell(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "|", with: "\\|")
    }

    private static func escapeMarkdownInline(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }

    private static func escapeInlineCode(_ value: String) -> String {
        escapeMarkdownInline(value).replacingOccurrences(of: "`", with: "'")
    }

    private static func formatHM(_ date: Date) -> String {
        let comps = Calendar.current.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", comps.hour ?? 0, comps.minute ?? 0)
    }

    static func makeSnapshot(from analytics: DayAnalytics, behaviour: BehaviourSnapshot? = nil) -> DailySnapshot {
        DailySnapshot(
            dayStart: analytics.dayStart,
            generatedAt: .now,
            markdown: markdown(for: analytics, behaviour: behaviour),
            activeSeconds: analytics.activeDuration,
            idleSeconds: analytics.idleDuration,
            focusScore: analytics.focusScore,
            topAppName: analytics.topAppName,
            topDomain: analytics.topDomain
        )
    }

    static func periodMarkdown(for period: PeriodAnalytics, now: Date = .now) -> String {
        let endInclusive = Calendar.current.date(byAdding: .day, value: -1, to: period.rangeEnd) ?? period.rangeStart
        let startStr = period.rangeStart.formatted(date: .abbreviated, time: .omitted)
        let endStr = endInclusive.formatted(date: .abbreviated, time: .omitted)

        var lines: [String] = []
        lines.append("# Lumen \(period.dayCount)-Day Digest")
        lines.append("")
        lines.append("**\(startStr) – \(endStr)**")
        lines.append("")
        lines.append("Generated \(now.formatted(.iso8601))")
        lines.append("")
        lines.append("## Summary")
        lines.append("")
        lines.append("| Metric | Value |")
        lines.append("| --- | --- |")
        lines.append("| Active time | \(DurationFormat.compact(period.activeDuration)) |")
        lines.append("| Deep work | \(DurationFormat.compact(period.deepWorkDuration)) |")
        lines.append("| Distraction | \(DurationFormat.compact(period.distractionDuration)) |")
        lines.append("| Average focus score | \(String(format: "%.0f", period.averageFocusScore))/100 |")
        lines.append("| Context switches | \(period.contextSwitches) |")
        lines.append("| Top app | \(escapeMarkdownTableCell(period.topAppName)) |")
        lines.append("| Top website | \(escapeMarkdownTableCell(period.topDomain)) |")
        lines.append("")

        lines.append("## Day-by-Day")
        lines.append("")
        lines.append("| Date | Active | Deep work | Distraction | Focus |")
        lines.append("| --- | --- | --- | --- | --- |")
        for day in period.dailyRollups {
            let label = day.dayStart.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
            lines.append(
                "| \(label) | \(DurationFormat.compact(day.activeDuration)) | \(DurationFormat.compact(day.deepWorkDuration)) | \(DurationFormat.compact(day.distractionDuration)) | \(String(format: "%.0f", day.focusScore)) |"
            )
        }
        lines.append("")

        if !period.categoryUsages.isEmpty {
            lines.append("## Categories")
            lines.append("")
            lines.append("| Category | Time | Share |")
            lines.append("| --- | --- | --- |")
            for item in period.categoryUsages {
                let share = period.activeDuration > 0 ? (item.duration / period.activeDuration) * 100 : 0
                lines.append("| \(item.category.displayName) | \(DurationFormat.compact(item.duration)) | \(String(format: "%.0f%%", share)) |")
            }
            lines.append("")
        }

        if !period.appUsages.isEmpty {
            lines.append("## Top Apps")
            lines.append("")
            lines.append("| App | Category | Time |")
            lines.append("| --- | --- | --- |")
            for app in period.appUsages.prefix(15) {
                lines.append("| \(escapeMarkdownTableCell(app.appName)) | \(app.category.displayName) | \(DurationFormat.compact(app.duration)) |")
            }
            lines.append("")
        }

        if !period.domainUsages.isEmpty {
            lines.append("## Top Websites")
            lines.append("")
            lines.append("| Website | Visits | Time |")
            lines.append("| --- | --- | --- |")
            for site in period.domainUsages.prefix(15) {
                lines.append("| \(escapeMarkdownTableCell(site.domain)) | \(site.visitCount) | \(DurationFormat.compact(site.duration)) |")
            }
            lines.append("")
        }

        return lines.joined(separator: "\n")
    }
}

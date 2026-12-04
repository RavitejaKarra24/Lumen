import Charts
import SwiftUI

struct TodayView: View {
    @Environment(AppState.self) private var appState
    @State private var hoveredHour: Int?
    @State private var hoveredDay: Date?
    @State private var showCustomFocusSheet = false

    private var isSingleDay: Bool {
        appState.selectedRange == .day
    }

    var body: some View {
        @Bindable var appState = appState

        VStack(spacing: 0) {
            header
            Divider()
            if let analytics = appState.analytics, let period = appState.periodAnalytics {
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        metrics(analytics: analytics, period: period)

                        if isSingleDay {
                            hourlyChartCard(analytics)
                        } else {
                            periodTrendChartCard(period)
                        }

                        HStack(alignment: .top, spacing: 20) {
                            categoriesCard(
                                categories: isSingleDay ? analytics.categoryUsages : period.categoryUsages,
                                totalActive: isSingleDay ? analytics.activeDuration : period.activeDuration
                            )
                            focusCard(
                                score: isSingleDay ? analytics.focusScore : period.averageFocusScore,
                                topApp: isSingleDay ? analytics.topAppName : period.topAppName,
                                topSite: isSingleDay ? analytics.topDomain : period.topDomain,
                                baseline: isSingleDay ? period.sevenDayBaseline : nil
                            )
                        }

                        if isSingleDay {
                            deepWorkCard(analytics)
                        }

                        appsCard(
                            apps: isSingleDay ? analytics.appUsages : period.appUsages,
                            totalActive: isSingleDay ? analytics.activeDuration : period.activeDuration
                        )
                        sitesCard(
                            sites: isSingleDay ? analytics.domainUsages : period.domainUsages
                        )

                        if isSingleDay && Calendar.current.isDateInToday(appState.selectedDay) {
                            behaviourTeaser
                        }
                        if isSingleDay {
                            intelligenceTeaser
                        }
                        if isSingleDay && Calendar.current.isDateInToday(appState.selectedDay) {
                            liveCard
                        }
                    }
                    .padding(24)
                }
            } else {
                ProgressView("Loading…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(isSingleDay ? "Today" : appState.selectedRange.displayName)
        .sheet(isPresented: $showCustomFocusSheet) {
            CustomFocusSheet()
        }
        .toolbar {
            ToolbarItemGroup {
                AnalyticsRangePicker()
                if appState.selectedRange != .custom {
                    DayPickerBar(day: $appState.selectedDay) { date in
                        appState.selectDay(date)
                    }
                }
                Button {
                    if appState.behaviour.activeFocusSession == nil {
                        showCustomFocusSheet = true
                    } else {
                        appState.selectedSidebar = .behaviour
                    }
                } label: {
                    Label(
                        appState.behaviour.activeFocusSession == nil ? "Start Focus" : "View Focus",
                        systemImage: appState.behaviour.activeFocusSession == nil ? "timer" : "timer.circle.fill"
                    )
                }

                Button {
                    appState.refreshAnalytics()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Refresh")
                .accessibilityLabel("Refresh analytics")
            }
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                Text(headerTitle)
                    .font(.largeTitle.weight(.semibold))
                Text(subtitle)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let message = appState.statusMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
    }

    private var headerTitle: String {
        if !isSingleDay, let period = appState.periodAnalytics {
            let endInclusive = Calendar.current.date(byAdding: .day, value: -1, to: period.rangeEnd) ?? period.rangeStart
            return "\(period.rangeStart.formatted(date: .abbreviated, time: .omitted)) – \(endInclusive.formatted(date: .abbreviated, time: .omitted))"
        }
        if Calendar.current.isDateInToday(appState.selectedDay) {
            return "Today"
        }
        if Calendar.current.isDateInYesterday(appState.selectedDay) {
            return "Yesterday"
        }
        return TimeFormat.fullDate(appState.selectedDay)
    }

    private var subtitle: String {
        if let until = appState.pausedUntil, appState.isTrackingPaused {
            return "Tracking paused until \(until.formatted(date: .omitted, time: .shortened))"
        }
        if appState.recorder.isRunning {
            if let meeting = appState.calendar.activeMeetingTitle {
                return "In meeting: \(meeting)"
            }
            if appState.recorder.isCurrentlyIdle {
                return "You’re idle · tracking continues when you return"
            }
            if let snap = appState.recorder.currentSnapshot {
                return "Now: \(snap.appName)"
            }
            return "Recording"
        }
        return "Tracking paused"
    }

    private func metrics(analytics: DayAnalytics, period: PeriodAnalytics) -> some View {
        let active = isSingleDay ? analytics.activeDuration : period.activeDuration
        let idle = isSingleDay ? analytics.idleDuration : period.idleDuration
        let deep = isSingleDay ? analytics.deepWorkDuration : period.deepWorkDuration
        let switches = isSingleDay ? analytics.contextSwitches : period.contextSwitches
        let baseline = isSingleDay ? period.sevenDayBaseline : nil

        let activeSubtitle: String = {
            if let pct = baseline?.activeDeltaPercent(current: active) {
                let sign = pct >= 0 ? "+" : ""
                return "\(sign)\(pct)% vs \(baseline!.sampleDays)d avg"
            }
            return isSingleDay ? "Total active computer time" : "Across \(period.dayCount) days"
        }()

        let deepSubtitle: String = {
            if isSingleDay, appState.behaviour.activeFocusSession != nil {
                return "\(DurationFormat.clock(appState.behaviour.focusRemainingSeconds)) remaining"
            }
            if let pct = baseline?.deepWorkDeltaPercent(current: deep) {
                let sign = pct >= 0 ? "+" : ""
                return "\(sign)\(pct)% vs \(baseline!.sampleDays)d avg"
            }
            return "Automatic + focus sessions"
        }()

        return LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 160), spacing: 14)],
            spacing: 14
        ) {
            MetricCard(
                title: "Active",
                value: DurationFormat.compact(active),
                subtitle: activeSubtitle,
                symbol: "bolt.fill",
                accent: .orange
            )
            MetricCard(
                title: "Idle",
                value: DurationFormat.compact(idle),
                subtitle: "Away from keyboard",
                symbol: "moon.zzz.fill",
                accent: .indigo
            )
            MetricCard(
                title: "Deep work",
                value: DurationFormat.compact(deep),
                subtitle: deepSubtitle,
                symbol: "brain.head.profile",
                accent: .blue
            )
            MetricCard(
                title: "Switches",
                value: "\(switches)",
                subtitle: isSingleDay ? "App context changes" : "Total context changes",
                symbol: "arrow.left.arrow.right",
                accent: .pink
            )
        }
    }

    // MARK: - Interactive Swift Charts

    private func hourlyChartCard(_ analytics: DayAnalytics) -> some View {
        let buckets = AnalyticsService.hourlyRollups(for: analytics)
        let selectedBucket = hoveredHour.flatMap { h in buckets.first { $0.hour == h } }

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Hourly rhythm", systemImage: "chart.bar.xaxis")
                    .font(.headline)
                Spacer()
                if let bucket = selectedBucket {
                    HStack(spacing: 10) {
                        Text(WeeklyPatternAnalyzer.formatHour(bucket.hour))
                            .font(.caption.weight(.semibold))
                        Text("Active \(DurationFormat.compact(bucket.activeDuration))")
                            .foregroundStyle(.secondary)
                        Text("Focused \(DurationFormat.compact(bucket.focusedDuration))")
                            .foregroundStyle(.blue)
                        if bucket.distractionDuration > 0 {
                            Text("Distract \(DurationFormat.compact(bucket.distractionDuration))")
                                .foregroundStyle(.red)
                        }
                    }
                    .font(.caption.monospacedDigit())
                } else {
                    Text("Hover or drag across bars to inspect")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }

            Chart {
                ForEach(buckets) { bucket in
                    let focusedMin = bucket.focusedDuration / 60
                    let distractMin = bucket.distractionDuration / 60
                    let otherMin = max(0, (bucket.activeDuration - bucket.focusedDuration - bucket.distractionDuration) / 60)

                    BarMark(
                        x: .value("Hour", bucket.hour),
                        y: .value("Minutes", focusedMin)
                    )
                    .foregroundStyle(Color.blue.gradient)
                    .cornerRadius(2)

                    BarMark(
                        x: .value("Hour", bucket.hour),
                        y: .value("Minutes", otherMin)
                    )
                    .foregroundStyle(Color.secondary.opacity(0.35))
                    .cornerRadius(2)

                    BarMark(
                        x: .value("Hour", bucket.hour),
                        y: .value("Minutes", distractMin)
                    )
                    .foregroundStyle(Color.red.opacity(0.75))
                    .cornerRadius(2)
                }
                if let hoveredHour {
                    RuleMark(x: .value("Selected", hoveredHour))
                        .foregroundStyle(Color.primary.opacity(0.25))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                }
            }
            .chartXScale(domain: 0...23)
            .chartXAxis {
                AxisMarks(values: [0, 3, 6, 9, 12, 15, 18, 21]) { value in
                    AxisGridLine()
                    AxisValueLabel {
                        if let h = value.as(Int.self) {
                            Text(WeeklyPatternAnalyzer.formatHour(h))
                                .font(.caption2)
                        }
                    }
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading) { value in
                    AxisGridLine()
                    AxisValueLabel {
                        if let m = value.as(Double.self) {
                            Text("\(Int(m))m").font(.caption2)
                        }
                    }
                }
            }
            .chartXSelection(value: $hoveredHour)
            .frame(height: 150)

            HStack(spacing: 14) {
                legendDot(color: .blue, label: "Focused")
                legendDot(color: .secondary.opacity(0.5), label: "Other active")
                legendDot(color: .red.opacity(0.75), label: "Distraction")
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding(16)
        .lumenCard()
    }

    private func periodTrendChartCard(_ period: PeriodAnalytics) -> some View {
        let selectedRollup: DailyRollup? = hoveredDay.flatMap { day in
            period.dailyRollups.first { Calendar.current.isDate($0.dayStart, inSameDayAs: day) }
        }

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Daily trend (\(period.dayCount) days)", systemImage: "chart.xyaxis.line")
                    .font(.headline)
                Spacer()
                if let rollup = selectedRollup {
                    HStack(spacing: 10) {
                        Text(rollup.dayStart.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()))
                            .font(.caption.weight(.semibold))
                        Text("Active \(DurationFormat.compact(rollup.activeDuration))")
                            .foregroundStyle(.secondary)
                        Text("Deep \(DurationFormat.compact(rollup.deepWorkDuration))")
                            .foregroundStyle(.blue)
                        Text("Focus \(Int(rollup.focusScore.rounded()))")
                            .foregroundStyle(.orange)
                    }
                    .font(.caption.monospacedDigit())
                } else {
                    Text("Click or drag to inspect daily totals")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }

            Chart {
                ForEach(period.dailyRollups) { day in
                    let deepHours = day.deepWorkDuration / 3600
                    let otherHours = max(0, (day.activeDuration - day.deepWorkDuration) / 3600)

                    BarMark(
                        x: .value("Day", day.dayStart, unit: .day),
                        y: .value("Hours", deepHours)
                    )
                    .foregroundStyle(Color.blue.gradient)
                    .cornerRadius(3)

                    BarMark(
                        x: .value("Day", day.dayStart, unit: .day),
                        y: .value("Hours", otherHours)
                    )
                    .foregroundStyle(Color.orange.opacity(0.45))
                    .cornerRadius(3)
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading) { value in
                    AxisGridLine()
                    AxisValueLabel {
                        if let h = value.as(Double.self) {
                            Text(String(format: "%.0fh", h)).font(.caption2)
                        }
                    }
                }
            }
            .chartXSelection(value: $hoveredDay)
            .frame(height: 170)

            HStack(spacing: 14) {
                legendDot(color: .blue, label: "Deep work")
                legendDot(color: .orange.opacity(0.55), label: "Other active")
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding(16)
        .lumenCard()
    }

    private func legendDot(color: Color, label: String) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(label)
        }
    }

    // MARK: - Cards with Interactive Drill-Downs

    private func categoriesCard(categories: [CategoryUsage], totalActive: TimeInterval) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Categories")
                .font(.headline)
            if categories.isEmpty {
                Text("No data yet — keep working and Lumen will fill this in.")
                    .foregroundStyle(.secondary)
                    .font(.callout)
            } else {
                ForEach(categories.prefix(6)) { item in
                    Button {
                        appState.drillDownToTimeline(category: item.category)
                    } label: {
                        UsageBarRow(
                            title: item.category.displayName,
                            subtitle: nil,
                            duration: item.duration,
                            total: max(totalActive, 1),
                            symbol: item.category.symbolName,
                            color: item.category.color
                        )
                    }
                    .buttonStyle(.plain)
                    .help("Show \(item.category.displayName) sessions in Timeline")
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .lumenCard()
    }

    private func focusCard(score: Double, topApp: String, topSite: String, baseline: BaselineComparison?) -> some View {
        VStack(spacing: 14) {
            HStack {
                Text(isSingleDay ? "Focus score" : "Avg focus score")
                    .font(.headline)
                Spacer()
                if let baseline {
                    let delta = baseline.focusScoreDelta(current: score)
                    let sign = delta >= 0 ? "+" : ""
                    DeltaBadge(text: "\(sign)\(delta) vs \(baseline.sampleDays)d", isPositive: delta >= 0)
                }
            }
            FocusRing(score: score)
            Text(focusBlurb(score))
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            VStack(alignment: .leading, spacing: 6) {
                labeled("Top app", topApp)
                labeled("Top site", topSite)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(16)
        .frame(width: 260, alignment: .top)
        .lumenCard()
    }

    private func deepWorkCard(_ analytics: DayAnalytics) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Deep work blocks", systemImage: "brain.head.profile")
                    .font(.headline)
                Spacer()
                Text(DurationFormat.compact(analytics.deepWorkDuration))
                    .font(.callout.monospacedDigit().weight(.medium))
                    .foregroundStyle(.blue)
            }

            if analytics.deepWorkBlocks.isEmpty {
                Text("No sustained blocks yet. Lumen counts a run of focused work lasting \(Int(AnalyticsService.deepWorkMinimumBlock / 60)) minutes or more — brief interruptions won’t break it.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(analytics.deepWorkBlocks) { block in
                    HStack(spacing: 12) {
                        Image(systemName: block.isFocusSession ? "timer" : block.dominantCategory.symbolName)
                            .foregroundStyle(block.isFocusSession ? Color.blue : block.dominantCategory.color)
                            .frame(width: 18)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(blockRange(block))
                                .font(.body.monospacedDigit().weight(.medium))
                            Text(block.appNames.isEmpty ? "—" : block.appNames.joined(separator: " · "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Text(DurationFormat.compact(block.focusedDuration))
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .padding(16)
        .lumenCard()
    }

    private func blockRange(_ block: DeepWorkBlock) -> String {
        "\(TimeFormat.hm(block.start)) – \(TimeFormat.hm(block.end))"
    }

    private func appsCard(apps: [AppUsage], totalActive: TimeInterval) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Top apps")
                    .font(.headline)
                Spacer()
                Button("See all") { appState.selectedSidebar = .apps }
                    .buttonStyle(.borderless)
            }
            if apps.isEmpty {
                Text("No apps yet.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(apps.prefix(5)) { app in
                    Button {
                        appState.drillDownToTimeline(appName: app.appName, bundleIdentifier: app.bundleIdentifier)
                    } label: {
                        HStack(spacing: 10) {
                            AppIconView(bundleIdentifier: app.bundleIdentifier, category: app.category, size: 22)
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(app.appName)
                                        .font(.body.weight(.medium))
                                        .lineLimit(1)
                                    Text(app.category.displayName)
                                        .font(.caption)
                                        .foregroundStyle(.tertiary)
                                    Spacer()
                                    Text(DurationFormat.compact(app.duration))
                                        .font(.callout.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                GeometryReader { geo in
                                    let ratio = min(1, max(0, app.duration / max(totalActive, 1)))
                                    ZStack(alignment: .leading) {
                                        Capsule().fill(Color.primary.opacity(0.06))
                                        Capsule()
                                            .fill(app.category.color.gradient)
                                            .frame(width: max(4, geo.size.width * ratio))
                                    }
                                }
                                .frame(height: 5)
                            }
                        }
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Show \(app.appName) sessions in Timeline")
                }
            }
        }
        .padding(16)
        .lumenCard()
    }

    private func sitesCard(sites: [DomainUsage]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Top websites")
                    .font(.headline)
                Spacer()
                Button("See all") { appState.selectedSidebar = .websites }
                    .buttonStyle(.borderless)
            }
            if sites.isEmpty {
                Text("No websites yet. Grant Accessibility so Lumen can read browser URLs.")
                    .foregroundStyle(.secondary)
                    .font(.callout)
            } else {
                ForEach(sites.prefix(5)) { site in
                    Button {
                        appState.drillDownToTimeline(domain: site.domain)
                    } label: {
                        UsageBarRow(
                            title: site.domain,
                            subtitle: site.visitsLabel,
                            duration: site.duration,
                            total: max(sites.first?.duration ?? 1, 1),
                            symbol: "globe",
                            color: .cyan
                        )
                    }
                    .buttonStyle(.plain)
                    .help("Show \(site.domain) visits in Timeline")
                }
            }
        }
        .padding(16)
        .lumenCard()
    }

    private var behaviourTeaser: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Behaviour", systemImage: "flame.fill")
                    .font(.headline)
                Spacer()
                Button("Open") { appState.selectedSidebar = .behaviour }
                    .buttonStyle(.borderless)
            }

            if let warning = appState.behaviour.activeWarning, warning.isActive {
                Label(warning.title, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.callout.weight(.semibold))
                Text(warning.message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if let next = appState.behaviour.snapshot?.recommendations.first {
                Text(next.title)
                    .font(.body.weight(.semibold))
                Text(next.suggestedFirstStep)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                Text("Goals, distraction guards, and “what to build next” live here.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            if let progress = appState.behaviour.snapshot?.goalProgress.prefix(3), !progress.isEmpty {
                ForEach(Array(progress)) { item in
                    HStack {
                        Text(item.goal.title)
                        Spacer()
                        Text(item.isMet ? "✓" : String(format: "%.0f/%.0f", item.currentValue, item.goal.targetValue))
                            .foregroundStyle(item.isMet ? .green : .secondary)
                            .monospacedDigit()
                    }
                    .font(.caption)
                }
            }
        }
        .padding(16)
        .lumenCard()
    }

    private var intelligenceTeaser: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Intelligence", systemImage: "sparkles")
                    .font(.headline)
                Spacer()
                Button("Open") { appState.selectedSidebar = .intelligence }
                    .buttonStyle(.borderless)
            }
            if let summary = appState.insights.first(where: { $0.kind == .learningSummary })?.body {
                Text(summary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
            } else {
                Text("Capture pages, classify sessions, and extract ideas — run Analyze in Intelligence.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            let topics = appState.insights.filter { $0.kind == .interest }.prefix(5).map(\.title)
            if !topics.isEmpty {
                Text(topics.joined(separator: " · "))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.purple)
            }
            HStack(spacing: 16) {
                Label("\(appState.actionInsights.count) actions", systemImage: "checklist")
                Label("\(appState.ideaInsights.count) ideas", systemImage: "lightbulb")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(16)
        .lumenCard()
    }

    private var liveCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Live")
                .font(.headline)
            HStack(spacing: 14) {
                statusPill
                if let snap = appState.recorder.currentSnapshot {
                    AppIconView(bundleIdentifier: snap.bundleIdentifier, size: 24)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(snap.appName).font(.body.weight(.medium))
                        if let url = snap.urlString {
                            Text(url)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else if !snap.windowTitle.isEmpty {
                            Text(snap.windowTitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                Spacer()
                Text("Idle \(DurationFormat.clock(appState.recorder.secondsIdle))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .lumenCard()
    }

    private var statusPill: some View {
        let color: Color = {
            if !appState.permissions.hasAccessibility { return .orange }
            if !appState.recorder.isRunning { return .secondary }
            if appState.recorder.isCurrentlyIdle { return .yellow }
            return .green
        }()
        let text: String = {
            if !appState.permissions.hasAccessibility { return "Permission" }
            if !appState.recorder.isRunning { return "Paused" }
            if appState.recorder.isCurrentlyIdle { return "Idle" }
            return "Live"
        }()
        return Text(text)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(color.opacity(0.18), in: Capsule())
            .foregroundStyle(color)
    }

    private func labeled(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value).fontWeight(.medium)
        }
        .font(.callout)
    }

    private func focusBlurb(_ score: Double) -> String {
        switch score {
        case 80...: return "Strong focus day — deep work is winning."
        case 60..<80: return "Solid mix of deep and shallow work."
        case 40..<60: return "Attention is split. Try longer single-app blocks."
        case 1..<40: return "Lots of shallow time. Protect a focus block next."
        default: return "Start working and your score will appear."
        }
    }
}

/// Modal launcher for a custom focus session (custom title, duration, project, tag).
struct CustomFocusSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    @State private var title = ""
    @State private var durationMinutes = 25.0
    @State private var selectedProject = ""
    @State private var tag = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Start focus session", systemImage: "timer")
                .font(.title2.weight(.semibold))

            TextField("What are you focusing on?", text: $title)
                .textFieldStyle(.roundedBorder)

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Duration")
                    Spacer()
                    Text("\(Int(durationMinutes)) min")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 6) {
                    ForEach([15.0, 25.0, 45.0, 60.0, 90.0], id: \.self) { preset in
                        Button("\(Int(preset))m") {
                            durationMinutes = preset
                        }
                        .buttonStyle(.bordered)
                        .tint(durationMinutes == preset ? .blue : .secondary)
                    }
                }
                Slider(value: $durationMinutes, in: 5...180, step: 5)
            }

            if !appState.behaviour.projects.isEmpty {
                Picker("Project (optional)", selection: $selectedProject) {
                    Text("None").tag("")
                    ForEach(appState.behaviour.projects) { project in
                        Text(project.name).tag(project.name)
                    }
                }
            }

            TextField("Tag (optional)", text: $tag)
                .textFieldStyle(.roundedBorder)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Start") {
                    appState.behaviour.defaultFocusMinutes = durationMinutes
                    let chosenTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
                    let project = selectedProject.isEmpty ? nil : selectedProject
                    let chosenTag = tag.trimmingCharacters(in: .whitespacesAndNewlines)
                    Task {
                        await appState.behaviour.startFocusSession(
                            title: chosenTitle.isEmpty ? nil : chosenTitle,
                            durationMinutes: durationMinutes,
                            projectName: project,
                            tag: chosenTag.isEmpty ? nil : chosenTag
                        )
                        dismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 420)
        .onAppear {
            durationMinutes = appState.behaviour.defaultFocusMinutes
            if title.isEmpty {
                title = appState.behaviour.snapshot?.recommendations.first?.title ?? ""
            }
        }
    }
}

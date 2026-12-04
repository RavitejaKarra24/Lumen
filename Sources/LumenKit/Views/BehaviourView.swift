import Charts
import SwiftUI

struct BehaviourView: View {
    private struct GoalSheetItem: Identifiable {
        let id = UUID()
        let goal: CreationGoal?
    }

    @Environment(AppState.self) private var appState
    @State private var newProjectName = ""
    @State private var newProjectKeywords = ""
    @State private var goalSheet: GoalSheetItem?

    var body: some View {
        let engine = appState.behaviour
        let snap = engine.snapshot

        VStack(spacing: 0) {
            header(engine: engine)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if let error = engine.lastError {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                    }

                    if let warning = engine.activeWarning {
                        warningBanner(warning)
                    }

                    FocusSessionCard()
                    nextBuildCard(snap?.recommendations ?? [], engine: engine)
                    goalsCard(snap?.goalProgress ?? [])
                    HStack(alignment: .top, spacing: 16) {
                        weeklyCard(snap?.weekly)
                        streakCard(snap)
                    }
                    projectsCard(snap?.projectScores ?? [], engine: engine)
                    warningsHistory(engine.recentWarnings)
                }
                .padding(24)
            }
        }
        .navigationTitle("Behaviour")
        .sheet(item: $goalSheet) { item in
            GoalEditorSheet(goal: item.goal) { goal in
                Task { await engine.saveGoal(goal) }
            }
        }
        .onAppear {
            Task { await appState.refreshBehaviour() }
        }
    }

    private func header(engine: BehaviourEngine) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Behaviour")
                    .font(.largeTitle.weight(.semibold))
                Text(engine.lastEvaluatedAt.map { "Updated \($0.formatted(date: .omitted, time: .shortened))" }
                     ?? "Goals · warnings · projects · weekly patterns · next build")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                Task { await appState.refreshBehaviour(triggerWarnings: true) }
            } label: {
                if engine.isEvaluating {
                    ProgressView().controlSize(.small)
                } else {
                    Label("Refresh", systemImage: "arrow.triangle.2.circlepath")
                }
            }
            .buttonStyle(.bordered)
            .disabled(engine.isEvaluating)
        }
        .padding(20)
    }

    private func warningBanner(_ warning: BehaviourWarning) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: warning.severity == .critical ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(warning.severity == .critical ? .red : .orange)
                Text(warning.title)
                    .font(.headline)
                Spacer()
                Text(warning.createdAt, style: .time)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(warning.message)
                .font(.callout)
            HStack {
                Button("Start \(Int(appState.behaviour.defaultFocusMinutes))m Focus") {
                    Task {
                        await appState.behaviour.startFocusSession(
                            title: appState.behaviour.snapshot?.recommendations.first?.title
                        )
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(appState.behaviour.activeFocusSession != nil)
                Button("Snooze \(Int(appState.behaviour.snoozeMinutes))m") {
                    Task { await appState.behaviour.snoozeWarning(warning) }
                }
                .buttonStyle(.bordered)
                Button("Dismiss") {
                    Task { await appState.behaviour.dismissWarning(warning) }
                }
                .buttonStyle(.bordered)
                Spacer()
                if let domain = warning.domain {
                    Text(domain)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(16)
        .background(
            (warning.severity == .critical ? Color.red : Color.orange).opacity(0.12),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder((warning.severity == .critical ? Color.red : Color.orange).opacity(0.35), lineWidth: 1)
        }
    }

    private func nextBuildCard(_ recs: [BuildRecommendation], engine: BehaviourEngine) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Recommended next action", systemImage: "hammer.fill")
                .font(.headline)
            Text("Lumen ranks recent open actions, repeated interests, and project momentum. Recommendations stay on this Mac and never start work automatically.")
                .font(.callout)
                .foregroundStyle(.secondary)

            if let top = recs.first {
                VStack(alignment: .leading, spacing: 8) {
                    Text(top.title)
                        .font(.title2.weight(.semibold))
                    Text(top.summary)
                        .foregroundStyle(.secondary)
                    if !top.reasons.isEmpty {
                        Text(top.reasons.joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(.purple)
                    }
                    Label(top.suggestedFirstStep, systemImage: "arrow.right.circle.fill")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.orange)
                        .padding(.top, 4)
                    HStack {
                        Button("Start Focus Session") {
                            Task { await engine.startFocusSession(title: top.title) }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(engine.activeFocusSession != nil)

                        if !top.sourceActionIDs.isEmpty || !top.sourceIdeaIDs.isEmpty {
                            Button("Mark Source Done") {
                                Task { await engine.completeRecommendation(top) }
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    .padding(.top, 4)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                if recs.count > 1 {
                    Text("Also consider")
                        .font(.subheadline.weight(.semibold))
                        .padding(.top, 4)
                    ForEach(recs.dropFirst().prefix(3)) { rec in
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(rec.title).font(.body.weight(.medium))
                                Text(rec.suggestedFirstStep)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            Spacer()
                        }
                        .padding(.vertical, 4)
                    }
                }
            } else {
                Text("No recommendation yet. Add a project or an explicit TODO in a session note, then run Intelligence.")
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .lumenCard()
    }

    private func goalsCard(_ progress: [GoalProgress]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Creation goals", systemImage: "target")
                    .font(.headline)
                Spacer()
                Button {
                    goalSheet = GoalSheetItem(goal: nil)
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Add goal")
            }

            if progress.isEmpty {
                Text("No goals yet.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(progress) { item in
                    GoalProgressRow(item: item) {
                        goalSheet = GoalSheetItem(goal: item.goal)
                    } onDelete: {
                        Task { await appState.behaviour.deleteGoal(item.goal) }
                    }
                }
            }
        }
        .padding(16)
        .lumenCard()
    }

    private func weeklyCard(_ weekly: WeeklyPatternReport?) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Weekly patterns", systemImage: "calendar")
                .font(.headline)
            if let weekly {
                Text(weekly.narrative)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                // Interactive Swift Charts hourly deep-work & distraction chart
                Text("Deep work & distraction by hour")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)

                Chart {
                    ForEach(weekly.hourBuckets) { bucket in
                        BarMark(
                            x: .value("Hour", bucket.hour),
                            y: .value("Minutes", bucket.deepWorkDuration / 60)
                        )
                        .foregroundStyle(Color.blue.gradient)
                        .cornerRadius(2)

                        if bucket.distractionDuration > 0 {
                            BarMark(
                                x: .value("Hour", bucket.hour),
                                y: .value("Minutes", bucket.distractionDuration / 60)
                            )
                            .foregroundStyle(Color.red.opacity(0.65))
                            .cornerRadius(2)
                        }
                    }
                }
                .chartXScale(domain: 0...23)
                .chartXAxis {
                    AxisMarks(values: [0, 6, 12, 18, 23]) { value in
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
                .frame(height: 110)

                if !weekly.weekdayBuckets.isEmpty {
                    Text("Focus score by weekday")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                    Chart(weekly.weekdayBuckets) { day in
                        BarMark(
                            x: .value("Day", day.label),
                            y: .value("Focus", day.focusScore)
                        )
                        .foregroundStyle(Color.orange.gradient)
                        .cornerRadius(3)
                    }
                    .chartYScale(domain: 0...100)
                    .frame(height: 85)
                }

                HStack {
                    metricChip("Active", DurationFormat.compact(weekly.totalActive))
                    metricChip("Deep", DurationFormat.compact(weekly.totalDeepWork))
                    metricChip("Distract", DurationFormat.compact(weekly.totalDistraction))
                }
            } else {
                Text("Collect a few days of data to see weekly patterns.")
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .lumenCard()
    }

    private func streakCard(_ snap: BehaviourSnapshot?) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Focus pulse", systemImage: "flame.fill")
                .font(.headline)
            Text("\(snap?.focusStreakDays ?? 0)")
                .font(.system(size: 44, weight: .bold, design: .rounded))
                .foregroundStyle(.orange)
            Text("day deep-work streak")
                .foregroundStyle(.secondary)
            Divider()
            labeled("Deep work today", String(format: "%.0f min", snap?.todayDeepWorkMinutes ?? 0))
            labeled("Creation today", String(format: "%.0f min", snap?.todayCreationMinutes ?? 0))
            labeled("Distraction today", String(format: "%.0f min", snap?.todayDistractionMinutes ?? 0))
        }
        .padding(16)
        .frame(width: 220, alignment: .leading)
        .lumenCard()
    }

    private func projectsCard(_ scores: [ProjectScore], engine: BehaviourEngine) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Project scores", systemImage: "folder.fill")
                .font(.headline)

            HStack {
                TextField("New project name", text: $newProjectName)
                    .textFieldStyle(.roundedBorder)
                TextField("Keywords (comma-separated)", text: $newProjectKeywords)
                    .textFieldStyle(.roundedBorder)
                Button("Add") {
                    let name = newProjectName.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty else { return }
                    let keywords = newProjectKeywords
                        .split(separator: ",")
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    let project = ProjectDefinition(name: name, keywords: keywords.isEmpty ? [name] : keywords)
                    Task {
                        await engine.saveProject(project)
                        newProjectName = ""
                        newProjectKeywords = ""
                    }
                }
                .disabled(newProjectName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if scores.isEmpty {
                Text("Add projects with keywords matching apps, domains, titles, or tags. Lumen scores momentum and deep work.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(scores) { score in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Circle()
                                .fill(Color(hex: score.project.colorHex) ?? .blue)
                                .frame(width: 10, height: 10)
                            Text(score.project.name)
                                .font(.body.weight(.semibold))
                            Spacer()
                            Text(String(format: "%.0f", score.score))
                                .font(.title3.monospacedDigit().weight(.bold))
                                .foregroundStyle(score.score >= 60 ? .green : (score.score >= 35 ? .orange : .secondary))
                            if score.isInferred {
                                Button("Save as Project") {
                                    Task { await engine.saveProject(score.project) }
                                }
                                .buttonStyle(.borderless)
                            } else {
                                Button(role: .destructive) {
                                    Task { await engine.deleteProject(score.project) }
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.caption)
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Delete \(score.project.name)")
                            }
                        }
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.primary.opacity(0.06))
                                Capsule()
                                    .fill(Color.blue.gradient)
                                    .frame(width: max(4, geo.size.width * CGFloat(min(1, score.score / 100))))
                            }
                        }
                        .frame(height: 6)
                        Text(score.rationale)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 12) {
                            Text("Active \(DurationFormat.compact(score.activeDuration))")
                            if score.isInferred {
                                Text("\(score.sessionCount) session\(score.sessionCount == 1 ? "" : "s")")
                            } else {
                                Text("Creation/Deep \(DurationFormat.compact(score.deepWorkDuration))")
                                Text(String(format: "Momentum %.0f%%", score.momentum * 100))
                            }
                        }
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 6)
                }
            }
        }
        .padding(16)
        .lumenCard()
    }

    private func warningsHistory(_ warnings: [BehaviourWarning]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Warning history", systemImage: "bell.fill")
                .font(.headline)
            if warnings.isEmpty {
                Text("No distraction warnings yet.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(warnings.prefix(8)) { warning in
                    HStack(alignment: .top) {
                        Image(systemName: warning.severity == .critical ? "exclamationmark.octagon" : "exclamationmark.triangle")
                            .foregroundStyle(warning.severity == .critical ? .red : .orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(warning.title).font(.body.weight(.medium))
                            Text(warning.message)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Spacer()
                        Text(warning.createdAt, style: .relative)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .padding(16)
        .lumenCard()
    }

    private func metricChip(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title.uppercased())
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.callout.monospacedDigit().weight(.semibold))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }

    private func labeled(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value).fontWeight(.medium)
        }
        .font(.callout)
    }

}

struct FocusSessionCard: View {
    @Environment(AppState.self) private var appState
    @State private var durationMinutes = 25.0
    @State private var customTitle = ""
    @State private var selectedProject = ""
    @State private var sessionTag = ""

    var body: some View {
        let engine = appState.behaviour
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Focus session", systemImage: "timer")
                    .font(.headline)
                Spacer()
                if engine.activeFocusSession != nil {
                    Text("In progress")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.green)
                }
            }

            if let session = engine.activeFocusSession {
                Text(session.title)
                    .font(.title3.weight(.semibold))
                    .lineLimit(2)
                if session.projectName != nil || session.tag != nil {
                    HStack(spacing: 8) {
                        if let project = session.projectName {
                            Label(project, systemImage: "folder.fill")
                                .font(.caption)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.blue.opacity(0.14), in: Capsule())
                                .foregroundStyle(.blue)
                        }
                        if let tag = session.tag {
                            Label(tag, systemImage: "tag.fill")
                                .font(.caption)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.orange.opacity(0.14), in: Capsule())
                                .foregroundStyle(.orange)
                        }
                    }
                }
                Text(DurationFormat.clock(engine.focusRemainingSeconds))
                    .font(.system(.largeTitle, design: .rounded, weight: .bold))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                ProgressView(value: engine.focusProgress)
                    .tint(.blue)
                HStack {
                    Text("Started \(session.startAt.formatted(date: .omitted, time: .shortened))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("End Session") {
                        Task { await engine.endFocusSession() }
                    }
                    .buttonStyle(.bordered)
                }
            } else {
                Text("Start an intentional work block with a custom goal, duration, and optional project or tag.")
                    .font(.callout)
                    .foregroundStyle(.secondary)

                HStack(spacing: 10) {
                    TextField(
                        engine.snapshot?.recommendations.first?.title ?? "What are you focusing on?",
                        text: $customTitle
                    )
                    .textFieldStyle(.roundedBorder)

                    if !engine.projects.isEmpty {
                        Picker("Project", selection: $selectedProject) {
                            Text("No project").tag("")
                            ForEach(engine.projects) { project in
                                Text(project.name).tag(project.name)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 160)
                    }

                    TextField("Tag", text: $sessionTag)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 120)
                }

                HStack(spacing: 10) {
                    HStack(spacing: 4) {
                        ForEach([15.0, 25.0, 45.0, 60.0, 90.0], id: \.self) { preset in
                            Button("\(Int(preset))m") {
                                durationMinutes = preset
                            }
                            .buttonStyle(.bordered)
                            .tint(durationMinutes == preset ? .blue : .secondary)
                        }
                    }

                    Stepper("\(Int(durationMinutes)) min", value: $durationMinutes, in: 5...180, step: 5)
                        .monospacedDigit()
                        .frame(width: 115)

                    Spacer()
                    Button("Start Focus Session") {
                        engine.defaultFocusMinutes = durationMinutes
                        let typed = customTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                        let chosenTitle = typed.isEmpty
                            ? engine.snapshot?.recommendations.first?.title
                            : typed
                        let chosenProject = selectedProject.isEmpty ? nil : selectedProject
                        let chosenTag = sessionTag.trimmingCharacters(in: .whitespacesAndNewlines)
                        Task {
                            await engine.startFocusSession(
                                title: chosenTitle,
                                durationMinutes: durationMinutes,
                                projectName: chosenProject,
                                tag: chosenTag.isEmpty ? nil : chosenTag
                            )
                            customTitle = ""
                            sessionTag = ""
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(16)
        .lumenCard()
        .onAppear {
            syncDuration(from: engine.defaultFocusMinutes)
        }
        .onChange(of: engine.defaultFocusMinutes) { _, newValue in
            syncDuration(from: newValue)
        }
    }

    private func syncDuration(from minutes: Double) {
        durationMinutes = min(180, max(5, minutes))
    }
}

struct GoalProgressRow: View {
    let item: GoalProgress
    var onEdit: () -> Void
    var onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: item.goal.metric.symbolName)
                    .foregroundStyle(item.isMet ? .green : .orange)
                Text(item.goal.title)
                    .font(.body.weight(.medium))
                Spacer()
                Text(valueLabel)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text(item.statusLabel)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background((item.isMet ? Color.green : Color.orange).opacity(0.15), in: Capsule())
                    .foregroundStyle(item.isMet ? .green : .orange)
                Button(action: onEdit) {
                    Image(systemName: "pencil")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Edit \(item.goal.title)")
                Button(role: .destructive, action: onDelete) {
                    Image(systemName: "trash")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Delete \(item.goal.title)")
            }
            GeometryReader { geo in
                let ratio = CGFloat(min(1, item.goal.metric == .maxDistractionMinutes
                                        ? (item.isMet ? item.ratio : 1)
                                        : item.ratio))
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.06))
                    Capsule()
                        .fill((item.isMet ? Color.green : Color.orange).gradient)
                        .frame(width: max(4, geo.size.width * ratio))
                }
            }
            .frame(height: 6)
        }
        .padding(.vertical, 4)
        .opacity(item.goal.isEnabled ? 1 : 0.55)
    }

    private var valueLabel: String {
        if item.goal.metric == .focusScore {
            return String(format: "%.0f / %.0f", item.currentValue, item.goal.targetValue)
        }
        return String(format: "%.0f / %.0f %@", item.currentValue, item.goal.targetValue, item.unitLabel)
    }
}

struct GoalEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    let goal: CreationGoal?
    var onSave: (CreationGoal) -> Void

    @State private var title: String = ""
    @State private var metric: GoalMetric = .deepWorkMinutes
    @State private var target: Double = 120
    @State private var enabled = true

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(goal == nil ? "New goal" : "Edit goal")
                .font(.title2.weight(.semibold))
            TextField("Title", text: $title)
                .textFieldStyle(.roundedBorder)
            Picker("Metric", selection: $metric) {
                ForEach(GoalMetric.allCases) { m in
                    Text(m.displayName).tag(m)
                }
            }
            HStack {
                Text("Target")
                Slider(value: $target, in: rangeForMetric, step: stepForMetric)
                Text(String(format: "%.0f %@", target, metric.unitLabel))
                    .monospacedDigit()
                    .frame(width: 80, alignment: .trailing)
            }
            Toggle("Enabled", isOn: $enabled)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") {
                    let cleaned = title.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !cleaned.isEmpty else { return }
                    let saved = CreationGoal(
                        id: goal?.id ?? UUID(),
                        title: cleaned,
                        metric: metric,
                        targetValue: metric.clamped(target),
                        isEnabled: enabled,
                        createdAt: goal?.createdAt ?? .now
                    )
                    onSave(saved)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 420)
        .onAppear {
            if let goal {
                title = goal.title
                metric = goal.metric
                target = goal.metric.clamped(goal.targetValue)
                enabled = goal.isEnabled
            } else {
                title = GoalMetric.deepWorkMinutes.displayName
                metric = .deepWorkMinutes
                target = GoalMetric.deepWorkMinutes.defaultTarget
            }
        }
        .onChange(of: metric) { _, newValue in
            if goal == nil {
                title = newValue.displayName
                target = newValue.defaultTarget
            } else {
                // Always clamp target into the new metric's valid range so the
                // Slider never holds an out-of-bounds value on edit.
                target = newValue.clamped(target)
            }
        }
    }

    private var rangeForMetric: ClosedRange<Double> {
        metric.validRange
    }

    private var stepForMetric: Double {
        metric.step
    }
}

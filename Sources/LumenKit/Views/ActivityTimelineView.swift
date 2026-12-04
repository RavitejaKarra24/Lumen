import SwiftUI

struct ActivityTimelineView: View {
    @Environment(AppState.self) private var appState
    @State private var selectedSegmentIDs: Set<UUID> = []
    @State private var tagDraft = ""
    @State private var bulkTagDraft = ""
    @State private var hideIdle = true
    @State private var zoomScale: Double = 1.0
    @State private var showManualBlockSheet = false
    @State private var showDeleteConfirmation = false

    private var singleSelectedID: UUID? {
        selectedSegmentIDs.count == 1 ? selectedSegmentIDs.first : nil
    }

    private var selectedSegment: ActivitySegment? {
        guard let id = singleSelectedID else { return nil }
        return appState.analytics?.segments.first(where: { $0.id == id })
    }

    private var filteredSegments: [ActivitySegment] {
        guard let analytics = appState.analytics else { return [] }
        return analytics.segments.filter { seg in
            if hideIdle && seg.isIdle { return false }
            if appState.timelineFilter.isActive && !appState.timelineFilter.matches(seg) {
                return false
            }
            return true
        }
    }

    var body: some View {
        @Bindable var appState = appState

        HSplitView {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Text("Timeline")
                        .font(.largeTitle.weight(.semibold))
                    Spacer()
                    Button {
                        showManualBlockSheet = true
                    } label: {
                        Label("Add Block", systemImage: "plus")
                    }
                    .buttonStyle(.bordered)
                    .help("Log an offline or manual activity block")

                    Toggle("Hide idle", isOn: $hideIdle)
                        .toggleStyle(.checkbox)

                    DayPickerBar(day: $appState.selectedDay) { appState.selectDay($0) }
                }
                .padding(20)

                if appState.timelineFilter.isActive {
                    activeFilterBar
                }

                Divider()

                if let analytics = appState.analytics {
                    let segments = filteredSegments
                    if segments.isEmpty {
                        EmptyStateView(
                            symbol: "timeline.selection",
                            title: appState.timelineFilter.isActive ? "No matching sessions" : "No activity yet",
                            message: appState.timelineFilter.isActive
                                ? "Try clearing the active filter or switching days."
                                : "As you use your Mac, sessions will appear here for tagging, editing, and review.",
                            actionTitle: appState.timelineFilter.isActive ? "Clear Filter" : nil,
                            action: { appState.timelineFilter = TimelineFilter() }
                        )
                    } else {
                        DayStrip(
                            analytics: analytics,
                            selection: Binding(
                                get: { singleSelectedID },
                                set: { newID in
                                    selectedSegmentIDs = newID.map { [$0] } ?? []
                                }
                            ),
                            zoomScale: $zoomScale
                        )
                        .padding(.horizontal, 20)
                        .padding(.vertical, 12)

                        Divider()

                        List(segments, selection: $selectedSegmentIDs) { segment in
                            TimelineRow(
                                segment: segment,
                                dayStart: analytics.dayStart,
                                dayEnd: analytics.dayEnd
                            )
                            .tag(segment.id)
                            .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                            .contextMenu {
                                Button("Delete Session", role: .destructive) {
                                    appState.deleteSegments([segment.id])
                                    selectedSegmentIDs.remove(segment.id)
                                }
                            }
                        }
                        .listStyle(.inset)
                    }
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(minWidth: 480)

            detailPane
                .frame(minWidth: 290, idealWidth: 330, maxWidth: 420)
        }
        .sheet(isPresented: $showManualBlockSheet) {
            ManualBlockSheet(day: appState.selectedDay)
        }
        .confirmationDialog(
            "Delete \(selectedSegmentIDs.count) selected session\(selectedSegmentIDs.count == 1 ? "" : "s")?",
            isPresented: $showDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                let ids = selectedSegmentIDs
                selectedSegmentIDs.removeAll()
                appState.deleteSegments(ids)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Deleted sessions are permanently removed from this day's activity.")
        }
        .onChange(of: selectedSegmentIDs) { previous, _ in
            if previous.count == 1 {
                commitNotes(for: previous.first)
            }
            tagDraft = ""
        }
        .onChange(of: appState.selectedDay) { _, _ in
            commitNotes(for: singleSelectedID)
        }
        .onChange(of: appState.analytics?.segments) { _, segments in
            appState.noteDrafts.reconcile(with: segments ?? [])
            applyPendingSelectionIfNeeded()
        }
        .onChange(of: appState.pendingTimelineSelectionID) { _, _ in
            applyPendingSelectionIfNeeded()
        }
        .onDisappear { commitNotes(for: singleSelectedID) }
        .onAppear {
            if !applyPendingSelectionIfNeeded(), selectedSegmentIDs.isEmpty {
                if let first = filteredSegments.first {
                    selectedSegmentIDs = [first.id]
                }
            }
        }
    }

    @discardableResult
    private func applyPendingSelectionIfNeeded() -> Bool {
        guard let pending = appState.pendingTimelineSelectionID,
              appState.analytics?.segments.contains(where: { $0.id == pending }) == true
        else { return false }
        selectedSegmentIDs = [pending]
        appState.pendingTimelineSelectionID = nil
        return true
    }

    private var activeFilterBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal.decrease.circle.fill")
                .foregroundStyle(.orange)
            Text("Filtered:")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            if let app = appState.timelineFilter.appName {
                filterChip("App: \(app)") {
                    appState.timelineFilter.appName = nil
                    appState.timelineFilter.bundleIdentifier = nil
                }
            }
            if let domain = appState.timelineFilter.domain {
                filterChip("Site: \(domain)") {
                    appState.timelineFilter.domain = nil
                }
            }
            if let cat = appState.timelineFilter.category {
                filterChip("Category: \(cat.displayName)") {
                    appState.timelineFilter.category = nil
                }
            }
            if !appState.timelineFilter.searchText.isEmpty {
                filterChip("“\(appState.timelineFilter.searchText)”") {
                    appState.timelineFilter.searchText = ""
                }
            }
            Spacer()
            Button("Clear all") {
                appState.timelineFilter = TimelineFilter()
            }
            .buttonStyle(.borderless)
            .font(.caption)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 10)
    }

    private func filterChip(_ label: String, onRemove: @escaping () -> Void) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.caption.weight(.medium))
            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Color.orange.opacity(0.15), in: Capsule())
        .foregroundStyle(.orange)
    }

    private func commitNotes(for segmentID: UUID?) {
        appState.noteDrafts.save(for: segmentID) { text, id in
            await appState.setNotes(text, for: id)
        }
    }

    @ViewBuilder
    private var detailPane: some View {
        if selectedSegmentIDs.count > 1 {
            multiSelectPane
        } else if let segment = selectedSegment {
            singleSegmentPane(segment)
        } else {
            EmptyStateView(
                symbol: "tag",
                title: "Select a session",
                message: "Pick a timeline block to inspect, tag, edit, or select multiple blocks (⌘-click) to merge or bulk-tag."
            )
        }
    }

    private var multiSelectPane: some View {
        let selectedSegments = (appState.analytics?.segments ?? []).filter { selectedSegmentIDs.contains($0.id) }
        let totalDuration = selectedSegments.reduce(0.0) { $0 + $1.duration }
        let mergeableCount = selectedSegments.filter { !$0.isIdle }.count

        return ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("\(selectedSegmentIDs.count) sessions selected")
                    .font(.title2.weight(.semibold))
                Text("Combined duration: \(DurationFormat.compact(totalDuration))")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)

                Divider()

                group("Bulk tag") {
                    HStack {
                        TextField("Add tag to all…", text: $bulkTagDraft)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { applyBulkTag() }
                        Button("Apply") { applyBulkTag() }
                            .disabled(bulkTagDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    let quickTags = appState.tagDefinitions.prefix(8)
                    if !quickTags.isEmpty {
                        FlowLayout(spacing: 6) {
                            ForEach(Array(quickTags)) { tag in
                                Button {
                                    appState.bulkAddTag(tag.name, to: selectedSegmentIDs)
                                } label: {
                                    Text("+ \(tag.name)")
                                        .font(.caption)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background((Color(hex: tag.colorHex) ?? .orange).opacity(0.15), in: Capsule())
                                        .foregroundStyle(Color(hex: tag.colorHex) ?? .orange)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                Divider()

                group("Actions") {
                    Button {
                        appState.mergeSegments(selectedSegmentIDs)
                    } label: {
                        Label("Merge \(mergeableCount) Active Sessions", systemImage: "arrow.triangle.merge")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(mergeableCount < 2)

                    Button(role: .destructive) {
                        showDeleteConfirmation = true
                    } label: {
                        Label("Delete Selected Sessions", systemImage: "trash")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(20)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func singleSegmentPane(_ segment: ActivitySegment) -> some View {
        let suggestedTags = appState.tagDefinitions.filter { def in
            let alreadyOn = segment.tags.contains { $0.caseInsensitiveCompare(def.name) == .orderedSame }
            if alreadyOn { return false }
            let query = tagDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            return query.isEmpty || def.name.localizedCaseInsensitiveContains(query)
        }

        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text(segment.isManual ? "Manual Block" : "Session")
                        .font(.headline)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(role: .destructive) {
                        showDeleteConfirmation = true
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .help("Delete this session")
                    .accessibilityLabel("Delete session")
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        AppIconView(
                            bundleIdentifier: segment.bundleIdentifier,
                            category: segment.category,
                            size: 28
                        )
                        Text(segment.appName)
                            .font(.title2.weight(.semibold))
                    }
                    HStack(spacing: 8) {
                        CategoryBadge(category: segment.category)
                        SessionKindBadge(kind: segment.sessionKind)
                    }
                    Text(timeRange(segment))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)

                    let dayPortion = AnalyticsService.clippedDuration(
                        segment,
                        dayStart: appState.analytics?.dayStart ?? .distantPast,
                        dayEnd: appState.analytics?.dayEnd ?? .distantFuture
                    )
                    Text(DurationFormat.compact(dayPortion))
                        .font(.title3.monospacedDigit())
                    if segment.duration - dayPortion > 1 {
                        Text("Full session: \(DurationFormat.compact(segment.duration))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                if let url = segment.urlString {
                    group("URL") {
                        Text(url)
                            .font(.callout)
                            .textSelection(.enabled)
                            .foregroundStyle(.blue)
                    }
                }

                if !segment.windowTitle.isEmpty {
                    group("Window") {
                        Text(segment.windowTitle)
                            .font(.callout)
                            .textSelection(.enabled)
                    }
                }

                if !segment.topics.isEmpty {
                    group("Topics") {
                        Text(segment.topics.joined(separator: " · "))
                            .font(.callout)
                            .foregroundStyle(.purple)
                    }
                }

                if let summary = segment.contentSummary, !summary.isEmpty {
                    group("Captured summary") {
                        Text(summary)
                            .font(.callout)
                            .textSelection(.enabled)
                    }
                } else if segment.contentStatus == .ready || segment.contentStatus == .failed || segment.contentStatus == .pending {
                    group("Content") {
                        Text(segment.contentStatus.rawValue.capitalized)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }

                group("Tags") {
                    FlowTags(tags: segment.tags, tagDefinitions: appState.tagDefinitions) { tag in
                        appState.removeTag(tag, from: segment.id)
                    }
                    HStack {
                        TextField("Add tag…", text: $tagDraft)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { addTag(to: segment) }
                        Button("Add") { addTag(to: segment) }
                            .disabled(tagDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    if !suggestedTags.isEmpty {
                        FlowLayout(spacing: 6) {
                            ForEach(Array(suggestedTags.prefix(8))) { def in
                                Button {
                                    appState.addTag(def.name, to: segment.id)
                                    tagDraft = ""
                                } label: {
                                    Text("+ \(def.name)")
                                        .font(.caption2.weight(.medium))
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .background((Color(hex: def.colorHex) ?? .orange).opacity(0.14), in: Capsule())
                                        .foregroundStyle(Color(hex: def.colorHex) ?? .orange)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                group("Notes") {
                    TextEditor(text: Binding(
                        get: { appState.noteDrafts.text(for: segment.id, stored: segment.notes) },
                        set: { appState.noteDrafts.edit($0, for: segment.id, stored: segment.notes) }
                    ))
                    .font(.body)
                    .frame(minHeight: 100)
                    .padding(6)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                    Button("Save notes") {
                        commitNotes(for: segment.id)
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(20)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func group(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased())
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .tracking(0.5)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func timeRange(_ segment: ActivitySegment) -> String {
        let end = segment.endAt ?? .now
        return "\(TimeFormat.hms(segment.startAt)) – \(TimeFormat.hms(end))"
    }

    private func addTag(to segment: ActivitySegment) {
        let value = tagDraft
        appState.addTag(value, to: segment.id)
        tagDraft = ""
    }

    private func applyBulkTag() {
        let value = bulkTagDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        appState.bulkAddTag(value, to: selectedSegmentIDs)
        bulkTagDraft = ""
    }
}

/// Modal sheet for adding a manual offline block (meeting, reading, whiteboard, etc.).
struct ManualBlockSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    let day: Date
    @State private var title = ""
    @State private var startTime = Date.now.addingTimeInterval(-30 * 60)
    @State private var endTime = Date.now
    @State private var category: ActivityCategory = .productivity
    @State private var sessionKind: SessionKind = .deepWork
    @State private var tagsText = ""
    @State private var notes = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Add manual block", systemImage: "clock.badge.checkmark")
                .font(.title2.weight(.semibold))

            TextField("Activity title (e.g. Whiteboard design, Client call)", text: $title)
                .textFieldStyle(.roundedBorder)

            HStack {
                DatePicker("Start", selection: $startTime, displayedComponents: [.hourAndMinute])
                Spacer()
                DatePicker("End", selection: $endTime, displayedComponents: [.hourAndMinute])
            }

            HStack {
                Picker("Category", selection: $category) {
                    ForEach(ActivityCategory.allCases) { c in
                        Text(c.displayName).tag(c)
                    }
                }
                Picker("Type", selection: $sessionKind) {
                    ForEach([SessionKind.deepWork, .creation, .learning, .research, .meeting, .communication, .admin], id: \.self) { k in
                        Text(k.displayName).tag(k)
                    }
                }
            }

            TextField("Tags (comma-separated, optional)", text: $tagsText)
                .textFieldStyle(.roundedBorder)

            TextField("Notes (optional)", text: $notes)
                .textFieldStyle(.roundedBorder)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Add Block") {
                    let cal = Calendar.current
                    let startComps = cal.dateComponents([.hour, .minute], from: startTime)
                    let endComps = cal.dateComponents([.hour, .minute], from: endTime)
                    let baseStart = cal.date(bySettingHour: startComps.hour ?? 9, minute: startComps.minute ?? 0, second: 0, of: day) ?? day
                    var baseEnd = cal.date(bySettingHour: endComps.hour ?? 10, minute: endComps.minute ?? 0, second: 0, of: day) ?? baseStart.addingTimeInterval(1800)
                    if baseEnd <= baseStart {
                        baseEnd = baseStart.addingTimeInterval(15 * 60)
                    }
                    let tags = tagsText
                        .split(separator: ",")
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    appState.addManualBlock(
                        title: title,
                        startAt: baseStart,
                        endAt: baseEnd,
                        category: category,
                        sessionKind: sessionKind,
                        tags: tags,
                        notes: notes
                    )
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 450)
    }
}

/// A proportional, zoomable 24-hour view of the day: where the time actually went, at a glance.
struct DayStrip: View {
    let analytics: DayAnalytics
    @Binding var selection: UUID?
    @Binding var zoomScale: Double

    private let trackHeight: CGFloat = 34

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Day at a glance")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if !analytics.deepWorkBlocks.isEmpty {
                    Label(
                        "\(analytics.deepWorkBlocks.count) deep-work block\(analytics.deepWorkBlocks.count == 1 ? "" : "s")",
                        systemImage: "brain.head.profile"
                    )
                    .font(.caption)
                    .foregroundStyle(.blue)
                }
                HStack(spacing: 4) {
                    Image(systemName: "minus.magnifyingglass")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Slider(value: $zoomScale, in: 1...4, step: 0.5)
                        .frame(width: 72)
                    Image(systemName: "plus.magnifyingglass")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .help("Zoom timeline strip")
            }

            GeometryReader { outerGeo in
                let stripWidth = max(outerGeo.size.width, outerGeo.size.width * zoomScale)
                ScrollView(.horizontal, showsIndicators: zoomScale > 1.05) {
                    VStack(alignment: .leading, spacing: 4) {
                        ZStack(alignment: .topLeading) {
                            RoundedRectangle(cornerRadius: 6)
                                .fill(Color.primary.opacity(0.05))

                            ForEach(analytics.deepWorkBlocks) { block in
                                let frame = span(block.start, block.end, width: stripWidth)
                                RoundedRectangle(cornerRadius: 4)
                                    .fill(Color.blue.opacity(0.16))
                                    .frame(width: frame.width, height: trackHeight)
                                    .offset(x: frame.x)
                            }

                            ForEach(analytics.segments) { segment in
                                let frame = span(segment.startAt, segment.endAt ?? .now, width: stripWidth)
                                if frame.width > 0.5 {
                                    Rectangle()
                                        .fill(color(for: segment))
                                        .frame(width: frame.width, height: segment.isIdle ? 8 : trackHeight)
                                        .overlay(alignment: .leading) {
                                            if segment.id == selection {
                                                Rectangle()
                                                    .stroke(Color.primary, lineWidth: 1.5)
                                                    .frame(width: max(2, frame.width), height: trackHeight)
                                            }
                                        }
                                        .offset(x: frame.x, y: segment.isIdle ? trackHeight - 8 : 0)
                                        .onTapGesture { selection = segment.id }
                                        .help(tooltip(for: segment))
                                }
                            }

                            let tickStep = zoomScale >= 2.5 ? 1 : 3
                            ForEach(Array(stride(from: 0, through: 24, by: tickStep)), id: \.self) { hour in
                                Rectangle()
                                    .fill(Color.primary.opacity(0.12))
                                    .frame(width: 1, height: trackHeight)
                                    .offset(x: stripWidth * CGFloat(hour) / 24)
                            }
                        }
                        .frame(width: stripWidth, height: trackHeight)
                        .clipShape(RoundedRectangle(cornerRadius: 6))

                        let labelStep = zoomScale >= 2.5 ? 1 : 3
                        HStack(spacing: 0) {
                            ForEach(Array(stride(from: 0, to: 24, by: labelStep)), id: \.self) { hour in
                                Text(hourLabel(hour))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .frame(width: stripWidth)
                    }
                }
            }
            .frame(height: trackHeight + 20)
        }
    }

    private func span(_ start: Date, _ end: Date, width: CGFloat) -> (x: CGFloat, width: CGFloat) {
        let total = analytics.dayEnd.timeIntervalSince(analytics.dayStart)
        guard total > 0 else { return (0, 0) }
        let clippedStart = max(start, analytics.dayStart)
        let clippedEnd = min(end, analytics.dayEnd)
        guard clippedEnd > clippedStart else { return (0, 0) }
        let x = CGFloat(clippedStart.timeIntervalSince(analytics.dayStart) / total) * width
        let w = CGFloat(clippedEnd.timeIntervalSince(clippedStart) / total) * width
        return (x, max(w, 1.5))
    }

    private func color(for segment: ActivitySegment) -> Color {
        segment.isIdle ? Color.secondary.opacity(0.35) : segment.category.color.opacity(0.85)
    }

    private func tooltip(for segment: ActivitySegment) -> String {
        let label = segment.isIdle ? "Idle" : segment.displayTitle
        let dayDuration = AnalyticsService.clippedDuration(
            segment,
            dayStart: analytics.dayStart,
            dayEnd: analytics.dayEnd
        )
        return "\(TimeFormat.hm(segment.startAt)) · \(label) · \(DurationFormat.compact(dayDuration))"
    }

    private func hourLabel(_ hour: Int) -> String {
        WeeklyPatternAnalyzer.formatHour(hour)
    }
}

struct TimelineRow: View {
    let segment: ActivitySegment
    var dayStart: Date = .distantPast
    var dayEnd: Date = .distantFuture

    private var dayDuration: TimeInterval {
        AnalyticsService.clippedDuration(segment, dayStart: dayStart, dayEnd: dayEnd)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            RoundedRectangle(cornerRadius: 3)
                .fill(segment.isIdle ? Color.secondary.opacity(0.4) : segment.category.color)
                .frame(width: 4)
                .padding(.vertical, 2)

            AppIconView(
                bundleIdentifier: segment.bundleIdentifier,
                category: segment.category,
                size: 22
            )
            .padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(primaryLabel)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                    if segment.isManual {
                        Text("Manual")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.16), in: Capsule())
                            .foregroundStyle(.orange)
                    }
                    Spacer()
                    Text(DurationFormat.compact(dayDuration))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 8) {
                    Text(timeLabel)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    if !segment.isIdle {
                        SessionKindBadge(kind: segment.sessionKind)
                        CategoryBadge(category: segment.category)
                    }
                    if !segment.tags.isEmpty {
                        Text(segment.tags.prefix(3).joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                    }
                }
                if let domain = segment.domain {
                    Text(domain)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                } else if !segment.windowTitle.isEmpty && segment.windowTitle != segment.appName {
                    Text(segment.windowTitle)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private var primaryLabel: String {
        if segment.isIdle { return "Idle" }
        return segment.appName
    }

    private var timeLabel: String {
        let end = segment.endAt ?? .now
        return "\(TimeFormat.hm(segment.startAt))–\(TimeFormat.hm(end))"
    }
}

struct FlowTags: View {
    let tags: [String]
    var tagDefinitions: [TagDefinition] = []
    var onRemove: (String) -> Void

    var body: some View {
        if tags.isEmpty {
            Text("No tags")
                .foregroundStyle(.tertiary)
                .font(.callout)
        } else {
            FlowLayout(spacing: 6) {
                ForEach(tags, id: \.self) { tag in
                    let color = tagColor(for: tag)
                    HStack(spacing: 4) {
                        Text(tag)
                            .font(.caption.weight(.medium))
                        Button {
                            onRemove(tag)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption2.weight(.bold))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove tag \(tag)")
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(color.opacity(0.18), in: Capsule())
                    .foregroundStyle(color)
                }
            }
        }
    }

    private func tagColor(for name: String) -> Color {
        if let hex = tagDefinitions.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })?.colorHex,
           let color = Color(hex: hex) {
            return color
        }
        return .orange
    }
}

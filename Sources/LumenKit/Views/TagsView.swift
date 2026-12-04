import SwiftUI

struct TagsView: View {
    static let palette: [String] = [
        "#5B8DEF", // Blue
        "#FF8A3D", // Orange
        "#34C759", // Green
        "#AF52DE", // Purple
        "#FF3B30", // Red
        "#32ADE6", // Cyan
        "#FFCC00", // Yellow
        "#FF2D55", // Pink
    ]

    @Environment(AppState.self) private var appState
    @State private var newTag = ""
    @State private var newTagColorHex = "#5B8DEF"
    @State private var selectedTag: String?
    @State private var editingTag: TagDefinition?

    private var isSingleDay: Bool { appState.selectedRange == .day }

    private var activeSegments: [ActivitySegment] {
        if isSingleDay {
            return appState.analytics?.segments ?? []
        }
        return appState.periodAnalytics?.segments ?? []
    }

    var body: some View {
        @Bindable var appState = appState

        VStack(spacing: 0) {
            HStack {
                Text("Tags")
                    .font(.largeTitle.weight(.semibold))
                Spacer()
                AnalyticsRangePicker()
                if appState.selectedRange != .custom {
                    DayPickerBar(day: $appState.selectedDay) { appState.selectDay($0) }
                }
            }
            .padding(20)

            Divider()

            HSplitView {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        TextField("New tag", text: $newTag)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit(create)
                        Button("Add", action: create)
                            .disabled(newTag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 16)

                    // Color swatch picker for new tags
                    HStack(spacing: 8) {
                        ForEach(Self.palette, id: \.self) { hex in
                            Button {
                                newTagColorHex = hex
                            } label: {
                                Circle()
                                    .fill(Color(hex: hex) ?? .blue)
                                    .frame(width: 16, height: 16)
                                    .overlay {
                                        if newTagColorHex == hex {
                                            Circle()
                                                .strokeBorder(Color.primary, lineWidth: 2)
                                                .padding(-2)
                                        }
                                    }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Tag color \(hex)")
                        }
                    }
                    .padding(.horizontal, 16)

                    if appState.tagDefinitions.isEmpty {
                        Text("Create tags to label sessions from the Timeline.")
                            .foregroundStyle(.secondary)
                            .padding(16)
                        Spacer()
                    } else {
                        List(selection: $selectedTag) {
                            ForEach(appState.tagDefinitions) { tag in
                                HStack(spacing: 8) {
                                    Circle()
                                        .fill(Color(hex: tag.colorHex) ?? .orange)
                                        .frame(width: 10, height: 10)
                                    Text(tag.name)
                                    Spacer()
                                    let stats = usageStats(for: tag.name)
                                    if stats.duration > 0 {
                                        Text(DurationFormat.compact(stats.duration))
                                            .foregroundStyle(.secondary)
                                            .font(.caption.monospacedDigit())
                                    }
                                    Text("\(stats.count)")
                                        .foregroundStyle(.tertiary)
                                        .font(.caption.monospacedDigit())
                                        .frame(minWidth: 20, alignment: .trailing)
                                }
                                .tag(tag.name as String?)
                                .contextMenu {
                                    Button("Rename / Change Color…") {
                                        editingTag = tag
                                    }
                                    Button("Delete", role: .destructive) {
                                        appState.deleteTagDefinition(tag)
                                        if selectedTag == tag.name { selectedTag = nil }
                                    }
                                }
                            }
                        }
                        .listStyle(.inset)
                    }
                }
                .frame(minWidth: 270, idealWidth: 300)

                sessionsForSelectedTag
                    .frame(minWidth: 400)
            }
        }
        .sheet(item: $editingTag) { tag in
            TagEditorSheet(tag: tag) { newName, newColor in
                let wasSelected = selectedTag == tag.name
                appState.updateTagDefinition(id: tag.id, name: newName, colorHex: newColor)
                if wasSelected { selectedTag = newName }
            }
        }
    }

    @ViewBuilder
    private var sessionsForSelectedTag: some View {
        if let selectedTag {
            let matches = activeSegments.filter {
                $0.tags.contains(where: { $0.caseInsensitiveCompare(selectedTag) == .orderedSame })
            }
            let totalDuration = matches.reduce(0.0) { $0 + segmentDuration($1) }
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("Sessions tagged “\(selectedTag)”")
                        .font(.headline)
                    Spacer()
                    if totalDuration > 0 {
                        Text(DurationFormat.compact(totalDuration))
                            .font(.callout.monospacedDigit().weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(16)
                Divider()
                if matches.isEmpty {
                    EmptyStateView(
                        symbol: "tag",
                        title: "No sessions",
                        message: "Tag timeline sessions with “\(selectedTag)” to see them here."
                    )
                } else {
                    List(matches) { segment in
                        Button {
                            appState.drillDownToTimeline(day: segment.startAt, segmentID: segment.id)
                        } label: {
                            TimelineRow(
                                segment: segment,
                                dayStart: isSingleDay ? (appState.analytics?.dayStart ?? .distantPast) : (appState.periodAnalytics?.rangeStart ?? .distantPast),
                                dayEnd: isSingleDay ? (appState.analytics?.dayEnd ?? .distantFuture) : (appState.periodAnalytics?.rangeEnd ?? .distantFuture)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                    .listStyle(.inset)
                }
            }
        } else {
            EmptyStateView(
                symbol: "tag.fill",
                title: "Tags",
                message: "Organize deep work, meetings, clients, or learning with color-coded manual tags. Right-click a tag to rename or recolor it."
            )
        }
    }

    private func create() {
        appState.createTagDefinition(name: newTag, colorHex: newTagColorHex)
        newTag = ""
    }

    private func segmentDuration(_ segment: ActivitySegment) -> TimeInterval {
        let start = isSingleDay ? (appState.analytics?.dayStart ?? .distantPast) : (appState.periodAnalytics?.rangeStart ?? .distantPast)
        let end = isSingleDay ? (appState.analytics?.dayEnd ?? .distantFuture) : (appState.periodAnalytics?.rangeEnd ?? .distantFuture)
        return AnalyticsService.clippedDuration(segment, dayStart: start, dayEnd: end)
    }

    private func usageStats(for name: String) -> (count: Int, duration: TimeInterval) {
        let matched = activeSegments.filter {
            $0.tags.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame })
        }
        let dur = matched.reduce(0.0) { $0 + segmentDuration($1) }
        return (matched.count, dur)
    }
}

private struct TagEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    let tag: TagDefinition
    var onSave: (String, String) -> Void

    @State private var name = ""
    @State private var colorHex = "#5B8DEF"

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Edit tag")
                .font(.title2.weight(.semibold))
            TextField("Tag name", text: $name)
                .textFieldStyle(.roundedBorder)
            HStack(spacing: 10) {
                ForEach(TagsView.palette, id: \.self) { hex in
                    Button {
                        colorHex = hex
                    } label: {
                        Circle()
                            .fill(Color(hex: hex) ?? .blue)
                            .frame(width: 22, height: 22)
                            .overlay {
                                if colorHex == hex {
                                    Circle()
                                        .strokeBorder(Color.primary, lineWidth: 2)
                                        .padding(-3)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                }
            }
            Text("Renaming updates every session that uses this tag.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") {
                    let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !cleaned.isEmpty else { return }
                    onSave(cleaned, colorHex)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 360)
        .onAppear {
            name = tag.name
            colorHex = tag.colorHex
        }
    }
}

extension Color {
    init?(hex: String) {
        var cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("#") { cleaned.removeFirst() }
        guard cleaned.count == 6 || cleaned.count == 8 else { return nil }
        var value: UInt64 = 0
        guard Scanner(string: cleaned).scanHexInt64(&value) else { return nil }
        let r, g, b, a: Double
        if cleaned.count == 8 {
            a = Double((value & 0xFF00_0000) >> 24) / 255
            r = Double((value & 0x00FF_0000) >> 16) / 255
            g = Double((value & 0x0000_FF00) >> 8) / 255
            b = Double(value & 0x0000_00FF) / 255
        } else {
            a = 1
            r = Double((value & 0xFF0000) >> 16) / 255
            g = Double((value & 0x00FF00) >> 8) / 255
            b = Double(value & 0x0000FF) / 255
        }
        self.init(.sRGB, red: r, green: g, blue: b, opacity: a)
    }
}

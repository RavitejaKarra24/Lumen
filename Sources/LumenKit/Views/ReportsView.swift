import AppKit
import SwiftUI

struct ReportsView: View {
    @Environment(AppState.self) private var appState

    private enum ReportMode: String, CaseIterable, Identifiable {
        case daily = "Daily"
        case weekly = "7-Day Digest"
        case monthly = "30-Day Digest"

        var id: String { rawValue }
    }

    private enum PreviewSource: Equatable {
        case savedSnapshot
        case live
        case digest
        case placeholder
    }

    @State private var reportMode: ReportMode = .daily
    @State private var previewMarkdown: String = ""
    @State private var previewSource: PreviewSource = .placeholder
    @State private var renderFormatted = true

    var body: some View {
        @Bindable var appState = appState

        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Reports")
                    .font(.largeTitle.weight(.semibold))
                Spacer()
                Picker("Mode", selection: $reportMode) {
                    ForEach(ReportMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 260)

                DayPickerBar(day: $appState.selectedDay) { day in
                    appState.selectDay(day)
                }

                if reportMode == .daily {
                    Button("Generate") {
                        generateReport()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(hasNoRawSessions)
                }

                Menu("Export…") {
                    if reportMode == .daily {
                        Button("Saved report (.md)") {
                            if let snapshot = savedSnapshot {
                                appState.exportSavedReport(snapshot, format: .markdown)
                            }
                        }
                        .disabled(savedSnapshot == nil)

                        Button("Regenerate from sessions (.md)") {
                            appState.exportReportToDownloads(format: .markdown)
                        }
                        .disabled(hasNoRawSessions)

                        Button("Sessions as CSV (.csv)") {
                            appState.exportReportToDownloads(format: .csv)
                        }
                        .disabled(hasNoRawSessions)
                    } else {
                        Button("Export \(reportMode.rawValue) (.md)") {
                            appState.exportWeeklyDigestToDownloads(days: reportMode == .monthly ? 30 : 7)
                        }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
            .padding(20)

            Divider()

            HSplitView {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Saved Daily History")
                        .font(.headline)
                        .padding(16)
                    if appState.snapshots.isEmpty {
                        Text("Generated or auto-saved daily reports will appear here.")
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 16)
                        Spacer()
                    } else {
                        List(appState.snapshots) { snap in
                            Button {
                                reportMode = .daily
                                showSnapshot(snap)
                                appState.selectDay(snap.dayStart)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(dayLabel(snap.dayStart))
                                            .font(.body.weight(.medium))
                                            .foregroundStyle(.primary)
                                        Text("Focus \(Int(snap.focusScore.rounded())) · \(DurationFormat.compact(snap.activeSeconds)) active")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "doc.richtext")
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                        .listStyle(.inset)
                    }
                }
                .frame(minWidth: 250, idealWidth: 270)

                MarkdownPreview(text: previewMarkdown, renderFormatted: $renderFormatted)
                    .frame(minWidth: 480)
            }
        }
        .onAppear(perform: loadPreview)
        .onChange(of: appState.selectedDay) { _, _ in
            loadPreview()
        }
        .onChange(of: reportMode) { _, _ in
            loadPreview()
        }
        .onChange(of: appState.analyticsRevision) { _, _ in
            refreshIfLive()
        }
        .onChange(of: appState.isRefreshing) { _, _ in
            refreshIfLive()
        }
        .onChange(of: appState.snapshots) { _, _ in
            if reportMode == .daily, let snapshot = savedSnapshot {
                previewMarkdown = snapshot.markdown
                previewSource = .savedSnapshot
            }
        }
    }

    private var savedSnapshot: DailySnapshot? {
        let dayStart = Calendar.current.startOfDay(for: appState.selectedDay)
        return appState.snapshots.first { Calendar.current.isDate($0.dayStart, inSameDayAs: dayStart) }
    }

    private var hasNoRawSessions: Bool {
        guard let analytics = appState.analytics,
              Calendar.current.isDate(analytics.dayStart, inSameDayAs: appState.selectedDay)
        else { return true }
        return analytics.segments.isEmpty
    }

    private func generateReport() {
        let day = appState.selectedDay
        Task {
            if let snap = await appState.generateReport(for: day) {
                guard Calendar.current.isDate(day, inSameDayAs: appState.selectedDay) else { return }
                previewMarkdown = snap.markdown
                previewSource = .savedSnapshot
            }
        }
    }

    private func showSnapshot(_ snap: DailySnapshot) {
        previewMarkdown = snap.markdown
        previewSource = .savedSnapshot
    }

    private func loadPreview() {
        if reportMode != .daily {
            previewSource = .digest
            let targetRange: AnalyticsRange = reportMode == .monthly ? .month : .week
            let anchor = appState.selectedDay
            Task {
                if let period = try? await appState.store.periodAnalytics(range: targetRange, anchorDay: anchor) {
                    previewMarkdown = ReportGenerator.periodMarkdown(for: period)
                } else {
                    previewMarkdown = "_Could not generate digest._"
                }
            }
            return
        }

        if let snapshot = savedSnapshot {
            previewMarkdown = snapshot.markdown
            previewSource = .savedSnapshot
            return
        }
        previewSource = .live
        if let analytics = appState.analytics,
           Calendar.current.isDate(analytics.dayStart, inSameDayAs: appState.selectedDay) {
            let behaviourSnapshot = Calendar.current.isDateInToday(analytics.dayStart)
                ? appState.behaviour.snapshot
                : nil
            previewMarkdown = ReportGenerator.markdown(for: analytics, behaviour: behaviourSnapshot)
        } else if appState.isRefreshing {
            previewMarkdown = "_Loading this day’s activity…_"
            previewSource = .placeholder
        } else {
            previewMarkdown = "_No data for this day yet._"
            previewSource = .placeholder
        }
    }

    private func refreshIfLive() {
        guard previewSource != .savedSnapshot && previewSource != .digest else { return }
        loadPreview()
    }

    private func dayLabel(_ date: Date) -> String {
        TimeFormat.mediumDate(date)
    }
}

struct MarkdownPreview: View {
    let text: String
    @Binding var renderFormatted: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(renderFormatted ? "Preview" : "Markdown")
                    .font(.headline)
                Spacer()
                Picker("Format", selection: $renderFormatted) {
                    Text("Rendered").tag(true)
                    Text("Raw").tag(false)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 150)

                Button {
                    copy()
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .disabled(text.isEmpty)
            }
            .padding(16)
            Divider()
            ScrollView {
                if renderFormatted {
                    RenderedMarkdownView(markdown: text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(20)
                } else {
                    Text(text)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// Clean native SwiftUI renderer for Lumen's Markdown reports (headings, tables, lists, inline emphasis).
struct RenderedMarkdownView: View {
    let markdown: String

    private enum Block: Identifiable {
        case heading(level: Int, text: String, index: Int)
        case table(headers: [String], rows: [[String]], index: Int)
        case bullet(text: String, index: Int)
        case paragraph(text: String, index: Int)

        var id: Int {
            switch self {
            case let .heading(_, _, i),
                 let .table(_, _, i),
                 let .bullet(_, i),
                 let .paragraph(_, i):
                return i
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(parseBlocks()) { block in
                switch block {
                case let .heading(level, text, _):
                    Text(inlineAttributed(text))
                        .font(level == 1 ? .title.weight(.bold) : (level == 2 ? .title3.weight(.semibold) : .headline))
                        .padding(.top, level == 1 ? 0 : 8)
                case let .bullet(text, _):
                    HStack(alignment: .top, spacing: 8) {
                        Text("•")
                            .foregroundStyle(.secondary)
                        Text(inlineAttributed(text))
                            .textSelection(.enabled)
                    }
                case let .paragraph(text, _):
                    Text(inlineAttributed(text))
                        .textSelection(.enabled)
                case let .table(headers, rows, _):
                    tableView(headers: headers, rows: rows)
                }
            }
        }
    }

    private func tableView(headers: [String], rows: [[String]]) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                ForEach(Array(headers.enumerated()), id: \.offset) { idx, cell in
                    Text(cell)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: idx == 0 ? .leading : .trailing)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.05))

            ForEach(Array(rows.enumerated()), id: \.offset) { rIdx, row in
                Divider()
                HStack(spacing: 12) {
                    ForEach(Array(row.enumerated()), id: \.offset) { cIdx, cell in
                        Text(inlineAttributed(cell))
                            .font(.callout.monospacedDigit())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: cIdx == 0 ? .leading : .trailing)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(rIdx.isMultiple(of: 2) ? Color.clear : Color.primary.opacity(0.02))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        }
    }

    private func inlineAttributed(_ raw: String) -> AttributedString {
        (try? AttributedString(markdown: raw, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(raw)
    }

    private func parseBlocks() -> [Block] {
        let lines = markdown.components(separatedBy: .newlines)
        var blocks: [Block] = []
        var i = 0
        var blockIndex = 0

        while i < lines.count {
            let line = lines[i].trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                i += 1
                continue
            }
            if line.hasPrefix("### ") {
                blocks.append(.heading(level: 3, text: String(line.dropFirst(4)), index: blockIndex))
                blockIndex += 1
                i += 1
            } else if line.hasPrefix("## ") {
                blocks.append(.heading(level: 2, text: String(line.dropFirst(3)), index: blockIndex))
                blockIndex += 1
                i += 1
            } else if line.hasPrefix("# ") {
                blocks.append(.heading(level: 1, text: String(line.dropFirst(2)), index: blockIndex))
                blockIndex += 1
                i += 1
            } else if line.hasPrefix("|"), i + 1 < lines.count, lines[i + 1].contains("---") {
                let headers = splitTableRow(line)
                i += 2
                var rows: [[String]] = []
                while i < lines.count {
                    let rowLine = lines[i].trimmingCharacters(in: .whitespaces)
                    guard rowLine.hasPrefix("|") else { break }
                    rows.append(splitTableRow(rowLine))
                    i += 1
                }
                blocks.append(.table(headers: headers, rows: rows, index: blockIndex))
                blockIndex += 1
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
                blocks.append(.bullet(text: String(line.dropFirst(2)), index: blockIndex))
                blockIndex += 1
                i += 1
            } else {
                blocks.append(.paragraph(text: line, index: blockIndex))
                blockIndex += 1
                i += 1
            }
        }
        return blocks
    }

    private func splitTableRow(_ line: String) -> [String] {
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("|") { trimmed.removeFirst() }
        if trimmed.hasSuffix("|") { trimmed.removeLast() }
        return trimmed
            .components(separatedBy: "|")
            .map { $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\\|", with: "|") }
    }
}

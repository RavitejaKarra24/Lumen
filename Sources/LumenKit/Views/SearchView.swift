import SwiftUI

struct SearchView: View {
    enum Scope: String, CaseIterable, Identifiable {
        case all = "All"
        case sessions = "Sessions"
        case insights = "Insights"
        case captures = "Captures"

        var id: String { rawValue }
    }

    @Environment(AppState.self) private var appState
    @State private var query = ""
    @State private var scope: Scope = .all
    @State private var results = GlobalSearchResults(query: "", segments: [], insights: [], captures: [])
    @State private var isSearching = false
    @State private var searchTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Search")
                        .font(.largeTitle.weight(.semibold))
                    Text("Search across all recorded days, notes, tags, insights, and captured pages.")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Picker("Scope", selection: $scope) {
                    ForEach(Scope.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 280)
            }
            .padding(20)

            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search apps, window titles, websites, tags, notes, insights…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.body)
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
                if isSearching {
                    ProgressView().controlSize(.small)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 14)

            Divider()

            if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                EmptyStateView(
                    symbol: "magnifyingglass",
                    title: "Search your history",
                    message: "Type keywords (multiple words match all) to find sessions, notes, tags, or insights across every day."
                )
            } else if filteredIsEmpty {
                EmptyStateView(
                    symbol: "doc.text.magnifyingglass",
                    title: "No matches",
                    message: "Nothing matched “\(query)” in \(scope.rawValue.lowercased())."
                )
            } else {
                List {
                    if (scope == .all || scope == .sessions), !results.segments.isEmpty {
                        Section("Sessions (\(results.segments.count))") {
                            ForEach(results.segments) { segment in
                                Button {
                                    appState.drillDownToTimeline(
                                        day: segment.startAt,
                                        segmentID: segment.id
                                    )
                                } label: {
                                    HStack(alignment: .top, spacing: 12) {
                                        AppIconView(
                                            bundleIdentifier: segment.bundleIdentifier,
                                            category: segment.category,
                                            size: 24
                                        )
                                        VStack(alignment: .leading, spacing: 3) {
                                            HStack {
                                                Text(segment.appName)
                                                    .font(.body.weight(.semibold))
                                                Text(segment.startAt.formatted(date: .abbreviated, time: .shortened))
                                                    .font(.caption.monospacedDigit())
                                                    .foregroundStyle(.secondary)
                                                Spacer()
                                                Text(DurationFormat.compact(segment.duration))
                                                    .font(.callout.monospacedDigit())
                                                    .foregroundStyle(.secondary)
                                            }
                                            if let domain = segment.domain {
                                                Text(domain)
                                                    .font(.caption)
                                                    .foregroundStyle(.blue)
                                            } else if !segment.windowTitle.isEmpty {
                                                Text(segment.windowTitle)
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                            }
                                            if !segment.notes.isEmpty {
                                                Text(segment.notes)
                                                    .font(.caption)
                                                    .foregroundStyle(.orange)
                                                    .lineLimit(2)
                                            }
                                            if !segment.tags.isEmpty {
                                                Text(segment.tags.map { "#\($0)" }.joined(separator: " "))
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                    }
                                    .padding(.vertical, 4)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    if (scope == .all || scope == .insights), !results.insights.isEmpty {
                        Section("Insights (\(results.insights.count))") {
                            ForEach(results.insights) { insight in
                                Button {
                                    appState.selectDay(insight.dayStart)
                                    appState.selectedSidebar = .intelligence
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack {
                                            Text(insight.title)
                                                .font(.body.weight(.medium))
                                            Spacer()
                                            Text(insight.dayStart.formatted(date: .abbreviated, time: .omitted))
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        if !insight.body.isEmpty {
                                            Text(insight.body)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(2)
                                        }
                                    }
                                    .padding(.vertical, 4)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    if (scope == .all || scope == .captures), !results.captures.isEmpty {
                        Section("Captured Pages (\(results.captures.count))") {
                            ForEach(results.captures) { artifact in
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text(artifact.title.isEmpty ? (artifact.urlString ?? "Capture") : artifact.title)
                                            .font(.body.weight(.medium))
                                            .lineLimit(1)
                                        Spacer()
                                        Text(artifact.fetchedAt.formatted(date: .abbreviated, time: .shortened))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    if !artifact.text.isEmpty {
                                        Text(artifact.text)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(3)
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                        }
                    }
                }
                .listStyle(.inset)
            }
        }
        .navigationTitle("Search")
        .onChange(of: query) { _, newValue in
            runSearch(newValue)
        }
    }

    private var filteredIsEmpty: Bool {
        switch scope {
        case .all: results.isEmpty
        case .sessions: results.segments.isEmpty
        case .insights: results.insights.isEmpty
        case .captures: results.captures.isEmpty
        }
    }

    private func runSearch(_ text: String) {
        searchTask?.cancel()
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            results = GlobalSearchResults(query: "", segments: [], insights: [], captures: [])
            isSearching = false
            return
        }
        isSearching = true
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled else { return }
            let found = await appState.searchGlobal(query: cleaned)
            guard !Task.isCancelled else { return }
            results = found
            isSearching = false
        }
    }
}

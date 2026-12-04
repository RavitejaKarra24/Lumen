import SwiftUI

struct AppsView: View {
    @Environment(AppState.self) private var appState
    @State private var query = ""

    private var isSingleDay: Bool { appState.selectedRange == .day }

    var body: some View {
        @Bindable var appState = appState

        VStack(spacing: 0) {
            HStack {
                Text("Apps")
                    .font(.largeTitle.weight(.semibold))
                Spacer()
                AnalyticsRangePicker()
                if appState.selectedRange != .custom {
                    DayPickerBar(day: $appState.selectedDay) { appState.selectDay($0) }
                }
            }
            .padding(20)

            Divider()

            if let sourceApps = currentApps, let totalActive = currentActiveDuration {
                let filtered = sourceApps.filter {
                    query.isEmpty || $0.appName.localizedCaseInsensitiveContains(query)
                        || $0.bundleIdentifier.localizedCaseInsensitiveContains(query)
                }

                if filtered.isEmpty {
                    EmptyStateView(
                        symbol: "square.grid.2x2",
                        title: "No apps",
                        message: query.isEmpty
                            ? "App usage for this period will show up here."
                            : "No apps match “\(query)”."
                    )
                } else {
                    List {
                        ForEach(Array(filtered.enumerated()), id: \.element.id) { index, app in
                            Button {
                                appState.drillDownToTimeline(
                                    appName: app.appName,
                                    bundleIdentifier: app.bundleIdentifier
                                )
                            } label: {
                                HStack(spacing: 12) {
                                    Text("\(index + 1)")
                                        .font(.headline.monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                        .frame(width: 28, alignment: .trailing)

                                    AppIconView(
                                        bundleIdentifier: app.bundleIdentifier,
                                        category: app.category,
                                        size: 26
                                    )

                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(app.appName)
                                            .font(.body.weight(.semibold))
                                        Text(app.bundleIdentifier)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }

                                    Spacer()

                                    CategoryBadge(category: app.category)

                                    Text(DurationFormat.compact(app.duration))
                                        .font(.body.monospacedDigit().weight(.medium))
                                        .frame(width: 90, alignment: .trailing)

                                    Text(shareLabel(app.duration, total: totalActive))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .frame(width: 48, alignment: .trailing)
                                }
                                .padding(.vertical, 6)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button("Show in Timeline") {
                                    appState.drillDownToTimeline(
                                        appName: app.appName,
                                        bundleIdentifier: app.bundleIdentifier
                                    )
                                }
                                Divider()
                                Menu("Override Category") {
                                    ForEach(ActivityCategory.allCases) { category in
                                        Button(category.displayName) {
                                            let rule = ClassificationRule(
                                                name: app.appName,
                                                target: .app,
                                                pattern: app.bundleIdentifier,
                                                category: category
                                            )
                                            appState.saveClassificationRule(rule)
                                        }
                                    }
                                }
                                Divider()
                                Button("Exclude App (Do Not Record)") {
                                    let rule = PrivacyExclusionRule(
                                        target: .app,
                                        pattern: app.bundleIdentifier,
                                        mode: .ignoreCompletely
                                    )
                                    appState.saveExclusionRule(rule)
                                }
                                Button("Hide Window Titles (App Only)") {
                                    let rule = PrivacyExclusionRule(
                                        target: .app,
                                        pattern: app.bundleIdentifier,
                                        mode: .appOnly
                                    )
                                    appState.saveExclusionRule(rule)
                                }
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
        // Attached to the container, not the list: when a query matched nothing the
        // search field disappeared along with the list, stranding the user.
        .searchable(text: $query, prompt: "Filter apps")
    }

    private var currentApps: [AppUsage]? {
        if isSingleDay { return appState.analytics?.appUsages }
        return appState.periodAnalytics?.appUsages
    }

    private var currentActiveDuration: TimeInterval? {
        if isSingleDay { return appState.analytics?.activeDuration }
        return appState.periodAnalytics?.activeDuration
    }

    private func shareLabel(_ part: TimeInterval, total: TimeInterval) -> String {
        guard total > 0 else { return "—" }
        return String(format: "%.0f%%", (part / total) * 100)
    }
}

import AppKit
import SwiftUI

enum SettingsTab: String, CaseIterable, Identifiable {
    case general
    case tracking
    case rules
    case behaviour
    case intelligence
    case backups

    var id: Self { self }

    var title: String {
        switch self {
        case .general: "General"
        case .tracking: "Tracking & Privacy"
        case .rules: "Rules"
        case .behaviour: "Behaviour"
        case .intelligence: "Intelligence"
        case .backups: "Backups & Data"
        }
    }

    var symbolName: String {
        switch self {
        case .general: "gearshape"
        case .tracking: "hand.raised"
        case .rules: "slider.horizontal.3"
        case .behaviour: "flame"
        case .intelligence: "sparkles"
        case .backups: "externaldrive.badge.icloud"
        }
    }
}

struct SettingsView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.scenePhase) private var scenePhase
    @State private var selectedTab: SettingsTab = .general

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Settings")
                    .font(.largeTitle.weight(.semibold))
                Spacer()
                Picker("Settings Section", selection: $selectedTab) {
                    ForEach(SettingsTab.allCases) { tab in
                        Label(tab.title, systemImage: tab.symbolName).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()

            Group {
                switch selectedTab {
                case .general:
                    GeneralSettingsPane()
                case .tracking:
                    TrackingPrivacySettingsPane()
                case .rules:
                    RulesSettingsPane()
                case .behaviour:
                    BehaviourSettingsPane()
                case .intelligence:
                    IntelligenceSettingsPane()
                case .backups:
                    BackupsDataSettingsPane()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle("Settings")
        .onAppear {
            appState.loginItem.refresh()
            appState.calendar.refreshStatus()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                appState.loginItem.refresh()
                appState.calendar.refreshStatus()
            }
        }
    }
}

// MARK: - General

private struct GeneralSettingsPane: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        @Bindable var appState = appState
        Form {
            Section("Startup & Menu Bar") {
                Toggle("Launch at login", isOn: Binding(
                    get: { appState.loginItem.isEnabled },
                    set: { newValue in
                        appState.loginItem.setEnabled(newValue)
                        if let error = appState.loginItem.lastError {
                            appState.setStatus(error)
                        }
                    }
                ))
                .disabled(!appState.loginItem.canManage)

                Text(appState.loginItem.statusDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if appState.loginItem.needsApproval {
                    Button("Open Login Items Settings") {
                        appState.loginItem.openApprovalSettings()
                    }
                }

                Toggle("Show current app in the menu bar", isOn: $appState.showMenuBarTitle)
                Text("Off by default — the title changes on every app switch. A running focus session always shows its countdown.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Auto-save yesterday’s daily report", isOn: $appState.autoSaveReportsEnabled)
                Text("Automatically saves a Markdown snapshot of each finished day so reports survive retention pruning.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("System-Wide Shortcuts") {
                Toggle("Enable global keyboard shortcuts", isOn: $appState.globalHotkeysEnabled)
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(GlobalHotkeyManager.Action.allCases, id: \.rawValue) { action in
                        HStack {
                            Text(action.label)
                            Spacer()
                            Text(action.shortcutDisplay)
                                .font(.caption.monospaced())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 4))
                        }
                        .font(.callout)
                    }
                }
                .foregroundStyle(appState.globalHotkeysEnabled ? .primary : .secondary)
            }

            Section("About & Updates") {
                LabeledContent("Version") {
                    Text(versionString)
                        .foregroundStyle(.secondary)
                }

                HStack {
                    Button("Check for Updates…") {
                        Task { await appState.updater.checkForUpdates() }
                    }
                    .disabled(appState.updater.state == .checking)

                    Spacer()

                    updateStatusView
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 8, for: .scrollContent)
    }

    @ViewBuilder
    private var updateStatusView: some View {
        switch appState.updater.state {
        case .idle:
            Text("Checks GitHub Releases on demand only.")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .checking:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Checking…").font(.caption).foregroundStyle(.secondary)
            }
        case let .upToDate(current):
            Label("Up to date (\(current))", systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
        case let .updateAvailable(latest, url, _):
            HStack(spacing: 8) {
                Text("Lumen \(latest) available")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                Button("Open Release") {
                    NSWorkspace.shared.open(url)
                }
                .controlSize(.small)
            }
        case let .failed(message):
            Text(message)
                .font(.caption)
                .foregroundStyle(.orange)
                .lineLimit(2)
        }
    }

    private var versionString: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.8.0"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "8"
        return "\(v) (\(b))"
    }
}

// MARK: - Tracking & Privacy

private struct TrackingPrivacySettingsPane: View {
    @Environment(AppState.self) private var appState
    @State private var newTarget: ExclusionTarget = .app
    @State private var newPattern = ""
    @State private var newMode: ExclusionMode = .ignoreCompletely

    var body: some View {
        @Bindable var appState = appState
        Form {
            Section("Tracking") {
                HStack {
                    Circle()
                        .fill(appState.recorder.isRunning ? Color.green : Color.secondary)
                        .frame(width: 8, height: 8)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(appState.recorder.isRunning ? "Recording" : "Paused")
                        if let until = appState.pausedUntil, appState.isTrackingPaused {
                            Text("Resumes at \(until.formatted(date: .omitted, time: .shortened))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if appState.recorder.isRunning {
                        Menu("Pause…") {
                            Button("Pause 15 minutes") { appState.pauseTracking(for: 15 * 60) }
                            Button("Pause 30 minutes") { appState.pauseTracking(for: 30 * 60) }
                            Button("Pause 1 hour") { appState.pauseTracking(for: 60 * 60) }
                            Button("Pause until tomorrow") { appState.pauseUntilTomorrow() }
                            Divider()
                            Button("Pause indefinitely") { appState.stopRecording() }
                        }
                    } else {
                        Button("Resume") {
                            appState.startRecordingIfPossible()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }

                LabeledContent("Idle threshold") {
                    HStack {
                        Slider(value: $appState.idleThresholdMinutes, in: 1...15, step: 1)
                        Text("\(Int(appState.idleThresholdMinutes))m")
                            .monospacedDigit()
                            .frame(width: 36, alignment: .trailing)
                    }
                    .frame(maxWidth: 260)
                }

                Text("After this many minutes without keyboard or mouse input, time is counted as idle.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Permissions") {
                HStack {
                    Label(
                        appState.permissions.hasAccessibility ? "Accessibility granted" : "Accessibility missing",
                        systemImage: appState.permissions.hasAccessibility
                            ? "checkmark.shield.fill"
                            : "exclamationmark.shield.fill"
                    )
                    .foregroundStyle(appState.permissions.hasAccessibility ? .green : .orange)
                    Spacer()
                    if appState.permissions.hasAccessibility {
                        Button("Refresh") { appState.permissions.refresh() }
                    } else {
                        Button("Grant…") { appState.permissions.requestAccessibility() }
                            .buttonStyle(.borderedProminent)
                    }
                }

                Text("Needed to read window titles and browser URLs. Live activity stays on this Mac.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Calendar Awareness (Opt-In)") {
                Toggle("Label scheduled meetings from macOS Calendar", isOn: Binding(
                    get: { appState.calendar.isEnabled },
                    set: { appState.calendar.isEnabled = $0 }
                ))

                HStack {
                    Text("Calendar access")
                    Spacer()
                    Text(appState.calendar.statusLabel)
                        .foregroundStyle(appState.calendar.isAuthorized ? .green : .secondary)
                    if appState.calendar.isEnabled && !appState.calendar.isAuthorized {
                        Button("Grant Access") {
                            Task { await appState.calendar.requestAccessIfNeeded() }
                        }
                    }
                }
                if let err = appState.calendar.lastError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Text("Read-only. When you are inside a scheduled non-all-day Calendar event, Lumen marks the session as a meeting and pauses distraction alerts.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Privacy Exclusions") {
                Text("Exclude sensitive apps or websites completely, or record app time only without saving window titles or URLs.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack(spacing: 8) {
                    Picker("Target", selection: $newTarget) {
                        ForEach(ExclusionTarget.allCases) { target in
                            Text(target.displayName).tag(target)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 130)

                    TextField(newTarget.placeholder, text: $newPattern)
                        .textFieldStyle(.roundedBorder)

                    Picker("Mode", selection: $newMode) {
                        ForEach(ExclusionMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 190)

                    Button("Add") {
                        let cleaned = newPattern.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !cleaned.isEmpty else { return }
                        appState.saveExclusionRule(
                            PrivacyExclusionRule(target: newTarget, pattern: cleaned, mode: newMode)
                        )
                        newPattern = ""
                    }
                    .disabled(newPattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if appState.exclusionRules.isEmpty {
                    Text("No privacy exclusions configured yet.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                } else {
                    ForEach(appState.exclusionRules) { rule in
                        HStack {
                            Image(systemName: rule.target == .app ? "app.badge" : "globe")
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(rule.pattern).font(.body.weight(.medium))
                                Text("\(rule.target.displayName) · \(rule.mode.displayName)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(role: .destructive) {
                                appState.deleteExclusionRule(rule)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 8, for: .scrollContent)
    }
}

// MARK: - Custom Classification Rules

private struct RulesSettingsPane: View {
    @Environment(AppState.self) private var appState
    @State private var target: RuleMatchTarget = .domain
    @State private var pattern = ""
    @State private var category: ActivityCategory = .learning
    @State private var sessionKindSelection: String = "auto"

    var body: some View {
        Form {
            Section("Add Classification Rule") {
                Text("Rules override Lumen’s built-in heuristics. First matching enabled rule wins.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack(spacing: 8) {
                    Picker("Match", selection: $target) {
                        ForEach(RuleMatchTarget.allCases) { t in
                            Text(t.displayName).tag(t)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 135)

                    TextField(target.placeholder, text: $pattern)
                        .textFieldStyle(.roundedBorder)
                }

                HStack(spacing: 8) {
                    Picker("Category", selection: $category) {
                        ForEach(ActivityCategory.allCases) { cat in
                            Text(cat.displayName).tag(cat)
                        }
                    }

                    Picker("Session type", selection: $sessionKindSelection) {
                        Text("Automatic").tag("auto")
                        ForEach([SessionKind.deepWork, .creation, .learning, .research, .communication, .meeting, .admin, .distraction], id: \.rawValue) { kind in
                            Text(kind.displayName).tag(kind.rawValue)
                        }
                    }

                    Button("Add Rule") {
                        let cleaned = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !cleaned.isEmpty else { return }
                        let kind = SessionKind(rawValue: sessionKindSelection)
                        let rule = ClassificationRule(
                            name: cleaned,
                            target: target,
                            pattern: cleaned,
                            category: category,
                            sessionKind: kind
                        )
                        appState.saveClassificationRule(rule)
                        pattern = ""
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }

            Section("Active Rules (\(appState.classificationRules.count))") {
                if appState.classificationRules.isEmpty {
                    Text("No custom rules yet. You can also right-click any app or website in Apps / Websites to add a rule.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(appState.classificationRules) { rule in
                        HStack(spacing: 10) {
                            Toggle("", isOn: Binding(
                                get: { rule.isEnabled },
                                set: { enabled in
                                    var updated = rule
                                    updated.isEnabled = enabled
                                    appState.saveClassificationRule(updated)
                                }
                            ))
                            .labelsHidden()

                            VStack(alignment: .leading, spacing: 2) {
                                Text(rule.pattern)
                                    .font(.body.weight(.medium))
                                Text("\(rule.target.displayName) → \(rule.category.displayName)\(rule.sessionKind.map { " · \($0.displayName)" } ?? "")")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            CategoryBadge(category: rule.category)
                            Button(role: .destructive) {
                                appState.deleteClassificationRule(rule)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }

                Button("Reclassify Selected Day with Current Rules") {
                    appState.reclassifySelectedDay()
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 8, for: .scrollContent)
    }
}

// MARK: - Behaviour

private struct BehaviourSettingsPane: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        Form {
            Section("Distraction Guards & Focus") {
                Toggle("Distraction warnings", isOn: Binding(
                    get: { appState.behaviour.warningsEnabled },
                    set: { appState.behaviour.warningsEnabled = $0 }
                ))
                Toggle("System notifications", isOn: Binding(
                    get: { appState.behaviour.notificationsEnabled },
                    set: { appState.behaviour.notificationsEnabled = $0 }
                ))
                LabeledContent("Warn after distraction") {
                    HStack {
                        Slider(
                            value: Binding(
                                get: { appState.behaviour.distractionWarningMinutes },
                                set: { appState.behaviour.distractionWarningMinutes = $0 }
                            ),
                            in: 3...45,
                            step: 1
                        )
                        Text("\(Int(appState.behaviour.distractionWarningMinutes))m")
                            .monospacedDigit()
                            .frame(width: 36, alignment: .trailing)
                    }
                    .frame(maxWidth: 260)
                }
                LabeledContent("Default focus length") {
                    Picker("Default focus length", selection: Binding(
                        get: { appState.behaviour.defaultFocusMinutes },
                        set: { appState.behaviour.defaultFocusMinutes = $0 }
                    )) {
                        Text("15 minutes").tag(15.0)
                        Text("25 minutes").tag(25.0)
                        Text("45 minutes").tag(45.0)
                        Text("60 minutes").tag(60.0)
                        Text("90 minutes").tag(90.0)
                    }
                    .labelsHidden()
                    .frame(maxWidth: 180)
                }
                LabeledContent("Snooze length") {
                    HStack {
                        Slider(
                            value: Binding(
                                get: { appState.behaviour.snoozeMinutes },
                                set: { appState.behaviour.snoozeMinutes = $0 }
                            ),
                            in: 5...60,
                            step: 5
                        )
                        Text("\(Int(appState.behaviour.snoozeMinutes))m")
                            .monospacedDigit()
                            .frame(width: 36, alignment: .trailing)
                    }
                    .frame(maxWidth: 260)
                }
                Text("Warnings fire for long distraction sessions, broken goals, and late-day deep-work lag.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 8, for: .scrollContent)
    }
}

// MARK: - Intelligence & Local LLM

private struct IntelligenceSettingsPane: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        @Bindable var llm = appState.localLLM
        Form {
            Section("Page Content & Transcripts") {
                Toggle("Auto-capture page content & transcripts", isOn: Binding(
                    get: { appState.intelligence.autoCaptureEnabled },
                    set: { appState.intelligence.autoCaptureEnabled = $0 }
                ))

                LabeledContent("Min session for capture") {
                    HStack {
                        Slider(
                            value: Binding(
                                get: { appState.intelligence.minimumCaptureDuration },
                                set: { appState.intelligence.minimumCaptureDuration = $0 }
                            ),
                            in: 15...300,
                            step: 15
                        )
                        Text("\(Int(appState.intelligence.minimumCaptureDuration))s")
                            .monospacedDigit()
                            .frame(width: 40, alignment: .trailing)
                    }
                    .frame(maxWidth: 260)
                }

                Text("Off by default. When enabled, Lumen fetches public web pages and YouTube captions for longer browser sessions; local/intranet hosts and URLs with sensitive tokens are skipped.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Button("Run intelligence now") {
                    Task { await appState.runIntelligence() }
                }

                MutedTopicsRow()
            }

            Section("Local LLM Enhancement (Ollama · Localhost Only)") {
                Toggle("Enhance summaries, actions & ideas with local Ollama", isOn: $llm.isEnabled)

                TextField("Ollama endpoint (localhost only)", text: $llm.endpointURLString)
                    .textFieldStyle(.roundedBorder)
                    .disabled(!llm.isEnabled)

                if !llm.availableModels.isEmpty {
                    Picker("Model", selection: $llm.modelName) {
                        ForEach(llm.availableModels, id: \.self) { model in
                            Text(model).tag(model)
                        }
                    }
                    .disabled(!llm.isEnabled)
                } else {
                    TextField("Model name (e.g. llama3.2, qwen2.5)", text: $llm.modelName)
                        .textFieldStyle(.roundedBorder)
                        .disabled(!llm.isEnabled)
                }

                HStack {
                    Button("Test Connection") {
                        Task { await llm.testConnection() }
                    }
                    .disabled(!llm.isEnabled || llm.isTesting)

                    if llm.isTesting {
                        ProgressView().controlSize(.small)
                    } else if !llm.connectionStatus.isEmpty {
                        Text(llm.connectionStatus)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Text("Strictly restricted to 127.0.0.1 / localhost so activity never leaves this Mac. Falls back to built-in heuristics whenever Ollama isn’t running.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 8, for: .scrollContent)
    }
}

// MARK: - Backups & Data

private struct BackupsDataSettingsPane: View {
    @Environment(AppState.self) private var appState
    @State private var pendingRetentionDays: Int?
    @State private var pendingRetentionImpact: ActivityStore.RetentionImpact?
    @State private var showRetentionConfirmation = false

    var body: some View {
        Form {
            BackupSettingsSection()

            Section("Data & Retention") {
                Text("Activity is stored locally as JSON in your Application Support/Lumen folder.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                LabeledContent("Keep raw activity for") {
                    Picker("Keep raw activity for", selection: Binding(
                        get: { appState.retentionDays },
                        set: { newValue in handleRetentionChange(newValue) }
                    )) {
                        Text("Forever").tag(0)
                        Text("30 days").tag(30)
                        Text("90 days").tag(90)
                        Text("1 year").tag(365)
                    }
                    .labelsHidden()
                    .frame(maxWidth: 180)
                }
                Text("Older sessions are deleted to keep the app fast. Generated reports are always kept.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack {
                    Button("Reveal Data Folder") {
                        appState.revealDataFolder()
                    }
                    Button("Refresh Analytics") {
                        appState.refreshAnalytics()
                    }
                    Button("Export CSV to Downloads") {
                        appState.exportReportToDownloads(format: .csv)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 8, for: .scrollContent)
        .confirmationDialog(
            "Delete activity older than \(pendingRetentionDays ?? 0) days?",
            isPresented: $showRetentionConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete Older Activity", role: .destructive) {
                if let days = pendingRetentionDays {
                    appState.retentionDays = days
                }
                pendingRetentionDays = nil
                pendingRetentionImpact = nil
            }
            Button("Cancel", role: .cancel) {
                pendingRetentionDays = nil
                pendingRetentionImpact = nil
            }
        } message: {
            Text(retentionConfirmationMessage)
        }
    }

    private func handleRetentionChange(_ newDays: Int) {
        let current = appState.retentionDays
        guard newDays != current else { return }
        let isShortening = newDays > 0 && (current == 0 || newDays < current)
        guard isShortening else {
            appState.retentionDays = newDays
            return
        }
        Task {
            let impact = await appState.previewRetentionImpact(olderThan: newDays)
            if let impact, impact.totalAffected == 0 {
                appState.retentionDays = newDays
            } else {
                pendingRetentionDays = newDays
                pendingRetentionImpact = impact
                showRetentionConfirmation = true
            }
        }
    }

    private var retentionConfirmationMessage: String {
        guard let days = pendingRetentionDays else { return "" }
        if let impact = pendingRetentionImpact {
            return "This will permanently delete \(impact.segmentsCount) session(s), \(impact.contentCount) captured page(s), and \(impact.insightsCount) unpinned insight(s) older than \(days) days. Saved daily reports are kept."
        }
        return "Sessions, captured content, and unpinned insights older than \(days) days will be permanently deleted. Saved daily reports are kept."
    }
}

/// Undo/reset controls for the insight mute and dismissal state.
private struct MutedTopicsRow: View {
    @Environment(AppState.self) private var appState
    @State private var mutedCount = 0
    @State private var hasDismissed = false

    var body: some View {
        HStack {
            if mutedCount > 0 {
                Button("Reset \(mutedCount) muted topic\(mutedCount == 1 ? "" : "s")") {
                    Task {
                        await appState.resetMutedTopics()
                        await refresh()
                    }
                }
            }
            if hasDismissed {
                Button("Restore dismissed insights") {
                    Task {
                        await appState.resetDismissedInsights()
                        await refresh()
                    }
                }
            }
        }
        .task { await refresh() }
        .onChange(of: appState.insights) { _, _ in
            Task { await refresh() }
        }
    }

    private func refresh() async {
        do {
            let dismissed = try await appState.store.dismissedInsightCount()
            mutedCount = await appState.store.mutedTopics.count
            hasDismissed = dismissed > 0
        } catch {
            appState.setStatus(error.localizedDescription)
        }
    }
}

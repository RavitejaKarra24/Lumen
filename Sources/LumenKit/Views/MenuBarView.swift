import AppKit
import SwiftUI

struct MenuBarView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.openWindow) private var openWindow
    @State private var focusTitle = ""
    @State private var quickNote = ""
    @State private var noteSavedFeedback = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            statusHeader

            if let warning = appState.behaviour.activeWarning, warning.isActive {
                warningCard(warning)
            }

            if appState.backups.lastError != nil {
                Button {
                    openDashboard(tab: .settings)
                } label: {
                    Label("Backup needs attention", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
            }

            if !appState.permissions.hasAccessibility {
                Button {
                    appState.permissions.requestAccessibility()
                } label: {
                    Label("Grant Accessibility permission…", systemImage: "hand.raised.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
            }

            todayStatsRow

            Divider()

            focusSection

            Divider()

            quickNoteSection

            Divider()

            controlsFooter
        }
        .padding(14)
        .frame(width: 320)
    }

    // MARK: - Header

    private var statusHeader: some View {
        HStack(spacing: 10) {
            if let snap = appState.recorder.currentSnapshot, appState.recorder.isRunning, !appState.recorder.isCurrentlyIdle {
                AppIconView(bundleIdentifier: snap.bundleIdentifier, size: 28)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(snap.appName)
                            .font(.headline)
                            .lineLimit(1)
                        if appState.calendar.activeMeetingTitle != nil {
                            Text("Meeting")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.mint.opacity(0.2), in: Capsule())
                                .foregroundStyle(.mint)
                        }
                    }
                    if let meeting = appState.calendar.activeMeetingTitle {
                        Text(meeting)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else if !snap.isPrivate, let url = snap.urlString, let host = CategoryClassifier.domain(from: url) {
                        Text(host)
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
            } else {
                Image(systemName: appState.menuBarSymbol)
                    .font(.title2)
                    .foregroundStyle(appState.recorder.isCurrentlyIdle ? .yellow : .secondary)
                    .frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(appState.recorder.isCurrentlyIdle ? "Idle" : (appState.isTrackingPaused ? "Paused" : "Lumen"))
                        .font(.headline)
                    if let until = appState.pausedUntil, appState.isTrackingPaused {
                        Text("Resumes at \(until.formatted(date: .omitted, time: .shortened))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if appState.isTrackingPaused {
                        Text("Tracking is paused")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Spacer()
            Circle()
                .fill(statusDotColor)
                .frame(width: 8, height: 8)
        }
    }

    private var statusDotColor: Color {
        if !appState.permissions.hasAccessibility { return .orange }
        if !appState.recorder.isRunning { return .secondary }
        if appState.recorder.isCurrentlyIdle { return .yellow }
        return .green
    }

    // MARK: - Warning Banner

    private func warningCard(_ warning: BehaviourWarning) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: warning.severity == .critical ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(warning.severity == .critical ? .red : .orange)
                Text(warning.title)
                    .font(.caption.weight(.semibold))
            }
            Text(warning.message)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            HStack(spacing: 6) {
                Button("Snooze") {
                    Task { await appState.behaviour.snoozeWarning(warning) }
                }
                .controlSize(.small)
                Button("Dismiss") {
                    Task { await appState.behaviour.dismissWarning(warning) }
                }
                .controlSize(.small)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background((warning.severity == .critical ? Color.red : Color.orange).opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Today Stats

    private var todayStatsRow: some View {
        let active = appState.analytics?.activeDuration ?? 0
        let deep = appState.analytics?.deepWorkDuration ?? 0
        let score = appState.analytics?.focusScore ?? 0

        return HStack(spacing: 12) {
            ZStack {
                Circle()
                    .stroke(Color.primary.opacity(0.08), lineWidth: 5)
                Circle()
                    .trim(from: 0, to: min(1, max(0, score / 100)))
                    .stroke(score >= 70 ? Color.green : (score >= 45 ? Color.orange : Color.red), style: StrokeStyle(lineWidth: 5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Text("\(Int(score.rounded()))")
                    .font(.system(size: 13, weight: .bold, design: .rounded).monospacedDigit())
            }
            .frame(width: 44, height: 44)

            VStack(alignment: .leading, spacing: 2) {
                Text("ACTIVE")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(DurationFormat.compact(active))
                    .font(.callout.monospacedDigit().weight(.semibold))
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .leading, spacing: 2) {
                Text("DEEP WORK")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(DurationFormat.compact(deep))
                    .font(.callout.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.blue)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(10)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Focus Section

    private var focusSection: some View {
        let engine = appState.behaviour
        return VStack(alignment: .leading, spacing: 8) {
            if let session = engine.activeFocusSession {
                HStack {
                    Label(session.title, systemImage: "timer")
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                    Spacer()
                    Text(DurationFormat.clock(engine.focusRemainingSeconds))
                        .font(.callout.monospacedDigit().weight(.bold))
                        .foregroundStyle(.blue)
                }
                ProgressView(value: engine.focusProgress)
                    .tint(.blue)
                Button("End Focus Session") {
                    Task { await engine.endFocusSession() }
                }
                .controlSize(.small)
                .frame(maxWidth: .infinity, alignment: .trailing)
            } else {
                Text("Quick Focus")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                TextField(
                    engine.snapshot?.recommendations.first?.title ?? "Focus goal (optional)…",
                    text: $focusTitle
                )
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                HStack(spacing: 6) {
                    ForEach([25.0, 45.0, 60.0], id: \.self) { mins in
                        Button("\(Int(mins))m") {
                            let typed = focusTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                            let chosen = typed.isEmpty ? engine.snapshot?.recommendations.first?.title : typed
                            Task {
                                await engine.startFocusSession(title: chosen, durationMinutes: mins)
                                focusTitle = ""
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .frame(maxWidth: .infinity)
                    }
                }
            }
        }
    }

    // MARK: - Quick Note

    private var quickNoteSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Quick note to current session")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if noteSavedFeedback {
                    Text("Saved")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.green)
                }
            }
            HStack(spacing: 6) {
                TextField("TODO: follow up on…", text: $quickNote)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .onSubmit(submitQuickNote)
                Button("Save", action: submitQuickNote)
                    .controlSize(.small)
                    .disabled(quickNote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    // MARK: - Footer Controls

    private var controlsFooter: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    openDashboard(tab: nil)
                } label: {
                    Label("Dashboard", systemImage: "macwindow")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if appState.recorder.isRunning {
                    Menu {
                        Button("Pause 15 minutes") { appState.pauseTracking(for: 15 * 60) }
                        Button("Pause 30 minutes") { appState.pauseTracking(for: 30 * 60) }
                        Button("Pause 1 hour") { appState.pauseTracking(for: 60 * 60) }
                        Button("Pause until tomorrow") { appState.pauseUntilTomorrow() }
                        Divider()
                        Button("Pause until resumed") { appState.stopRecording() }
                    } label: {
                        Label("Pause", systemImage: "pause.circle")
                            .frame(maxWidth: .infinity)
                    }
                    .controlSize(.small)
                } else {
                    Button {
                        appState.startRecordingIfPossible()
                    } label: {
                        Label("Resume", systemImage: "play.circle.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }

            HStack(spacing: 12) {
                Button("Report") {
                    appState.selectDay(.now)
                    openDashboard(tab: .reports)
                    Task { _ = await appState.generateReport(for: .now) }
                }
                .buttonStyle(.borderless)
                .font(.caption)

                Button("Search") {
                    openDashboard(tab: .search)
                }
                .buttonStyle(.borderless)
                .font(.caption)

                Button("Settings") {
                    openDashboard(tab: .settings)
                }
                .buttonStyle(.borderless)
                .font(.caption)

                Spacer()

                Button("Quit") {
                    Task {
                        await appState.recorder.stopAndClose()
                        NSApp.terminate(nil)
                    }
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .padding(.top, 2)
        }
    }

    private func openDashboard(tab: SidebarItem?) {
        if let tab { appState.selectedSidebar = tab }
        openWindow(id: "dashboard")
        NSApp.activate(ignoringOtherApps: true)
    }

    private func submitQuickNote() {
        let text = quickNote
        quickNote = ""
        Task {
            if await appState.addQuickNoteToCurrentSession(text) {
                noteSavedFeedback = true
                try? await Task.sleep(for: .seconds(2))
                noteSavedFeedback = false
            }
        }
    }
}

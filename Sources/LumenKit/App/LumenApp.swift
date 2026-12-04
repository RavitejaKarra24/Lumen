import AppKit
import SwiftUI

/// Coordinates app-level lifecycle independently of whether the dashboard window
/// is open (important for login-item launches and menu-bar operation).
@MainActor
final class LumenAppDelegate: NSObject, NSApplicationDelegate {
    static let sharedAppState = AppState()

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.sharedAppState.bootstrap()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Lumen lives in the menu bar; closing the dashboard should not stop tracking.
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Stop all timers, observers, and background loops synchronously before
        // closing the final segment and flushing pending writes.
        Self.sharedAppState.shutdownServices()

        let store = Self.sharedAppState.store
        let done = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            do {
                try await store.closeOpenSegment(at: .now, minimumDuration: 1.5)
            } catch {
                NSLog("Lumen could not close the final session: %@", error.localizedDescription)
            }
            do {
                try await store.flush()
            } catch {
                NSLog("Lumen could not save pending data before exit: %@", error.localizedDescription)
            }
            done.signal()
        }
        if done.wait(timeout: .now() + 4) == .timedOut {
            NSLog("Lumen timed out saving pending data before exit")
        }
    }
}

/// Entry hook for the thin executable target: all app code lives in this
/// library so the LumenTests harness can import and exercise it directly.
public enum LumenEntry {
    @MainActor
    public static func run() {
        do {
            try BackupRestore.applyIfPending()
        } catch {
            // Initialize and activate NSApplication so the recovery dialog is
            // visible and interactive instead of stranding the user.
            let app = NSApplication.shared
            app.setActivationPolicy(.regular)
            app.activate(ignoringOtherApps: true)

            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = "Lumen could not apply the pending restore"
            alert.informativeText = "\(error.localizedDescription)\n\nYou can discard the pending restore and launch with your existing data, or quit to inspect Application Support manually."
            alert.addButton(withTitle: "Discard Pending Restore & Open")
            alert.addButton(withTitle: "Quit")

            if alert.runModal() == .alertFirstButtonReturn {
                do {
                    try BackupRestore.cancelPending()
                } catch {
                    let cleanupAlert = NSAlert()
                    cleanupAlert.alertStyle = .critical
                    cleanupAlert.messageText = "Could not remove the pending restore"
                    cleanupAlert.informativeText = "\(error.localizedDescription) Inspect \(BackupRestore.pendingDirectory(for: ActivityStore.defaultDirectory).path) before reopening Lumen."
                    cleanupAlert.runModal()
                    return
                }
            } else {
                return
            }
        }
        LumenApp.main()
    }
}

struct LumenApp: App {
    @NSApplicationDelegateAdaptor(LumenAppDelegate.self) private var appDelegate
    @State private var appState = LumenAppDelegate.sharedAppState

    var body: some Scene {
        Window("Lumen", id: "dashboard") {
            RootView()
                .environment(appState)
                .frame(minWidth: 980, minHeight: 640)
                .onAppear {
                    appState.isDashboardVisible = true
                    appState.bootstrap()
                }
                .onDisappear {
                    appState.isDashboardVisible = false
                }
        }
        .defaultSize(width: 1180, height: 760)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Generate Daily Report") {
                    Task { _ = await appState.generateReport() }
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])

                Button("Export Markdown to Downloads") {
                    appState.exportReportToDownloads(format: .markdown)
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])

                Button("Export Sessions CSV to Downloads") {
                    appState.exportReportToDownloads(format: .csv)
                }

                Button("Export 7-Day Digest to Downloads") {
                    appState.exportWeeklyDigestToDownloads(days: 7)
                }

                Divider()

                Button("Search History") {
                    appState.selectedSidebar = .search
                }
                .keyboardShortcut("k", modifiers: [.command])

                Button("Quick Note to Current Session") {
                    appState.showQuickNoteSheet = true
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])
            }
            CommandMenu("Tracking") {
                Button(appState.recorder.isRunning ? "Pause Tracking" : "Resume Tracking") {
                    if appState.recorder.isRunning {
                        appState.stopRecording()
                    } else {
                        appState.startRecordingIfPossible()
                    }
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])

                Menu("Pause For…") {
                    Button("15 Minutes") { appState.pauseTracking(for: 15 * 60) }
                    Button("30 Minutes") { appState.pauseTracking(for: 30 * 60) }
                    Button("1 Hour") { appState.pauseTracking(for: 60 * 60) }
                    Button("Until Tomorrow") { appState.pauseUntilTomorrow() }
                }
                .disabled(!appState.recorder.isRunning)

                Button("Run Intelligence") {
                    Task { await appState.runIntelligence() }
                }
                .keyboardShortcut("i", modifiers: [.command, .shift])

                Button("Start Focus Session") {
                    Task {
                        await appState.behaviour.startFocusSession(
                            title: appState.behaviour.snapshot?.recommendations.first?.title
                        )
                    }
                }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(appState.behaviour.activeFocusSession != nil)

                Button("End Focus Session") {
                    Task { await appState.behaviour.endFocusSession() }
                }
                .disabled(appState.behaviour.activeFocusSession == nil)

                Button("Refresh Behaviour") {
                    Task { await appState.refreshBehaviour(triggerWarnings: true) }
                }
                .keyboardShortcut("b", modifiers: [.command, .shift])
            }
        }

        MenuBarExtra {
            MenuBarView()
                .environment(appState)
        } label: {
            Label(appState.menuBarTitle, systemImage: appState.menuBarSymbol)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView()
                .environment(appState)
                .frame(minWidth: 720, minHeight: 560)
        }
    }
}

struct RootView: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        @Bindable var appState = appState

        ZStack {
            NavigationSplitView {
                SidebarView(selection: $appState.selectedSidebar)
                    .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 260)
            } detail: {
                detail
            }

            if appState.showOnboarding {
                OnboardingView()
                    .transition(.opacity)
                    .zIndex(10)
            }

            if let warning = appState.behaviour.activeWarning,
               warning.isActive,
               !appState.showOnboarding,
               appState.selectedSidebar != .behaviour {
                VStack {
                    DistractionToast(warning: warning)
                        .padding(.top, 12)
                        .transition(.move(edge: .top).combined(with: .opacity))
                    Spacer()
                }
                .zIndex(20)
                .animation(.spring(response: 0.35, dampingFraction: 0.85), value: warning.id)
            }
        }
        .sheet(isPresented: $appState.showQuickNoteSheet) {
            QuickNoteSheet()
                .environment(appState)
        }
    }

    @ViewBuilder
    private var detail: some View {
        switch appState.selectedSidebar {
        case .today:
            TodayView()
        case .timeline:
            ActivityTimelineView()
        case .search:
            SearchView()
        case .apps:
            AppsView()
        case .websites:
            WebsitesView()
        case .intelligence:
            IntelligenceView()
        case .behaviour:
            BehaviourView()
        case .tags:
            TagsView()
        case .reports:
            ReportsView()
        case .settings:
            SettingsView()
        }
    }
}

struct SidebarView: View {
    @Binding var selection: SidebarItem
    @Environment(AppState.self) private var appState

    var body: some View {
        List(selection: $selection) {
            Section("Track") {
                ForEach(SidebarItem.allCases.filter { $0 != .settings }) { item in
                    Label(item.title, systemImage: item.symbolName)
                        .tag(item)
                }
            }
            Section {
                Label(SidebarItem.settings.title, systemImage: SidebarItem.settings.symbolName)
                    .tag(SidebarItem.settings)
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 8, height: 8)
                    Text(statusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let snap = appState.recorder.currentSnapshot, appState.recorder.isRunning {
                    Text(snap.appName)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                if appState.backups.lastError != nil {
                    Button("Backup needs attention") {
                        appState.selectedSidebar = .settings
                    }
                    .font(.caption)
                    .foregroundStyle(.orange)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
        .navigationTitle("Lumen")
    }

    private var statusColor: Color {
        if let warning = appState.behaviour.activeWarning, warning.isActive {
            return warning.severity == .critical ? .red : .orange
        }
        if !appState.permissions.hasAccessibility { return .orange }
        if !appState.recorder.isRunning { return .secondary }
        if appState.recorder.isCurrentlyIdle { return .yellow }
        return .green
    }

    private var statusText: String {
        if let warning = appState.behaviour.activeWarning, warning.isActive {
            return warning.severity == .critical ? "Distracted" : "Warning"
        }
        if !appState.permissions.hasAccessibility { return "Needs Accessibility" }
        if !appState.recorder.isRunning { return "Paused" }
        if appState.recorder.isCurrentlyIdle { return "Idle" }
        return "Recording"
    }
}

struct DistractionToast: View {
    @Environment(AppState.self) private var appState
    let warning: BehaviourWarning

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: warning.severity == .critical ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(warning.severity == .critical ? .red : .orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(warning.title)
                    .font(.headline)
                Text(warning.message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
            Button("Start Focus") {
                Task {
                    await appState.behaviour.startFocusSession(
                        title: appState.behaviour.snapshot?.recommendations.first?.title
                    )
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(appState.behaviour.activeFocusSession != nil)
            Button("Snooze") {
                Task { await appState.behaviour.snoozeWarning(warning) }
            }
            .buttonStyle(.bordered)
            Button("Dismiss") {
                Task { await appState.behaviour.dismissWarning(warning) }
            }
            .buttonStyle(.bordered)
            Button {
                appState.selectedSidebar = .behaviour
            } label: {
                Image(systemName: "arrow.right.circle")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Open Behaviour")
        }
        .padding(14)
        .frame(maxWidth: 720)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(color: .black.opacity(0.18), radius: 18, y: 8)
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder((warning.severity == .critical ? Color.red : Color.orange).opacity(0.35), lineWidth: 1)
        }
        .padding(.horizontal, 24)
    }
}

struct QuickNoteSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Quick note", systemImage: "note.text.badge.plus")
                .font(.title3.weight(.semibold))
            Text("Attached to your active (or most recent) session. Prefix with “TODO:” or “Idea:” to extract into Intelligence.")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextEditor(text: $text)
                .font(.body)
                .frame(minHeight: 90)
                .padding(6)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save Note") {
                    let note = text
                    Task {
                        _ = await appState.addQuickNoteToCurrentSession(note)
                        dismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 420)
    }
}

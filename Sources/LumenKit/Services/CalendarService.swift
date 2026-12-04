import EventKit
import Foundation
import Observation

/// Opt-in, read-only macOS Calendar integration for automatic meeting labeling.
/// Never requests EventKit access unless the user explicitly enables it.
@MainActor
@Observable
final class CalendarService {
    var isEnabled: Bool {
        didSet {
            defaults.set(isEnabled, forKey: "calendar.enabled")
            if isEnabled {
                Task { await requestAccessIfNeeded() }
            } else {
                activeMeetingTitle = nil
            }
        }
    }

    private(set) var authorizationStatus: EKAuthorizationStatus = .notDetermined
    private(set) var activeMeetingTitle: String?
    private(set) var lastError: String?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let eventStore = EKEventStore()
    @ObservationIgnored private var lastLookupAt: Date?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        isEnabled = defaults.bool(forKey: "calendar.enabled")
        authorizationStatus = EKEventStore.authorizationStatus(for: .event)
    }

    var isAuthorized: Bool {
        authorizationStatus == .fullAccess
    }

    var statusLabel: String {
        if !isEnabled { return "Off" }
        if isAuthorized { return "Connected" }
        switch authorizationStatus {
        case .denied, .restricted: return "Denied in System Settings"
        case .notDetermined: return "Permission required"
        default: return "Unavailable"
        }
    }

    func refreshStatus() {
        authorizationStatus = EKEventStore.authorizationStatus(for: .event)
    }

    func requestAccessIfNeeded() async {
        refreshStatus()
        guard !isAuthorized else {
            refreshActiveMeeting(force: true)
            return
        }
        do {
            let granted = try await eventStore.requestFullAccessToEvents()
            refreshStatus()
            if granted {
                lastError = nil
                refreshActiveMeeting(force: true)
            } else {
                lastError = "Calendar access was not granted. Enable Lumen under Privacy & Security → Calendars."
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Returns the title of an active, non-all-day calendar event at `date`,
    /// caching lookups for 30 seconds to keep the recorder loop fast.
    func currentMeetingTitle(at date: Date = .now) -> String? {
        guard isEnabled, isAuthorized else { return nil }
        if let lastLookupAt, abs(date.timeIntervalSince(lastLookupAt)) < 30 {
            return activeMeetingTitle
        }
        refreshActiveMeeting(at: date, force: false)
        return activeMeetingTitle
    }

    func refreshActiveMeeting(at date: Date = .now, force: Bool = false) {
        guard isEnabled, isAuthorized else {
            activeMeetingTitle = nil
            return
        }
        if !force, let lastLookupAt, abs(date.timeIntervalSince(lastLookupAt)) < 30 {
            return
        }
        lastLookupAt = date
        let start = date.addingTimeInterval(-60)
        let end = date.addingTimeInterval(60)
        let predicate = eventStore.predicateForEvents(withStart: start, end: end, calendars: nil)
        let events = eventStore.events(matching: predicate)
        // Prefer non-all-day, non-cancelled events that aren't marked "free".
        let active = events.first { event in
            !event.isAllDay
                && event.status != .canceled
                && event.availability != .free
                && event.startDate <= date
                && event.endDate >= date
        }
        let title = active?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        activeMeetingTitle = title.flatMap { $0.isEmpty ? nil : $0 }
    }
}

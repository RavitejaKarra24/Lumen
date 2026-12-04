import Foundation

enum RuleMatchTarget: String, Codable, CaseIterable, Identifiable, Sendable {
    case app
    case domain
    case windowTitle

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .app: "App"
        case .domain: "Website domain"
        case .windowTitle: "Window title"
        }
    }

    var placeholder: String {
        switch self {
        case .app: "e.g. Figma or com.figma.Desktop"
        case .domain: "e.g. docs.rs or youtube.com"
        case .windowTitle: "e.g. Pull Request or SwiftUI"
        }
    }
}

/// User-defined override for category and/or session kind classification.
struct ClassificationRule: Identifiable, Codable, Hashable, Sendable {
    var id: UUID
    var name: String
    var target: RuleMatchTarget
    var pattern: String
    var category: ActivityCategory
    var sessionKind: SessionKind?
    var isEnabled: Bool
    var createdAt: Date

    init(
        id: UUID = UUID(),
        name: String = "",
        target: RuleMatchTarget,
        pattern: String,
        category: ActivityCategory,
        sessionKind: SessionKind? = nil,
        isEnabled: Bool = true,
        createdAt: Date = .now
    ) {
        self.id = id
        self.name = name
        self.target = target
        self.pattern = pattern
        self.category = category
        self.sessionKind = sessionKind
        self.isEnabled = isEnabled
        self.createdAt = createdAt
    }

    var displayLabel: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? pattern : trimmed
    }

    func matches(
        bundleIdentifier: String,
        appName: String,
        domain: String?,
        windowTitle: String
    ) -> Bool {
        guard isEnabled else { return false }
        let needle = pattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return false }

        switch target {
        case .app:
            return bundleIdentifier.lowercased().contains(needle)
                || appName.lowercased().contains(needle)
        case .domain:
            guard let domain else { return false }
            let host = domain.lowercased().replacingOccurrences(of: "www.", with: "")
            let cleanNeedle = needle.replacingOccurrences(of: "www.", with: "")
            return host == cleanNeedle || host.hasSuffix(".\(cleanNeedle)") || host.contains(cleanNeedle)
        case .windowTitle:
            return windowTitle.lowercased().contains(needle)
        }
    }
}

enum ExclusionMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case ignoreCompletely
    case appOnly

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .ignoreCompletely: "Do not record"
        case .appOnly: "App time only (hide title & URL)"
        }
    }
}

enum ExclusionTarget: String, Codable, CaseIterable, Identifiable, Sendable {
    case app
    case domain

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .app: "App"
        case .domain: "Website domain"
        }
    }

    var placeholder: String {
        switch self {
        case .app: "e.g. 1Password or com.1password.1password"
        case .domain: "e.g. chase.com or mail.proton.me"
        }
    }
}

/// User-defined privacy rule excluding sensitive apps or domains from full capture.
struct PrivacyExclusionRule: Identifiable, Codable, Hashable, Sendable {
    var id: UUID
    var target: ExclusionTarget
    var pattern: String
    var mode: ExclusionMode
    var isEnabled: Bool
    var createdAt: Date

    init(
        id: UUID = UUID(),
        target: ExclusionTarget,
        pattern: String,
        mode: ExclusionMode = .ignoreCompletely,
        isEnabled: Bool = true,
        createdAt: Date = .now
    ) {
        self.id = id
        self.target = target
        self.pattern = pattern
        self.mode = mode
        self.isEnabled = isEnabled
        self.createdAt = createdAt
    }

    func matches(bundleIdentifier: String, appName: String, domain: String?) -> Bool {
        guard isEnabled else { return false }
        let needle = pattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return false }

        switch target {
        case .app:
            return bundleIdentifier.lowercased().contains(needle)
                || appName.lowercased().contains(needle)
        case .domain:
            guard let domain else { return false }
            let host = domain.lowercased().replacingOccurrences(of: "www.", with: "")
            let cleanNeedle = needle.replacingOccurrences(of: "www.", with: "")
            return host == cleanNeedle || host.hasSuffix(".\(cleanNeedle)")
        }
    }
}

// MARK: - Global Search

struct GlobalSearchResults: Sendable {
    var query: String
    var segments: [ActivitySegment]
    var insights: [InsightRecord]
    var captures: [ContentArtifact]

    var isEmpty: Bool {
        segments.isEmpty && insights.isEmpty && captures.isEmpty
    }

    var totalCount: Int {
        segments.count + insights.count + captures.count
    }
}

// MARK: - Timeline Filter (for interactive drill-downs)

struct TimelineFilter: Equatable, Sendable {
    var appName: String? = nil
    var bundleIdentifier: String? = nil
    var domain: String? = nil
    var category: ActivityCategory? = nil
    var searchText: String = ""

    var isActive: Bool {
        appName != nil || bundleIdentifier != nil || domain != nil || category != nil
            || !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func matches(_ segment: ActivitySegment) -> Bool {
        if let bundleIdentifier, segment.bundleIdentifier != bundleIdentifier {
            return false
        }
        if let appName, bundleIdentifier == nil,
           segment.appName.localizedCaseInsensitiveCompare(appName) != .orderedSame {
            return false
        }
        if let domain {
            guard let segDomain = segment.domain else { return false }
            let a = segDomain.lowercased().replacingOccurrences(of: "www.", with: "")
            let b = domain.lowercased().replacingOccurrences(of: "www.", with: "")
            guard a == b || a.hasSuffix(".\(b)") else { return false }
        }
        if let category, segment.category != category {
            return false
        }
        let needle = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !needle.isEmpty {
            let haystack = [
                segment.appName,
                segment.windowTitle,
                segment.domain ?? "",
                segment.notes,
                segment.contentSummary ?? "",
                segment.tags.joined(separator: " "),
                segment.topics.joined(separator: " "),
            ].joined(separator: " ")
            if !haystack.localizedCaseInsensitiveContains(needle) {
                return false
            }
        }
        return true
    }
}

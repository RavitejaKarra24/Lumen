import AppKit
import SwiftUI

/// Caches real macOS application icons resolved from bundle identifiers via NSWorkspace.
@MainActor
final class AppIconCache {
    static let shared = AppIconCache()
    private var cache: [String: NSImage] = [:]
    private var missing: Set<String> = []

    func icon(for bundleIdentifier: String) -> NSImage? {
        guard !bundleIdentifier.isEmpty,
              bundleIdentifier != "lumen.idle",
              bundleIdentifier != "lumen.manual"
        else { return nil }
        if let cached = cache[bundleIdentifier] { return cached }
        if missing.contains(bundleIdentifier) { return nil }

        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) {
            let icon = NSWorkspace.shared.icon(forFile: appURL.path)
            cache[bundleIdentifier] = icon
            return icon
        }
        missing.insert(bundleIdentifier)
        return nil
    }
}

/// Renders the real macOS app icon when available, falling back cleanly to a tinted SF Symbol.
struct AppIconView: View {
    let bundleIdentifier: String
    var category: ActivityCategory = .other
    var size: CGFloat = 20

    var body: some View {
        if let image = AppIconCache.shared.icon(for: bundleIdentifier) {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
                    .fill(fallbackColor.opacity(0.16))
                Image(systemName: fallbackSymbol)
                    .font(.system(size: size * 0.52, weight: .semibold))
                    .foregroundStyle(fallbackColor)
            }
            .frame(width: size, height: size)
        }
    }

    private var fallbackSymbol: String {
        switch bundleIdentifier {
        case "lumen.idle": "moon.zzz.fill"
        case "lumen.manual": "clock.badge.checkmark"
        default: category.symbolName
        }
    }

    private var fallbackColor: Color {
        switch bundleIdentifier {
        case "lumen.idle": .secondary
        case "lumen.manual": .orange
        default: category.color
        }
    }
}

/// Compact segmented range selector shared across Today, Apps, and Websites.
struct AnalyticsRangePicker: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        @Bindable var appState = appState
        HStack(spacing: 8) {
            Picker("Range", selection: Binding(
                get: { appState.selectedRange },
                set: { appState.selectRange($0) }
            )) {
                ForEach(AnalyticsRange.allCases) { range in
                    Text(range.displayName).tag(range)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 240)

            if appState.selectedRange == .custom {
                DatePicker(
                    "From",
                    selection: Binding(
                        get: { appState.customRangeStart },
                        set: { newDate in
                            appState.customRangeStart = Calendar.current.startOfDay(for: newDate)
                            appState.refreshAnalytics()
                        }
                    ),
                    in: ...Date.now,
                    displayedComponents: .date
                )
                .labelsHidden()
                .datePickerStyle(.compact)

                Text("–")
                    .foregroundStyle(.secondary)

                DatePicker(
                    "To",
                    selection: Binding(
                        get: { appState.customRangeEnd },
                        set: { newDate in
                            appState.customRangeEnd = Calendar.current.startOfDay(for: newDate)
                            appState.refreshAnalytics()
                        }
                    ),
                    in: ...Date.now,
                    displayedComponents: .date
                )
                .labelsHidden()
                .datePickerStyle(.compact)
            }
        }
    }
}

/// Compact delta pill comparing today's metric against the 7-day baseline.
struct DeltaBadge: View {
    let text: String
    let isPositive: Bool

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold).monospacedDigit())
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background((isPositive ? Color.green : Color.orange).opacity(0.14), in: Capsule())
            .foregroundStyle(isPositive ? .green : .orange)
    }
}

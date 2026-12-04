import Foundation
import Observation

/// On-demand update check against GitHub Releases (never phones home automatically).
@MainActor
@Observable
final class UpdateChecker {
    enum State: Equatable {
        case idle
        case checking
        case upToDate(current: String)
        case updateAvailable(latest: String, releaseURL: URL, notes: String?)
        case failed(String)
    }

    private(set) var state: State = .idle
    private static let releasesAPI = URL(string: "https://api.github.com/repos/RavitejaKarra24/Lumen/releases/latest")!
    private static let fallbackReleasesURL = URL(string: "https://github.com/RavitejaKarra24/Lumen/releases")!

    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.8.0"
    }

    func checkForUpdates() async {
        guard state != .checking else { return }
        state = .checking
        let current = currentVersion

        do {
            var request = URLRequest(url: Self.releasesAPI)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("Lumen/\(current)", forHTTPHeaderField: "User-Agent")
            request.timeoutInterval = 10

            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                state = .failed("Unexpected network response.")
                return
            }
            if http.statusCode == 404 {
                // No GitHub Releases published yet.
                state = .upToDate(current: current)
                return
            }
            guard (200...299).contains(http.statusCode) else {
                state = .failed("GitHub returned HTTP \(http.statusCode).")
                return
            }
            struct Release: Decodable {
                let tagName: String
                let htmlUrl: String?
                let body: String?
                enum CodingKeys: String, CodingKey {
                    case tagName = "tag_name"
                    case htmlUrl = "html_url"
                    case body
                }
            }
            let release = try JSONDecoder().decode(Release.self, from: data)
            let latest = release.tagName.trimmingCharacters(in: CharacterSet(charactersIn: "vV "))
            if Self.isNewer(latest, than: current) {
                let url = release.htmlUrl.flatMap(URL.init(string:)) ?? Self.fallbackReleasesURL
                state = .updateAvailable(latest: latest, releaseURL: url, notes: release.body)
            } else {
                state = .upToDate(current: current)
            }
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    nonisolated static func isNewer(_ candidate: String, than current: String) -> Bool {
        let a = candidate.split(separator: ".").compactMap { Int($0) }
        let b = current.split(separator: ".").compactMap { Int($0) }
        let count = max(a.count, b.count)
        for idx in 0..<count {
            let lhs = idx < a.count ? a[idx] : 0
            let rhs = idx < b.count ? b[idx] : 0
            if lhs != rhs { return lhs > rhs }
        }
        return false
    }
}

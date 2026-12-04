import Darwin
import Foundation

/// Fetches page text and YouTube transcripts for browser sessions.
actor ContentCaptureService {
    static let shared = ContentCaptureService()

    enum CaptureError: Error, LocalizedError {
        case httpStatus(Int)
        case unsupportedContentType(String)
        case tooLarge(Int)
        case disallowedDestination(String)

        var errorDescription: String? {
            switch self {
            case let .httpStatus(code): "HTTP \(code)"
            case let .unsupportedContentType(type): "Unsupported content type: \(type)"
            case let .tooLarge(limit): "Response exceeded \(limit / 1_000_000) MB download limit"
            case let .disallowedDestination(reason): "Skipped URL: \(reason)"
            }
        }
    }

    private let session: URLSession
    private let maxTextCharacters = 20_000
    /// Download ceiling enforced during chunked transfer, not after.
    private let maxResponseBytes = 2_000_000
    /// Content types we can meaningfully turn into text. Missing headers are
    /// allowed (some endpoints, e.g. YouTube timedtext, omit them).
    private static let supportedContentTypes: Set<String> = [
        "text/html", "application/xhtml+xml", "text/plain",
        "application/xml", "text/xml", "application/json", "application/ld+json",
    ]

    /// Query parameter names that frequently hold credentials or one-time action tokens.
    private static let sensitiveQueryNames: Set<String> = [
        "token", "access_token", "id_token", "refresh_token", "auth", "auth_token",
        "key", "api_key", "apikey", "secret", "password", "passwd", "pwd",
        "code", "sig", "signature", "session", "session_id", "sessionid", "jwt",
        "reset", "reset_token", "invite", "magic", "verify", "unsubscribe",
        "x-amz-signature", "x-amz-credential", "x-amz-security-token",
    ]

    private static let titleRegex = try! NSRegularExpression(
        pattern: #"<title[^>]*>(.*?)</title>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators]
    )
    private static let htmlStripRegexes: [NSRegularExpression] = [
        #"<script[^>]*>[\s\S]*?</script>"#,
        #"<style[^>]*>[\s\S]*?</style>"#,
        #"<noscript[^>]*>[\s\S]*?</noscript>"#,
        #"<svg[^>]*>[\s\S]*?</svg>"#,
        #"<!--[\s\S]*?-->"#,
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }
    private static let blockBreakRegex = try! NSRegularExpression(
        pattern: #"</(p|div|br|li|h1|h2|h3|h4|tr|section|article)[^>]*>"#,
        options: [.caseInsensitive]
    )
    private static let tagStripRegex = try! NSRegularExpression(pattern: #"<[^>]+>"#, options: [])
    private static let timedTextLangRegex = try! NSRegularExpression(pattern: #"lang_code=\"([^\"]+)\""#, options: [])
    private static let timedTextBodyRegex = try! NSRegularExpression(pattern: #"<text[^>]*>([\s\S]*?)</text>"#, options: [])
    private static let whitespaceRegex = try! NSRegularExpression(pattern: #"\s+"#, options: [])
    private static let decimalEntityRegex = try! NSRegularExpression(pattern: #"&#(\d+);"#, options: [])
    private static let hexEntityRegex = try! NSRegularExpression(pattern: #"&#[xX]([0-9a-fA-F]+);"#, options: [])

    private struct CachedText {
        var title: String?
        var text: String
        var fetchedAt: Date

        init(title: String?, text: String, fetchedAt: Date = .now) {
            self.title = title
            self.text = text
            self.fetchedAt = fetchedAt
        }
    }

    /// Successful downloads keyed by normalized URL, so revisiting a page within
    /// the expiry window does not re-download identical bytes.
    private var cache: [String: CachedText] = [:]
    private let cacheExpiry: TimeInterval = 6 * 60 * 60
    private let cacheLimit = 64

    init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 18
            config.timeoutIntervalForResource = 30
            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.7.0"
            config.httpAdditionalHeaders = [
                "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_0) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15 Lumen/\(version)",
                "Accept-Language": "en-US,en;q=0.9",
            ]
            self.session = URLSession(configuration: config)
        }
    }

    func capture(for segment: ActivitySegment) async -> ContentArtifact {
        guard !Task.isCancelled else {
            return failure(segment: segment, url: segment.urlString ?? "", kind: .page, message: "Capture cancelled")
        }
        guard let urlString = segment.urlString?.trimmingCharacters(in: .whitespacesAndNewlines),
              !urlString.isEmpty,
              let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else {
            // Fall back to window title metadata only.
            let title = segment.windowTitle
            let text = [segment.windowTitle, segment.notes].filter { !$0.isEmpty }.joined(separator: "\n")
            return ContentArtifact(
                segmentID: segment.id,
                urlString: segment.urlString,
                kind: .metadata,
                title: title,
                text: text,
                status: text.isEmpty ? .skipped : .ready,
                source: "metadata"
            )
        }

        if let reason = Self.disallowedReason(for: url) {
            return ContentArtifact(
                segmentID: segment.id,
                urlString: url.absoluteString,
                kind: .metadata,
                title: segment.windowTitle,
                text: segment.windowTitle,
                status: .skipped,
                errorMessage: reason,
                source: "policy"
            )
        }

        let sanitizedURL = Self.sanitizedFetchURL(url)
        if let videoID = Self.youtubeVideoID(from: sanitizedURL) {
            return await captureYouTube(videoID: videoID, segment: segment, pageURL: sanitizedURL, recordedURL: url)
        }

        return await capturePage(url: sanitizedURL, recordedURL: url, segment: segment)
    }

    // MARK: - Destination policy

    /// Rejects non-public/local/intranet hosts, private/link-local IP literals,
    /// embedded userinfo credentials, and URLs carrying sensitive auth/one-time
    /// query parameters so background capture cannot probe local servers or
    /// replay single-use links.
    static func disallowedReason(for url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return "Non-HTTP scheme"
        }
        if url.user != nil || url.password != nil {
            return "URL contains embedded credentials"
        }
        guard let rawHost = url.host?.lowercased(), !rawHost.isEmpty else {
            return "Missing host"
        }
        let host = rawHost.hasPrefix("[") && rawHost.hasSuffix("]")
            ? String(rawHost.dropFirst().dropLast())
            : rawHost

        if host == "localhost"
            || host.hasSuffix(".localhost")
            || host.hasSuffix(".local")
            || host.hasSuffix(".internal")
            || host.hasSuffix(".home.arpa")
            || host.hasSuffix(".lan")
            || host.hasSuffix(".corp") {
            return "Local or intranet host is not fetched"
        }

        if let ipBlockReason = nonPublicIPReason(host) {
            return ipBlockReason
        }

        if !host.contains(".") {
            return "Single-label local host is not fetched"
        }

        if let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems {
            for item in items {
                let name = item.name.lowercased()
                if sensitiveQueryNames.contains(name)
                    || name.hasSuffix("_token")
                    || name.hasSuffix("_secret")
                    || name.hasSuffix("_key") {
                    return "URL contains sensitive query parameter"
                }
            }
        }

        return nil
    }

    private static func nonPublicIPReason(_ host: String) -> String? {
        // IPv4 literal check
        var ipv4 = in_addr()
        if inet_pton(AF_INET, host, &ipv4) == 1 {
            let value = UInt32(bigEndian: ipv4.s_addr)
            let a = (value >> 24) & 0xFF
            let b = (value >> 16) & 0xFF
            let isPrivate =
                a == 0 // 0.0.0.0/8
                || a == 10 // 10.0.0.0/8
                || a == 127 // 127.0.0.0/8 loopback
                || (a == 100 && (b >= 64 && b <= 127)) // 100.64.0.0/10 CGNAT
                || (a == 169 && b == 254) // 169.254.0.0/16 link-local / cloud metadata
                || (a == 172 && (b >= 16 && b <= 31)) // 172.16.0.0/12
                || (a == 192 && b == 168) // 192.168.0.0/16
                || a >= 224 // multicast / reserved
            if isPrivate { return "Private or local IP address is not fetched" }
        }

        // IPv6 literal check
        var ipv6 = in6_addr()
        if inet_pton(AF_INET6, host, &ipv6) == 1 {
            let bytes = withUnsafeBytes(of: &ipv6) { Array($0) }
            let isUnspecified = bytes.allSatisfy { $0 == 0 }
            let isLoopback = bytes.prefix(15).allSatisfy { $0 == 0 } && bytes[15] == 1
            let isUniqueLocal = (bytes[0] & 0xFE) == 0xFC // fc00::/7
            let isLinkLocal = bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 // fe80::/10
            let isMulticast = bytes[0] == 0xFF
            let isIPv4Mapped = bytes.prefix(10).allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF
            if isUnspecified || isLoopback || isUniqueLocal || isLinkLocal || isMulticast {
                return "Private or local IPv6 address is not fetched"
            }
            if isIPv4Mapped {
                let mapped = "\(bytes[12]).\(bytes[13]).\(bytes[14]).\(bytes[15])"
                if let reason = nonPublicIPReason(mapped) { return reason }
            }
        }
        return nil
    }

    /// Strips fragments and tracking parameters before contacting the remote host.
    static func sanitizedFetchURL(_ url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }
        components.fragment = nil
        if let items = components.queryItems {
            let filtered = items.filter {
                let name = $0.name.lowercased()
                return !name.hasPrefix("utm_") && name != "fbclid" && name != "gclid"
            }
            components.queryItems = filtered.isEmpty ? nil : filtered
        }
        return components.url ?? url
    }

    // MARK: - Page

    private func capturePage(url: URL, recordedURL: URL, segment: ActivitySegment) async -> ContentArtifact {
        let key = Self.normalizedCacheKey(url)
        if let cached = cachedValue(for: key) {
            return ContentArtifact(
                segmentID: segment.id,
                urlString: recordedURL.absoluteString,
                kind: .page,
                title: cached.title ?? segment.windowTitle,
                text: cached.text,
                status: cached.text.isEmpty ? .failed : .ready,
                source: "cache"
            )
        }

        do {
            let (data, _) = try await fetchBounded(from: url)
            guard let html = String(data: data, encoding: .utf8)
                    ?? String(data: data, encoding: .isoLatin1)
            else {
                return failure(segment: segment, url: recordedURL.absoluteString, kind: .page, message: "Unreadable encoding")
            }

            let extractedTitle = Self.htmlTitle(html)
            let title = extractedTitle ?? segment.windowTitle
            let text = String(Self.htmlToText(html).prefix(maxTextCharacters))
            if !text.isEmpty {
                store(CachedText(title: extractedTitle, text: text), for: key)
            }
            return ContentArtifact(
                segmentID: segment.id,
                urlString: recordedURL.absoluteString,
                kind: .page,
                title: title,
                text: text,
                status: text.isEmpty ? .failed : .ready,
                errorMessage: text.isEmpty ? "Empty body" : nil,
                source: "url-session"
            )
        } catch let error as CaptureError {
            if case let .disallowedDestination(reason) = error {
                return ContentArtifact(
                    segmentID: segment.id,
                    urlString: recordedURL.absoluteString,
                    kind: .metadata,
                    title: segment.windowTitle,
                    text: segment.windowTitle,
                    status: .skipped,
                    errorMessage: reason,
                    source: "policy"
                )
            }
            return failure(segment: segment, url: recordedURL.absoluteString, kind: .page, message: error.localizedDescription)
        } catch {
            return failure(segment: segment, url: recordedURL.absoluteString, kind: .page, message: error.localizedDescription)
        }
    }

    // MARK: - Bounded chunked transfer with redirect policy

    private final class BoundedTransferDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let maxResponseBytes: Int
        private let lock = NSLock()
        private var continuation: CheckedContinuation<(Data, Int), Error>?
        private var buffer = Data()
        private var statusCode = 0
        private var terminalError: Error?

        init(maxResponseBytes: Int, continuation: CheckedContinuation<(Data, Int), Error>) {
            self.maxResponseBytes = maxResponseBytes
            self.continuation = continuation
            self.buffer.reserveCapacity(65_536)
        }

        private func finish(_ result: Result<(Data, Int), Error>) {
            lock.lock()
            let pending = continuation
            continuation = nil
            lock.unlock()
            pending?.resume(with: result)
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            if let redirectURL = request.url, let reason = ContentCaptureService.disallowedReason(for: redirectURL) {
                lock.lock()
                terminalError = CaptureError.disallowedDestination(reason)
                lock.unlock()
                completionHandler(nil)
                task.cancel()
                return
            }
            completionHandler(request)
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
        ) {
            guard let http = response as? HTTPURLResponse else {
                recordFailure(CaptureError.httpStatus(0))
                completionHandler(.cancel)
                return
            }
            let status = http.statusCode
            guard (200..<400).contains(status) else {
                recordFailure(CaptureError.httpStatus(status))
                completionHandler(.cancel)
                return
            }
            if response.expectedContentLength > Int64(maxResponseBytes) {
                recordFailure(CaptureError.tooLarge(maxResponseBytes))
                completionHandler(.cancel)
                return
            }
            if let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() {
                let type = (contentType.split(separator: ";").first.map(String.init) ?? contentType)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !ContentCaptureService.supportedContentTypes.contains(type) {
                    recordFailure(CaptureError.unsupportedContentType(type))
                    completionHandler(.cancel)
                    return
                }
            }
            lock.lock()
            statusCode = status
            lock.unlock()
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            lock.lock()
            if buffer.count + data.count > maxResponseBytes {
                terminalError = CaptureError.tooLarge(maxResponseBytes)
                lock.unlock()
                dataTask.cancel()
                return
            }
            buffer.append(data)
            lock.unlock()
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            lock.lock()
            let recorded = terminalError
            let payload = buffer
            let code = statusCode
            lock.unlock()

            if let recorded {
                finish(.failure(recorded))
            } else if let error {
                finish(.failure(error))
            } else {
                finish(.success((payload, code)))
            }
        }

        private func recordFailure(_ error: Error) {
            lock.lock()
            if terminalError == nil { terminalError = error }
            lock.unlock()
        }
    }

    private func fetchBounded(from url: URL) async throws -> (Data, Int) {
        try Task.checkCancellation()
        if let reason = Self.disallowedReason(for: url) {
            throw CaptureError.disallowedDestination(reason)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData

        let dataTask = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let delegate = BoundedTransferDelegate(
                    maxResponseBytes: maxResponseBytes,
                    continuation: continuation
                )
                dataTask.delegate = delegate
                dataTask.resume()
            }
        } onCancel: {
            dataTask.cancel()
        }
    }

    // MARK: - Cache

    /// Normalizes a URL for caching: fragments and tracking parameters dropped,
    /// host lowercased, query sorted — repeated visits to the same page hit the
    /// same key.
    static func normalizedCacheKey(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString.lowercased()
        }
        components.fragment = nil
        components.host = components.host?.lowercased()
        components.queryItems = components.queryItems?
            .filter {
                let name = $0.name.lowercased()
                return !name.hasPrefix("utm_") && name != "fbclid" && name != "gclid"
            }
            .sorted { $0.name < $1.name }
        if components.queryItems?.isEmpty == true { components.queryItems = nil }
        return components.url?.absoluteString ?? url.absoluteString
    }

    private func cachedValue(for key: String) -> CachedText? {
        guard let hit = cache[key] else { return nil }
        guard hit.fetchedAt.addingTimeInterval(cacheExpiry) > Date() else {
            cache.removeValue(forKey: key)
            return nil
        }
        return hit
    }

    private func store(_ value: CachedText, for key: String) {
        if cache.count >= cacheLimit, cache[key] == nil {
            if let oldest = cache.min(by: { $0.value.fetchedAt < $1.value.fetchedAt })?.key {
                cache.removeValue(forKey: oldest)
            }
        }
        cache[key] = value
    }

    // MARK: - YouTube

    private func captureYouTube(
        videoID: String,
        segment: ActivitySegment,
        pageURL: URL,
        recordedURL: URL
    ) async -> ContentArtifact {
        // 1) Try timedtext list → transcript
        if let transcript = await fetchYouTubeTranscript(videoID: videoID) {
            let title = segment.windowTitle.isEmpty ? "YouTube \(videoID)" : segment.windowTitle
            return ContentArtifact(
                segmentID: segment.id,
                urlString: recordedURL.absoluteString,
                kind: .transcript,
                title: title,
                text: String(transcript.prefix(maxTextCharacters)),
                status: .ready,
                source: "youtube-timedtext"
            )
        }

        // 2) Fall back to watch page title + description-ish meta.
        let key = Self.normalizedCacheKey(pageURL)
        if let cached = cachedValue(for: key) {
            let text = cached.text
            return ContentArtifact(
                segmentID: segment.id,
                urlString: recordedURL.absoluteString,
                kind: .metadata,
                title: cached.title ?? segment.windowTitle,
                text: text,
                status: text.isEmpty ? .failed : .ready,
                source: "youtube-meta"
            )
        }
        do {
            let (data, _) = try await fetchBounded(from: pageURL)
            if let html = String(data: data, encoding: .utf8) {
                let pageTitle = Self.htmlTitle(html)
                let title = pageTitle ?? segment.windowTitle
                let desc = Self.metaContent(html, property: "og:description")
                    ?? Self.metaContent(html, name: "description")
                    ?? ""
                let text = [title, desc].filter { !$0.isEmpty }.joined(separator: "\n\n")
                if !text.isEmpty {
                    store(CachedText(title: pageTitle, text: text), for: key)
                }
                return ContentArtifact(
                    segmentID: segment.id,
                    urlString: recordedURL.absoluteString,
                    kind: .metadata,
                    title: title,
                    text: text,
                    status: text.isEmpty ? .failed : .ready,
                    errorMessage: text.isEmpty ? "No captions or description" : nil,
                    source: "youtube-meta"
                )
            }
        } catch {
            return failure(segment: segment, url: recordedURL.absoluteString, kind: .transcript, message: error.localizedDescription)
        }

        return failure(segment: segment, url: recordedURL.absoluteString, kind: .transcript, message: "Transcript unavailable")
    }

    private func fetchYouTubeTranscript(videoID: String) async -> String? {
        guard let listURL = URL(string: "https://www.youtube.com/api/timedtext?type=list&v=\(videoID)") else {
            return nil
        }
        do {
            let (data, _) = try await fetchBounded(from: listURL)
            guard let xml = String(data: data, encoding: .utf8), !xml.isEmpty else { return nil }

            let langs = Self.extractTimedTextLangs(xml)
            let lang = langs.first(where: { $0.hasPrefix("en") }) ?? langs.first
            guard let lang else { return nil }

            guard let trackURL = URL(string: "https://www.youtube.com/api/timedtext?v=\(videoID)&lang=\(lang)") else {
                return nil
            }
            let (trackData, _) = try await fetchBounded(from: trackURL)
            guard let trackXML = String(data: trackData, encoding: .utf8) else { return nil }
            let text = Self.extractTimedTextBody(trackXML)
            return text.isEmpty ? nil : text
        } catch {
            return nil
        }
    }

    // MARK: - Helpers

    private func failure(segment: ActivitySegment, url: String, kind: ContentKind, message: String) -> ContentArtifact {
        ContentArtifact(
            segmentID: segment.id,
            urlString: url,
            kind: kind,
            title: segment.windowTitle,
            text: segment.windowTitle,
            status: .failed,
            errorMessage: message,
            source: "error"
        )
    }

    static func youtubeVideoID(from url: URL) -> String? {
        let host = url.host?.lowercased() ?? ""
        let isShortHost = host == "youtu.be" || host.hasSuffix(".youtu.be")
        let isWatchHost = host == "youtube.com" || host.hasSuffix(".youtube.com")
            || host == "youtube-nocookie.com" || host.hasSuffix(".youtube-nocookie.com")
        if isShortHost {
            let id = url.path.split(separator: "/").first.map(String.init)
            return validVideoID(id)
        }
        if isWatchHost {
            if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let v = comps.queryItems?.first(where: { $0.name == "v" })?.value {
                return validVideoID(v)
            }
            let parts = url.path.split(separator: "/").map(String.init)
            if let idx = parts.firstIndex(where: { $0 == "embed" || $0 == "shorts" || $0 == "live" }),
               idx + 1 < parts.count {
                return validVideoID(parts[idx + 1])
            }
        }
        return nil
    }

    private static func validVideoID(_ value: String?) -> String? {
        guard let value, value.count >= 6,
              value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") })
        else { return nil }
        return value
    }

    static func htmlTitle(_ html: String) -> String? {
        let range = NSRange(html.startIndex..<html.endIndex, in: html)
        guard let match = titleRegex.firstMatch(in: html, options: [], range: range),
              let titleRange = Range(match.range(at: 1), in: html)
        else { return nil }
        return decodeHTMLEntities(String(html[titleRange])).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func metaContent(_ html: String, property: String? = nil, name: String? = nil) -> String? {
        let key: String
        let value: String
        if let property {
            key = "property"
            value = property
        } else if let name {
            key = "name"
            value = name
        } else {
            return nil
        }
        let escapedValue = NSRegularExpression.escapedPattern(for: value)
        let pattern = #"<meta[^>]*\#(key)\s*=\s*[\"']\#(escapedValue)[\"'][^>]*content\s*=\s*[\"']([^\"']+)[\"'][^>]*>"#
        let alt = #"<meta[^>]*content\s*=\s*[\"']([^\"']+)[\"'][^>]*\#(key)\s*=\s*[\"']\#(escapedValue)[\"'][^>]*>"#
        for pat in [pattern, alt] {
            if let regex = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]),
               let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..<html.endIndex, in: html)),
               let r = Range(match.range(at: 1), in: html) {
                return decodeHTMLEntities(String(html[r]))
            }
        }
        return nil
    }

    static func htmlToText(_ html: String) -> String {
        var work = html
        for regex in htmlStripRegexes {
            let range = NSRange(work.startIndex..<work.endIndex, in: work)
            work = regex.stringByReplacingMatches(in: work, options: [], range: range, withTemplate: " ")
        }
        work = blockBreakRegex.stringByReplacingMatches(
            in: work,
            options: [],
            range: NSRange(work.startIndex..<work.endIndex, in: work),
            withTemplate: "\n"
        )
        work = tagStripRegex.stringByReplacingMatches(
            in: work,
            options: [],
            range: NSRange(work.startIndex..<work.endIndex, in: work),
            withTemplate: " "
        )
        work = decodeHTMLEntities(work)
        let lines = work
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0.count > 2 }
        var seen = Set<String>()
        var unique: [String] = []
        for line in lines {
            let key = line.lowercased()
            if seen.insert(key).inserted {
                unique.append(line)
            }
        }
        return unique.joined(separator: "\n")
    }

    static func extractTimedTextLangs(_ xml: String) -> [String] {
        let range = NSRange(xml.startIndex..<xml.endIndex, in: xml)
        return timedTextLangRegex.matches(in: xml, range: range).compactMap { match in
            guard let r = Range(match.range(at: 1), in: xml) else { return nil }
            return String(xml[r])
        }
    }

    static func extractTimedTextBody(_ xml: String) -> String {
        let range = NSRange(xml.startIndex..<xml.endIndex, in: xml)
        let parts: [String] = timedTextBodyRegex.matches(in: xml, range: range).compactMap { match in
            guard let r = Range(match.range(at: 1), in: xml) else { return nil }
            let decoded = decodeHTMLEntities(String(xml[r]))
            let collapsed = whitespaceRegex.stringByReplacingMatches(
                in: decoded,
                options: [],
                range: NSRange(decoded.startIndex..<decoded.endIndex, in: decoded),
                withTemplate: " "
            )
            return collapsed.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        .filter { !$0.isEmpty }

        var out: [String] = []
        for part in parts {
            if out.last != part { out.append(part) }
        }
        return out.joined(separator: " ")
    }

    static func decodeHTMLEntities(_ string: String) -> String {
        var result = string
        // Decode numeric decimal and hex entities first, then named entities,
        // and decode &amp; LAST so &amp;lt; does not double-decode.
        for (regex, radix) in [(decimalEntityRegex, 10), (hexEntityRegex, 16)] {
            let matches = regex.matches(in: result, range: NSRange(result.startIndex..<result.endIndex, in: result))
            for match in matches.reversed() {
                guard let full = Range(match.range, in: result),
                      let numRange = Range(match.range(at: 1), in: result),
                      let value = Int(result[numRange], radix: radix),
                      let scalar = UnicodeScalar(value)
                else { continue }
                result.replaceSubrange(full, with: String(Character(scalar)))
            }
        }
        let entities: [(String, String)] = [
            ("&nbsp;", " "),
            ("&quot;", "\""),
            ("&apos;", "'"),
            ("&lt;", "<"),
            ("&gt;", ">"),
            ("&mdash;", "—"),
            ("&ndash;", "–"),
            ("&lsquo;", "‘"),
            ("&rsquo;", "’"),
            ("&ldquo;", "“"),
            ("&rdquo;", "”"),
            ("&hellip;", "…"),
            ("&amp;", "&"),
        ]
        for (entity, replacement) in entities {
            result = result.replacingOccurrences(of: entity, with: replacement)
        }
        return result
    }
}

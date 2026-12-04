import Foundation

enum BackupError: LocalizedError {
    case invalidDestination
    case invalidBackup
    case busy
    case archiveFailed
    case destinationUnresponsive
    case restoreRollbackFailed(preservedPath: String, reason: String)

    var errorDescription: String? {
        switch self {
        case .invalidDestination:
            "Choose an existing backup folder outside Lumen’s live data folder."
        case .invalidBackup:
            "Choose the extracted Lumen data folder containing segments.json. The backup must contain regular files only."
        case .busy:
            "A backup or restore is already in progress."
        case .archiveFailed:
            "The backup archive could not be created or verified. Check available disk space and folder access."
        case .destinationUnresponsive:
            "Google Drive isn’t responding. Make sure Google Drive for desktop is running and signed in. Lumen will try again automatically."
        case let .restoreRollbackFailed(preservedPath, reason):
            "Restore failed (\(reason)) and your previous data could not be moved back automatically. Your original data is preserved at \(preservedPath)."
        }
    }
}

/// Runs blocking file work against a cloud-synced folder on a dedicated thread.
/// Scoped per destination key so a wedged cloud mount never prevents switching
/// to an unrelated local backup folder.
final class BlockingWorkGate: @unchecked Sendable {
    static let shared = BlockingWorkGate()

    private let lock = NSLock()
    private var outstandingKeys: Set<String> = []

    func run<T: Sendable>(
        key: String = "default",
        timeout: TimeInterval,
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        guard enter(key: key) else { throw BackupError.destinationUnresponsive }
        return try await withCheckedThrowingContinuation { continuation in
            let once = ResumeOnce(continuation)
            let thread = Thread {
                let result = Result { try work() }
                self.leave(key: key)
                once.resume(result)
            }
            thread.start()
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                once.resume(.failure(BackupError.destinationUnresponsive))
            }
        }
    }

    static func key(for url: URL) -> String {
        let components = url.standardizedFileURL.pathComponents
        if let drive = components.first(where: { $0.hasPrefix(GoogleDriveLocator.prefix) }) {
            return "drive:\(drive)"
        }
        return "path:\(url.standardizedFileURL.path)"
    }

    private func enter(key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !outstandingKeys.contains(key) else { return false }
        outstandingKeys.insert(key)
        return true
    }

    private func leave(key: String) {
        lock.lock()
        outstandingKeys.remove(key)
        lock.unlock()
    }
}

private final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) { self.continuation = continuation }

    func resume(_ result: Result<T, Error>) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(with: result)
    }
}

/// A Google Drive for desktop account signed in on this Mac.
struct GoogleDriveAccount: Identifiable, Hashable, Sendable {
    let email: String
    let myDrive: URL
    var id: String { email }
}

/// Finds Google Drive for desktop accounts from the names of their mount points
/// in ~/Library/CloudStorage. Only the parent directory is listed, so a hung
/// Drive mount can never block this.
enum GoogleDriveLocator {
    static let prefix = "GoogleDrive-"

    static var cloudStorage: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/CloudStorage", isDirectory: true)
    }

    static func accounts(in cloudStorage: URL = cloudStorage) -> [GoogleDriveAccount] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: cloudStorage.path)) ?? []
        return names.compactMap { name -> GoogleDriveAccount? in
            guard name.hasPrefix(prefix), name.count > prefix.count, name.contains("@") else { return nil }
            return GoogleDriveAccount(
                email: String(name.dropFirst(prefix.count)),
                myDrive: cloudStorage.appendingPathComponent(name, isDirectory: true)
                    .appendingPathComponent("My Drive", isDirectory: true))
        }.sorted { $0.email < $1.email }
    }

    /// Resolves localized "My Drive" folder names inside a GoogleDrive-* mount
    /// when called safely behind `BlockingWorkGate`.
    static func resolveDriveDestination(_ destination: URL) -> URL {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: destination.path, isDirectory: &isDir), isDir.boolValue {
            return destination
        }
        guard destination.lastPathComponent == "My Drive" else { return destination }
        let mountRoot = destination.deletingLastPathComponent()
        guard mountRoot.lastPathComponent.hasPrefix(prefix),
              let entries = try? fm.contentsOfDirectory(
                at: mountRoot,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
              )
        else { return destination }
        // Pick the non-shared-drives root if Drive localized "My Drive".
        let directories = entries.filter {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }
        if let localized = directories.first(where: {
            let name = $0.lastPathComponent.lowercased()
            return !name.contains("shared") && !name.contains("computers")
        }) {
            return localized
        }
        return directories.first ?? destination
    }

    /// The Drive account email when `url` lies inside a Drive mount.
    static func email(containing url: URL) -> String? {
        url.standardizedFileURL.pathComponents.first { $0.hasPrefix(prefix) && $0.contains("@") }
            .map { String($0.dropFirst(prefix.count)) }
    }
}

/// Compression runs off the main actor against a private, restore-validated local
/// snapshot. Each installation writes to its own series folder inside
/// `Lumen Backups/` so multiple Macs sharing Google Drive never overwrite each
/// other's backups. Rotation preserves a verified fallback through every step.
actor BackupService {
    static let folderName = "Lumen Backups"
    static let currentName = "Lumen Backup.zip"
    static let previousName = "Lumen Backup (previous).zip"
    static let encryptedCurrentName = "Lumen Backup.\(BackupCrypto.fileExtension)"
    static let encryptedPreviousName = "Lumen Backup (previous).\(BackupCrypto.fileExtension)"
    static let legacyPattern = #"^Lumen-\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2}Z-[0-9A-Fa-f-]{36}\.zip$"#
    private static let stagedOldPreviousName = ".\(previousName).old"

    private var isBusy = false
    private let gate: BlockingWorkGate
    private let destinationTimeout: TimeInterval

    init(gate: BlockingWorkGate = .shared, destinationTimeout: TimeInterval = 180) {
        self.gate = gate
        self.destinationTimeout = destinationTimeout
    }

    /// Deterministic per-installation subfolder name derived from the store's
    /// persistent `installationID`, preventing multi-Mac collisions on shared Drive.
    static func seriesFolderName(installationID: String, hostName: String? = nil) -> String {
        let shortID = String(
            installationID
                .lowercased()
                .filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
                .prefix(8)
        )
        let rawHost = (hostName ?? Host.current().localizedName ?? "Mac")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let sanitizedHost = rawHost
            .map { ch -> Character in
                if ch.isLetter || ch.isNumber || ch == "-" || ch == " " { return ch }
                return "-"
            }
            .reduce(into: "") { acc, ch in
                if ch == "-" && acc.last == "-" { return }
                acc.append(ch)
            }
            .trimmingCharacters(in: CharacterSet(charactersIn: " -"))
        let prefix = (sanitizedHost.isEmpty || sanitizedHost.lowercased() == "unknown")
            ? "Mac"
            : String(sanitizedHost.prefix(32))
        let suffix = shortID.isEmpty ? "default" : shortID
        return "\(prefix)-\(suffix)"
    }

    static func validateDestination(_ destination: URL, liveDirectory: URL) throws {
        let resolvedDest = GoogleDriveLocator.resolveDriveDestination(destination)
        let target = resolvedDest.resolvingSymlinksInPath().standardizedFileURL.path
        let live = liveDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target, isDirectory: &isDirectory),
            isDirectory.boolValue,
            target != live, !target.hasPrefix(live + "/"),
            resolvedDest.appendingPathComponent(folderName).resolvingSymlinksInPath().standardizedFileURL.path != live
        else { throw BackupError.invalidDestination }
    }

    func createBackup(
        store: ActivityStore,
        destination: URL,
        liveDirectory: URL? = nil,
        seriesName: String? = nil,
        passphrase: String? = nil
    ) async throws -> URL {
        guard !isBusy else { throw BackupError.busy }
        isBusy = true
        defer { isBusy = false }

        let resolvedLive = liveDirectory ?? store.directory
        let installID = try await store.storeInstallationID()
        let series = seriesName ?? Self.seriesFolderName(installationID: installID)

        let fm = FileManager.default
        let temporary = fm.temporaryDirectory.appendingPathComponent("lumen-backup-\(UUID().uuidString)")
        try fm.createDirectory(
            at: temporary, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: temporary) }

        let snapshot = temporary.appendingPathComponent("Lumen", isDirectory: true)
        try await store.copyBackupSnapshot(to: snapshot)
        // Verify the snapshot passes Lumen's own restore validator BEFORE publishing.
        try ActivityStore.validateBackup(at: snapshot)

        let localZip = temporary.appendingPathComponent("backup.zip")
        try Self.run("/usr/bin/ditto", ["-c", "-k", "--keepParent", "--norsrc", snapshot.path, localZip.path])
        try Self.run("/usr/bin/unzip", ["-tqq", localZip.path])

        let cleanedPass = passphrase?.trimmingCharacters(in: .newlines)
        let isEncrypted = cleanedPass != nil && !cleanedPass!.isEmpty
        let localArchive: URL
        if let pass = cleanedPass, !pass.isEmpty {
            let plainData = try Data(contentsOf: localZip)
            let encryptedData = try BackupCrypto.encrypt(plainData, passphrase: pass)
            // Verify round-trip decryption before touching the destination folder.
            let verifiedPlain = try BackupCrypto.decrypt(encryptedData, passphrase: pass)
            guard verifiedPlain == plainData else { throw BackupError.archiveFailed }
            let encURL = temporary.appendingPathComponent("backup.\(BackupCrypto.fileExtension)")
            try encryptedData.write(to: encURL, options: [.atomic])
            localArchive = encURL
        } else {
            localArchive = localZip
        }

        let gateKey = BlockingWorkGate.key(for: destination)
        return try await gate.run(key: gateKey, timeout: destinationTimeout) {
            try Self.publish(
                localArchive,
                to: destination,
                liveDirectory: resolvedLive,
                seriesName: series,
                isEncrypted: isEncrypted
            )
        }
    }

    /// Everything that touches the destination folder. Blocking by design; only
    /// ever called through the per-destination gate.
    private static func publish(
        _ localArchive: URL,
        to destination: URL,
        liveDirectory: URL,
        seriesName: String,
        isEncrypted: Bool
    ) throws -> URL {
        let fm = FileManager.default
        let resolvedDestination = GoogleDriveLocator.resolveDriveDestination(destination)
        try validateDestination(resolvedDestination, liveDirectory: liveDirectory)
        let rootFolder = resolvedDestination.appendingPathComponent(folderName, isDirectory: true)
        let seriesFolder = rootFolder.appendingPathComponent(seriesName, isDirectory: true)
        let live = liveDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        for candidate in [rootFolder, seriesFolder] {
            let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL.path
            guard resolved != live, !resolved.hasPrefix(live + "/") else { throw BackupError.invalidDestination }
        }
        try fm.createDirectory(at: seriesFolder, withIntermediateDirectories: true)

        let targetCurrentName = isEncrypted ? encryptedCurrentName : currentName
        let targetPreviousName = isEncrypted ? encryptedPreviousName : previousName
        let current = seriesFolder.appendingPathComponent(targetCurrentName)
        let previous = seriesFolder.appendingPathComponent(targetPreviousName)
        let stagedOldPrevious = seriesFolder.appendingPathComponent(".\(targetPreviousName).old")
        let partial = seriesFolder.appendingPathComponent(".\(targetCurrentName).partial-\(UUID().uuidString)")

        // Recover an interrupted previous rotation if needed.
        if !fm.fileExists(atPath: previous.path), fm.fileExists(atPath: stagedOldPrevious.path) {
            try? fm.moveItem(at: stagedOldPrevious, to: previous)
        } else if fm.fileExists(atPath: stagedOldPrevious.path) {
            try? fm.removeItem(at: stagedOldPrevious)
        }

        defer { try? fm.removeItem(at: partial) }
        try fm.copyItem(at: localArchive, to: partial)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: partial.path)
        if !isEncrypted {
            try run("/usr/bin/unzip", ["-tqq", partial.path])
        } else {
            guard BackupCrypto.isEncryptedFile(partial) else { throw BackupError.archiveFailed }
        }

        try rotateInPlace(
            partial: partial,
            current: current,
            previous: previous,
            stagedOldPrevious: stagedOldPrevious,
            fileManager: fm
        )

        // Legacy 0.6 archive cleanup is strictly optional: a failure here must
        // never mark an already-published backup as failed.
        try? removeLegacyArchives(in: rootFolder)
        try? removeLegacyArchives(in: seriesFolder)
        return current
    }

    /// Rotates `partial -> current -> previous` while keeping a verified backup
    /// on disk at every step and rolling back if publishing `current` fails.
    static func rotateInPlace(
        partial: URL,
        current: URL,
        previous: URL,
        stagedOldPrevious: URL,
        fileManager fm: FileManager = .default
    ) throws {
        var movedOldPrevious = false
        var movedCurrentToPrevious = false

        do {
            if fm.fileExists(atPath: current.path) {
                if fm.fileExists(atPath: previous.path) {
                    try fm.moveItem(at: previous, to: stagedOldPrevious)
                    movedOldPrevious = true
                }
                try fm.moveItem(at: current, to: previous)
                movedCurrentToPrevious = true
            }
            try fm.moveItem(at: partial, to: current)
        } catch {
            // Roll back so `current` and `previous` remain intact.
            if movedCurrentToPrevious, !fm.fileExists(atPath: current.path), fm.fileExists(atPath: previous.path) {
                try? fm.moveItem(at: previous, to: current)
            }
            if movedOldPrevious, !fm.fileExists(atPath: previous.path), fm.fileExists(atPath: stagedOldPrevious.path) {
                try? fm.moveItem(at: stagedOldPrevious, to: previous)
            }
            throw error
        }

        if movedOldPrevious {
            try? fm.removeItem(at: stagedOldPrevious)
        }
    }

    private static func run(_ executable: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw BackupError.archiveFailed }
    }

    private static func removeLegacyArchives(in folder: URL) throws {
        let fm = FileManager.default
        let entries = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey])
        for entry in entries where entry.lastPathComponent.range(of: legacyPattern, options: .regularExpression) != nil {
            guard try entry.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            try fm.removeItem(at: entry)
        }
    }
}

/// Restores are applied before the store or any recording/analysis tasks start.
/// The old data is moved to a sibling folder, never discarded. Selecting an
/// extracted folder avoids executing archive paths supplied by an unknown ZIP.
enum BackupRestore {
    static func pendingDirectory(for live: URL) -> URL {
        live.deletingLastPathComponent().appendingPathComponent("Lumen Pending Restore", isDirectory: true)
    }

    static func stage(from source: URL, live: URL = ActivityStore.defaultDirectory) throws {
        let fm = FileManager.default
        let root = source.resolvingSymlinksInPath().standardizedFileURL
        let pending = pendingDirectory(for: live)
        guard root.path != live.resolvingSymlinksInPath().standardizedFileURL.path,
            !root.path.hasPrefix(pending.path + "/"), root.path != pending.path,
            !fm.fileExists(atPath: pending.path)
        else { throw BackupError.invalidBackup }
        try ActivityStore.validateBackup(at: root)
        let temporary = live.deletingLastPathComponent().appendingPathComponent(".lumen-restore-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: temporary) }
        try fm.copyItem(at: root, to: temporary)
        try ActivityStore.validateBackup(at: temporary)
        try fm.moveItem(at: temporary, to: pending)
    }

    static func stageEncrypted(
        from encryptedFile: URL,
        passphrase: String,
        live: URL = ActivityStore.defaultDirectory
    ) throws {
        let fm = FileManager.default
        let encryptedData = try Data(contentsOf: encryptedFile)
        let zipData = try BackupCrypto.decrypt(encryptedData, passphrase: passphrase)

        let tempDir = fm.temporaryDirectory.appendingPathComponent("lumen-decrypt-\(UUID().uuidString)")
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: tempDir) }

        let zipURL = tempDir.appendingPathComponent("decrypted.zip")
        try zipData.write(to: zipURL, options: [.atomic])
        let extractDir = tempDir.appendingPathComponent("extracted", isDirectory: true)
        try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", zipURL.path, extractDir.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw BackupError.invalidBackup }

        let lumenDir = extractDir.appendingPathComponent("Lumen", isDirectory: true)
        let sourceDir = fm.fileExists(atPath: lumenDir.path) ? lumenDir : extractDir
        try stage(from: sourceDir, live: live)
    }

    static func cancelPending(live: URL = ActivityStore.defaultDirectory) throws {
        let fm = FileManager.default
        let pending = pendingDirectory(for: live)
        guard fm.fileExists(atPath: pending.path) else { return }
        try fm.removeItem(at: pending)
    }

    @discardableResult
    static func applyIfPending(live: URL = ActivityStore.defaultDirectory) throws -> URL? {
        let fm = FileManager.default
        let pending = pendingDirectory(for: live)
        guard fm.fileExists(atPath: pending.path) else { return nil }
        try ActivityStore.validateBackup(at: pending)
        let preserved = live.deletingLastPathComponent().appendingPathComponent(
            "Lumen Before Restore \(ISO8601DateFormatter().string(from: .now).replacingOccurrences(of: ":", with: "-"))-\(UUID().uuidString)"
        )
        let hadLive = fm.fileExists(atPath: live.path)
        if hadLive { try fm.moveItem(at: live, to: preserved) }
        do {
            try fm.moveItem(at: pending, to: live)
        } catch {
            if hadLive {
                do {
                    try fm.moveItem(at: preserved, to: live)
                } catch {
                    throw BackupError.restoreRollbackFailed(
                        preservedPath: preserved.path,
                        reason: error.localizedDescription
                    )
                }
            }
            throw error
        }
        return hadLive ? preserved : nil
    }
}

import AppKit
import Foundation
import Network
import Observation

enum BackupFrequency: String, CaseIterable, Identifiable, Sendable {
    case daily
    case weekly

    var id: String { rawValue }

    var title: String {
        switch self {
        case .daily: "Once a day"
        case .weekly: "Once a week"
        }
    }

    var interval: TimeInterval {
        switch self {
        case .daily: 86400
        case .weekly: 7 * 86400
        }
    }
}

enum BackupActivity: Equatable, Sendable {
    case idle
    case backingUp
    case validatingFolder
    case stagingRestore

    var label: String {
        switch self {
        case .idle: ""
        case .backingUp: "Backing up…"
        case .validatingFolder: "Checking folder…"
        case .stagingRestore: "Preparing restore…"
        }
    }
}

/// Reports whether the Mac has a usable network path. Backups land in a local
/// Drive for desktop folder, but automatic runs wait for a connection so each
/// copy can upload promptly instead of sitting stale offline.
final class NetworkStatusMonitor: @unchecked Sendable {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "lumen.backup.network")

    func start(_ onChange: @escaping @Sendable (Bool) -> Void) {
        monitor.pathUpdateHandler = { path in onChange(path.status == .satisfied) }
        monitor.start(queue: queue)
    }

    func cancel() { monitor.cancel() }
}

@MainActor
@Observable
final class BackupController {
    private(set) var folderURL: URL?
    private(set) var activity: BackupActivity = .idle
    private(set) var lastBackupAt: Date?
    private(set) var lastError: String?
    private(set) var restorePending = false
    private(set) var driveAccounts: [GoogleDriveAccount] = []
    private(set) var seriesFolderName: String?
    /// Assumed online until the monitor reports; tests set it directly.
    var isOnline = true

    var isBusy: Bool { activity != .idle }

    var automaticEnabled: Bool {
        didSet { defaults.set(automaticEnabled, forKey: Keys.automatic) }
    }

    var frequency: BackupFrequency {
        didSet { defaults.set(frequency.rawValue, forKey: Keys.frequency) }
    }

    var encryptionEnabled: Bool {
        didSet { defaults.set(encryptionEnabled, forKey: Keys.encryptionEnabled) }
    }

    private(set) var hasSavedPassphrase = false

    /// The Drive account when the backup folder is inside Google Drive.
    var driveEmail: String? { folderURL.flatMap(GoogleDriveLocator.email(containing:)) }

    var nextBackupAt: Date? {
        Self.nextBackupDate(
            automaticEnabled: automaticEnabled,
            hasFolder: folderURL != nil,
            lastBackup: lastBackupAt,
            frequency: frequency,
            calendar: calendar
        )
    }

    /// Calendar-aware next backup date so DST transitions agree with `isDue`.
    static func nextBackupDate(
        automaticEnabled: Bool,
        hasFolder: Bool,
        lastBackup: Date?,
        frequency: BackupFrequency,
        calendar: Calendar = .current
    ) -> Date? {
        guard automaticEnabled, hasFolder, let lastBackup else { return nil }
        if frequency == .daily {
            let start = calendar.startOfDay(for: lastBackup)
            return calendar.date(byAdding: .day, value: 1, to: start)
        }
        return lastBackup.addingTimeInterval(frequency.interval)
    }

    var isWaitingForNetwork: Bool {
        automaticEnabled && folderURL != nil && !isOnline && Self.isDue(lastBackup: lastBackupAt, frequency: frequency)
    }

    private enum Keys {
        static let automatic = "backup.automatic"
        static let frequency = "backup.frequency"
        static let folderPath = "backup.folderPath"
        static let lastSuccess = "backup.lastSuccess"
        static let lastError = "backup.lastError"
        static let encryptionEnabled = "backup.encryptionEnabled"
    }

    /// Failed automatic attempts are retried after this long; manual retries
    /// and a returning network connection retry immediately.
    static let retryDelay: TimeInterval = 30 * 60

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let store: ActivityStore
    @ObservationIgnored private let service: BackupService
    @ObservationIgnored private let gate: BlockingWorkGate
    @ObservationIgnored private let calendar: Calendar
    @ObservationIgnored private let network = NetworkStatusMonitor()
    @ObservationIgnored private var timerTask: Task<Void, Never>?
    @ObservationIgnored private var lastAttemptAt: Date?

    init(
        defaults: UserDefaults = .standard,
        store: ActivityStore = .shared,
        gate: BlockingWorkGate = .shared,
        destinationTimeout: TimeInterval = 180,
        calendar: Calendar = .current
    ) {
        self.defaults = defaults
        self.store = store
        self.gate = gate
        self.calendar = calendar
        service = BackupService(gate: gate, destinationTimeout: destinationTimeout)
        automaticEnabled = defaults.bool(forKey: Keys.automatic)
        frequency = defaults.string(forKey: Keys.frequency).flatMap(BackupFrequency.init(rawValue:)) ?? .weekly
        encryptionEnabled = defaults.bool(forKey: Keys.encryptionEnabled)
        hasSavedPassphrase = BackupCrypto.loadPassphrase() != nil
        lastBackupAt = defaults.object(forKey: Keys.lastSuccess) as? Date
        lastError = defaults.string(forKey: Keys.lastError)
        restorePending = FileManager.default.fileExists(
            atPath: BackupRestore.pendingDirectory(for: store.directory).path)
        if let path = defaults.string(forKey: Keys.folderPath) {
            folderURL = URL(fileURLWithPath: path, isDirectory: true)
        }
        refreshDriveAccounts()
    }

    func start() {
        guard timerTask == nil else { return }
        network.start { [weak self] online in
            Task { @MainActor in await self?.networkChanged(online: online) }
        }
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.backUpIfDue()
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
            }
        }
    }

    func stop() {
        timerTask?.cancel()
        timerTask = nil
        network.cancel()
    }

    func refreshDriveAccounts() {
        driveAccounts = GoogleDriveLocator.accounts()
    }

    /// Weekly uses elapsed time; daily uses the local calendar day. Either way a
    /// missed backup is caught up on the next launch or after wake.
    static func isDue(
        lastBackup: Date?, frequency: BackupFrequency, now: Date = .now, calendar: Calendar = .current
    ) -> Bool {
        guard let lastBackup else { return true }
        if lastBackup > now { return true }
        if frequency == .daily { return !calendar.isDate(lastBackup, inSameDayAs: now) }
        return now.timeIntervalSince(lastBackup) >= frequency.interval
    }

    func networkChanged(online: Bool) async {
        let reconnected = online && !isOnline
        isOnline = online
        guard reconnected else { return }
        lastAttemptAt = nil
        await backUpIfDue()
    }

    func backUpIfDue(now: Date = .now) async {
        guard automaticEnabled, folderURL != nil, isOnline, !isBusy, !restorePending,
            Self.isDue(lastBackup: lastBackupAt, frequency: frequency, now: now, calendar: calendar),
            lastAttemptAt.map({ now.timeIntervalSince($0) >= Self.retryDelay }) ?? true
        else { return }
        await backUpNow(now: now)
    }

    /// One-click setup for a detected Drive for desktop account. A Drive that
    /// is temporarily unresponsive is still saved; automatic retries cover it.
    func useGoogleDrive(_ account: GoogleDriveAccount) async {
        await applyFolder(account.myDrive, allowUnresponsive: true)
    }

    func chooseFolder() {
        guard !isBusy, !restorePending else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose Backup Folder"
        panel.message =
            "Select a folder in Google Drive for desktop. Lumen creates a Lumen Backups subfolder for this Mac; your live data stays local."
        panel.prompt = "Use Backup Folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = folderURL ?? driveAccounts.first?.myDrive
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await applyFolder(url, allowUnresponsive: false) }
    }

    private func applyFolder(_ url: URL, allowUnresponsive: Bool) async {
        do {
            try await setFolder(url, allowUnresponsive: allowUnresponsive)
            await backUpNow()
        } catch {
            recordError(error.localizedDescription)
        }
    }

    /// Validation runs through a destination-scoped gate so a hung Drive mount
    /// never blocks selecting an unrelated local folder.
    func setFolder(_ url: URL, allowUnresponsive: Bool = false, validationTimeout: TimeInterval = 20) async throws {
        guard !isBusy, !restorePending else { throw BackupError.busy }
        activity = .validatingFolder
        defer { activity = .idle }
        let liveDir = store.directory
        let gateKey = BlockingWorkGate.key(for: url)
        do {
            try await gate.run(key: gateKey, timeout: validationTimeout) {
                try BackupService.validateDestination(url, liveDirectory: liveDir)
            }
        } catch BackupError.destinationUnresponsive where allowUnresponsive {
            // Keep the choice; the first automatic attempt reports the outcome.
        }
        let changedFolder = folderURL?.standardizedFileURL.path != url.standardizedFileURL.path
        folderURL = url
        defaults.set(url.path, forKey: Keys.folderPath)
        if changedFolder {
            lastBackupAt = nil
            defaults.removeObject(forKey: Keys.lastSuccess)
        }
        lastAttemptAt = nil
        clearError()
        automaticEnabled = true
    }

    func setEncryptionPassphrase(_ passphrase: String) -> Bool {
        let trimmed = passphrase.trimmingCharacters(in: .newlines)
        guard trimmed.count >= 6 else {
            recordError(BackupCryptoError.invalidPassphrase.localizedDescription)
            return false
        }
        guard BackupCrypto.savePassphrase(trimmed) else {
            recordError("Could not store backup passphrase in Keychain.")
            return false
        }
        hasSavedPassphrase = true
        encryptionEnabled = true
        clearError()
        return true
    }

    func disableEncryption(removePassphrase: Bool = true) {
        encryptionEnabled = false
        if removePassphrase {
            BackupCrypto.deletePassphrase()
            hasSavedPassphrase = false
        }
        clearError()
    }

    func backUpNow(now: Date = .now) async {
        guard !isBusy, !restorePending, let folderURL else { return }
        let activePassphrase: String?
        if encryptionEnabled {
            guard let pass = BackupCrypto.loadPassphrase(), !pass.isEmpty else {
                recordError("Backup encryption is enabled, but no passphrase is saved. Set a passphrase in Backups.")
                return
            }
            activePassphrase = pass
        } else {
            activePassphrase = nil
        }

        activity = .backingUp
        lastAttemptAt = now
        defer { activity = .idle }
        do {
            let published = try await service.createBackup(
                store: store,
                destination: folderURL,
                passphrase: activePassphrase
            )
            seriesFolderName = published.deletingLastPathComponent().lastPathComponent
            lastBackupAt = now
            defaults.set(now, forKey: Keys.lastSuccess)
            clearError()
        } catch {
            recordError(error.localizedDescription)
        }
    }

    func revealFolder() {
        guard let folderURL else { return }
        let fm = FileManager.default
        let resolvedRoot = GoogleDriveLocator.resolveDriveDestination(folderURL)
        let backupsRoot = resolvedRoot.appendingPathComponent(BackupService.folderName, isDirectory: true)
        if let seriesFolderName {
            let series = backupsRoot.appendingPathComponent(seriesFolderName, isDirectory: true)
            if fm.fileExists(atPath: series.path) {
                NSWorkspace.shared.open(series)
                return
            }
        }
        if fm.fileExists(atPath: backupsRoot.path) {
            NSWorkspace.shared.open(backupsRoot)
        } else {
            NSWorkspace.shared.open(resolvedRoot)
        }
    }

    func chooseRestore() {
        guard !isBusy, !restorePending else { return }
        let panel = NSOpenPanel()
        panel.title = "Restore Lumen Backup"
        panel.message = "Select an extracted Lumen folder, or an encrypted .\(BackupCrypto.fileExtension) file."
        panel.prompt = "Select Backup"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let source = panel.url else { return }

        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: source.path, isDirectory: &isDir)
        let isEncrypted = !isDir.boolValue && BackupCrypto.isEncryptedFile(source)

        var passphrase: String?
        if isEncrypted {
            guard let entered = promptForRestorePassphrase() else { return }
            passphrase = entered
        }

        let alert = NSAlert()
        alert.messageText = "Restore this backup on the next launch?"
        alert.informativeText =
            "After you quit and reopen Lumen, this backup will replace your activity data. Your current data will be preserved beside the live data folder as Lumen Before Restore. Preferences will stay as they are."
        alert.addButton(withTitle: "Prepare Restore")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        activity = .stagingRestore
        let liveDir = store.directory
        let enteredPass = passphrase
        Task {
            defer { activity = .idle }
            do {
                try await Task.detached(priority: .userInitiated) {
                    if let enteredPass {
                        try BackupRestore.stageEncrypted(from: source, passphrase: enteredPass, live: liveDir)
                    } else {
                        try BackupRestore.stage(from: source, live: liveDir)
                    }
                }.value
                restorePending = true
                clearError()
            } catch {
                recordError(error.localizedDescription)
            }
        }
    }

    private func promptForRestorePassphrase() -> String? {
        let alert = NSAlert()
        alert.messageText = "Enter Backup Passphrase"
        alert.informativeText = "This backup is encrypted. Enter the passphrase used when it was created."
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.placeholderString = "Passphrase"
        alert.accessoryView = field
        alert.addButton(withTitle: "Decrypt & Continue")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return field.stringValue
    }

    func cancelPendingRestore() {
        guard !isBusy, restorePending else { return }
        do {
            try BackupRestore.cancelPending(live: store.directory)
            restorePending = false
            clearError()
        } catch {
            recordError(error.localizedDescription)
        }
    }

    private func recordError(_ message: String) {
        lastError = message
        defaults.set(message, forKey: Keys.lastError)
    }

    private func clearError() {
        lastError = nil
        defaults.removeObject(forKey: Keys.lastError)
    }
}

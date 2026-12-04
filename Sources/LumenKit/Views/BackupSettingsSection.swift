import SwiftUI

struct BackupSettingsSection: View {
    @Environment(AppState.self) private var appState
    @State private var showPassphraseSheet = false
    @State private var passphraseDraft = ""
    @State private var passphraseConfirm = ""
    @State private var passphraseError: String?

    var body: some View {
        @Bindable var backups = appState.backups

        Section("Google Drive & Folder Backup") {
            Text(
                "Lumen keeps one up-to-date backup of all your data in your Google Drive folder (or any folder you choose). Live data stays on this Mac."
            )
            .font(.caption)
            .foregroundStyle(.secondary)

            if backups.driveEmail == nil {
                if backups.driveAccounts.isEmpty {
                    Text(
                        "Google Drive for desktop isn’t signed in on this Mac. Install it from google.com/drive/download and sign in, or choose any folder below."
                    )
                    .font(.caption)
                    .foregroundStyle(.orange)
                } else {
                    ForEach(backups.driveAccounts) { account in
                        Button {
                            Task { await backups.useGoogleDrive(account) }
                        } label: {
                            Label("Back up to Google Drive (\(account.email))", systemImage: "icloud.and.arrow.up")
                        }
                        .disabled(backups.isBusy || backups.restorePending)
                    }
                }
            }

            if let folder = backups.folderURL {
                LabeledContent("Saving to") {
                    if let email = backups.driveEmail {
                        Text("Google Drive · \(email) › \(BackupService.folderName)")
                            .font(.caption)
                    } else {
                        Text(folder.appendingPathComponent(BackupService.folderName).path(percentEncoded: false))
                            .font(.caption)
                            .textSelection(.enabled)
                            .lineLimit(2)
                    }
                }
            }

            Toggle("Back up automatically while online", isOn: $backups.automaticEnabled)
                .disabled(backups.folderURL == nil || backups.restorePending)

            Picker("How often", selection: $backups.frequency) {
                ForEach(BackupFrequency.allCases) { Text($0.title).tag($0) }
            }
            .disabled(!backups.automaticEnabled || backups.folderURL == nil)

            if backups.folderURL != nil {
                LabeledContent("Status") { status(backups) }
            }

            // Optional AES-256-GCM Backup Encryption
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Label(
                        backups.encryptionEnabled ? "Backup encryption enabled (AES-256-GCM)" : "Backup encryption off",
                        systemImage: backups.encryptionEnabled ? "lock.shield.fill" : "lock.open"
                    )
                    .foregroundStyle(backups.encryptionEnabled ? .green : .primary)
                    Text(
                        backups.encryptionEnabled
                            ? "Archives are encrypted as .\(BackupCrypto.fileExtension) files using your Keychain passphrase."
                            : "ZIP backups are unencrypted. Enable encryption to protect private browsing history in cloud folders."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer()
                if backups.encryptionEnabled {
                    Button("Change Passphrase…") {
                        passphraseDraft = ""
                        passphraseConfirm = ""
                        passphraseError = nil
                        showPassphraseSheet = true
                    }
                    Button("Disable") {
                        backups.disableEncryption()
                    }
                } else {
                    Button("Set Passphrase…") {
                        passphraseDraft = ""
                        passphraseConfirm = ""
                        passphraseError = nil
                        showPassphraseSheet = true
                    }
                }
            }
            .disabled(backups.isBusy || backups.restorePending)

            if backups.restorePending {
                HStack {
                    Label("Restore ready. Quit and reopen Lumen to apply it.", systemImage: "arrow.clockwise")
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("Cancel Restore") {
                        backups.cancelPendingRestore()
                    }
                    .disabled(backups.isBusy)
                }
            }
            if let error = backups.lastError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
            }

            HStack {
                Button("Choose Folder…") { backups.chooseFolder() }
                Button("Back Up Now") { Task { await backups.backUpNow() } }
                    .disabled(backups.folderURL == nil)
                Button("Show Backup") { backups.revealFolder() }
                    .disabled(backups.folderURL == nil)
            }
            .disabled(backups.isBusy || backups.restorePending)

            Button("Restore from Folder or Encrypted Backup…") { backups.chooseRestore() }
                .disabled(backups.isBusy || backups.restorePending)
        }
        .onAppear { backups.refreshDriveAccounts() }
        .sheet(isPresented: $showPassphraseSheet) {
            VStack(alignment: .leading, spacing: 14) {
                Label("Encrypt backups with a passphrase", systemImage: "lock.shield.fill")
                    .font(.title3.weight(.semibold))
                Text("Your passphrase is saved in macOS Keychain for automatic backups. Keep a copy somewhere safe — Lumen cannot recover encrypted backups without it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                SecureField("Passphrase (min 6 characters)", text: $passphraseDraft)
                    .textFieldStyle(.roundedBorder)
                SecureField("Confirm passphrase", text: $passphraseConfirm)
                    .textFieldStyle(.roundedBorder)
                if let passphraseError {
                    Text(passphraseError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                HStack {
                    Spacer()
                    Button("Cancel") { showPassphraseSheet = false }
                    Button("Save Passphrase") {
                        guard passphraseDraft.count >= 6 else {
                            passphraseError = "Passphrase must be at least 6 characters."
                            return
                        }
                        guard passphraseDraft == passphraseConfirm else {
                            passphraseError = "Passphrases do not match."
                            return
                        }
                        if backups.setEncryptionPassphrase(passphraseDraft) {
                            showPassphraseSheet = false
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(24)
            .frame(width: 400)
        }
    }

    @ViewBuilder
    private func status(_ backups: BackupController) -> some View {
        if backups.isBusy {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(backups.activity.label)
            }
        } else if backups.isWaitingForNetwork {
            Label("Waiting for an internet connection", systemImage: "wifi.slash")
        } else {
            VStack(alignment: .trailing, spacing: 2) {
                if let last = backups.lastBackupAt {
                    Text("Last saved \(last.formatted(.dateTime.month().day().hour().minute()))")
                } else {
                    Text("No backup yet")
                }
                if let next = backups.nextBackupAt, next > .now {
                    Text("Next \(next.formatted(.relative(presentation: .named)))")
                        .foregroundStyle(.secondary)
                } else if !backups.automaticEnabled {
                    Text("Automatic backups off").foregroundStyle(.secondary)
                }
            }
        }
    }
}

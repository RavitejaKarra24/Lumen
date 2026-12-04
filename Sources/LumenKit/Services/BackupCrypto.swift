import CryptoKit
import Foundation
import Security

enum BackupCryptoError: LocalizedError {
    case invalidPassphrase
    case invalidFormat
    case keyDerivationFailed
    case decryptionFailed

    var errorDescription: String? {
        switch self {
        case .invalidPassphrase:
            "Enter a backup passphrase (at least 6 characters)."
        case .invalidFormat:
            "This file is not a valid encrypted Lumen backup."
        case .keyDerivationFailed:
            "Could not derive an encryption key."
        case .decryptionFailed:
            "Could not decrypt this backup — check the passphrase and try again."
        }
    }
}

/// Authenticated AES-256-GCM encryption for Lumen backup archives using PBKDF2-SHA256.
/// Format: [9-byte magic "LUMENENC1"][16-byte salt][AES.GCM.SealedBox.combined (12B nonce + ciphertext + 16B tag)].
enum BackupCrypto {
    static let fileExtension = "lumenbackup"
    private static let magic = Data("LUMENENC1".utf8)
    private static let saltLength = 16
    private static let iterations = 60_000
    private static let keychainService = "com.lumen.backup.passphrase"
    private static let keychainAccount = "default"

    static func encrypt(_ plaintext: Data, passphrase: String) throws -> Data {
        let trimmed = passphrase.trimmingCharacters(in: .newlines)
        guard trimmed.count >= 6 else { throw BackupCryptoError.invalidPassphrase }

        var salt = Data(count: saltLength)
        let status = salt.withUnsafeMutableBytes { buf in
            SecRandomCopyBytes(kSecRandomDefault, saltLength, buf.baseAddress!)
        }
        guard status == errSecSuccess else { throw BackupCryptoError.keyDerivationFailed }

        let key = try deriveKey(passphrase: trimmed, salt: salt)
        let sealed = try AES.GCM.seal(plaintext, using: key)
        guard let combined = sealed.combined else { throw BackupCryptoError.keyDerivationFailed }

        var output = Data(capacity: magic.count + saltLength + combined.count)
        output.append(magic)
        output.append(salt)
        output.append(combined)
        return output
    }

    static func decrypt(_ ciphertext: Data, passphrase: String) throws -> Data {
        let headerLength = magic.count + saltLength
        guard ciphertext.count > headerLength + 28 else { throw BackupCryptoError.invalidFormat }
        let prefix = ciphertext.prefix(magic.count)
        guard prefix == magic else { throw BackupCryptoError.invalidFormat }

        let salt = ciphertext.subdata(in: magic.count..<headerLength)
        let combined = ciphertext.subdata(in: headerLength..<ciphertext.count)
        let key = try deriveKey(passphrase: passphrase.trimmingCharacters(in: .newlines), salt: salt)

        do {
            let box = try AES.GCM.SealedBox(combined: combined)
            return try AES.GCM.open(box, using: key)
        } catch {
            throw BackupCryptoError.decryptionFailed
        }
    }

    static func isEncryptedFile(_ url: URL) -> Bool {
        if url.pathExtension.lowercased() == fileExtension { return true }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: magic.count)) ?? Data()
        return head == magic
    }

    /// RFC 2898 PBKDF2-HMAC-SHA256 (32-byte key) built on CryptoKit's hardware-backed HMAC.
    private static func deriveKey(passphrase: String, salt: Data) throws -> SymmetricKey {
        let passwordKey = SymmetricKey(data: Data(passphrase.utf8))
        var saltWithBlockIndex = salt
        saltWithBlockIndex.append(contentsOf: [0, 0, 0, 1]) // Big-endian block index 1

        var u = Data(HMAC<SHA256>.authenticationCode(for: saltWithBlockIndex, using: passwordKey))
        var derived = u
        if iterations > 1 {
            for _ in 2...iterations {
                u = Data(HMAC<SHA256>.authenticationCode(for: u, using: passwordKey))
                for i in 0..<derived.count {
                    derived[i] ^= u[i]
                }
            }
        }
        return SymmetricKey(data: derived)
    }

    // MARK: - Keychain persistence for automatic encrypted backups

    static func savePassphrase(_ passphrase: String, service: String = keychainService) -> Bool {
        guard let data = passphrase.data(using: .utf8) else { return false }
        deletePassphrase(service: service)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: keychainAccount,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    static func loadPassphrase(service: String = keychainService) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func deletePassphrase(service: String = keychainService) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: keychainAccount,
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

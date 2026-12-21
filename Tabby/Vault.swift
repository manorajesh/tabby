import CryptoKit
import Foundation
import Security

/// The key that opens tabby's files in the shared container (see `Sealed`). It lives in the login
/// keychain as an item only tabby may read: macOS asks the user before giving it to anything else.
nonisolated final class Vault: Sendable {
    let key: Sealed.PrivateKey

    init(key: Sealed.PrivateKey) { self.key = key }

    /// The stored key, or a new one, with its public half put where the extension's handler
    /// finds it. If the keychain can't be used, a key that lasts until tabby quits: the files
    /// are written again by the next Safari session.
    static func load() -> Vault {
        let vault = Vault(key: storedKey() ?? Sealed.PrivateKey())
        vault.publish()
        return vault
    }

    /// Writes the public key if the file is missing or isn't this key's (a new key, or a file
    /// something else replaced). True if it had to.
    @discardableResult
    func publish() -> Bool {
        guard let file = Sealed.publicKeyFile else { return false }
        let data = key.publicKey.rawRepresentation
        if (try? Data(contentsOf: file)) == data { return false }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        do { try data.write(to: file, options: .atomic) } catch {
            log.error("public key: \(error.localizedDescription, privacy: .public)")
        }
        return true
    }

    func open(_ data: Data) -> Data? { try? Sealed.open(data, with: key) }
    func seal(_ data: Data) -> Data? { try? Sealed.seal(data, to: key.publicKey) }

    /// The contents of a file in the container. A file from before tabby encrypted them is
    /// sealed in place; one this key can't open (sealed to a key since lost) is deleted.
    func read(_ file: URL) -> Data? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        if Sealed.isSealed(data) {
            if let opened = open(data) { return opened }
            try? FileManager.default.removeItem(at: file)
            return nil
        }
        if let sealed = seal(data) { try? sealed.write(to: file, options: .atomic) }
        return data
    }

    // MARK: Keychain

    private static let service = "dev.mano.tabby.container-key"
    private static let account = "key"

    private static func storedKey() -> Sealed.PrivateKey? {
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service,
                                      kSecAttrAccount: account]
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query.merging([kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]) { $1 } as CFDictionary, &found)
        if status == errSecSuccess, let data = found as? Data, let key = try? Sealed.PrivateKey(rawRepresentation: data) {
            return key
        }
        guard status == errSecItemNotFound else {
            // Locked, or the user said no: don't replace the stored key, carry on with a temporary one.
            log.error("container key: keychain status \(status)")
            return nil
        }
        let key = Sealed.PrivateKey()
        let added = SecItemAdd(query.merging([kSecValueData: key.rawRepresentation,
                                              kSecAttrLabel: "tabby container key",
                                              kSecAttrSynchronizable: false]) { $1 } as CFDictionary, nil)
        if added != errSecSuccess { log.error("container key: couldn't store, status \(added)") }
        return key
    }
}

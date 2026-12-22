import CryptoKit
import Foundation
import Security

/// The key that opens tabby's files in the shared container (see `Sealed`). It lives in the login
/// keychain as an item only tabby may read: macOS asks the user before giving it to anything else.
nonisolated final class Vault: Sendable {
    let key: Sealed.PrivateKey

    init(key: Sealed.PrivateKey) { self.key = key }

    /// The stored key, or a new one. If the keychain can't be used, a key that lasts until tabby
    /// quits: the files are written again by the next Safari session.
    static func load() -> Vault {
        if let old = Sealed.oldPublicKeyFile { try? FileManager.default.removeItem(at: old) }
        return Vault(key: storedKey() ?? Sealed.PrivateKey())
    }

    /// What the extension's handler needs, sent to it through Safari and never written to disk:
    /// the public key it seals files to, and the key it names icon files with.
    var handlerKeys: [String: String] {
        ["key": key.publicKey.rawRepresentation.base64EncodedString(),
         "names": iconNamesKey.withUnsafeBytes { Data($0) }.base64EncodedString()]
    }

    var iconNamesKey: SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: key.rawRepresentation),
                               info: Data("dev.mano.tabby icon names v1".utf8), outputByteCount: 32)
    }

    /// `data` sealed as the contents of `file`.
    func seal(_ data: Data, for file: URL) -> Data? { try? Sealed.seal(data, to: key.publicKey, as: Sealed.name(of: file)) }

    /// The contents of a file in the container, if it was sealed to this key under that file's
    /// name. Anything else doesn't belong there and is deleted: a file that isn't sealed, one
    /// sealed to a key since lost, one moved from another name. With `old`, a file 1.11 sealed
    /// is read too, and sealed again under its name.
    func read(_ file: URL, old: Bool = false, unopenable: (() -> Void)? = nil) -> Data? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        if Sealed.isSealed(data), let opened = try? Sealed.open(data, with: key, as: Sealed.name(of: file)) { return opened }
        if old, Sealed.isOld(data), let opened = try? Sealed.openOld(data, with: key) {
            if let sealed = seal(opened, for: file) { try? sealed.write(to: file, options: .atomic) }
            return opened
        }
        try? FileManager.default.removeItem(at: file)
        if Sealed.isSealed(data) || Sealed.isOld(data) { unopenable?() }
        return nil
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

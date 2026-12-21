import CryptoKit
import Foundation

/// What tabby keeps in the shared container (tab titles and addresses, page thumbnails, site
/// icons) is encrypted, so no other app can read which pages are open by reading the files.
///
/// The Safari extension's handler only ever writes: it seals each file to tabby's public key,
/// which sits beside the files. Only tabby.app has the private key, in the login keychain, where
/// macOS lets no other app read it without asking. Nothing in the container can open the files.
nonisolated enum Sealed {
    typealias PublicKey = Curve25519.KeyAgreement.PublicKey
    typealias PrivateKey = Curve25519.KeyAgreement.PrivateKey

    /// The first bytes of a sealed file; the sender's ephemeral key and the ciphertext follow.
    static let magic = Data("TBY1".utf8)
    private static let suite = HPKE.Ciphersuite.Curve25519_SHA256_ChachaPoly
    private static let info = Data("dev.mano.tabby container v1".utf8)
    private static let keyLength = 32

    static func isSealed(_ data: Data) -> Bool { data.starts(with: magic) }

    static func seal(_ data: Data, to key: PublicKey) throws -> Data {
        var sender = try HPKE.Sender(recipientKey: key, ciphersuite: suite, info: info)
        let sealed = try sender.seal(data)
        return magic + sender.encapsulatedKey + sealed
    }

    static func open(_ data: Data, with key: PrivateKey) throws -> Data {
        guard isSealed(data), data.count >= magic.count + keyLength else { throw CryptoKitError.incorrectParameterSize }
        let start = data.startIndex + magic.count
        var recipient = try HPKE.Recipient(privateKey: key, ciphersuite: suite, info: info,
                                           encapsulatedKey: data[start..<start + keyLength])
        return try recipient.open(data[(start + keyLength)...])
    }

    /// tabby's public key, which the handler seals to. Not a secret.
    static var publicKeyFile: URL? { Shared.container?.appending(path: "key.pub", directoryHint: .notDirectory) }

    static func publicKey() -> PublicKey? {
        guard let file = publicKeyFile, let data = try? Data(contentsOf: file) else { return nil }
        return try? PublicKey(rawRepresentation: data)
    }
}

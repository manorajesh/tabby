import AppKit
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// What tabby keeps in the shared container (tab titles and addresses, page thumbnails, site
/// icons) is encrypted, so no other app can read which pages are open by reading the files.
///
/// The Safari extension's handler only ever writes: it seals each file to tabby's public key.
/// Only tabby.app has the private key, in the login keychain, where macOS lets no other app read
/// it without asking. The public key isn't kept on disk either, where something could swap it for
/// its own or seal files of its own making: tabby hands it to the handler through Safari (app to
/// extension to handler), a route only tabby can send on, and the handler holds it in memory.
/// Each file is sealed under its own name, so one can't be put in another's place, and tabby
/// reads nothing from the container that isn't sealed.
nonisolated enum Sealed {
    typealias PublicKey = Curve25519.KeyAgreement.PublicKey
    typealias PrivateKey = Curve25519.KeyAgreement.PrivateKey

    /// The first bytes of a sealed file; the sender's ephemeral key and the ciphertext follow.
    static let magic = Data("TBY2".utf8)
    /// 1.11's files, sealed without their names.
    static let oldMagic = Data("TBY1".utf8)
    private static let suite = HPKE.Ciphersuite.Curve25519_SHA256_ChachaPoly
    private static let info = Data("dev.mano.tabby container v1".utf8)
    private static let keyLength = 32

    static func isSealed(_ data: Data) -> Bool { data.starts(with: magic) }
    static func isOld(_ data: Data) -> Bool { data.starts(with: oldMagic) }

    /// What a file is sealed as: its folder and name ("thumbs/default_12.jpg").
    static func name(of file: URL) -> String {
        file.deletingLastPathComponent().lastPathComponent + "/" + file.lastPathComponent
    }

    static func seal(_ data: Data, to key: PublicKey, as name: String) throws -> Data {
        var sender = try HPKE.Sender(recipientKey: key, ciphersuite: suite, info: info)
        let sealed = try sender.seal(data, authenticating: Data(name.utf8))
        return magic + sender.encapsulatedKey + sealed
    }

    static func open(_ data: Data, with key: PrivateKey, as name: String) throws -> Data {
        guard isSealed(data) else { throw CryptoKitError.incorrectParameterSize }
        var (recipient, sealed) = try recipient(data, key)
        return try recipient.open(sealed, authenticating: Data(name.utf8))
    }

    /// Opens a file 1.11 sealed.
    static func openOld(_ data: Data, with key: PrivateKey) throws -> Data {
        guard isOld(data) else { throw CryptoKitError.incorrectParameterSize }
        var (recipient, sealed) = try recipient(data, key)
        return try recipient.open(sealed)
    }

    private static func recipient(_ data: Data, _ key: PrivateKey) throws -> (HPKE.Recipient, Data) {
        guard data.count >= magic.count + keyLength else { throw CryptoKitError.incorrectParameterSize }
        let start = data.startIndex + magic.count
        let recipient = try HPKE.Recipient(privateKey: key, ciphersuite: suite, info: info,
                                           encapsulatedKey: data[start..<start + keyLength])
        return (recipient, data[(start + keyLength)...])
    }

    /// Where 1.10's first encrypted builds kept the public key; removed at launch.
    static var oldPublicKeyFile: URL? { Shared.container?.appending(path: "key.pub", directoryHint: .notDirectory) }

    /// The name of a site icon's file: a keyed hash of its address, so the names say nothing
    /// about the sites (a plain hash would confirm a guess).
    static func iconName(_ url: String, key: SymmetricKey) -> String {
        HMAC<SHA256>.authenticationCode(for: Data(url.utf8), using: key).prefix(12).map { String(format: "%02x", $0) }.joined()
    }
}

/// A site chooses its icon's bytes, in any format macOS can read. The extension's handler, which
/// is sandboxed, draws the icon and keeps a small PNG of its own making; tabby.app, which isn't,
/// only ever reads those.
nonisolated enum IconImage {
    static let maxPixels = 128
    private static let pngStart = Data([0x89, 0x50, 0x4E, 0x47])
    private static let jpegStart = Data([0xFF, 0xD8, 0xFF])

    static func isPNG(_ data: Data) -> Bool { data.starts(with: pngStart) }
    static func isJPEG(_ data: Data) -> Bool { data.starts(with: jpegStart) }

    /// `data` drawn at up to `maxPixels` and written again as a PNG; nil if it isn't an image.
    static func png(from data: Data) -> Data? {
        guard let image = NSImage(data: data), image.isValid, image.size.width > 0, image.size.height > 0 else { return nil }
        // The largest size the icon has, up to the limit (an .ico holds several).
        let largest = image.representations.map { max($0.pixelsWide, $0.pixelsHigh) }.max() ?? 0
        let side = CGFloat(min(maxPixels, max(largest, 64)))
        let scale = side / max(image.size.width, image.size.height)
        let width = max(1, Int((image.size.width * scale).rounded())), height = max(1, Int((image.size.height * scale).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        var rect = CGRect(x: 0, y: 0, width: width, height: height)
        guard let drawn = image.cgImage(forProposedRect: &rect, context: nil, hints: [.interpolation: NSImageInterpolation.high.rawValue])
        else { return nil }
        context.interpolationQuality = .high
        context.draw(drawn, in: CGRect(x: 0, y: 0, width: width, height: height))
        let out = NSMutableData()
        guard let result = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, result, nil)
        return CGImageDestinationFinalize(destination) ? out as Data : nil
    }
}

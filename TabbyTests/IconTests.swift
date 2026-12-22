import AppKit
import ImageIO
import Testing
@testable import tabby

/// A site picks its icon's bytes, so the size is checked before anything is decoded.
@MainActor struct IconTests {
    private func picture(_ width: Int, _ height: Int, _ color: NSColor = .red) throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(color.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(context.makeImage())
    }

    private func file(_ type: String, _ images: [CGImage], _ properties: [CFString: Any] = [:]) throws -> Data {
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, type as CFString, images.count, nil))
        for image in images { CGImageDestinationAddImage(destination, image, properties as CFDictionary) }
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// An .ico of PNGs, each listed as `listed` pixels wide, whatever it really is.
    private func ico(_ entries: [(listed: UInt8, png: Data)]) -> Data {
        func bytes<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        var header = bytes(UInt16(0)) + bytes(UInt16(1)) + bytes(UInt16(entries.count)), body = Data()
        for (listed, png) in entries {
            header += Data([listed, listed, 0, 0]) + bytes(UInt16(1)) + bytes(UInt16(32))
            header += bytes(UInt32(png.count)) + bytes(UInt32(6 + 16 * entries.count + body.count))
            body += png
        }
        return header + body
    }

    private func drawn(_ data: Data) throws -> NSBitmapImageRep {
        let png = try #require(IconImage.png(from: data))
        return try #require(NSBitmapImageRep(data: png))
    }

    @Test(arguments: [(16, 16, 64, 64), (100, 100, 100, 100), (180, 180, 128, 128), (512, 256, 128, 64), (2048, 2048, 128, 128)])
    func sizes(_ width: Int, _ height: Int, _ drawnWidth: Int, _ drawnHeight: Int) throws {
        let icon = try drawn(try file("public.png", [picture(width, height)]))
        #expect(icon.pixelsWide == drawnWidth && icon.pixelsHigh == drawnHeight)
    }

    @Test func tooLargeIsRefused() throws {
        #expect(IconImage.png(from: try file("public.png", [picture(2049, 16)])) == nil)
        #expect(IconImage.png(from: try file("public.png", [picture(16, 9000)])) == nil)
        // An .ico that says its picture is small.
        #expect(IconImage.png(from: ico([(16, try file("public.png", [picture(3000, 3000)]))])) == nil)
    }

    @Test func theLargestWithinTheLimitIsDrawn() throws {
        let icon = try drawn(ico([(16, try file("public.png", [picture(16, 16)])),
                                  (48, try file("public.png", [picture(48, 48, .green)])),
                                  (0, try file("public.png", [picture(3000, 3000, .blue)]))]))
        #expect(icon.pixelsWide == 64)
        let color = try #require(icon.colorAt(x: 32, y: 32)?.usingColorSpace(.sRGB))
        #expect(color.greenComponent > 0.9 && color.redComponent < 0.5 && color.blueComponent < 0.5)
    }

    @Test func photosAreTheRightWayUp() throws {
        let icon = try drawn(try file("public.jpeg", [picture(60, 30)], [kCGImagePropertyOrientation: 6]))
        #expect(icon.pixelsWide == 32 && icon.pixelsHigh == 64)
    }

    @Test func svgIsDrawn() throws {
        let svg = "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 10 10'><rect width='10' height='10' fill='red'/></svg>"
        let icon = try drawn(Data(svg.utf8))
        #expect(icon.pixelsWide == 64 && icon.pixelsHigh == 64)
        #expect(try #require(icon.colorAt(x: 32, y: 32)?.usingColorSpace(.sRGB)).redComponent > 0.9)
    }

    @Test func otherFilesAreNot() {
        #expect(IconImage.png(from: Data()) == nil)
        #expect(IconImage.png(from: Data("<html>not an image</html>".utf8)) == nil)
    }
}

/// The handler's rule for sites without thumbnails: the same cases as history.test.js has for the
/// extension's, which hands over the list already in this form.
struct SiteListTests {
    private let sites = ["nas.example.com", "example.org", "xn--bcher-kva.example", "[::1]"]

    @Test(arguments: ["nas.example.com:5001", "example.org.", "mail.example.org", "EXAMPLE.org",
                      "xn--bcher-kva.example", "xn--bcher-kva.example:8443", "[::1]", "[::1]:3000"])
    func listed(_ host: String) { #expect(SiteList.covers(host, sites)) }

    @Test(arguments: ["example.com", "notexample.org", "example.org.evil.example", ""])
    func notListed(_ host: String) { #expect(!SiteList.covers(host, sites)) }
}

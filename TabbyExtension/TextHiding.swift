import CoreGraphics
import ImageIO
import Vision

/// Hides the words in a picture of a page: each run of text is painted over with a bar in the
/// text's own colour, as a wireframe would show it. Layout, pictures and colours stay, so tabs can
/// be told apart, and nothing written on the page reaches the disk. Done on this Mac by Vision.
nonisolated enum TextHiding {
    /// The text finder goes by how tall text is in pixels, so the page is read at no less than
    /// this many times the thumbnail's size: there, any text still legible in the thumbnail is
    /// found. A Retina display's picture is that large already; a plain display's is half as
    /// large, and read as it came (or at the thumbnail's size) ordinary text is missed. Measured,
    /// not guessed: at 4 times, text is left that can be read back.
    static let readingScale = 4.5

    /// `image` (a thumbnail of `source`) with its text painted over, or nil if the text couldn't
    /// be looked for (then no picture is kept at all).
    static func hidingText(in image: CGImage, from source: CGImageSource) -> CGImage? {
        let side = Int((Double(max(image.width, image.height)) * readingScale).rounded())
        guard let page = page(from: source, atLeast: side), let boxes = textBoxes(in: page) else { return nil }
        return painting(over: boxes, in: image)
    }

    /// The picture in `source` for the text finder: as it came if its longer side is about `side`
    /// pixels or more, otherwise drawn that large.
    ///
    /// Either way the finder is handed a JPEG to decode itself, never pixels already drawn: it
    /// works through a JPEG in a third of the memory (93 MB at its peak against 290 MB for the
    /// same page), which is also why a larger picture isn't made smaller first.
    static func page(from source: CGImageSource, atLeast side: Int) -> CGImage? {
        guard let full = CGImageSourceCreateImageAtIndex(source, 0, nil), full.width > 0, full.height > 0 else { return nil }
        let longest = max(full.width, full.height)
        if Double(longest) >= Double(side) * 0.9 { return full }
        let scale = Double(side) / Double(longest)
        let width = Int((Double(full.width) * scale).rounded()), height = Int((Double(full.height) * scale).rounded())
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .medium
        context.draw(full, in: CGRect(x: 0, y: 0, width: width, height: height))
        let jpeg = NSMutableData()
        guard let drawn = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(jpeg, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, drawn, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(destination), let larger = CGImageSourceCreateWithData(jpeg, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(larger, 0, nil)
    }

    /// Where the text is in `source`, in unit space from the bottom left; nil if it couldn't be looked for.
    static func textBoxes(in source: CGImage) -> [CGRect]? {
        let request = VNDetectTextRectanglesRequest()
        request.reportCharacterBoxes = false
        do { try VNImageRequestHandler(cgImage: source, options: [:]).perform([request]) } catch { return nil }
        return (request.results ?? []).map(\.boundingBox)
    }

    static func painting(over boxes: [CGRect], in image: CGImage) -> CGImage? {
        let width = image.width, height = image.height
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let pixels = context.data?.bindMemory(to: UInt8.self, capacity: width * height * 4) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        // Vision's boxes are in unit space from the bottom left, as the context draws; the bitmap's
        // rows run from the top.
        struct Bar { var rect: CGRect; var page: CGColor; var ink: CGColor }
        var bars: [Bar] = []
        for box in boxes {
            let rect = CGRect(x: box.minX * CGFloat(width), y: box.minY * CGFloat(height),
                              width: box.width * CGFloat(width), height: box.height * CGFloat(height))
                // A little wider than found: a leading minus or a trailing full stop is often left out.
                .insetBy(dx: -max(2, box.height * CGFloat(height) * 0.6), dy: -1.5)
                .intersection(CGRect(x: 0, y: 0, width: width, height: height)).integral
            guard rect.width >= 2, rect.height >= 2 else { continue }
            let x0 = Int(rect.minX), x1 = Int(rect.maxX) - 1
            let top = height - Int(rect.maxY), bottom = height - Int(rect.minY) - 1
            func pixel(_ x: Int, _ y: Int) -> (Double, Double, Double) {
                let p = pixels + (y * width + x) * 4
                return (Double(p[0]), Double(p[1]), Double(p[2]))
            }
            // The page behind the text: the box's outline. The text: what differs most from it.
            var page = (0.0, 0.0, 0.0), n = 0.0
            for x in stride(from: x0, through: x1, by: 2) {
                for y in [top, bottom] { let c = pixel(x, y); page.0 += c.0; page.1 += c.1; page.2 += c.2; n += 1 }
            }
            page = (page.0 / n, page.1 / n, page.2 / n)
            var ink = (0.0, 0.0, 0.0), weight = 0.0
            for y in stride(from: top, through: bottom, by: 1) {
                for x in stride(from: x0, through: x1, by: 2) {
                    let c = pixel(x, y)
                    let d = abs(c.0 - page.0) + abs(c.1 - page.1) + abs(c.2 - page.2)
                    let w = d * d
                    ink.0 += c.0 * w; ink.1 += c.1 * w; ink.2 += c.2 * w; weight += w
                }
            }
            if weight > 0 { ink = (ink.0 / weight, ink.1 / weight, ink.2 / weight) } else { ink = page }
            func color(_ c: (Double, Double, Double), alpha: CGFloat = 1) -> CGColor {
                CGColor(srgbRed: c.0 / 255, green: c.1 / 255, blue: c.2 / 255, alpha: alpha)
            }
            bars.append(Bar(rect: rect, page: color(page), ink: color(ink, alpha: 0.42)))
        }
        // Every box is covered before any bar is drawn: boxes overlap.
        for bar in bars {
            context.setFillColor(bar.page)
            context.fill(bar.rect)
        }
        for bar in bars {
            let thickness = max(2, (bar.rect.height * 0.5).rounded())
            let line = CGRect(x: bar.rect.minX + 1, y: bar.rect.midY - thickness / 2,
                              width: max(2, bar.rect.width - 2), height: thickness)
            context.setFillColor(bar.ink)
            context.addPath(CGPath(roundedRect: line, cornerWidth: min(thickness, line.width) / 2,
                                   cornerHeight: thickness / 2, transform: nil))
            context.fillPath()
        }
        return context.makeImage()
    }
}

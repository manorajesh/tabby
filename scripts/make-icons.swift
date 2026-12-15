// Builds every Tabby icon (app, menu bar, Safari extension, README) from one vector drawing of
// the cat. Run from the repo root: swift scripts/make-icons.swift
import AppKit

let fm = FileManager.default

// MARK: - The drawing

/// Coordinates are in the sketch's own space (664×670, y down), traced by hand.
enum Cat {
    /// Open strokes. Interior points become softly rounded corners.
    static let strokes: [[CGPoint]] = [
        // Head: left ear, top, right ear.
        [p(193, 257), p(189, 190), p(191, 168), p(250, 167), p(286, 196), p(292, 225),
         p(369, 209), p(404, 209), p(430, 242), p(492, 219), p(523, 217), p(524, 270), p(511, 293)],
        // Whiskers, left.
        [p(140, 326), p(210, 330)],
        [p(127, 412), p(190, 390), p(213, 378)],
        // Whiskers, right.
        [p(477, 374), p(527, 403)],
        [p(462, 420), p(502, 466)],
        // Mouth.
        [p(231, 432), p(296, 466), p(322, 476), p(417, 476)],
    ]
    /// Eyes: centre and radius.
    static let dots: [(CGPoint, CGFloat)] = [(p(291, 337), 17), (p(397, 343), 19)]
    static let lineWidth: CGFloat = 30
    /// How far before a corner the line starts to bend.
    static let cornerReach: CGFloat = 16

    static func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }

    /// Ink bounds, stroke width included.
    static let bounds: CGRect = {
        var r = CGRect.null
        for s in strokes { for q in s { r = r.union(CGRect(x: q.x, y: q.y, width: 0, height: 0)) } }
        for (c, rad) in dots { r = r.union(CGRect(x: c.x - rad, y: c.y - rad, width: 2 * rad, height: 2 * rad)) }
        return r.insetBy(dx: -lineWidth / 2, dy: -lineWidth / 2)
    }()

    /// What the eye reads as the cat's centre: the point between its eyes (the left whiskers
    /// reach further than the right ones, so the plain bounding box sits too far right).
    static let visualCentreX: CGFloat = (dots[0].0.x + dots[1].0.x) / 2

    /// The ink bounds widened to be symmetric about `visualCentreX`. Everything fits and centres
    /// this rect, so the cat looks centred and still never touches the edge.
    static let frame: CGRect = {
        let half = max(visualCentreX - bounds.minX, bounds.maxX - visualCentreX)
        return CGRect(x: visualCentreX - half, y: bounds.minY, width: 2 * half, height: bounds.height)
    }()

    /// One stroke as path segments: straight runs joined by quadratic bends at each corner.
    enum Segment { case move(CGPoint), line(CGPoint), quad(CGPoint, CGPoint) }
    static func segments(_ pts: [CGPoint]) -> [Segment] {
        guard pts.count > 1 else { return [] }
        func toward(_ a: CGPoint, _ b: CGPoint, _ d: CGFloat) -> CGPoint {
            let len = hypot(b.x - a.x, b.y - a.y)
            let t = min(d, len / 2) / max(len, 0.001)
            return CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
        }
        var out: [Segment] = [.move(pts[0])]
        for i in 1..<pts.count - 1 {
            out.append(.line(toward(pts[i], pts[i - 1], cornerReach)))
            out.append(.quad(pts[i], toward(pts[i], pts[i + 1], cornerReach)))
        }
        out.append(.line(pts[pts.count - 1]))
        return out
    }

    /// Draws into `ctx` (y-up), fitting the ink bounds into `box`.
    static func draw(in ctx: CGContext, box: CGRect, color: CGColor, widthScale: CGFloat = 1) {
        let s = min(box.width / frame.width, box.height / frame.height)
        let ox = box.midX - frame.midX * s, oy = box.midY + frame.midY * s
        func map(_ q: CGPoint) -> CGPoint { CGPoint(x: ox + q.x * s, y: oy - q.y * s) }
        ctx.saveGState()
        ctx.setStrokeColor(color); ctx.setFillColor(color)
        ctx.setLineWidth(lineWidth * s * widthScale)
        ctx.setLineCap(.round); ctx.setLineJoin(.round)
        for stroke in strokes {
            for seg in segments(stroke) {
                switch seg {
                case .move(let a): ctx.move(to: map(a))
                case .line(let a): ctx.addLine(to: map(a))
                case .quad(let c, let a): ctx.addQuadCurve(to: map(a), control: map(c))
                }
            }
            ctx.strokePath()
        }
        for (c, r) in dots {
            let m = map(c), rr = r * s * widthScale.squareRoot()
            ctx.fillEllipse(in: CGRect(x: m.x - rr, y: m.y - rr, width: 2 * rr, height: 2 * rr))
        }
        ctx.restoreGState()
    }

    /// The same drawing as an SVG document, fitted into `box` of a `canvas`-sized view (y down).
    /// The strokes are converted to filled outlines: some icon renderers (the legacy .icns that
    /// the About panel and Safari's extension list use) fill open stroked paths solid.
    static func svg(canvas: CGFloat, box: CGRect) -> String {
        let s = min(box.width / frame.width, box.height / frame.height)
        let ox = box.midX - frame.midX * s, oy = box.midY - frame.midY * s
        func map(_ q: CGPoint) -> CGPoint { CGPoint(x: ox + q.x * s, y: oy + q.y * s) }

        let ink = CGMutablePath()
        for stroke in strokes {
            let line = CGMutablePath()
            for seg in segments(stroke) {
                switch seg {
                case .move(let a): line.move(to: map(a))
                case .line(let a): line.addLine(to: map(a))
                case .quad(let c, let a): line.addQuadCurve(to: map(a), control: map(c))
                }
            }
            ink.addPath(line.copy(strokingWithWidth: lineWidth * s, lineCap: .round, lineJoin: .round, miterLimit: 10))
        }
        for (c, r) in dots {
            let m = map(c)
            ink.addEllipse(in: CGRect(x: m.x - r * s, y: m.y - r * s, width: 2 * r * s, height: 2 * r * s))
        }

        func f(_ v: CGFloat) -> String { String(format: "%.2f", v) }
        func pt(_ q: CGPoint) -> String { "\(f(q.x)) \(f(q.y))" }
        var d = ""
        ink.applyWithBlock { element in
            let e = element.pointee, p = e.points
            switch e.type {
            case .moveToPoint: d += "M\(pt(p[0]))"
            case .addLineToPoint: d += "L\(pt(p[0]))"
            case .addQuadCurveToPoint: d += "Q\(pt(p[0])) \(pt(p[1]))"
            case .addCurveToPoint: d += "C\(pt(p[0])) \(pt(p[1])) \(pt(p[2]))"
            case .closeSubpath: d += "Z"
            @unknown default: break
            }
        }
        let w = f(canvas)
        return """
        <svg xmlns="http://www.w3.org/2000/svg" width="\(w)" height="\(w)" viewBox="0 0 \(w) \(w)">
          <path d="\(d)" fill="#000"/>
        </svg>

        """
    }
}

// MARK: - Output helpers

func render(_ size: CGSize, _ draw: (CGContext) -> Void) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    draw(NSGraphicsContext.current!.cgContext)
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

func write(_ rep: NSBitmapImageRep, _ path: String) {
    try! fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}

/// A box of `widthFraction` of the canvas, centred, with the drawing's aspect ratio.
func centredBox(canvas: CGFloat, widthFraction: CGFloat) -> CGRect {
    let w = canvas * widthFraction
    let h = w * Cat.frame.height / Cat.frame.width
    return CGRect(x: (canvas - w) / 2, y: (canvas - h) / 2, width: w, height: h)
}

// MARK: 1. Icon Composer document: the cat as a flat vector layer, blue on cream. Glass lighting
// (specular rim, shadow) is off for it: on thin open strokes it reads as a blurry halo.
// Every appearance uses the same colours so the app, the extension and the README all match.

let cream = "srgb:0.98039,0.94510,0.90196,1.00000"   // #FAF1E6
let blue = "srgb:0.13333,0.34902,0.72941,1.00000"    // #2259BA

let iconDir = "Tabby/AppIcon.icon"
try? fm.removeItem(atPath: "\(iconDir)/Assets")
try! fm.createDirectory(atPath: "\(iconDir)/Assets", withIntermediateDirectories: true)
try! Cat.svg(canvas: 1024, box: centredBox(canvas: 1024, widthFraction: 0.64))
    .write(toFile: "\(iconDir)/Assets/cat.svg", atomically: true, encoding: .utf8)
// Dark mode replaces the document's fill with its own dark backdrop; a full-bleed layer keeps it cream.
try! """
<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024"><rect width="1024" height="1024" fill="#000"/></svg>

""".write(toFile: "\(iconDir)/Assets/background.svg", atomically: true, encoding: .utf8)
try! """
{
  "fill" : {
    "solid" : "\(cream)"
  },
  "groups" : [
    {
      "layers" : [
        {
          "fill" : {
            "solid" : "\(blue)"
          },
          "fill-specializations" : [
            { "appearance" : "dark", "value" : { "solid" : "\(blue)" } }
          ],
          "image-name" : "cat.svg",
          "name" : "cat"
        }
      ],
      "lighting" : "individual",
      "shadow" : {
        "kind" : "none",
        "opacity" : 0.5
      },
      "specular" : false,
      "translucency" : {
        "enabled" : false,
        "value" : 0.5
      }
    },
    {
      "layers" : [
        {
          "fill" : {
            "solid" : "\(cream)"
          },
          "fill-specializations" : [
            { "appearance" : "dark", "value" : { "solid" : "\(cream)" } }
          ],
          "image-name" : "background.svg",
          "name" : "background"
        }
      ],
      "lighting" : "individual",
      "shadow" : {
        "kind" : "none",
        "opacity" : 0.5
      },
      "specular" : false,
      "translucency" : {
        "enabled" : false,
        "value" : 0.5
      }
    }
  ],
  "supported-platforms" : {
    "squares" : [
      "macOS"
    ]
  }
}
""".write(toFile: "\(iconDir)/icon.json", atomically: true, encoding: .utf8)

// MARK: 2. Menu bar template image (black + alpha; AppKit tints it), 22×16 pt.
// The ink is fitted inside a padded box so nothing touches the canvas edge.

let menuDir = "Tabby/Assets.xcassets/MenuBarIcon.imageset"
try? fm.removeItem(atPath: "\(menuDir)/menubar@3x.png")
for scale in [1, 2] {
    let s = CGFloat(scale)
    let rep = render(CGSize(width: 22 * s, height: 16 * s)) { ctx in
        ctx.interpolationQuality = .high
        ctx.setShouldAntialias(true)
        // Slightly heavier strokes so the glyph matches system menu bar icons.
        Cat.draw(in: ctx, box: CGRect(x: 1 * s, y: 1 * s, width: 20 * s, height: 14 * s),
                 color: .black, widthScale: 1.15)
    }
    write(rep, "\(menuDir)/menubar@\(scale)x.png")
}
try! """
{
  "images" : [
    { "filename" : "menubar@1x.png", "idiom" : "mac", "scale" : "1x" },
    { "filename" : "menubar@2x.png", "idiom" : "mac", "scale" : "2x" }
  ],
  "info" : { "author" : "xcode", "version" : 1 },
  "properties" : { "template-rendering-intent" : "template" }
}
""".write(toFile: "\(menuDir)/Contents.json", atomically: true, encoding: .utf8)
try! """
{ "info" : { "author" : "xcode", "version" : 1 } }
""".write(toFile: "Tabby/Assets.xcassets/Contents.json", atomically: true, encoding: .utf8)
print("wrote \(iconDir), \(menuDir)")

// MARK: 3. Safari extension icons and the README's copy, rendered from the Icon Composer document.
// ictool draws the icon edge to edge; macOS draws app icons inside a margin (the body is about 80%
// of the canvas), so these are inset the same way to match the app icon everywhere.

let ictool = "/Applications/Xcode.app/Contents/Applications/Icon Composer.app/Contents/Executables/ictool"
let bodyFraction: CGFloat = 0.8

func exportIcon(size: Int, to path: String) {
    let body = Int((CGFloat(size) * bodyFraction).rounded())
    let tmp = NSTemporaryDirectory() + "tabby-icon-\(size).png"
    let p = Process()
    p.executableURL = URL(fileURLWithPath: ictool)
    p.arguments = [iconDir, "--export-image", "--output-file", tmp,
                   "--platform", "macOS", "--rendition", "Default",
                   "--width", "\(body)", "--height", "\(body)", "--scale", "1"]
    p.standardOutput = FileHandle.nullDevice
    try! p.run(); p.waitUntilExit()
    let image = NSImage(contentsOfFile: tmp)!
    let rep = render(CGSize(width: size, height: size)) { _ in
        let inset = CGFloat(size - body) / 2
        image.draw(in: NSRect(x: inset, y: inset, width: CGFloat(body), height: CGFloat(body)))
    }
    write(rep, path)
    try? fm.removeItem(atPath: tmp)
}

for size in [48, 96, 128, 256, 512] {
    exportIcon(size: size, to: "TabbyExtension/Resources/icon-\(size).png")
}
exportIcon(size: 512, to: "docs/icon.png")   // shown at 128 pt: sharp on Retina
print("wrote extension icons and docs/icon.png")

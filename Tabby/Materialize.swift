import AppKit
import SwiftUI

/// SwiftUI's materialize transition, for AppKit's glass (which SwiftUI draws, but whose
/// transitions AppKit doesn't expose). Measured from SwiftUI's own (macOS 27.3): materialize is
/// one spring progress `p`, and every strength of the glass's `glassBackground` backdrop filter
/// follows it, mostly linearly from a neutral value (`neutral`), a few on fitted curves
/// (`value(_:own:p:)`). The backdrop layer and the content over the glass fade with `p`.
/// Here `p` comes from SwiftUI's own spring, sampled at 120 Hz into keyframe animations that run in
/// the render server.
enum Materialize {
    /// Inputs materialize leaves alone.
    private static let fixed: Set<String> = [
        "inputKeyFillHighlightAmount", "inputKeyFillHighlightAngle", "inputKeyFillHighlightColorBias",
        "inputKeyFillHighlightSpread", "inputKeyFillHighlightSpreadSDR", "inputMaxHeadroom",
        "inputRingShadowMask", "inputSDRHoldingToneWhite", "inputBleedDarkenBlend",
    ]
    /// Rise a little ahead of `p`: own × (1.08p − 0.08p²).
    private static let leading: Set<String> = [
        "inputOuterRefractionAmount", "inputOuterRefractionHeight", "inputBleedAmount", "inputBleedHeight",
        "inputBleedBlurRadius", "inputBlurDistance0",
    ]
    /// Blur opacities: p × (start + (own − start) × p).
    private static let blurOpacityStart = ["inputBlurOpacity0": 1.0, "inputBlurOpacity1": 0.2,
                                           "inputBlurOpacity2": 0.2, "inputBlurOpacity3": 0.4]
    private static let keyPrefix = "materialize."

    private static func neutral(_ key: String) -> Double {
        let one = ["ColorMatrixWhite", "ColorMatrixSaturation", "MaxLuma", "Clamp", "RingShadowBlurRadius"]
        return one.contains { key.contains($0) } ? 1 : 0
    }

    /// The curve `key` follows, as a function of `p`, ending at `own`.
    private static func curve(_ key: String, own: Double) -> (Double) -> Double {
        if leading.contains(key) { return { p in own * (1.08 * p - 0.08 * p * p) } }
        if let start = blurOpacityStart[key] { return { p in p * (start + (own - start) * p) } }
        let n = neutral(key)
        return { p in n + (own - n) * p }
    }

    /// The SwiftUI switcher's springs: `.snappy(duration: 0.17)` in, `.smooth(duration: 0.13)` out.
    private static let appear = Spring.snappy(duration: 0.17)
    private static let disappear = Spring.smooth(duration: 0.13)

    /// Materializes (`appearing`) or dissolves the glass in `glass`, fading `fading` with it.
    /// Interrupted, it carries on from where the glass is.
    static func run(glass: NSView, fading: [CALayer], appearing: Bool, completion: (() -> Void)? = nil) {
        let backdrops = backdrops(in: glass)
        let opacityLayers = backdrops + fading
        // Where an interrupted run had got to: the backdrop's opacity is `p`.
        let start: Double = backdrops.first.flatMap { layer in
            animating(layer) ? layer.presentation().map { Double($0.opacity) } : nil
        } ?? (appearing ? 0 : 1)
        reset(glass: glass, fading: fading)
        // Settle the glass's own values (tint, size) before animating towards them.
        glass.layoutSubtreeIfNeeded()
        glass.displayIfNeeded()

        let spring = appearing ? appear : disappear
        let target: Double = appearing ? 1 : 0
        let duration = spring.settlingDuration
        let steps = max(2, Int((duration * 120).rounded(.up)))
        let progress = (0...steps).map { i in
            start + (target - start) * spring.value(target: 1.0, time: duration * Double(i) / Double(steps))
        }
        func animation(_ keyPath: String, _ values: [Double]) -> CAKeyframeAnimation {
            let a = CAKeyframeAnimation(keyPath: keyPath)
            a.values = values
            a.duration = duration
            a.calculationMode = .linear
            if !appearing {
                a.fillMode = .forwards
                a.isRemovedOnCompletion = false
            }
            return a
        }

        CATransaction.begin()
        CATransaction.setCompletionBlock(completion)
        for layer in backdrops {
            guard let filter = layer.filters?.first as? NSObject,
                  let name = filter.value(forKey: "name") as? String,
                  let keys = filter.value(forKey: "inputKeys") as? [String] else { continue }
            for key in keys where !fixed.contains(key) {
                guard let own = (filter.value(forKey: key) as? NSNumber)?.doubleValue else { continue }
                let f = curve(key, own: own)
                guard abs(f(0) - own) > 1e-6 else { continue }
                let keyPath = "filters.\(name).\(key)"
                layer.add(animation(keyPath, progress.map(f)), forKey: keyPrefix + keyPath)
            }
        }
        for layer in opacityLayers {
            layer.add(animation("opacity", progress), forKey: keyPrefix + "opacity")
        }
        CATransaction.commit()
        // Send it to the render server now: tabby often blocks next (switching Safari's tab with
        // Apple Events that wait for a reply), which would hold the animation back until after.
        CATransaction.flush()
    }

    /// Back to the glass's own look, with no animation.
    static func reset(glass: NSView, fading: [CALayer]) {
        for layer in backdrops(in: glass) + fading {
            for key in layer.animationKeys() ?? [] where key.hasPrefix(keyPrefix) { layer.removeAnimation(forKey: key) }
        }
    }

    private static func animating(_ layer: CALayer) -> Bool {
        (layer.animationKeys() ?? []).contains { $0.hasPrefix(keyPrefix) }
    }

    private static func backdrops(in view: NSView) -> [CALayer] {
        var found: [CALayer] = []
        func walk(_ layer: CALayer) {
            if String(describing: type(of: layer)) == "CABackdropLayer" { found.append(layer) }
            layer.sublayers?.forEach(walk)
        }
        view.layer.map(walk)
        return found
    }
}

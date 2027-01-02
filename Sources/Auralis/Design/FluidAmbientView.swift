import CoreImage
import Foundation
import QuartzCore
import UIKit

/// A multi-colour ambient field rendered from the playing artwork.
///
/// Three oversized, heavily blurred copies of the cover drift in different directions
/// over a palette-tinted gradient. The bottom is shaded into near-black so white
/// controls keep their contrast. This is intentionally Core Animation, not a per-frame
/// Metal pass: the slow motion is GPU-composited, while a 30 Hz envelope from
/// `AudioReactiveEngine` adds only a small bass scale and treble bloom.
@MainActor
final class FluidAmbientView: UIView {

    private let baseLayer = CAGradientLayer()
    private let artworkContainer = CALayer()
    private var artworkLayers: [CALayer] = []
    private let glowContainer = CALayer()
    private var glowLayers: [CAGradientLayer] = []
    private let bloomLayer = CAGradientLayer()
    private let shadeLayer = CAGradientLayer()
    private var palette = AmbientPalette(
        primary: AmbientPalette.warmFallback,
        secondary: AmbientPalette.coolFallback,
        tertiary: AmbientPalette.warmFallback
    )
    private var mode: AmbientBackgroundMode = .fluid
    private var isDrifting = false
    private var treble = Float(0)
    private var didLogStart = false
    private var baseRotations: [CGFloat] = [-0.06, 0.05, 0.11]

    static var canAnimate: Bool {
        !UIAccessibility.isReduceMotionEnabled && !ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        clipsToBounds = true
        backgroundColor = .black
        accessibilityElementsHidden = true

        baseLayer.startPoint = CGPoint(x: 0, y: 0)
        baseLayer.endPoint = CGPoint(x: 1, y: 1)
        layer.addSublayer(baseLayer)

        artworkContainer.zPosition = 1
        layer.addSublayer(artworkContainer)
        for _ in 0..<3 {
            let copy = CALayer()
            copy.contentsGravity = .resizeAspectFill
            copy.contentsScale = UIScreen.main.scale
            copy.opacity = 0
            artworkContainer.addSublayer(copy)
            artworkLayers.append(copy)
        }

        glowContainer.zPosition = 2
        layer.addSublayer(glowContainer)
        for index in 0..<3 {
            let glow = CAGradientLayer()
            glow.type = .radial
            glow.startPoint = CGPoint(x: 0.5, y: 0.5)
            glow.endPoint = CGPoint(x: 1, y: 1)
            glow.locations = [NSNumber(value: 0.0), NSNumber(value: 0.52), NSNumber(value: 1.0)]
            glow.opacity = Float(AMFluid.glowAlpha)
            glow.zPosition = CGFloat(index)
            glowContainer.addSublayer(glow)
            glowLayers.append(glow)
        }

        bloomLayer.type = .radial
        bloomLayer.startPoint = CGPoint(x: 0.5, y: 0.5)
        bloomLayer.endPoint = CGPoint(x: 1, y: 1)
        bloomLayer.locations = [NSNumber(value: 0.0), NSNumber(value: 1.0)]
        bloomLayer.zPosition = 3
        bloomLayer.opacity = Float(AMFluid.bloomRest)
        layer.addSublayer(bloomLayer)

        shadeLayer.zPosition = 4
        shadeLayer.startPoint = CGPoint(x: 0.5, y: 0)
        shadeLayer.endPoint = CGPoint(x: 0.5, y: 1)
        shadeLayer.colors = [
            UIColor.black.withAlphaComponent(AMFluid.topShadeAlpha).cgColor,
            UIColor.black.withAlphaComponent(AMFluid.midShadeAlpha).cgColor,
            UIColor.black.withAlphaComponent(AMFluid.boostMidAlpha).cgColor,
            UIColor.black.withAlphaComponent(AMFluid.bottomShadeAlpha).cgColor,
        ]
        shadeLayer.locations = [
            NSNumber(value: 0.0),
            NSNumber(value: Double(AMFluid.bottomShadeStart)),
            NSNumber(value: 0.78),
            NSNumber(value: 1.0),
        ]
        layer.addSublayer(shadeLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    // MARK: - Content

    /// Rebuilds the field for a new cover. `.still` keeps the field empty so the existing
    /// static recipe shows through; `.colors` and `.fluid` both draw the multi-colour bed.
    func configure(image: UIImage, accent: UIColor, mode: AmbientBackgroundMode) {
        self.mode = mode
        palette = AmbientPalette.make(from: image)
        baseLayer.colors = [
            palette.tertiary.cgColor,
            palette.secondary.cgColor,
            palette.primary.cgColor,
            UIColor.black.cgColor,
        ]
        baseLayer.locations = [
            NSNumber(value: 0.0),
            NSNumber(value: 0.38),
            NSNumber(value: 0.68),
            NSNumber(value: 1.0),
        ]

        let colours: [(UIColor, Float)] = [
            (palette.secondary, 0.62),
            (palette.primary, 0.58),
            (palette.tertiary, 0.46),
        ]
        for (index, glow) in glowLayers.enumerated() {
            let colour = colours[index].0
            glow.colors = [
                colour.withAlphaComponent(CGFloat(colours[index].1)).cgColor,
                colour.withAlphaComponent(CGFloat(colours[index].1) * 0.44).cgColor,
                colour.withAlphaComponent(0).cgColor,
            ]
        }
        bloomLayer.colors = [
            accent.withAlphaComponent(0.48).cgColor,
            accent.withAlphaComponent(0.16).cgColor,
            accent.withAlphaComponent(0).cgColor,
        ]
        bloomLayer.locations = [NSNumber(value: 0.0), NSNumber(value: 0.45), NSNumber(value: 1.0)]

        let art = AmbientArtworkRenderer.blurredArtwork(from: image)
        let alphas: [Float] = [
            Float(AMFluid.alphaA),
            Float(AMFluid.alphaB),
            Float(AMFluid.alphaC),
        ]
        for (index, copy) in artworkLayers.enumerated() {
            if let cg = art?.cgImage {
                copy.contents = cg
            } else {
                copy.contents = nil
            }
            copy.opacity = alphas[index]
            // A slight fixed rotation on each copy keeps overlapping edges from lining up.
            copy.transform = CATransform3DMakeRotation(baseRotations[index], 0, 0, 1)
        }
        setNeedsLayout()
        layoutIfNeeded()
        updateDriftState()
        if !didLogStart {
            didLogStart = true
            writeDetailedLog(
                "[Ambient] field configured — mode=\(mode.rawValue)"
                    + " primary=\(hex(palette.primary)) secondary=\(hex(palette.secondary))"
                    + " tertiary=\(hex(palette.tertiary))"
            )
        }
    }

    /// Stops drift and audio registration when the field is hidden or torn down.
    func suspendAmbientMotion() {
        mode = .still
        isHidden = true
        updateDriftState()
        resetAudio()
    }

    /// Called by `FluidAmbientRuntime` from the audio engine's main-thread tick.
    func applyAudio(low: Float, high: Float) {
        guard mode == .fluid, Self.canAnimate, isDrifting else { return }
        let bass = CGFloat(min(max(low, 0), 1))
        treble = treble * 0.82 + min(max(high, 0), 1) * 0.18
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let scale = 1 + AMFluid.bassScale * bass
        artworkContainer.transform = CATransform3DMakeScale(scale, scale, 1)
        glowContainer.transform = CATransform3DMakeScale(1 + AMFluid.bassScale * 0.65 * bass, 1 + AMFluid.bassScale * 0.65 * bass, 1)
        bloomLayer.opacity = Float(AMFluid.bloomRest)
            + Float(AMFluid.trebleBloom) * treble * (0.5 + 0.5 * Float(bass))
        CATransaction.commit()
    }

    func resetAudio() {
        treble = 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        artworkContainer.transform = CATransform3DIdentity
        glowContainer.transform = CATransform3DIdentity
        bloomLayer.opacity = Float(AMFluid.bloomRest)
        CATransaction.commit()
    }

    // MARK: - Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 1, bounds.height > 1 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        baseLayer.frame = bounds
        shadeLayer.frame = bounds

        artworkContainer.frame = bounds
        artworkContainer.bounds = bounds
        artworkContainer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        let side = max(bounds.width, bounds.height) * (1 + AMFluid.overscan * 2)
        let centre = CGPoint(x: bounds.midX, y: bounds.midY)
        let offsets = [AMFluid.offsetA, AMFluid.offsetB, AMFluid.offsetC]
        for (index, copy) in artworkLayers.enumerated() {
            copy.bounds = CGRect(x: 0, y: 0, width: side, height: side)
            copy.position = CGPoint(
                x: centre.x + offsets[index].x * bounds.width,
                y: centre.y + offsets[index].y * bounds.height
            )
            copy.contentsScale = UIScreen.main.scale
        }

        glowContainer.frame = bounds
        glowContainer.bounds = bounds
        glowContainer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        let glowSize = CGSize(width: bounds.width * 0.96, height: bounds.height * 0.62)
        let anchors = [
            CGPoint(x: bounds.width * 0.13, y: bounds.height * 0.30),
            CGPoint(x: bounds.width * 0.88, y: bounds.height * 0.34),
            CGPoint(x: bounds.width * 0.46, y: bounds.height * 0.56),
        ]
        for (index, glow) in glowLayers.enumerated() {
            glow.bounds = CGRect(origin: .zero, size: glowSize)
            glow.position = anchors[index]
            glow.contentsScale = UIScreen.main.scale
        }

        bloomLayer.bounds = bounds
        bloomLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()
        updateDriftState()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateDriftState()
    }

    // MARK: - Drift

    private func updateDriftState() {
        let wanted = window != nil && mode == .fluid && bounds.width > 1 && Self.canAnimate
        if wanted, !isDrifting {
            startDrift()
            isDrifting = true
            FluidAmbientRuntime.register(self)
        } else if !wanted, isDrifting {
            stopDrift()
            isDrifting = false
            FluidAmbientRuntime.unregister(self)
            resetAudio()
        }
    }

    private func startDrift() {
        guard artworkLayers.count == 3, glowLayers.count == 3 else { return }
        let periods: [CFTimeInterval] = [AMFluid.periodA, AMFluid.periodB, AMFluid.periodC]
        let directions: [CGFloat] = [1, -1, 1]
        for (index, copy) in artworkLayers.enumerated() {
            copy.removeAnimation(forKey: "auralis.fluid.rotation")
            copy.removeAnimation(forKey: "auralis.fluid.breathe")
            let current = baseRotations[index]
            let spin = CABasicAnimation(keyPath: "transform.rotation.z")
            spin.fromValue = current
            spin.toValue = current + CGFloat.pi * 2 * directions[index]
            spin.duration = periods[index] * (index == 1 ? 1.22 : 1.0)
            spin.repeatCount = .infinity
            spin.timingFunction = CAMediaTimingFunction(name: .linear)
            copy.add(spin, forKey: "auralis.fluid.rotation")

            let breathe = CABasicAnimation(keyPath: "transform.scale")
            breathe.fromValue = index == 1 ? 0.04 : 0.0
            breathe.toValue = index == 1 ? 0.0 : (index == 0 ? 0.07 : 0.05)
            breathe.duration = periods[index] * 0.36
            breathe.autoreverses = true
            breathe.repeatCount = .infinity
            breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            breathe.isAdditive = true
            copy.add(breathe, forKey: "auralis.fluid.breathe")
        }
        let driftVectors: [CGPoint] = [
            CGPoint(x: 42, y: 34),
            CGPoint(x: -52, y: -30),
            CGPoint(x: 26, y: -38),
        ]
        for (index, glow) in glowLayers.enumerated() {
            glow.removeAnimation(forKey: "auralis.fluid.drift")
            let vector = driftVectors[index]
            let drift = CABasicAnimation(keyPath: "position")
            let base = glow.position
            drift.fromValue = CGPoint(x: base.x - vector.x, y: base.y - vector.y)
            drift.toValue = CGPoint(x: base.x + vector.x, y: base.y + vector.y)
            drift.duration = periods[index] * 0.42
            drift.autoreverses = true
            drift.repeatCount = .infinity
            drift.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            glow.add(drift, forKey: "auralis.fluid.drift")
        }
    }

    private func stopDrift() {
        for copy in artworkLayers {
            copy.removeAnimation(forKey: "auralis.fluid.rotation")
            copy.removeAnimation(forKey: "auralis.fluid.breathe")
        }
        for glow in glowLayers {
            glow.removeAnimation(forKey: "auralis.fluid.drift")
        }
    }

    private func hex(_ colour: UIColor) -> String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
        guard colour.getRed(&r, green: &g, blue: &b, alpha: &a) else { return "??????" }
        return String(format: "%02X%02X%02X", Int((r * 255).rounded()), Int((g * 255).rounded()), Int((b * 255).rounded()))
    }
}

/// Bridges the ambient views to `AudioReactiveEngine`.
enum FluidAmbientRuntime {

    private static let views = NSHashTable<FluidAmbientView>.weakObjects()
    /// Plain count so the audio engine can answer `isWanted` without hopping queues.
    private static var driftingCount = 0

    static var isAudioWanted: Bool {
        driftingCount > 0 && AmbientBackgroundMode.current == .fluid
    }

    @MainActor
    static func register(_ view: FluidAmbientView) {
        if !views.allObjects.contains(where: { $0 === view }) { views.add(view) }
        driftingCount = views.allObjects.count
        AudioReactiveEngine.shared.refresh()
    }

    @MainActor
    static func unregister(_ view: FluidAmbientView) {
        views.remove(view)
        driftingCount = views.allObjects.count
        AudioReactiveEngine.shared.refresh()
    }

    static func noteAudio(low: Float, high: Float) {
        guard driftingCount > 0 else { return }
        onMainThreadSync {
            for view in views.allObjects {
                view.applyAudio(low: low, high: high)
            }
        }
    }
}

/// Renders the small, heavily blurred artwork the fluid layers share.
private enum AmbientArtworkRenderer {

    static func blurredArtwork(from image: UIImage) -> UIImage? {
        guard let cgImage = image.cgImage else { return nil }
        let input = CIImage(cgImage: cgImage)
        let extent = input.extent
        guard extent.width > 1, extent.height > 1 else { return nil }
        let scale = max(1, extent.width / AMFluid.sampleSide)
        let small = input.transformed(by: CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
        let blurred: CIImage
        if let blur = CIFilter(name: "CIGaussianBlur") {
            blur.setValue(small.clampedToExtent(), forKey: kCIInputImageKey)
            blur.setValue(AMFluid.blurRadius, forKey: kCIInputRadiusKey)
            blurred = blur.outputImage?.cropped(to: small.extent) ?? small
        } else {
            blurred = small
        }
        let graded: CIImage
        if let controls = CIFilter(name: "CIColorControls") {
            controls.setValue(blurred, forKey: kCIInputImageKey)
            controls.setValue(AMFluid.artworkSaturation, forKey: kCIInputSaturationKey)
            controls.setValue(AMFluid.artworkContrast, forKey: kCIInputContrastKey)
            controls.setValue(AMFluid.artworkBrightness, forKey: kCIInputBrightnessKey)
            graded = controls.outputImage?.cropped(to: small.extent) ?? blurred
        } else {
            graded = blurred
        }
        let context = CIContext(options: [.useSoftwareRenderer: false])
        guard let out = context.createCGImage(graded, from: small.extent) else { return nil }
        return UIImage(cgImage: out)
    }
}

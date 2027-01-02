import Foundation
import UIKit

/// A dark, blurred legibility bed that sits behind a translucent glass control.
///
/// It is deliberately separate from the glass itself: the system material still supplies
/// the refraction, while this view stops bright content underneath from bleeding through
/// the labels. The top-to-bottom rim gradient makes the edge catch light like the rest of
/// the redesign instead of looking like a flat white stroke.
final class GlassBackdropView: UIView {

    private let blurView = UIVisualEffectView(effect: nil)
    private let tintLayer = CAGradientLayer()
    private let rimLayer = CAGradientLayer()
    private let rimMask = CAShapeLayer()

    var depth: GlassDepth = .current {
        didSet { applyDepth() }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        clipsToBounds = true
        layer.cornerCurve = .continuous
        backgroundColor = UIColor.black.withAlphaComponent(0.35)

        blurView.isUserInteractionEnabled = false
        addSubview(blurView)

        tintLayer.colors = [
            UIColor.black.withAlphaComponent(0.24).cgColor,
            UIColor.black.withAlphaComponent(0.46).cgColor,
        ]
        tintLayer.locations = [NSNumber(value: 0.0), NSNumber(value: 1.0)]
        layer.addSublayer(tintLayer)

        rimLayer.colors = [
            UIColor.white.withAlphaComponent(AMGlassDepthTokens.rimTopAlpha).cgColor,
            UIColor.white.withAlphaComponent(AMGlassDepthTokens.rimBottomAlpha).cgColor,
        ]
        rimLayer.locations = [NSNumber(value: 0.0), NSNumber(value: 1.0)]
        rimLayer.startPoint = CGPoint(x: 0.5, y: 0)
        rimLayer.endPoint = CGPoint(x: 0.5, y: 1)
        rimMask.fillColor = UIColor.clear.cgColor
        rimMask.strokeColor = UIColor.black.cgColor
        rimMask.lineWidth = AMGlassDepthTokens.rimWidth * 2
        rimLayer.mask = rimMask
        layer.addSublayer(rimLayer)

        applyDepth()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func applyDepth() {
        if UIAccessibility.isReduceTransparencyEnabled {
            blurView.isHidden = true
            backgroundColor = UIColor(red: 0.055, green: 0.055, blue: 0.065, alpha: 1)
            tintLayer.isHidden = true
        } else {
            blurView.isHidden = false
            tintLayer.isHidden = false
            let style: UIBlurEffect.Style = depth == .deep ? .systemChromeMaterialDark : .systemUltraThinMaterialDark
            let wanted = UIBlurEffect(style: style)
            blurView.effect = wanted
            backgroundColor = UIColor.black.withAlphaComponent(depth.backingAlpha * 0.55)
            tintLayer.colors = [
                UIColor.black.withAlphaComponent(depth.backingAlpha * 0.40).cgColor,
                UIColor.black.withAlphaComponent(depth.backingAlpha * 0.82).cgColor,
            ]
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        blurView.frame = bounds
        tintLayer.frame = bounds
        rimLayer.frame = bounds
        let corner = layer.cornerRadius > 0 ? layer.cornerRadius : bounds.height / 2
        layer.cornerRadius = corner
        let inset = AMGlassDepthTokens.rimWidth / 2
        let rect = bounds.insetBy(dx: inset, dy: inset)
        rimMask.frame = bounds
        rimMask.path = UIBezierPath(roundedRect: rect, cornerRadius: max(0, corner - inset)).cgPath
        CATransaction.commit()
    }
}

/// The actual plate returned by `GlassCapsule.makeGlassView`.
final class AuralisGlassView: UIVisualEffectView {

    private let tintBacking = UIView()
    private let rimLayer = CAGradientLayer()
    private let rimMask = CAShapeLayer()
    /// When true the dark legibility bed is supplied by a sibling behind this effect view.
    private var usesExteriorBackdrop = false

    init(depth: GlassDepth?, refined: Bool) {
        super.init(effect: nil)
        isUserInteractionEnabled = true
        clipsToBounds = true
        layer.cornerCurve = .continuous

        tintBacking.isUserInteractionEnabled = false
        tintBacking.backgroundColor = .clear
        contentView.addSubview(tintBacking)
        rimLayer.mask = rimMask
        layer.addSublayer(rimLayer)
        if refined, depth != nil {
            applyRefinedStyle()
        } else {
            tintBacking.isHidden = true
            rimLayer.isHidden = true
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Lets a caller supply the shared dark backdrop behind this glass instead of tinting
    /// above it. The mini player uses this so it matches the system tab bar platter.
    func setExteriorBackdrop(_ enabled: Bool) {
        usesExteriorBackdrop = enabled
    }

    /// Re-reads the live preferences. Called on every mini-bar layout pass, so a depth
    /// change in Settings takes effect the next time the bar is laid out.
    func applyRefinedStyle() {
        guard UserDefaults.chromeRefinement else {
            tintBacking.isHidden = true
            rimLayer.isHidden = true
            if NSClassFromString("UIGlassEffect") == nil {
                effect = UIBlurEffect(style: .systemUltraThinMaterialDark)
            }
            layer.borderWidth = AMGlass.edgeWidth
            layer.borderColor = UIColor.white.withAlphaComponent(AMGlass.edgeAlpha).cgColor
            return
        }
        let depth = GlassDepth.current
        if NSClassFromString("UIGlassEffect") == nil {
            let style: UIBlurEffect.Style = depth == .deep ? .systemChromeMaterialDark : .systemUltraThinMaterialDark
            effect = UIBlurEffect(style: style)
        }
        let reduceTransparency = UIAccessibility.isReduceTransparencyEnabled
        let hidesTint = reduceTransparency || usesExteriorBackdrop
        tintBacking.isHidden = hidesTint
        tintBacking.backgroundColor = hidesTint
            ? UIColor.clear
            : UIColor.black.withAlphaComponent(depth.backingAlpha)
        rimLayer.isHidden = false
        layer.borderWidth = 0
        layer.borderColor = UIColor.clear.cgColor
        rimLayer.colors = [
            UIColor.white.withAlphaComponent(AMGlassDepthTokens.rimTopAlpha).cgColor,
            UIColor.white.withAlphaComponent(AMGlassDepthTokens.rimBottomAlpha * 0.75).cgColor,
            UIColor.white.withAlphaComponent(AMGlassDepthTokens.rimBottomAlpha).cgColor,
        ]
        rimLayer.locations = [NSNumber(value: 0.0), NSNumber(value: 0.46), NSNumber(value: 1.0)]
        rimLayer.startPoint = CGPoint(x: 0.5, y: 0)
        rimLayer.endPoint = CGPoint(x: 0.5, y: 1)
        rimLayer.frame = bounds
        rimMask.fillColor = UIColor.clear.cgColor
        rimMask.strokeColor = UIColor.black.cgColor
        rimMask.lineWidth = AMGlassDepthTokens.rimWidth
        rimMask.frame = bounds
        let corner = layer.cornerRadius > 0 ? layer.cornerRadius : bounds.height / 2
        let inset = AMGlassDepthTokens.rimWidth / 2
        rimMask.path = UIBezierPath(
            roundedRect: bounds.insetBy(dx: inset, dy: inset),
            cornerRadius: max(0, corner - inset)
        ).cgPath
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        tintBacking.frame = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rimLayer.frame = bounds
        let corner = layer.cornerRadius > 0 ? layer.cornerRadius : bounds.height / 2
        let inset = AMGlassDepthTokens.rimWidth / 2
        rimMask.frame = bounds
        rimMask.path = UIBezierPath(
            roundedRect: bounds.insetBy(dx: inset, dy: inset),
            cornerRadius: max(0, corner - inset)
        ).cgPath
        CATransaction.commit()
    }
}

/// 底部那两条玻璃胶囊的**公共尺寸与做法**（标签栏 / 迷你播放条共用）。
///
/// 为什么单开一个文件：要求「迷你播放条也做成液态玻璃，高度、宽度
/// 和下面的导航栏一样」。两条要是各算各的高度，迟早会漂（以前就漂过 40 ↔ 56）——
/// 所以**高度、圆角、材质、那圈描边高光只留这一份定义**。
///
/// **宽度不共用**：标签栏那条贴它四颗图标（真机 312），迷你条那条贴它自己的内容（真机 398）——
/// 这是等高同款式，宽度各贴自己的内容。
enum GlassCapsule {

    /// 胶囊高度。标签栏那条按"有文字"版式量出来就是 `60`
    /// （图标 ∪ 文字 = 44 + 上下各 8；
    /// 迷你条的内容是 56，比它矮 4 → 上下各让 2pt 就同高）。
    static let height: CGFloat = AMGlass.capsuleHeight

    /// 圆角 = 半高（胶囊形状）。
    static var cornerRadius: CGFloat { height / 2 }

    /// 边缘高光：借 **MeloX** 的手法 —— 他们旧系统兜底那一支画的是
    /// `Capsule.stroke(.white.opacity(0.32), lineWidth: 0.75)`。
    /// 我们这条是深色玻璃，取比他们更淡一点，只负责把边缘"立"起来。
    private static let edgeHighlightWidth: CGFloat = AMGlass.edgeWidth
    private static let edgeHighlightAlpha: CGFloat = AMGlass.edgeAlpha

    /// 这版系统有没有真玻璃（两处日志都要用）。
    static var hasSystemGlass: Bool { NSClassFromString("UIGlassEffect") != nil }

    /// 造一块玻璃视图。
    ///
    /// ⚠️ **探测式**：iOS 26+ 上 `UIGlassEffect` 是真的（系统液态玻璃，带折射与边缘高光），
    /// 拿不到就退 `.systemUltraThinMaterialDark`（iOS 13+ 就有）。
    /// **不写 `#available`** —— 与本仓库既有做法一致。
    ///
    /// - Parameter wantsInteractive: 要不要"按下回弹"（`UIGlassEffect.isInteractive`）。
    /// ⚠️ 写 KVC 之前**必须先探 getter/setter** —— KVC 碰未知 key 会抛异常（崩）。
    /// - Returns: 视图 + 「interactive 真的打开了没有」（调用方拿它决定自己收不收触摸）。
    @MainActor
    static func makeGlassView(
        wantsInteractive: Bool
    ) -> (view: UIVisualEffectView, isInteractive: Bool) {
        let refined = UserDefaults.chromeRefinement
        let depth: GlassDepth? = refined ? GlassDepth.current : nil
        let view = AuralisGlassView(depth: depth, refined: refined)
        var isInteractive = false

        if let glassType = NSClassFromString("UIGlassEffect") as? UIVisualEffect.Type {
            let effect = glassType.init()
            let object = effect as? NSObject
            let hasGetter = object?.responds(to: NSSelectorFromString("isInteractive")) ?? false
            let hasSetter = object?.responds(to: NSSelectorFromString("setInteractive:")) ?? false
            if wantsInteractive, hasGetter, hasSetter {
                object?.setValue(true, forKey: "interactive")
                isInteractive = true
            }
            view.effect = effect
        } else {
            if refined {
                let style: UIBlurEffect.Style = depth == .deep ? .systemChromeMaterialDark : .systemUltraThinMaterialDark
                view.effect = UIBlurEffect(style: style)
            } else {
                view.effect = UIBlurEffect(style: .systemUltraThinMaterialDark)
            }
        }

        if !refined {
            view.layer.borderWidth = edgeHighlightWidth
            view.layer.borderColor = UIColor.white.withAlphaComponent(edgeHighlightAlpha).cgColor
        }
        view.autoresizingMask = []
        view.clipsToBounds = true
        view.layer.cornerCurve = .continuous

        return (view, isInteractive)
    }
}

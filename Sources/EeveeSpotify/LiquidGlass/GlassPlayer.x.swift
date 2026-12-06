import EeveeSpotifyC
import Orion
import UIKit
import ObjectiveC.runtime

struct PlayerBackdropGroup: HookGroup {}
struct PlayerLyricsCardGroup: HookGroup {}

// MARK: Placement

// The tilt view is shared with playlist and album headers, which keep their own look.
enum PlayerPlacement {
    private static var key: UInt8 = 0

    static func contains(_ view: UIView) -> Bool {
        if let verdict = objc_getAssociatedObject(view, &key) as? Bool { return verdict }
        guard view.window != nil else { return false }
        var ancestor = view.superview
        var inside = false
        while let next = ancestor, !inside {
            let name = NSStringFromClass(type(of: next))
            inside = name.contains("NowPlaying_") && !name.contains("NowPlaying_BarImpl")
            ancestor = next.superview
        }
        objc_setAssociatedObject(view, &key, inside, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return inside
    }
}

// MARK: Backdrop

enum PlayerBackdrop {
    static let meter = PerfMeter("Player][Backdrop")
    private static let artworkRadius: CGFloat = 12
    private static var backdropKey: UInt8 = 0
    private static var strippedKey: UInt8 = 0
    private static var timesKey: UInt8 = 0
    private static weak var backdrop: CoverBackdrop?
    private static weak var cover: UIImage?
    private static var restripUntil: CFTimeInterval = 0

    static func style(plane: UIView) {
        guard plane.bounds.height >= 200 else { return }
        let view = backdropView(in: plane)
        if view.superview !== plane { plane.insertSubview(view, at: 0) }
        view.frame = plane.bounds
        let count = plane.subviews.count
        // A track change can recolor subviews without adding any, so stripping repeats briefly after one.
        guard (objc_getAssociatedObject(plane, &strippedKey) as? Int) != count || CACurrentMediaTime() < restripUntil else { return }
        objc_setAssociatedObject(plane, &strippedKey, count, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        for sub in plane.subviews where sub !== view { sub.eeveeStripBackgrounds() }
    }

    private static func backdropView(in plane: UIView) -> CoverBackdrop {
        if let existing = objc_getAssociatedObject(plane, &backdropKey) as? CoverBackdrop { return existing }
        let intercepted = EeveeInterceptBackground(plane) { _ in }
        let view = CoverBackdrop()
        view.show(cover)
        backdrop = view
        objc_setAssociatedObject(plane, &backdropKey, view, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        if !intercepted { eeveeLog("[EeveeSpotify][Player] Backdrop album color intercept FAILED") }
        return view
    }

    static func follow(_ list: UIScrollView) {
        let middle = list.contentOffset.x + list.bounds.width / 2
        var found: UIImage?
        var widest: CGFloat = 200
        for cell in list.subviews where cell.frame.minX <= middle && middle <= cell.frame.maxX {
            var queue = [cell]
            while !queue.isEmpty {
                let view = queue.removeFirst()
                queue += view.subviews
                if let image = view as? UIImageView, let picture = image.image, image.bounds.width > widest {
                    widest = image.bounds.width
                    found = picture
                }
            }
        }
        guard let found, found !== cover else { return }
        cover = found
        restripUntil = CACurrentMediaTime() + 2
        backdrop?.show(found)
    }

    static func styleArtwork(_ tilt: UIView) {
        let size = tilt.bounds.size
        guard size.width >= 200 else { return }
        for view in tilt.subviews where view.bounds.size == size && view.layer.cornerRadius != artworkRadius {
            view.layer.cornerRadius = artworkRadius
            view.layer.cornerCurve = .continuous
            view.clipsToBounds = true
        }
        guard tilt.layer.shadowPath?.boundingBox != tilt.bounds else { return }
        tilt.layer.shadowColor = UIColor.black.cgColor
        tilt.layer.shadowOpacity = 0.45
        tilt.layer.shadowRadius = 32
        tilt.layer.shadowOffset = CGSize(width: 0, height: 12)
        tilt.layer.shadowPath = UIBezierPath(roundedRect: tilt.bounds, cornerRadius: artworkRadius).cgPath
    }

    private static let timeFont = UIFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)

    static func monospaceTimes(_ unit: UIViewController) {
        guard let host = unit.viewIfLoaded else { return }
        let cached = objc_getAssociatedObject(unit, &timesKey) as? NSHashTable<UILabel>
        var labels = cached?.allObjects.filter { $0.isDescendant(of: host) } ?? []
        if labels.count < 2 {
            labels = []
            var queue = [host]
            while !queue.isEmpty {
                let view = queue.removeFirst()
                queue += view.subviews
                if let label = view as? UILabel, label.font.pointSize <= 11 { labels.append(label) }
            }
            let table = NSHashTable<UILabel>.weakObjects()
            labels.forEach { table.add($0) }
            objc_setAssociatedObject(unit, &timesKey, table, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        for label in labels where label.font != timeFont { label.font = timeFont }
    }
}

class PlayerBackgroundHook: ClassHook<UIViewController> {
    typealias Group = PlayerBackdropGroup
    static let targetName = "_TtC21NowPlaying_ScrollImpl27NPVBackgroundViewController"

    func viewDidLayoutSubviews() {
        orig.viewDidLayoutSubviews()
        guard let plane = target.viewIfLoaded else { return }
        PlayerBackdrop.meter.measure { PlayerBackdrop.style(plane: plane) }
    }
}

class PlayerCoverListHook: ClassHook<UICollectionView> {
    typealias Group = PlayerBackdropGroup
    static let targetName = "_TtC35NowPlaying_ContentLayerPlatformImpl24AccessibleCollectionView"

    func layoutSubviews() {
        orig.layoutSubviews()
        PlayerBackdrop.meter.measure { PlayerBackdrop.follow(target) }
    }
}

class PlayerArtworkHook: ClassHook<UIView> {
    typealias Group = PlayerBackdropGroup
    static let targetName = "_TtC35CreativeWorkCommons_CoverArtTiltKit16CoverArtTiltView"

    func layoutSubviews() {
        orig.layoutSubviews()
        guard PlayerPlacement.contains(target) else { return }
        PlayerBackdrop.styleArtwork(target)
    }
}

class PlayerDurationHook: ClassHook<UIViewController> {
    typealias Group = PlayerBackdropGroup
    static let targetName = "_TtC20NowPlaying_ModesImpl19DurationElementUnit"

    func viewDidLayoutSubviews() {
        orig.viewDidLayoutSubviews()
        PlayerBackdrop.monospaceTimes(target)
    }
}

// MARK: Lyrics card

@available(iOS 26.0, *)
enum PlayerLyricsCard {
    static let meter = PerfMeter("Glass][LyricsCard")
    private static var paneKey: UInt8 = 0
    private static var tint: UIColor?
    private static weak var pane: UIVisualEffectView?
    private static let cellClass: AnyClass? = NSClassFromString("_TtC12Element_List18CollectionViewCell")

    static func style(_ card: UIView) {
        guard let cellClass else { return }
        var ancestor = card.superview
        while let view = ancestor, !view.isKind(of: cellClass) { ancestor = view.superview }
        guard let cell = ancestor, cell.bounds.height >= 40 else { return }

        if objc_getAssociatedObject(cell, &paneKey) == nil {
            var queue = [cell]
            while !queue.isEmpty {
                let view = queue.removeFirst()
                queue += view.subviews
                if let color = view.layer.backgroundColor, color.alpha > 0.5 {
                    _ = EeveeInterceptBackground(view) { color in
                        tint = color.withAlphaComponent(0.2)
                        if let pane { GlassKit.tint(pane, tint) }
                    }
                    tint = UIColor(cgColor: color).withAlphaComponent(0.2)
                }
            }
            cell.eeveeStripBackgrounds()
        }

        let glass = GlassKit.pane(in: cell, key: UnsafeRawPointer(&paneKey))
        pane = glass
        if glass.frame != cell.bounds {
            glass.frame = cell.bounds
            glass.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            glass.cornerConfiguration = .uniformCorners(radius: .fixed(16))
        }
        GlassKit.tint(glass, tint)
    }
}

class PlayerLyricsCardHook: ClassHook<UIView> {
    typealias Group = PlayerLyricsCardGroup
    static let targetName = "_TtC22Lyrics_CardElementImpl8CardView"

    func layoutSubviews() {
        orig.layoutSubviews()
        guard #available(iOS 26.0, *) else { return }
        PlayerLyricsCard.meter.measure { PlayerLyricsCard.style(target) }
    }
}

// MARK: Lyrics page

@available(iOS 26.0, *)
enum GlassLyricsPage {
    static let meter = PerfMeter("Glass][LyricsPage")
    private static var paneKey: UInt8 = 0
    private static weak var pane: UIVisualEffectView?
    private static var tint: UIColor?

    static func style(_ page: UIView) {
        guard page.bounds.height >= 200 else { return }
        if objc_getAssociatedObject(page, &paneKey) == nil {
            let intercepted = EeveeInterceptBackground(page) { color in
                tint = color.withAlphaComponent(0.25)
                if let pane { GlassKit.tint(pane, tint) }
            }
            if !intercepted { eeveeLog("[EeveeSpotify][Glass] Lyrics page album color intercept FAILED") }
        }
        // The page is presented over the player; clearing up to the transition view lets the player's backdrop through.
        var ancestor: UIView? = page
        while let view = ancestor, !(view is UIWindow), !NSStringFromClass(type(of: view)).hasPrefix("UITransition") {
            view.layer.backgroundColor = nil
            ancestor = view.superview
        }
        let glass = GlassKit.pane(in: page, key: UnsafeRawPointer(&paneKey))
        pane = glass
        if glass.frame != page.bounds {
            glass.frame = page.bounds
            glass.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        }
        GlassKit.tint(glass, tint)
    }
}

class GlassLyricsPageHook: ClassHook<UIView> {
    typealias Group = PlayerLyricsCardGroup
    static let targetName = "_TtC32Lyrics_FullscreenElementPageImpl14FullscreenView"

    func layoutSubviews() {
        orig.layoutSubviews()
        guard #available(iOS 26.0, *) else { return }
        GlassLyricsPage.meter.measure { GlassLyricsPage.style(target) }
    }
}


// MARK: Player header controls

struct PlayerChromeGlassGroup: HookGroup {}

private final class PlayerChromeSurface: UIVisualEffectView {
    private let highlight = CAGradientLayer()

    init() {
        let effect: UIVisualEffect
        if #available(iOS 26.0, *) {
            effect = UIGlassEffect(style: .regular)
        } else {
            effect = UIBlurEffect(style: .systemThinMaterialDark)
        }
        super.init(effect: effect)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        clipsToBounds = true
        layer.cornerCurve = .continuous
        layer.borderWidth = 0.8
        layer.borderColor = UIColor.white.withAlphaComponent(0.25).cgColor

        highlight.colors = [
            UIColor.white.withAlphaComponent(0.24).cgColor,
            UIColor.white.withAlphaComponent(0.07).cgColor,
            UIColor.clear.cgColor
        ]
        highlight.locations = [0, 0.52, 1]
        highlight.startPoint = CGPoint(x: 0.5, y: 0)
        highlight.endPoint = CGPoint(x: 0.5, y: 1)
        contentView.layer.insertSublayer(highlight, at: 0)
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.22
        layer.shadowRadius = 8
        layer.shadowOffset = CGSize(width: 0, height: 3)
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        highlight.frame = contentView.bounds
        highlight.cornerRadius = layer.cornerRadius
    }
}

private final class PlayerChromePressAnimator: NSObject {
    private var transformKey: UInt8 = 0

    @objc func press(_ sender: UIControl) {
        if LiquidGlass.usesLiquidAssRenderer,
           let glassButton = PlayerChromeGlass.liquidAssButton(for: sender),
           PlayerChromeGlass.sendTouchDown(
                to: glassButton,
                point: CGPoint(x: sender.bounds.midX, y: sender.bounds.midY)
           ) { return }

        let saved = objc_getAssociatedObject(sender, &transformKey) as? NSValue
        let original = saved?.cgAffineTransformValue ?? sender.transform
        objc_setAssociatedObject(sender, &transformKey,
                                 NSValue(cgAffineTransform: original),
                                 .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        UIView.animate(withDuration: 0.14, delay: 0,
                       options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut]) {
            sender.transform = original.scaledBy(x: 0.88, y: 0.88)
        }
    }

    @objc func release(_ sender: UIControl) {
        if LiquidGlass.usesLiquidAssRenderer,
           let glassButton = PlayerChromeGlass.liquidAssButton(for: sender),
           PlayerChromeGlass.sendTouchEnd(to: glassButton) { return }
        guard let saved = objc_getAssociatedObject(sender, &transformKey) as? NSValue else { return }
        let original = saved.cgAffineTransformValue
        // Keep the baseline transform for the lifetime of the control. Rapid repeated taps
        // can overlap spring completions; clearing it in an earlier completion would let
        // the next press capture a partially scaled transform and compound the bounce.
        UIView.animate(withDuration: 0.48, delay: 0,
                       usingSpringWithDamping: 0.48, initialSpringVelocity: 0.72,
                       options: [.beginFromCurrentState, .allowUserInteraction]) {
            sender.transform = original
        }
    }
}

private final class PlayerChromeControlState {
    weak var surface: PlayerChromeSurface?
    var liquidButton: NSObject?
    var bounceInstalled = false
}

enum PlayerChromeGlass {
    private static var stateKey: UInt8 = 0
    private static let animator = PlayerChromePressAnimator()
    private static let liquidButtonClassName = "LGButtonView"
    private static let liquidButtonInitializer = NSSelectorFromString("initWithFrame:symbolName:blurRadius:")
    private static let liquidButtonBackground = NSSelectorFromString("backgroundContainer")
    private static let liquidButtonTouchDown = NSSelectorFromString("handleTouchDownAtPoint:")
    private static let liquidButtonTouchEnd = NSSelectorFromString("handleTouchEnded")

    static func style(_ host: UIView) {
        guard host.window != nil, host.bounds.width > 120, host.bounds.height > 300 else { return }
        let buttons = controls(in: host)
        guard !buttons.isEmpty else { return }

        let width = host.bounds.width
        let safeTop = host.safeAreaInsets.top
        let minY = max(0, safeTop - 18)
        let maxY = min(host.bounds.height * 0.25, max(128, safeTop + 112))
        let header = buttons.filter { control in
            let frame = control.convert(control.bounds, to: host)
            return frame.width >= 26 && frame.height >= 26 &&
                   frame.width <= 82 && frame.height <= 82 &&
                   frame.midY >= minY && frame.midY <= maxY
        }
        guard !header.isEmpty else { return }

        let left = header.filter { $0.convert($0.bounds, to: host).midX < width * 0.24 }
            .min { $0.convert($0.bounds, to: host).midX < $1.convert($1.bounds, to: host).midX }
        let right = header.filter { $0.convert($0.bounds, to: host).midX > width * 0.76 }
            .max { $0.convert($0.bounds, to: host).midX < $1.convert($1.bounds, to: host).midX }

        if let left { apply(to: left, bounce: true) }
        if let right { apply(to: right, bounce: false) }
    }

    private static func controls(in host: UIView) -> [UIControl] {
        var queue = host.subviews
        var result = [UIControl]()
        while !queue.isEmpty {
            let view = queue.removeFirst()
            if view.isHidden || view.alpha < 0.05 { continue }
            if let control = view as? UIControl, control.isUserInteractionEnabled {
                result.append(control)
            }
            queue.append(contentsOf: view.subviews)
        }
        return result
    }

    fileprivate static func liquidAssButton(for control: UIControl) -> NSObject? {
        (objc_getAssociatedObject(control, &stateKey) as? PlayerChromeControlState)?.liquidButton
    }

    fileprivate static func sendTouchDown(to button: NSObject, point: CGPoint) -> Bool {
        guard button.responds(to: liquidButtonTouchDown),
              let method = class_getInstanceMethod(object_getClass(button), liquidButtonTouchDown) else { return false }
        typealias TouchDown = @convention(c) (AnyObject, Selector, CGPoint) -> Void
        let call = unsafeBitCast(method_getImplementation(method), to: TouchDown.self)
        call(button, liquidButtonTouchDown, point)
        return true
    }

    fileprivate static func sendTouchEnd(to button: NSObject) -> Bool {
        guard button.responds(to: liquidButtonTouchEnd),
              let method = class_getInstanceMethod(object_getClass(button), liquidButtonTouchEnd) else { return false }
        typealias TouchEnd = @convention(c) (AnyObject, Selector) -> Void
        let call = unsafeBitCast(method_getImplementation(method), to: TouchEnd.self)
        call(button, liquidButtonTouchEnd)
        return true
    }

    private static func makeLiquidAssBackground(for control: UIControl) -> (button: NSObject, background: UIView)? {
        guard LiquidGlass.usesLiquidAssRenderer,
              let buttonClass = NSClassFromString(liquidButtonClassName),
              class_getInstanceMethod(buttonClass, liquidButtonInitializer) != nil,
              class_getInstanceMethod(buttonClass, liquidButtonBackground) != nil,
              let allocated = class_createInstance(buttonClass, 0) else { return nil }

        typealias Initializer = @convention(c) (AnyObject, Selector, CGRect, NSString, CGFloat) -> Unmanaged<AnyObject>?
        let initializer = unsafeBitCast(
            method_getImplementation(class_getInstanceMethod(buttonClass, liquidButtonInitializer)!),
            to: Initializer.self
        )
        guard let initialized = initializer(
            allocated as AnyObject,
            liquidButtonInitializer,
            control.bounds,
            "" as NSString,
            3.0
        )?.takeRetainedValue() as? NSObject,
              let background = initialized.value(forKey: "backgroundContainer") as? UIView else {
            return nil
        }

        // Reuse the actual Liquid (Gl)ass framework's live backdrop, tint, rim and glow,
        // but keep its own touch handling disconnected so Spotify retains button actions.
        background.removeFromSuperview()
        background.frame = control.bounds
        background.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        background.isUserInteractionEnabled = false
        return (initialized, background)
    }

    private static func apply(to control: UIControl, bounce: Bool) {
        let state: PlayerChromeControlState
        if let existing = objc_getAssociatedObject(control, &stateKey) as? PlayerChromeControlState {
            state = existing
        } else {
            state = PlayerChromeControlState()
            objc_setAssociatedObject(control, &stateKey, state, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }

        if let liquidButton = state.liquidButton,
           let background = liquidButton.value(forKey: "backgroundContainer") as? UIView {
            background.frame = control.bounds
            background.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            if background.superview !== control { control.insertSubview(background, at: 0) }
        } else if let created = makeLiquidAssBackground(for: control) {
            state.liquidButton = created.button
            control.insertSubview(created.background, at: 0)
        } else if #available(iOS 26.0, *) {
            let surface: PlayerChromeSurface
            if let existing = state.surface, existing.superview === control {
                surface = existing
            } else {
                surface = PlayerChromeSurface()
                state.surface = surface
                control.insertSubview(surface, at: 0)
                surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            }

            surface.frame = control.bounds
            surface.layer.cornerRadius = min(control.bounds.width, control.bounds.height) / 2
            surface.layer.shadowPath = UIBezierPath(ovalIn: surface.bounds).cgPath
            control.sendSubviewToBack(surface)
        } else {
            // Pre-iOS-26 rendering is delegated to Liquid (Gl)ass; don't fake it with a blur.
            return
        }

        if bounce && !state.bounceInstalled {
            state.bounceInstalled = true
            control.addTarget(animator, action: #selector(PlayerChromePressAnimator.press(_:)), for: .touchDown)
            control.addTarget(animator, action: #selector(PlayerChromePressAnimator.release(_:)),
                             for: [.touchUpInside, .touchUpOutside, .touchCancel])
        }
    }
}

class PlayerChromeHostHook: ClassHook<UIViewController> {
    typealias Group = PlayerChromeGlassGroup
    static let targetName = "NowPlaying_ScrollImpl.NPVScrollViewController"

    func viewDidLayoutSubviews() {
        orig.viewDidLayoutSubviews()
        guard let host = target.viewIfLoaded else { return }
        PlayerChromeGlass.style(host)
    }
}

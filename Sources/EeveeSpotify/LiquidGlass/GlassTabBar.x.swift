import Darwin
import EeveeSpotifyC
import Orion
import UIKit

struct GlassTabBarGroup: HookGroup {}

// UIKit blur-based material used only before iOS 26. The native iOS 26 UITabBar
// platter remains untouched, while older systems get the same floating silhouette.
final class GlassFallbackPlatter: UIView {
    fileprivate let blurView = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterialDark))
    private let highlight = CAGradientLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear

        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.32
        layer.shadowRadius = 13
        layer.shadowOffset = CGSize(width: 0, height: 6)

        blurView.isUserInteractionEnabled = false
        blurView.clipsToBounds = true
        blurView.backgroundColor = UIColor(white: 0.08, alpha: 0.18)
        blurView.layer.borderWidth = 0.75
        blurView.layer.borderColor = UIColor.white.withAlphaComponent(0.22).cgColor
        addSubview(blurView)

        highlight.colors = [
            UIColor.white.withAlphaComponent(0.20).cgColor,
            UIColor.white.withAlphaComponent(0.055).cgColor,
            UIColor.clear.cgColor
        ]
        highlight.locations = [0, 0.48, 1]
        highlight.startPoint = CGPoint(x: 0.5, y: 0)
        highlight.endPoint = CGPoint(x: 0.5, y: 1)
        blurView.contentView.layer.insertSublayer(highlight, at: 0)
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        blurView.frame = bounds
        blurView.layer.cornerRadius = bounds.height / 2
        blurView.layer.cornerCurve = .continuous
        layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: bounds.height / 2).cgPath
        highlight.frame = blurView.contentView.bounds
    }
}

// The single selection pill drawn before iOS 26. It is a flat, tab-wide capsule that sits between the
// glass surface and the tab buttons, so the icons and labels stay crisp on top of it.
final class GlassSelectionPill: UIView {
    private static let restingAlpha: CGFloat = 0.17
    private static let pressedAlpha: CGFloat = 0.26

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = UIColor.white.withAlphaComponent(Self.restingAlpha)
        layer.borderWidth = 0.5
        layer.borderColor = UIColor.white.withAlphaComponent(0.16).cgColor
        layer.cornerCurve = .continuous
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.height / 2
    }

    // Pressing only brightens the pill. It never changes size, so it cannot balloon while dragging.
    func setPressed(_ pressed: Bool) {
        UIView.animate(withDuration: 0.18, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.backgroundColor = UIColor.white.withAlphaComponent(pressed ? Self.pressedAlpha : Self.restingAlpha)
        }
    }
}

// A real UITabBar over Spotify's hidden one: iOS 26 renders it as native Liquid Glass;
// iOS 16–25 use the lightweight UIKit material above. Taps are replayed on Spotify's items.
final class GlassSystemTabBar: UITabBar, UITabBarDelegate, UIGestureRecognizerDelegate {
    weak var stock: UIView?
    var sources: [GlassTabSource] = []

    // Liquid (Gl)ass paints its own smaller selection lens and a resting pill that can stay behind on the
    // previous tab. On top of it the glass bar draws one pill of its own and hides the others.
    fileprivate let selectionPill = GlassSelectionPill()
    private var selectionPan: UIPanGestureRecognizer?
    private var pillIndex: Int?
    private var pillTarget = CGRect.zero
    private var pillDragging = false
    private var pillSettles = false
    private var lastDispatch: (index: Int, time: CFTimeInterval)?

    override var selectedItem: UITabBarItem? {
        didSet { if selectedItem !== oldValue { setNeedsLayout() } }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        GlassTabBar.layoutFallback(self)
        guard GlassTabBar.drawsOwnPill else { return }
        installSelectionPill()
        GlassTabBar.neutralizeForeignSelection(in: self)
        layoutSelectionPill()
    }

    func tabBar(_ tabBar: UITabBar, didSelect item: UITabBarItem) {
        guard let index = items?.firstIndex(of: item), index < sources.count else { return }
        // A drag that ends on a tab and the tap UIKit reports for it are the same selection.
        let now = CACurrentMediaTime()
        if let last = lastDispatch, last.index == index, now - last.time < 0.25 { return }
        lastDispatch = (index, now)
        switch sources[index] {
        case .stock(let source):
            CustomTabs.deselect()
            GlassTabBar.holdSelection(index)
            if !EeveeFireTap(source) {
                eeveeLog("[EeveeSpotify][Glass] Tab %d '%@' tap FAILED", index, item.title ?? "")
            }
        case .custom(let tab):
            GlassTabBar.releaseSelection()
            CustomTabs.open(tab)
            if let stock { GlassTabBar.sync(stock) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            if let stock = self?.stock { GlassTabBar.sync(stock) }
        }
    }

    // MARK: Selection pill

    // Liquid (Gl)ass can register its classes after the bar exists, so this runs from layout and only once.
    private func installSelectionPill() {
        guard selectionPan == nil else { return }
        selectionPill.isHidden = true
        addSubview(selectionPill)
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleSelectionPan(_:)))
        pan.cancelsTouchesInView = false
        pan.delegate = self
        addGestureRecognizer(pan)
        selectionPan = pan
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer, pan === selectionPan else {
            return super.gestureRecognizerShouldBegin(gestureRecognizer)
        }
        let velocity = pan.velocity(in: self)
        return abs(velocity.x) > abs(velocity.y)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }

    // UIKit's own buttons give the real slot of every tab; equal slots across the glass surface cover
    // the moment before they are laid out.
    private func slotFrames() -> [CGRect]? {
        guard let tabItems = items, !tabItems.isEmpty else { return nil }
        let buttons = subviews
            .filter { NSStringFromClass(type(of: $0)).hasSuffix("UITabBarButton") && $0.bounds.width > 1 }
            .sorted { $0.frame.minX < $1.frame.minX }
        if buttons.count == tabItems.count { return buttons.map { $0.frame } }
        let surface = GlassTabBar.surfaceFrame(of: self)
        guard surface.width > 0 else { return nil }
        let width = surface.width / CGFloat(tabItems.count)
        return tabItems.indices.map { CGRect(x: surface.minX + width * CGFloat($0), y: surface.minY, width: width, height: surface.height) }
    }

    private func keepPillAboveSurface() {
        guard let current = subviews.firstIndex(of: selectionPill) else { return }
        guard let surface = GlassTabBar.surfaceView(of: self), surface.superview === self,
              let surfaceIndex = subviews.firstIndex(of: surface) else {
            if current != 0 { sendSubviewToBack(selectionPill) }
            return
        }
        if current != surfaceIndex + 1 { insertSubview(selectionPill, aboveSubview: surface) }
    }

    private func layoutSelectionPill() {
        guard let tabItems = items, !tabItems.isEmpty, bounds.width > 40, bounds.height > 1,
              let current = selectedItem, let index = tabItems.firstIndex(where: { $0 === current }),
              let slots = slotFrames(), index < slots.count else {
            if !selectionPill.isHidden { selectionPill.isHidden = true }
            pillIndex = nil
            pillTarget = .zero
            return
        }
        keepPillAboveSurface()
        if pillDragging { return }

        let surface = GlassTabBar.surfaceFrame(of: self)
        let slot = slots[index]
        let inset: CGFloat = 4
        let target = CGRect(x: slot.minX + 2, y: surface.minY + inset,
                            width: slot.width - 4, height: surface.height - inset * 2)
        guard target.width > 8, target.height > 8, target.minX.isFinite, target.minY.isFinite else { return }

        if selectionPill.isHidden {
            selectionPill.isHidden = false
            UIView.performWithoutAnimation { selectionPill.frame = target }
            pillIndex = index
            pillTarget = target
            return
        }
        // Layout runs constantly; an unchanged target must not restart a spring that is already moving.
        if target == pillTarget && !pillSettles { return }
        let animated = (index != pillIndex || pillSettles) && window != nil
        pillIndex = index
        pillTarget = target
        pillSettles = false
        if animated {
            UIView.animate(withDuration: 0.42, delay: 0, usingSpringWithDamping: 0.82, initialSpringVelocity: 0.3,
                           options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.selectionPill.frame = target
            }
        } else {
            selectionPill.layer.removeAllAnimations()
            UIView.performWithoutAnimation { selectionPill.frame = target }
        }
    }

    @objc private func handleSelectionPan(_ pan: UIPanGestureRecognizer) {
        guard let tabItems = items, !tabItems.isEmpty, let slots = slotFrames(), slots.count == tabItems.count,
              let first = slots.first, let last = slots.last else { return }
        let x = pan.location(in: self).x
        switch pan.state {
        case .began, .changed:
            guard !selectionPill.isHidden else { return }
            pillDragging = true
            var frame = selectionPill.layer.presentation()?.frame ?? selectionPill.frame
            selectionPill.layer.removeAllAnimations()
            let lowest = first.minX + 2
            let highest = max(lowest, last.maxX - 2 - frame.width)
            frame.origin.x = min(max(x - frame.width / 2, lowest), highest)
            selectionPill.frame = frame
            selectionPill.setPressed(true)
        case .ended:
            pillDragging = false
            pillSettles = true
            selectionPill.setPressed(false)
            let nearest = slots.enumerated().min { abs($0.element.midX - x) < abs($1.element.midX - x) }?.offset ?? 0
            let item = tabItems[nearest]
            if selectedItem !== item {
                selectedItem = item
                delegate?.tabBar?(self, didSelect: item)
            }
            setNeedsLayout()
        case .cancelled, .failed:
            pillDragging = false
            pillSettles = true
            selectionPill.setPressed(false)
            setNeedsLayout()
        default:
            break
        }
    }
}

enum GlassTabSource: Equatable {
    case stock(UIView)
    case custom(CustomTab)
}

enum GlassTabBar {
    static let meter = PerfMeter("Glass][TabBar")
    static weak var stock: UIView?
    private static var barKey: UInt8 = 0
    private static var iconCache: [IconKey: UIImage] = [:]
    private static var liveMisses: [IconKey: Int] = [:]
    private static weak var row: UIStackView?
    private static weak var platterView: UIView?
    private static var retries = 0
    private static var waitRetries = 0
    private static var waitScheduled = false
    private static var revealedWhileInactive = false
    private static var launchTabApplied = false
    private static var filmKey: UInt8 = 0
    private static var fallbackKey: UInt8 = 0
    private static var platterLogged = false
    private static var syncing = false
    private static var held: (index: Int, until: CFTimeInterval)?
    private static var concealKey: UInt8 = 0
    private static var subviewsLogged = false
    fileprivate static let clearIndicator: UIImage = {
        UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { _ in }
    }()

    // Before iOS 26 the system draws no selection pill, so Liquid (Gl)ass supplies one. The glass bar then
    // owns a single pill; without Liquid (Gl)ass the UIKit fallback keeps looking the way it always has.
    fileprivate static let beforeNativeGlass: Bool = {
        if #available(iOS 26.0, *) { return false }
        return true
    }()
    private static var liquidAssSeen = false
    fileprivate static var drawsOwnPill: Bool {
        guard beforeNativeGlass else { return false }
        if !liquidAssSeen { liquidAssSeen = NSClassFromString("LGLiveBackdropView") != nil }
        return liquidAssSeen
    }
    private static let tintObserver = NotificationCenter.default.addObserver(
        forName: .eeveeAlbumColorChanged, object: nil, queue: .main
    ) { _ in
        if let stock, let bar = objc_getAssociatedObject(stock, &barKey) as? GlassSystemTabBar { applyTint(bar) }
    }
    private static var options = UserDefaults.tabBarOptions
    private static var appliedOptions: TabBarOptions?
    private static let observer = NotificationCenter.default.addObserver(
        forName: .eeveeTabBarOptionsChanged, object: nil, queue: .main
    ) { _ in
        options = UserDefaults.tabBarOptions
        // Launch skips the hook when no custom tab is saved yet, so the first add has to arm it before the bar syncs.
        activateGlassCustomTabs()
        if let stock { sync(stock) }
    }
    // A cold launch can lay the stock bar out before its tabs exist, and sometimes nothing lays it out
    // again until the app is backgrounded and reopened. Becoming active is what used to rescue the bar,
    // so sync here as well and rebuild once if the first reveal happened before the scene was active.
    private static let activationObserver = NotificationCenter.default.addObserver(
        forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
    ) { _ in
        guard let stock else { return }
        waitRetries = 0
        waitScheduled = false
        if revealedWhileInactive,
           let bar = objc_getAssociatedObject(stock, &barKey) as? GlassSystemTabBar, !bar.isHidden {
            revealedWhileInactive = false
            rebuild(bar)
            eeveeLog("[EeveeSpotify][Glass] Tab bar rebuilt after activation")
        }
        sync(stock)
    }

    static func sync(_ stock: UIView) {
        _ = observer
        _ = tintObserver
        _ = activationObserver
        self.stock = stock
        let bar = systemBar(on: stock)
        // Spotify collapses and moves its tab bar while the player opens. A zero-sized stock view must not
        // reach UIKit or Liquid (Gl)ass as a degenerate frame, so the last good layout is left alone.
        guard stock.bounds.width > 40, stock.bounds.height > 1 else {
            waitForTabs(stock)
            return
        }
        // row.superview?.layoutIfNeeded() re-enters the layout hook; the nested pass would only repeat the outer one.
        guard !syncing else { return }
        syncing = true
        defer { syncing = false }
        guard let row = tabRow(in: stock) else {
            waitForTabs(stock)
            return
        }
        row.superview?.layoutIfNeeded()

        let tabs = row.arrangedSubviews.filter { !$0.isHidden && $0.bounds.width >= 20 }
        guard !tabs.isEmpty else {
            waitForTabs(stock)
            return
        }
        waitRetries = 0
        let labels = Dictionary(tabs.map { (ObjectIdentifier($0), label(in: $0)) }) { first, _ in first }
        func labelOf(_ tab: UIView) -> UILabel? { labels[ObjectIdentifier(tab)] ?? nil }
        func title(_ tab: UIView) -> String? { labelOf(tab)?.text }

        rememberTitles(tabs.compactMap(title), of: tabs.count)
        func key(_ source: GlassTabSource) -> String? {
            switch source {
            case .stock(let tab): return title(tab)
            case .custom(let tab): return tab.key
            }
        }
        func name(_ source: GlassTabSource) -> String? {
            switch source {
            case .stock(let tab): return title(tab)
            case .custom(let tab): return tab.displayTitle
            }
        }
        let customTabs = CustomTabs.available ? options.customTabs : []
        let sources = options.arrange(tabs.map(GlassTabSource.stock) + customTabs.map(GlassTabSource.custom), title: key)
        if sources != bar.sources || appliedOptions != options {
            bar.sources = sources
            appliedOptions = options
            bar.setItems(sources.enumerated().map {
                UITabBarItem(title: options.hideLabels ? nil : name($0.element), image: nil, tag: $0.offset)
            }, animated: false)
        }

        var missing = false
        let items = bar.items ?? []
        let activeFlags = sources.map { source -> Bool in
            guard case .stock(let tab) = source else { return false }
            return isActive(tab, label: labelOf(tab))
        }
        for ((item, entry), active) in zip(zip(items, sources), activeFlags) {
            let shownTitle = options.hideLabels ? nil : name(entry)
            if shownTitle != item.title { item.title = shownTitle }
            switch entry {
            case .custom(let tab):
                if item.image == nil {
                    item.image = tab.outlineImage
                    item.selectedImage = tab.image
                }
            case .stock(let source):
                let stockTitle = title(source)
                let normal = glyph(of: source, title: stockTitle, active: false, isActive: active)
                let filled = glyph(of: source, title: stockTitle, active: true, isActive: active)
                if let image = normal ?? filled, item.image !== image { item.image = image }
                if let image = filled ?? normal, item.selectedImage !== image { item.selectedImage = image }
            }
            missing = missing || item.image == nil
        }
        let custom = CustomTabs.selectedKey.flatMap { key in sources.firstIndex { if case .custom(let tab) = $0 { return tab.key == key } else { return false } } }
        // Right after a tap Spotify still reports the previous tab as active. Following that would bounce the
        // selection back for a moment, so the tapped tab stays selected until Spotify catches up.
        let stockActive = activeFlags.firstIndex(of: true)
        let active = custom ?? heldSelection(stockActive: stockActive) ?? stockActive
        if let active, active < items.count, bar.selectedItem !== items[active] { bar.selectedItem = items[active] }
        if missing && retries < 40 {
            retries += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { sync(stock) }
        }

        reveal(bar, over: stock, ready: !missing || retries >= 40)
        suppressStock(stock, except: bar)
        applyLaunchTab(tabs, title: title, label: labelOf)
        applyTint(bar)

        let frame = barFrame(in: stock)
        if bar.frame != frame { bar.frame = frame }
        if stock.subviews.last !== bar { stock.bringSubviewToFront(bar) }
    }

    fileprivate static func holdSelection(_ index: Int) {
        held = (index, CACurrentMediaTime() + 1)
    }

    fileprivate static func releaseSelection() {
        held = nil
    }

    private static func heldSelection(stockActive: Int?) -> Int? {
        guard let current = held else { return nil }
        if CACurrentMediaTime() > current.until || stockActive == current.index {
            held = nil
            return nil
        }
        return current.index
    }

    // Spotify can add or re-show views of its own (a selection pill, for one) next to the hidden tab row after the
    // reveal. They would show through the glass, so before iOS 26 everything but the glass bar stays hidden.
    private static func suppressStock(_ stock: UIView, except bar: UIView) {
        guard beforeNativeGlass, !bar.isHidden else { return }
        // Anything poking out of the bar (the Create menu opens above it) is not a leftover of the tab row.
        let inside = stock.bounds.insetBy(dx: -2, dy: -2)
        for sub in stock.subviews where sub !== bar && (sub.alpha != 0 || sub.isUserInteractionEnabled) && inside.contains(sub.frame) {
            sub.alpha = 0
            sub.isUserInteractionEnabled = false
        }
    }

    // Liquid (Gl)ass keeps a selection lens (and sometimes a resting pill) of its own next to the base surface. The
    // lens can stay stretched or stay behind on the old tab, so every Liquid (Gl)ass view but the base surface is
    // hidden and kept hidden; the glass bar's own pill replaces them.
    fileprivate static func neutralizeForeignSelection(in bar: GlassSystemTabBar) {
        guard let base = liquidAssPlatter(in: bar) else { return }
        if !subviewsLogged {
            subviewsLogged = true
            let layout = bar.subviews.map { "\(NSStringFromClass(type(of: $0))) \(NSStringFromCGRect($0.frame))" }
            eeveeLog("[EeveeSpotify][Glass] Tab bar subviews: %@", layout.joined(separator: " | "))
        }
        for view in bar.subviews where view !== base && view !== bar.selectionPill {
            guard NSStringFromClass(type(of: view)).hasPrefix("LG") else { continue }
            // A full-size overlay on the surface (an edge highlight, say) belongs to the glass itself, not to the
            // selection. A view that was hidden before stays hidden even if it later stretches that wide.
            let overlay = view.bounds.width >= base.bounds.width * 0.97 && view.bounds.height >= base.bounds.height * 0.9
            if overlay && objc_getAssociatedObject(view, &concealKey) == nil { continue }
            conceal(view)
        }
    }

    private static func conceal(_ view: UIView) {
        if view.alpha != 0 { view.alpha = 0 }
        if !view.isHidden { view.isHidden = true }
        if view.isUserInteractionEnabled { view.isUserInteractionEnabled = false }
        guard objc_getAssociatedObject(view, &concealKey) == nil else { return }
        let guards = [
            view.observe(\.isHidden, options: [.new]) { object, _ in if !object.isHidden { object.isHidden = true } },
            view.observe(\.alpha, options: [.new]) { object, _ in if object.alpha != 0 { object.alpha = 0 } }
        ]
        objc_setAssociatedObject(view, &concealKey, guards, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        eeveeLog("[EeveeSpotify][Glass] Hid Liquid (Gl)ass selection view %@ %@",
                 NSStringFromClass(type(of: view)), NSStringFromCGRect(view.frame))
    }

    // The glass surface the selection pill sits on: Liquid (Gl)ass's base platter, else the UIKit fallback.
    fileprivate static func surfaceView(of bar: UIView) -> UIView? {
        if let liquidAss = liquidAssPlatter(in: bar) { return liquidAss }
        return objc_getAssociatedObject(bar, &fallbackKey) as? GlassFallbackPlatter
    }

    fileprivate static func surfaceFrame(of bar: UIView) -> CGRect {
        if let surface = surfaceView(of: bar), surface.superview === bar, surface.bounds.width > 100 { return surface.frame }
        let inset: CGFloat = 11
        return CGRect(x: inset, y: 0, width: max(0, bar.bounds.width - inset * 2), height: min(58, bar.bounds.height))
    }

    // Spotify's own bar stays up until ours has every icon, so launch never shows an empty glass bar.
    private static func reveal(_ bar: GlassSystemTabBar, over stock: UIView, ready: Bool) {
        guard ready else { return }
        if bar.isHidden {
            for sub in stock.subviews where sub !== bar && sub.alpha != 0 {
                sub.alpha = 0
                sub.isUserInteractionEnabled = false
            }
            bar.alpha = 0
            bar.isHidden = false
            rebuild(bar)
            UIView.animate(withDuration: 0.2) { bar.alpha = 1 }
            eeveeLog("[EeveeSpotify][Glass] Tab bar revealed after %d retries", retries)
        }
        // Revealing before the scene is active can leave the glass platter blank until another layout
        // pass, which is why switching apps used to bring the bar back.
        if stock.window?.windowScene?.activationState != .foregroundActive {
            revealedWhileInactive = true
        }
    }

    // Items laid out while hidden (or before the scene is active) keep squashed or blank labels, so
    // they are rebuilt once the bar is on screen.
    private static func rebuild(_ bar: GlassSystemTabBar) {
        let selected = bar.selectedItem.flatMap { bar.items?.firstIndex(of: $0) }
        let fresh = (bar.items ?? []).map { UITabBarItem(title: $0.title, image: $0.image, selectedImage: $0.selectedImage) }
        bar.setItems(fresh, animated: false)
        if let selected, selected < fresh.count { bar.selectedItem = fresh[selected] }
        bar.setNeedsLayout()
        bar.layoutIfNeeded()
    }

    // A cold launch can run layout before Spotify adds or unhides its tab items, and no later layout
    // pass is guaranteed. Poll briefly while the glass bar is still hidden; once it is revealed the
    // normal layout/tap/foreground paths keep it in sync.
    private static func waitForTabs(_ stock: UIView) {
        guard !waitScheduled, waitRetries < 60,
              let bar = objc_getAssociatedObject(stock, &barKey) as? GlassSystemTabBar, bar.isHidden else { return }
        waitScheduled = true
        waitRetries += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak stock] in
            waitScheduled = false
            guard let stock else { return }
            sync(stock)
        }
    }

    private static func applyTint(_ bar: GlassSystemTabBar) {
        let color = options.albumTint == true ? AlbumColor.current?.withAlphaComponent(0.2) : nil
        guard let platter = platter(in: bar) else {
            if !platterLogged, color != nil {
                platterLogged = true
                eeveeLog("[EeveeSpotify][Glass] Tab bar platter not found, tint skipped")
            }
            return
        }
        let host: UIView
        if let fallback = platter as? GlassFallbackPlatter {
            host = fallback.blurView.contentView
        } else if let effect = platter as? UIVisualEffectView {
            host = effect.contentView
        } else {
            host = platter
        }
        let film: UIView
        if let existing = objc_getAssociatedObject(bar, &filmKey) as? UIView {
            film = existing
        } else {
            film = UIView()
            film.isUserInteractionEnabled = false
            objc_setAssociatedObject(bar, &filmKey, film, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        if film.superview !== host { host.insertSubview(film, at: 0) }
        film.frame = host.bounds
        film.layer.cornerRadius = host.bounds.height / 2
        film.layer.cornerCurve = .continuous
        if film.backgroundColor != color {
            UIView.animate(withDuration: 0.4) { film.backgroundColor = color }
        }
    }

    private static func platter(in bar: UIView) -> UIView? {
        // Liquid (Gl)ass hooks UIKit's UITabBar directly. Prefer its own live
        // renderer over our fallback so the two glass materials never stack.
        if let liquidAss = liquidAssPlatter(in: bar) {
            platterView = liquidAss
            return liquidAss
        }
        if let platterView, platterView.isDescendant(of: bar), platterView.bounds.width > 100 { return platterView }
        if #available(iOS 26.0, *) {
            platterView = bar.eeveeFirst(UIView.self) {
                $0 !== bar && NSStringFromClass(type(of: $0)).hasSuffix("PlatterView") && $0.bounds.width > 100
            }
            return platterView
        }
        platterView = nil
        return fallbackPlatter(in: bar)
    }

    // Liquid (Gl)ass 0.1.2 installs an LGLiveBackdropView for the UITabBar
    // surface and a separate, smaller LGLiveBackdropView for the selection lens.
    // Match only the wide, shallow base surface, not the animated selection lens.
    private static func liquidAssPlatter(in bar: UIView) -> UIView? {
        guard let glassClass = NSClassFromString("LGLiveBackdropView") else { return nil }
        let candidates = bar.subviews.filter { view in
            view !== bar && view.isKind(of: glassClass) &&
                view.bounds.width > 180 && view.bounds.height <= 90 &&
                view.bounds.width > view.bounds.height * 2.4
        }
        // A pressed lens can stretch across several tabs and look like a surface too; the base is always the widest.
        return candidates.max { $0.bounds.width < $1.bounds.width }
    }

    // On iOS 16–25, prefer Liquid (Gl)ass's own TabBar renderer when it has
    // injected one. Keep our UIKit material as a compatibility fallback when
    // Liquid (Gl)ass is missing, disabled for Spotify, or not loaded in-process.
    // iOS 26+ continues to use the system-provided native platter.
    fileprivate static func layoutFallback(_ bar: GlassSystemTabBar) {
        guard #available(iOS 26.0, *) else {
            if let liquidAss = liquidAssPlatter(in: bar) {
                platterView = liquidAss
                if let fallback = objc_getAssociatedObject(bar, &fallbackKey) as? GlassFallbackPlatter {
                    fallback.removeFromSuperview()
                    objc_setAssociatedObject(bar, &fallbackKey, nil, .OBJC_ASSOCIATION_ASSIGN)
                }
                if let film = objc_getAssociatedObject(bar, &filmKey) as? UIView {
                    film.removeFromSuperview()
                    objc_setAssociatedObject(bar, &filmKey, nil, .OBJC_ASSOCIATION_ASSIGN)
                }
                return
            }
            platterView = nil
            guard let platter = fallbackPlatter(in: bar) else { return }
            let bounds = bar.bounds
            let safeBottom = min(max(bar.safeAreaInsets.bottom, bar.stock?.safeAreaInsets.bottom ?? 0), max(0, bounds.height - 49))
            let contentHeight = max(49, bounds.height - safeBottom)
            let height = min(58, contentHeight)
            platter.frame = CGRect(x: 11, y: 0, width: max(0, bounds.width - 22), height: height)
            if bar.subviews.first !== platter { bar.sendSubviewToBack(platter) }
            return
        }
    }

    private static func fallbackPlatter(in bar: UIView) -> GlassFallbackPlatter? {
        if let existing = objc_getAssociatedObject(bar, &fallbackKey) as? GlassFallbackPlatter {
            if existing.superview !== bar { bar.insertSubview(existing, at: 0) }
            return existing
        }
        guard let tabBar = bar as? GlassSystemTabBar else { return nil }
        let platter = GlassFallbackPlatter(frame: .zero)
        objc_setAssociatedObject(bar, &fallbackKey, platter, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        bar.insertSubview(platter, at: 0)
        // Its first layout pass follows the bar's initial frame assignment.
        if tabBar.bounds.width > 0 { layoutFallback(tabBar) }
        return platter
    }

    private static func rememberTitles(_ titles: [String], of count: Int) {
        let titles = titles.filter { !$0.isEmpty }
        guard titles.count == count, titles != UserDefaults.knownTabs else { return }
        UserDefaults.knownTabs = titles
    }

    private static func applyLaunchTab(_ tabs: [UIView], title: (UIView) -> String?, label: (UIView) -> UILabel?) {
        guard !launchTabApplied, tabs.allSatisfy({ !(title($0) ?? "").isEmpty }) else { return }
        launchTabApplied = true
        guard let wanted = options.launchTab,
              let tab = tabs.first(where: { title($0) == wanted }),
              !isActive(tab, label: label(tab)) else { return }
        let fired = EeveeFireTap(tab)
        eeveeLog("[EeveeSpotify][Glass] Launch tab '%@' %@", wanted, fired ? "opened" : "FAILED")
    }

    private static func isActive(_ tab: UIView, label: UILabel?) -> Bool {
        iconIsActive(tab) == true || label?.textColor.isWhite == true
    }

    // Spotify lays its iPad tab bar out as a short full-width strip, well under the height a tab bar
    // needs for an icon plus a label. Inheriting that height squashes the items, so the glass bar gets
    // a floor of its own and is centred on Spotify's strip to keep the row where it was.
    // A bare 49pt strip is not enough on iOS 26: the glass platter is 62pt and squeezes its
    // labels into whatever height it is given. Grow upward instead of centring so banners that
    // shrink the strip (offline/data-saver) cannot cover the labels.
    private static let minimumBarHeight: CGFloat = 62

    // How much taller the glass bar had to grow than Spotify's current strip, so the now-playing
    // bar can move up by the same amount and keep its usual gap above the tab bar.
    static var extraHeight: CGFloat {
        guard let stock else { return 0 }
        let bounds = stock.bounds
        guard bounds.height > 0, bounds.height < minimumBarHeight else { return 0 }
        return minimumBarHeight - bounds.height
    }

    private static func barFrame(in stock: UIView) -> CGRect {
        let bounds = stock.bounds
        guard bounds.height > 0, bounds.height < minimumBarHeight else { return bounds }
        return CGRect(x: bounds.minX, y: bounds.maxY - minimumBarHeight,
                      width: bounds.width, height: minimumBarHeight)
    }

    private static func systemBar(on stock: UIView) -> GlassSystemTabBar {
        if let bar = objc_getAssociatedObject(stock, &barKey) as? GlassSystemTabBar { return bar }
        let bar = GlassSystemTabBar(frame: barFrame(in: stock))
        bar.isHidden = true
        bar.overrideUserInterfaceStyle = .dark
        bar.tintColor = UIColor(red: 0.12, green: 0.84, blue: 0.38, alpha: 1)
        bar.delegate = bar
        bar.stock = stock
        configureFallbackAppearance(bar)
        // The bar is a touch taller than Spotify's strip on iPad, so it must not be clipped away.
        stock.clipsToBounds = false
        retries = 0
        waitRetries = 0
        waitScheduled = false
        revealedWhileInactive = false
        objc_setAssociatedObject(stock, &barKey, bar, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        stock.addSubview(bar)
        return bar
    }

    private static func configureFallbackAppearance(_ bar: GlassSystemTabBar) {
        guard #available(iOS 26.0, *) else {
            let appearance = UITabBarAppearance()
            appearance.configureWithTransparentBackground()
            appearance.backgroundEffect = nil
            appearance.backgroundColor = .clear
            appearance.shadowColor = .clear

            let muted = UIColor.white.withAlphaComponent(0.68)
            let selected = UIColor(red: 0.12, green: 0.84, blue: 0.38, alpha: 1)
            for itemAppearance in [appearance.stackedLayoutAppearance, appearance.inlineLayoutAppearance, appearance.compactInlineLayoutAppearance] {
                itemAppearance.normal.iconColor = muted
                itemAppearance.normal.titleTextAttributes = [.foregroundColor: muted]
                itemAppearance.selected.iconColor = selected
                itemAppearance.selected.titleTextAttributes = [.foregroundColor: selected]
            }

            bar.isTranslucent = true
            bar.backgroundColor = .clear
            bar.barTintColor = .clear
            bar.unselectedItemTintColor = muted
            // The glass bar draws its own pill, so UIKit's indicator must stay empty.
            appearance.selectionIndicatorImage = clearIndicator
            bar.selectionIndicatorImage = clearIndicator
            bar.standardAppearance = appearance
            if #available(iOS 15.0, *) { bar.scrollEdgeAppearance = appearance }
            return
        }
    }

    private static func tabRow(in stock: UIView) -> UIStackView? {
        if let row, row.isDescendant(of: stock), row.arrangedSubviews.count >= 3 { return row }
        row = firstRow(in: stock)
        return row
    }

    private static func firstRow(in view: UIView) -> UIStackView? {
        var queue = view.subviews
        while !queue.isEmpty {
            let next = queue.removeFirst()
            if let stack = next as? UIStackView, stack.arrangedSubviews.count >= 3 { return stack }
            if !(next is GlassSystemTabBar) { queue += next.subviews }
        }
        return nil
    }

    private static func label(in item: UIView) -> UILabel? {
        item.eeveeFirst(UILabel.self) { !($0.text ?? "").isEmpty }
    }

    private static func iconView(in item: UIView) -> UIView? {
        item.eeveeFirst(UIView.self) { NSStringFromClass(type(of: $0)) == "SPTEncoreIconView" && $0.bounds.width >= 2 }
    }

    private static func iconIsActive(_ item: UIView) -> Bool? {
        guard let icon = iconView(in: item), icon.responds(to: NSSelectorFromString("isActive")) else { return nil }
        return icon.value(forKey: "isActive") as? Bool
    }

    private struct IconKey: Hashable {
        let title: String
        let active: Bool
        var file: String { active ? "\(title)-active" : title }
    }

    // Disk icons stand in until a live render replaces them, or for good once live renders keep failing.
    private static func glyph(of item: UIView, title: String?, active: Bool, isActive: Bool) -> UIImage? {
        guard let title else { return nil }
        let key = IconKey(title: title, active: active)
        if let cached = iconCache[key] { return cached }
        let stored = TabIconStore.load(key.file)
        guard stored == nil || liveMisses[key, default: 0] < 20 else { return stored }
        if let image = iconView(in: item).flatMap({ EeveeEncoreIconImage($0, active) ?? (isActive == active ? EeveeRenderTemplate($0) : nil) }) {
            TabIconStore.save(image, for: key.file)
            iconCache[key] = image
            return image
        }
        liveMisses[key, default: 0] += 1
        return stored
    }
}

class GlassTabBarViewHook: ClassHook<UIView> {
    typealias Group = GlassTabBarGroup
    static let targetName = "_TtC23NavigationUI_TabBarImpl10TabBarView"

    func layoutSubviews() {
        orig.layoutSubviews()
        activateGlassCustomTabs()
        GlassTabBar.meter.measure { GlassTabBar.sync(target) }
    }
}

class GlassTabBarContainerHook: ClassHook<UIViewController> {
    typealias Group = GlassTabBarGroup
    static let targetName = "_TtC23NavigationUI_TabBarImpl19TabBarContainerImpl"

    func setSelectedViewController(_ controller: UIViewController) {
        orig.setSelectedViewController(controller)
        DispatchQueue.main.async {
            guard let stock = GlassTabBar.stock else { return }
            GlassTabBar.meter.measure { GlassTabBar.sync(stock) }
        }
    }
}

struct CustomTabsGroup: HookGroup {}

enum CustomTabs {
    static weak var dispatcher: NSObject?
    fileprivate(set) static var available = false
    private(set) static var selectedKey: String?
    private static weak var page: UIViewController?
    private static var watch: Timer?
    private static let navigateShort = NSSelectorFromString("navigateToURI:options:interactionID:")
    private static let navigateFull = NSSelectorFromString("navigateToURI:options:reason:completionHandler:resultHandler:")

    // Spotify's own link dispatcher keeps the URI in-app; the system route would ask to open the other Spotify install.
    static func open(_ tab: CustomTab) {
        guard let url = URL(string: tab.uri) else {
            eeveeLog("[EeveeSpotify][CustomTabs] '%@' has an invalid URI %@", tab.title, tab.uri)
            return
        }
        guard let dispatcher else {
            eeveeLog("[EeveeSpotify][CustomTabs] '%@' not opened: link dispatcher not captured yet", tab.title)
            return
        }
        if dispatcher.responds(to: navigateShort) {
            typealias Navigate = @convention(c) (NSObject, Selector, NSURL, Int64, AnyObject?) -> Void
            unsafeBitCast(dispatcher.method(for: navigateShort), to: Navigate.self)(dispatcher, navigateShort, url as NSURL, 0, nil)
        } else if dispatcher.responds(to: navigateFull) {
            let reason: AnyObject? = {
                guard let reasonClass = NSClassFromString("SPTUBINavigationReason") else { return nil }
                let allocSel = NSSelectorFromString("alloc")
                let initSel = NSSelectorFromString("initWithSourceApplication:interactionID:")
                guard reasonClass.responds(to: allocSel), reasonClass.instancesRespond(to: initSel) else { return nil }
                guard let msgSend = dlsym(dlopen(nil, RTLD_LAZY), "objc_msgSend") else { return nil }
                typealias AllocFn = @convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>
                let allocFn = unsafeBitCast(msgSend, to: AllocFn.self)
                let raw = allocFn(reasonClass, allocSel)
                typealias InitFn = @convention(c) (Unmanaged<AnyObject>, Selector, AnyObject?, AnyObject?) -> Unmanaged<AnyObject>?
                let initFn = unsafeBitCast(msgSend, to: InitFn.self)
                guard let result = initFn(raw, initSel, nil, nil) else {
                    raw.release()
                    return nil
                }
                return result.takeRetainedValue()
            }()
            guard let reason else {
                eeveeLog("[EeveeSpotify][CustomTabs] '%@' not opened: navigation reason could not be created", tab.title)
                return
            }
            typealias Navigate = @convention(c) (NSObject, Selector, NSURL, Int64, AnyObject?, AnyObject?, AnyObject?) -> Void
            unsafeBitCast(dispatcher.method(for: navigateFull), to: Navigate.self)(dispatcher, navigateFull, url as NSURL, 0, reason, nil, nil)
        } else {
            eeveeLog("[EeveeSpotify][CustomTabs] '%@' not opened: link dispatcher has no known navigation method", tab.title)
            return
        }
        select(tab)
    }

    // The page is pushed on the current Spotify tab, so the custom tab stays selected only while that page is on screen.
    private static func select(_ tab: CustomTab) {
        selectedKey = tab.key
        page = nil
        watch?.invalidate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
            guard selectedKey == tab.key else { return }
            watch?.invalidate()
            watch = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
                guard let current = page else {
                    page = topController()
                    return
                }
                guard current.view.window == nil else { return }
                deselect()
            }
            watch?.fire()
        }
    }

    static func deselect() {
        guard selectedKey != nil else { return }
        selectedKey = nil
        page = nil
        watch?.invalidate()
        watch = nil
        if let stock = GlassTabBar.stock { GlassTabBar.sync(stock) }
    }

    private static func topController() -> UIViewController? {
        let window = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).first(where: \.isKeyWindow)
        var controller = window?.rootViewController
        while let current = controller {
            if let presented = current.presentedViewController { controller = presented; continue }
            if let nav = current as? UINavigationController, let top = nav.topViewController { controller = top; continue }
            if let visible = current.children.last(where: { $0.viewIfLoaded?.window != nil && $0.view.bounds.height > 300 }) {
                controller = visible
                continue
            }
            return current
        }
        return nil
    }

    static func capture(_ object: NSObject, _ via: String) {
        guard dispatcher !== object else { return }
        dispatcher = object
        eeveeLog("[EeveeSpotify][CustomTabs] Link dispatcher captured via %@", via)
    }
}

class LinkDispatcherHook: ClassHook<NSObject> {
    typealias Group = CustomTabsGroup
    static let targetName = "SPTLinkDispatcherImplementation"

    func setMainUILoaded(_ loaded: Bool) {
        orig.setMainUILoaded(loaded)
        CustomTabs.capture(target, "setMainUILoaded")
    }

    func navigateToURI(_ uri: NSURL, options: Int64, interactionID: AnyObject?) {
        CustomTabs.capture(target, "navigation")
        orig.navigateToURI(uri, options: options, interactionID: interactionID)
    }

    func navigateToURI(_ uri: NSURL, options: Int64, reason: AnyObject?, completionHandler: AnyObject?, resultHandler: AnyObject?) {
        CustomTabs.capture(target, "navigation")
        orig.navigateToURI(uri, options: options, reason: reason, completionHandler: completionHandler, resultHandler: resultHandler)
    }
}

func activateGlassCustomTabs() {
    guard !CustomTabs.available else { return }
    let glass = LiquidGlass.launchOptions
    let count = UserDefaults.tabBarOptions.customTabs.count
    guard glass.enabled, glass.tabBar, count > 0 else { return }
    let start = CFAbsoluteTimeGetCurrent()
    let found = NSClassFromString(LinkDispatcherHook.targetName) != nil
    if found {
        CustomTabsGroup().activate()
        CustomTabs.available = true
    }
    eeveeLog("[EeveeSpotify][CustomTabs] %d tabs, link dispatcher %@ (%.2f ms)", count, found ? "hooked" : "MISSING, custom tabs hidden",
             (CFAbsoluteTimeGetCurrent() - start) * 1000)
}

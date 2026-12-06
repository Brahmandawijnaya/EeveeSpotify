import Darwin
import EeveeSpotifyC
import Orion
import UIKit

struct GlassTabBarGroup: HookGroup {}

// A replacement UITabBar over Spotify's hidden one. iOS 15–25 use Liquid (Gl)ass
// surfaces; iOS 26+ uses the native system Liquid Glass platter.
final class GlassSystemTabBar: UITabBar, UITabBarDelegate, UIGestureRecognizerDelegate {
    weak var stock: UIView?
    var sources: [GlassTabSource] = []
    private var dragSelectionIndex: Int?
    private var dragStartIndex: Int?
    private var dragSelectionInstalled = false

    func installDragSelection() {
        guard !dragSelectionInstalled else { return }
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleDragSelection(_:)))
        pan.minimumNumberOfTouches = 1
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = true
        pan.delaysTouchesBegan = false
        pan.delaysTouchesEnded = false
        pan.delegate = self
        addGestureRecognizer(pan)
        dragSelectionInstalled = true
    }

    @objc private func handleDragSelection(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began:
            guard let items, !items.isEmpty else { return }
            dragStartIndex = selectedItem.flatMap { items.firstIndex(of: $0) } ?? 0
            updateDragSelection(at: gesture.location(in: self))
        case .changed:
            updateDragSelection(at: gesture.location(in: self))
        case .ended:
            updateDragSelection(at: gesture.location(in: self))
            if let index = dragSelectionIndex, let items, index < items.count,
               index != dragStartIndex {
                let item = items[index]
                selectedItem = item
                tabBar(self, didSelect: item)
            }
            dragSelectionIndex = nil
            dragStartIndex = nil
        case .cancelled, .failed:
            if let start = dragStartIndex, let items, start < items.count {
                selectedItem = items[start]
                setNeedsLayout()
            }
            dragSelectionIndex = nil
            dragStartIndex = nil
        default:
            break
        }
    }

    private func updateDragSelection(at point: CGPoint) {
        guard bounds.contains(point), let items, !items.isEmpty, bounds.width > 0 else { return }
        let raw = Int(point.x / bounds.width * CGFloat(items.count))
        let index = min(max(raw, 0), items.count - 1)
        guard dragSelectionIndex != index else { return }
        dragSelectionIndex = index
        let item = items[index]
        if selectedItem !== item {
            // Move the highlight while dragging, but defer navigation until touch-up.
            selectedItem = item
            setNeedsLayout()
        }
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
        let velocity = pan.velocity(in: self)
        return abs(velocity.x) > abs(velocity.y)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        false
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        GlassTabBar.layoutFallback(self)
        GlassTabBar.layoutSelection(self)
    }

    func tabBar(_ tabBar: UITabBar, didSelect item: UITabBarItem) {
        guard let index = items?.firstIndex(of: item), index < sources.count else { return }
        setNeedsLayout()
        switch sources[index] {
        case .stock(let source):
            CustomTabs.deselect()
            if !EeveeFireTap(source) {
                eeveeLog("[EeveeSpotify][Glass] Tab %d '%@' tap FAILED", index, item.title ?? "")
            }
        case .custom(let tab):
            CustomTabs.open(tab)
            if let stock { GlassTabBar.sync(stock) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            if let stock = self?.stock { GlassTabBar.sync(stock) }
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
    private static var rendererWaitRetries = 0
    private static var rendererWaitScheduled = false
    private static var revealedWhileInactive = false
    private static var launchTabApplied = false
    private static var filmKey: UInt8 = 0
    private static var selectionKey: UInt8 = 0
    private static var selectionTargetKey: UInt8 = 0
    private static var platterLogged = false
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
        rendererWaitRetries = 0
        rendererWaitScheduled = false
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
        let active = custom ?? activeFlags.firstIndex(of: true)
        if let active, active < items.count, bar.selectedItem !== items[active] { bar.selectedItem = items[active] }
        if missing && retries < 40 {
            retries += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { sync(stock) }
        }

        let rendererReady: Bool
        if #available(iOS 26.0, *) {
            rendererReady = true
        } else {
            rendererReady = liquidAssPlatter(in: bar) != nil
        }
        guard rendererReady else {
            // Keep Spotify's stock bar visible until Liquid (Gl)ass attaches its live surface.
            waitForRenderer(stock)
            return
        }
        rendererWaitRetries = 0
        rendererWaitScheduled = false

        reveal(bar, over: stock, ready: !missing || retries >= 40)
        applyLaunchTab(tabs, title: title, label: labelOf)
        applyTint(bar)

        let frame = barFrame(in: stock)
        if bar.frame != frame { bar.frame = frame }
        if stock.subviews.last !== bar { stock.bringSubviewToFront(bar) }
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

    private static func waitForRenderer(_ stock: UIView) {
        guard !rendererWaitScheduled, rendererWaitRetries < 60,
              let bar = objc_getAssociatedObject(stock, &barKey) as? GlassSystemTabBar,
              bar.isHidden else {
            if rendererWaitRetries >= 60 {
                eeveeLog("[EeveeSpotify][Glass] Waiting for Liquid (Gl)ass TabBar surface timed out; stock bar remains visible")
            }
            return
        }
        rendererWaitScheduled = true
        rendererWaitRetries += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak stock] in
            rendererWaitScheduled = false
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
        if let effect = platter as? UIVisualEffectView {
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
        if let liquidAss = liquidAssPlatter(in: bar) {
            platterView = liquidAss
            return liquidAss
        }
        if #available(iOS 26.0, *) {
            platterView = bar.eeveeFirst(UIView.self) {
                $0 !== bar && NSStringFromClass(type(of: $0)).hasSuffix("PlatterView") && $0.bounds.width > 100
            }
            return platterView
        }
        platterView = nil
        return nil
    }

    // Liquid (Gl)ass injects its live backdrop into UITabBar on iOS 15–25.
    // Match only the wide base surface; its separate animated selection lens is managed below.
    private static func liquidAssPlatter(in bar: UIView) -> UIView? {
        guard LiquidGlass.usesLiquidAssRenderer,
              let glassClass = NSClassFromString("LGLiveBackdropView") else { return nil }
        return bar.subviews.first { view in
            view !== bar && view.isKind(of: glassClass) &&
                view.bounds.width > 180 && view.bounds.height <= 90 &&
                view.bounds.width > view.bounds.height * 2.4
        }
    }

    // On legacy iOS, never substitute a local blur for Liquid (Gl)ass.
    fileprivate static func layoutFallback(_ bar: GlassSystemTabBar) {
        guard #available(iOS 26.0, *) else {
            guard LiquidGlass.usesLiquidAssRenderer else { return }
            platterView = liquidAssPlatter(in: bar)
            if let film = objc_getAssociatedObject(bar, &filmKey) as? UIView {
                film.removeFromSuperview()
                objc_setAssociatedObject(bar, &filmKey, nil, .OBJC_ASSOCIATION_ASSIGN)
            }
            return
        }
    }

    fileprivate static func layoutSelection(_ bar: GlassSystemTabBar) {
        // iOS 26 supplies its native selection lens. On legacy systems, replace Liquid (Gl)ass's
        // animated lens with an Eevee-managed LGLiveBackdropView using the TabBarSelection filter.
        // This keeps LiquidAss refraction while bounding selection geometry against repeated-tap growth.
        if #available(iOS 26.0, *) { return }
        hideLiquidAssSelectionLens(in: bar)
        guard let items = bar.items, !items.isEmpty,
              let selected = bar.selectedItem,
              let selectedIndex = items.firstIndex(of: selected),
              bar.bounds.width > 0, bar.bounds.height > 0 else { return }

        let buttons = tabButtons(in: bar)
        let itemFrame: CGRect
        if buttons.count == items.count {
            let button = buttons[selectedIndex]
            itemFrame = button.convert(button.bounds, to: bar)
        } else {
            let width = bar.bounds.width / CGFloat(items.count)
            itemFrame = CGRect(x: width * CGFloat(selectedIndex), y: 0,
                               width: width, height: bar.bounds.height)
        }

        let capsuleWidth = min(92, max(54, itemFrame.width * 0.82))
        let capsuleHeight = min(44, max(38, bar.bounds.height - 6))
        let targetFrame = CGRect(x: itemFrame.midX - capsuleWidth / 2,
                                 y: bar.bounds.midY - capsuleHeight / 2,
                                 width: capsuleWidth, height: capsuleHeight)
        guard let indicator = selectionPlatter(in: bar) else { return }
        if indicator.superview !== bar {
            let firstButtonIndex = buttons.first.flatMap { button in bar.subviews.firstIndex(of: button) }
            let insertIndex = min(firstButtonIndex ?? 1, bar.subviews.count)
            bar.insertSubview(indicator, at: insertIndex)
            setSelectionShape(indicator, pill: targetFrame)
            indicator.alpha = 0
            UIView.animate(withDuration: 0.18, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                indicator.alpha = 1
            }
        } else {
            // Animate only when the selected slot changes. layoutSubviews can run repeatedly;
            // comparing the requested pill frame prevents a new spring from starting on every pass.
            let previous = objc_getAssociatedObject(indicator, &selectionTargetKey) as? NSValue
            if previous?.cgRectValue != targetFrame {
                let update = { setSelectionShape(indicator, pill: targetFrame) }
                UIView.animate(withDuration: 0.30, delay: 0,
                               usingSpringWithDamping: 0.78, initialSpringVelocity: 0.55,
                               options: [.beginFromCurrentState, .allowUserInteraction], animations: update)
            }
        }
    }

    private static func hideLiquidAssSelectionLens(in bar: GlassSystemTabBar) {
        guard let glassClass = NSClassFromString("LGLiveBackdropView") else { return }
        let base = liquidAssPlatter(in: bar)
        let managedSelection = objc_getAssociatedObject(bar, &selectionKey) as? UIView
        var queue = bar.subviews
        while !queue.isEmpty {
            let view = queue.removeFirst()
            queue += view.subviews
            if let base, view === base || view.isDescendant(of: base) { continue }
            if let managedSelection, view === managedSelection || view.isDescendant(of: managedSelection) { continue }
            if view.isKind(of: glassClass) {
                view.isHidden = true
                view.transform = .identity
            }
        }
    }

    private static func tabButtons(in bar: GlassSystemTabBar) -> [UIView] {
        var queue = bar.subviews
        var result = [UIView]()
        while !queue.isEmpty {
            let view = queue.removeFirst()
            if NSStringFromClass(type(of: view)).contains("TabBarButton") {
                result.append(view)
            } else {
                queue += view.subviews
            }
        }
        return result.sorted {
            $0.convert($0.bounds, to: bar).minX < $1.convert($1.bounds, to: bar).minX
        }
    }

    private static func selectionPlatter(in bar: GlassSystemTabBar) -> UIView? {
        if let existing = objc_getAssociatedObject(bar, &selectionKey) as? UIView {
            return existing
        }
        guard LiquidGlass.usesLiquidAssRenderer,
              let glassClass = NSClassFromString("LGLiveBackdropView") else { return nil }

        let initializerSelector = NSSelectorFromString("initWithFrame:groupName:filterType:")
        guard let initializerMethod = class_getInstanceMethod(glassClass, initializerSelector),
              let allocated = class_createInstance(glassClass, 0) else { return nil }

        typealias Initializer = @convention(c) (AnyObject, Selector, CGRect, NSString?, NSString) -> Unmanaged<AnyObject>?
        let initializer = unsafeBitCast(method_getImplementation(initializerMethod), to: Initializer.self)
        guard let glass = initializer(
            allocated as AnyObject,
            initializerSelector,
            .zero,
            nil,
            "dylv.liquidglass.tabbarselect" as NSString
        )?.takeRetainedValue() as? UIView else { return nil }

        glass.isUserInteractionEnabled = false
        glass.isAccessibilityElement = false
        glass.accessibilityElementsHidden = true
        glass.backgroundColor = .clear
        glass.clipsToBounds = false
        glass.layer.masksToBounds = false
        glass.layer.cornerCurve = .continuous

        let noSpecularSelector = NSSelectorFromString("setLgSpecularEnabledOverride:")
        if glass.responds(to: noSpecularSelector),
           let method = class_getInstanceMethod(object_getClass(glass), noSpecularSelector) {
            typealias Setter = @convention(c) (AnyObject, Selector, NSNumber) -> Void
            unsafeBitCast(method_getImplementation(method), to: Setter.self)(
                glass, noSpecularSelector, NSNumber(value: false)
            )
        }

        objc_setAssociatedObject(bar, &selectionKey, glass, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return glass
    }

    private static func setSelectionShape(_ glass: UIView, pill: CGRect) {
        objc_setAssociatedObject(
            glass, &selectionTargetKey, NSValue(cgRect: pill), .OBJC_ASSOCIATION_RETAIN_NONATOMIC
        )
        // Liquid (Gl)ass captures a larger lens, then clips the optical shape to this capsule.
        let captureWidth = pill.width / 0.75
        let captureHeight = pill.height / 0.48
        let captureFrame = CGRect(
            x: pill.midX - captureWidth / 2,
            y: pill.midY - captureHeight / 2,
            width: captureWidth,
            height: captureHeight
        )
        glass.frame = captureFrame

        let shape = CGRect(
            x: (captureWidth - pill.width) / 2,
            y: (captureHeight - pill.height) / 2,
            width: pill.width,
            height: pill.height
        )
        let setRect = NSSelectorFromString("setLgShapeRect:")
        if glass.responds(to: setRect),
           let method = class_getInstanceMethod(object_getClass(glass), setRect) {
            typealias Setter = @convention(c) (AnyObject, Selector, CGRect) -> Void
            unsafeBitCast(method_getImplementation(method), to: Setter.self)(glass, setRect, shape)
        }
        let setRadius = NSSelectorFromString("setLgShapeCornerRadius:")
        if glass.responds(to: setRadius),
           let method = class_getInstanceMethod(object_getClass(glass), setRadius) {
            typealias Setter = @convention(c) (AnyObject, Selector, CGFloat) -> Void
            unsafeBitCast(method_getImplementation(method), to: Setter.self)(glass, setRadius, pill.height / 2)
        }
        glass.layer.cornerRadius = min(captureWidth, captureHeight) / 2

        let applySelector = NSSelectorFromString("applyFilters")
        if glass.responds(to: applySelector),
           let method = class_getInstanceMethod(object_getClass(glass), applySelector) {
            typealias Apply = @convention(c) (AnyObject, Selector) -> Void
            unsafeBitCast(method_getImplementation(method), to: Apply.self)(glass, applySelector)
        }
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
        bar.installDragSelection()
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
    guard glass.enabled, glass.tabBar, count > 0, LiquidGlass.rendererAvailable else { return }
    let start = CFAbsoluteTimeGetCurrent()
    let found = NSClassFromString(LinkDispatcherHook.targetName) != nil
    if found {
        CustomTabsGroup().activate()
        CustomTabs.available = true
    }
    eeveeLog("[EeveeSpotify][CustomTabs] %d tabs, link dispatcher %@ (%.2f ms)", count, found ? "hooked" : "MISSING, custom tabs hidden",
             (CFAbsoluteTimeGetCurrent() - start) * 1000)
}

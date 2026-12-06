import Foundation

private func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fatalError("FAIL: \(message)") }
}

private func read(_ path: String) -> String {
    var directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    while true {
        let candidate = directory.appendingPathComponent(path)
        if let text = try? String(contentsOf: candidate, encoding: .utf8) { return text }
        let parent = directory.deletingLastPathComponent()
        if parent.path == directory.path { break }
        directory = parent
    }
    fatalError("FAIL: could not read \(path)")
}

private let tabBar = read("Sources/EeveeSpotify/LiquidGlass/GlassTabBar.x.swift")
private let liquidGlass = read("Sources/EeveeSpotify/LiquidGlass/LiquidGlass.x.swift")
private let settings = read("Sources/EeveeSpotify/LiquidGlass/LiquidGlassSettingsView.swift")

require(!tabBar.contains("@available(iOS 26.0, *)\nfinal class GlassSystemTabBar"),
        "the tab-bar implementation must not be gated to iOS 26")
require(!tabBar.contains("@available(iOS 26.0, *)\nenum GlassTabBar"),
        "the tab-bar coordinator must be available on iOS 16")
require(tabBar.contains("UIBlurEffect(style: .systemThinMaterialDark)"),
        "pre-iOS-26 must use a UIKit material blur")
require(tabBar.contains("CAGradientLayer()") && tabBar.contains("layer.borderWidth"),
        "the fallback platter must include glass highlight and edge treatment")
require(tabBar.contains("fileprivate static func layoutFallback"),
        "the fallback platter must be laid out without replacing tab items")

let tabActivation = liquidGlass.range(of: "if options.tabBar {")
let ios26Gate = liquidGlass.range(of: "guard #available(iOS 26.0, *) else")
require(tabActivation != nil && ios26Gate != nil && tabActivation!.lowerBound < ios26Gate!.lowerBound,
        "the tab-bar hooks must activate before the iOS 26-only surfaces gate")
require(settings.contains("if #available(iOS 16.0, *) { return true }"),
        "the Liquid Glass settings entry must be available on iOS 16+")
require(settings.contains("Liquid (Gl)ass when installed and enabled") && settings.contains("UIKit blur fallback"),
        "older systems must be told about the optional Liquid (Gl)ass renderer and UIKit fallback")

print("Glass tab bar compatibility tests passed")

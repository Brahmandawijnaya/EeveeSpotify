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

let source = read("Sources/EeveeSpotify/LiquidGlass/GlassTabBar.x.swift")
let settings = read("Sources/EeveeSpotify/LiquidGlass/LiquidGlassSettingsView.swift")

require(source.contains("NSClassFromString(\"LGLiveBackdropView\")"),
        "detect Liquid (Gl)ass's runtime renderer without a hard dependency")
require(source.contains("private static func liquidAssPlatter(in bar: UIView)"),
        "find the Liquid (Gl)ass base platter")
require(source.contains("view.bounds.width > view.bounds.height * 2.4"),
        "avoid mistaking the smaller selection lens for the base platter")
require(source.contains("fallback.removeFromSuperview()"),
        "remove the fallback when Liquid (Gl)ass owns the tab-bar surface")
require(source.contains("return liquidAss"),
        "use the Liquid (Gl)ass renderer for album tint and platter lookup")
require(source.contains("fallbackPlatter(in: bar)"),
        "retain the UIKit fallback when Liquid (Gl)ass is not active")
require(settings.contains("Liquid (Gl)ass when installed and enabled"),
        "explain the optional Liquid (Gl)ass integration in settings")

print("Liquid (Gl)ass Tab Bar integration tests passed")

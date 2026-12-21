import AppKit
import ObjectiveC
import SwiftUI

// Renders the README screenshots from the real views. Paths and vaults are
// swapped for sample ones so no one's own folders end up in the images.

enum SnapshotStep {
    nonisolated(unsafe) static var value = 0
}

nonisolated(unsafe) var sampleHome = URL(fileURLWithPath: "/")

extension Bundle {
    @objc var sampleExecutableURL: URL? {
        URL(fileURLWithPath: "/Applications/Earshot.app/Contents/MacOS/Earshot")
    }
}

extension FileManager {
    @objc var sampleHomeDirectory: URL { sampleHome }
}

func swap(_ cls: AnyClass, _ original: Selector, _ replacement: Selector) {
    method_exchangeImplementations(
        class_getInstanceMethod(cls, original)!,
        class_getInstanceMethod(cls, replacement)!
    )
}

@MainActor
func render(step: Int, appearance: NSAppearance.Name, to url: URL) throws {
    SnapshotStep.value = step
    NSApp.appearance = NSAppearance(named: appearance)
    let window = NSWindow(
        contentRect: NSRect(x: -10_000, y: -10_000, width: 600, height: 560),
        styleMask: [.titled, .closable],
        backing: .buffered,
        defer: false
    )
    window.title = "Set up Earshot"
    window.contentView = NSHostingView(rootView: SetupView(settings: AppSettings()) {})
    window.orderFrontRegardless()
    RunLoop.main.run(until: Date().addingTimeInterval(1.5))

    let frame = window.contentView!.superview!
    frame.layoutSubtreeIfNeeded()
    let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds)!
    frame.cacheDisplay(in: frame.bounds, to: rep)
    window.orderOut(nil)
    try framed(rep, dark: appearance == .darkAqua).representation(using: .png, properties: [:])!.write(to: url)
}

/// Rounds the corners and adds a window shadow, as macOS draws them, on a
/// transparent margin so the image sits well on light and dark pages.
func framed(_ window: NSBitmapImageRep, dark: Bool) -> NSBitmapImageRep {
    let margin = 80, radius: CGFloat = 22
    let canvas = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: window.pixelsWide + margin * 2, pixelsHigh: window.pixelsHigh + margin * 2,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: canvas)
    let rect = NSRect(x: margin, y: margin, width: window.pixelsWide, height: window.pixelsHigh)
    let shape = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)

    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowBlurRadius = 50
    shadow.shadowOffset = NSSize(width: 0, height: -16)
    shadow.shadowColor = NSColor.black.withAlphaComponent(dark ? 0.55 : 0.28)
    shadow.set()
    NSColor.black.setFill()
    shape.fill()
    NSGraphicsContext.restoreGraphicsState()

    NSGraphicsContext.saveGraphicsState()
    shape.addClip()
    window.draw(in: rect)
    NSGraphicsContext.restoreGraphicsState()

    (dark ? NSColor.white.withAlphaComponent(0.18) : NSColor.black.withAlphaComponent(0.12)).setStroke()
    shape.lineWidth = 2
    shape.stroke()
    NSGraphicsContext.restoreGraphicsState()
    return canvas
}

let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
sampleHome = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)

swap(Bundle.self, #selector(getter: Bundle.executableURL), #selector(getter: Bundle.sampleExecutableURL))
swap(FileManager.self, #selector(getter: FileManager.homeDirectoryForCurrentUser), #selector(getter: FileManager.sampleHomeDirectory))

UserDefaults.standard.set(NSHomeDirectory() + "/Documents/Work", forKey: "vaultPath")
UserDefaults.standard.set("obsidian", forKey: "destination")
UserDefaults.standard.set("Calls", forKey: "subfolder")

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

let shots: [(Int, String)] = [(1, "notes"), (4, "test"), (5, "claude")]
MainActor.assumeIsolated {
    SpeechTest.shared.mine = "Testing, one two three."
    SpeechTest.shared.theirs = "This is the other side of the call."
    SpeechTest.shared.phase = .finished
    for (step, name) in shots {
        for (appearance, suffix) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            try! render(step: step, appearance: appearance, to: output.appendingPathComponent("\(name)-\(suffix).png"))
        }
    }
}
UserDefaults.standard.removePersistentDomain(forName: Bundle.main.bundleIdentifier!)

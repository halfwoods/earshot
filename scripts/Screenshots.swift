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

/// The menu during a call. The real one is a system menu, which can't be drawn
/// offscreen, so this copies its items and the app's own menu-bar icon.
struct CallMenu: View {
    let dark: Bool

    var body: some View {
        ZStack(alignment: .topTrailing) {
            LinearGradient(colors: dark ? [Color(red: 0.16, green: 0.2, blue: 0.3), Color(red: 0.28, green: 0.24, blue: 0.36)]
                                        : [Color(red: 0.62, green: 0.74, blue: 0.9), Color(red: 0.82, green: 0.76, blue: 0.9)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            HStack(spacing: 16) {
                MenuBarIcon(light: .transcribing, isBusy: true)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(.primary.opacity(0.15), in: RoundedRectangle(cornerRadius: 5))
                Image(systemName: "wifi")
                Image(systemName: "battery.100")
                Text("Fri 19 Dec  14:42")
            }
            .font(.system(size: 13))
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, maxHeight: 26, alignment: .trailing)
            .background(.ultraThinMaterial)
            menu.padding(.top, 30).padding(.trailing, 142)
        }
        .frame(width: 600, height: 350)
    }

    private var menu: some View {
        VStack(alignment: .leading, spacing: 0) {
            item("Transcribing: Acme renewal, since 14:30", enabled: false)
            item("You: 12 lines, them: 15. “Two years could work.”", enabled: false)
            item("Pause")
            item("Stop and save")
            divider
            Text("Recent calls").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                .padding(.horizontal, 10).padding(.top, 4).padding(.bottom, 2)
            item("Weekly check-in — 2026-12-18 10:00")
            item("Pricing with Sam — 2026-12-17 16:15")
            item("Onboarding: Northwind — 2026-12-16 13:30")
            divider
            item("Settings…", shortcut: "⌘,")
            item("Set up Earshot…")
            item("Check for updates…")
            item("Quit Earshot", shortcut: "⌘Q")
        }
        .font(.system(size: 13))
        .padding(5)
        .frame(width: 330)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.primary.opacity(0.12)))
        .shadow(color: .black.opacity(0.25), radius: 14, y: 6)
    }

    private var divider: some View {
        Rectangle().fill(.primary.opacity(0.12)).frame(height: 1).padding(.horizontal, 10).padding(.vertical, 5)
    }

    private func item(_ title: String, enabled: Bool = true, shortcut: String? = nil) -> some View {
        HStack {
            Text(title).lineLimit(1)
            Spacer()
            if let shortcut { Text(shortcut).foregroundStyle(.secondary) }
        }
        .foregroundStyle(enabled ? .primary : .secondary)
        .padding(.horizontal, 10).padding(.vertical, 3)
    }
}

@MainActor
func renderMenu(appearance: NSAppearance.Name, to url: URL) throws {
    NSApp.appearance = NSAppearance(named: appearance)
    let dark = appearance == .darkAqua
    let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 600, height: 350), styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = NSHostingView(rootView: CallMenu(dark: dark).environment(\.colorScheme, dark ? .dark : .light))
    window.orderFrontRegardless()
    RunLoop.main.run(until: Date().addingTimeInterval(1))
    let view = window.contentView!
    let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
    view.cacheDisplay(in: view.bounds, to: rep)
    window.orderOut(nil)
    try framed(rep, dark: dark).representation(using: .png, properties: [:])!.write(to: url)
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
    for (appearance, suffix) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
        try! renderMenu(appearance: appearance, to: output.appendingPathComponent("menu-\(suffix).png"))
    }
}
UserDefaults.standard.removePersistentDomain(forName: Bundle.main.bundleIdentifier!)

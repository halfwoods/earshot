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

/// The menu-bar panel, under a copy of the menu bar.
struct CallMenu: View {
    let dark: Bool
    let model: MenuPanelModel

    var body: some View {
        // Sized to the panel, so the desktop doesn't leave empty space below it.
        VStack(alignment: .trailing, spacing: 6) {
            HStack(spacing: 16) {
                MenuBarIcon(light: model.light, isBusy: model.light == .transcribing)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(.primary.opacity(0.15), in: RoundedRectangle(cornerRadius: 5))
                Image(systemName: "wifi")
                Image(systemName: "battery.100")
                // Real time, so the panel's "since" time matches the clock.
                Text("Fri 19 Dec  \(Date().formatted(date: .omitted, time: .shortened))")
            }
            .font(.system(size: 13))
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, maxHeight: 26, alignment: .trailing)
            .background(.ultraThinMaterial)
            MenuPanel(model: model, actions: MenuPanelActions())
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(.primary.opacity(0.12)))
                .shadow(color: .black.opacity(0.25), radius: 14, y: 6)
                .padding(.trailing, 92).padding(.bottom, 44)
        }
        .frame(width: 600)
        .background(LinearGradient(colors: dark ? [Color(red: 0.16, green: 0.2, blue: 0.3), Color(red: 0.28, green: 0.24, blue: 0.36)]
                                               : [Color(red: 0.62, green: 0.74, blue: 0.9), Color(red: 0.82, green: 0.76, blue: 0.9)],
                                    startPoint: .topLeading, endPoint: .bottomTrailing))
    }

    static func call(_ title: String, _ date: String, _ start: String, _ duration: String) -> CallNote {
        CallNote(url: URL(fileURLWithPath: "/\(title).md"), relativePath: "", title: title, date: date, start: start, duration: duration, app: "Zoom", attendees: [])
    }

    static let duringCall = MenuPanelModel(
        call: .recording(title: "Acme renewal", since: Date().addingTimeInterval(-12 * 60 - 7), paused: false),
        light: .transcribing,
        myLines: 12,
        theirLines: 15,
        theirName: "Sam Lee",
        lastLine: "Two years could work if the price holds.",
        recentCalls: [
            call("Weekly check-in", "2026-12-18", "10:00", "24 min"),
            call("Pricing with Sam", "2026-12-17", "16:15", "38 min"),
            call("Onboarding: Northwind", "2026-12-16", "13:30", "51 min"),
        ]
    )

    private static func meeting(_ title: String, in minutes: Double, for length: Double, on platform: String?, _ color: NSColor) -> UpcomingMeeting {
        let start = Date().addingTimeInterval(minutes * 60)
        return UpcomingMeeting(id: title, title: title, start: start, end: start.addingTimeInterval(length * 60), platformName: platform,
                               callApps: [], joinURL: platform == nil ? nil : URL(string: "https://zoom.us/j/1"),
                               calendarColor: color.cgColor, match: CalendarMatch(title: title, attendees: []), isCall: true)
    }

    static let betweenCalls = MenuPanelModel(
        call: .idle,
        light: .off,
        upcomingMeetings: [
            meeting("Acme renewal", in: -2, for: 30, on: "Zoom", .systemBlue),
            meeting("Northwind onboarding", in: 40, for: 45, on: "Google Meet", .systemPurple),
            meeting("Pricing with Sam", in: 180, for: 30, on: "Teams", .systemOrange),
        ],
        lastCalls: [
            "Northwind onboarding": LastCall(call: call("Onboarding: Northwind", "2026-12-16", "13:30", "51 min"), person: "Priya Nair"),
            "Pricing with Sam": LastCall(call: call("Pricing with Sam", "2026-12-10", "16:15", "38 min"), person: "Sam Lee"),
        ],
        recentCalls: [
            call("Weekly check-in", "2026-12-18", "10:00", "24 min"),
            call("Onboarding: Northwind", "2026-12-16", "13:30", "51 min"),
        ]
    )
}

@MainActor
func renderMenu(_ model: MenuPanelModel, appearance: NSAppearance.Name, to url: URL) throws {
    NSApp.appearance = NSAppearance(named: appearance)
    let dark = appearance == .darkAqua
    let host = NSHostingView(rootView: CallMenu(dark: dark, model: model).environment(\.colorScheme, dark ? .dark : .light))
    host.frame.size = host.fittingSize
    let window = NSWindow(contentRect: NSRect(origin: CGPoint(x: -10_000, y: -10_000), size: host.frame.size), styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    window.orderFrontRegardless()
    RunLoop.main.run(until: Date().addingTimeInterval(1))
    let view = window.contentView!
    let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
    view.cacheDisplay(in: view.bounds, to: rep)
    window.orderOut(nil)
    try framed(rep, dark: dark).representation(using: .png, properties: [:])!.write(to: url)
}

/// Sample calls in the sample vault, for the calls window. Returns the one to show.
func writeSampleCalls(to folder: URL) throws -> URL {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .current
    func at(_ day: Int, _ hour: Int, _ minute: Int) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }
    func lines(_ text: [(Speaker, String)]) -> [Segment] {
        text.enumerated().map { index, line in
            Segment(speaker: line.0, startMs: UInt64(4_000 + index * 7_000), endMs: UInt64(9_000 + index * 7_000), text: line.1)
        }
    }
    let others: [(String, Date, String, [Attendee])] = [
        ("Pricing with Sam", at(17, 16, 15), "Teams", [Attendee(name: "Sam Lee", email: nil)]),
        ("Weekly check-in", at(18, 10, 0), "Zoom", [Attendee(name: "Jane Smith", email: nil), Attendee(name: "Sam Lee", email: nil)]),
        ("Onboarding: Northwind", at(16, 13, 30), "Google Meet", [Attendee(name: "Priya Nair", email: nil)]),
        ("Intro with Globex", at(4, 11, 0), "Zoom", [Attendee(name: "Tom Becker", email: nil)]),
    ]
    for (title, start, app, attendees) in others {
        let transcript = CallTranscript(app: app, calendar: CalendarMatch(title: title, attendees: attendees), startedAt: start,
                                        endedAt: start.addingTimeInterval(1_800), segments: lines([(.me, "Thanks for joining.")]), pauses: [], endedEarly: nil)
        _ = try NoteWriter.save(transcript, to: folder, obsidianLinks: true)
    }
    let start = at(19, 14, 30)
    let acme = CallTranscript(
        app: "Zoom", calendar: CalendarMatch(title: "Acme renewal", attendees: [Attendee(name: "Jane Smith", email: nil)]),
        startedAt: start, endedAt: start.addingTimeInterval(32 * 60),
        segments: lines([
            (.them, "Hi, thanks for making the time."),
            (.me, "Of course. Shall we start with where things are?"),
            (.them, "Sure. We're happy with the product, but the price went up more than we planned for."),
            (.me, "That's fair. If you moved to a two-year term, I could keep this year's price."),
            (.them, "Two years could work, if finance approves it."),
            (.me, "I'll send the revised quote by Wednesday, and you'll check with finance?"),
            (.them, "Yes, I'll have an answer by Friday."),
        ]),
        pauses: [], endedEarly: nil)
    let note = try NoteWriter.save(acme, to: folder, obsidianLinks: true)
    try NoteWriter.add(CallSummary(
        overview: "Jane is happy with the product but the price rose more than planned. You offered to keep this year's price on a two-year term, and Jane will check with finance.",
        actionItems: ["You: send the revised two-year quote by Wednesday", "Jane: get an answer from finance by Friday"]
    ), to: note, written: NoteWriter.render(acme, obsidianLinks: true))
    return note
}

@MainActor
func renderCalls(showing note: URL, appearance: NSAppearance.Name, to url: URL) throws {
    NSApp.appearance = NSAppearance(named: appearance)
    let settings = AppSettings()
    // The sample vault, never the real one.
    settings.folderPath = note.deletingLastPathComponent().deletingLastPathComponent().path
    let library = CallLibrary(settings: settings)
    library.reload(selecting: note)
    let window = NSWindow(
        contentRect: NSRect(x: -10_000, y: -10_000, width: 940, height: 640),
        styleMask: [.titled, .closable, .resizable, .miniaturizable],
        backing: .buffered,
        defer: false
    )
    window.title = "Calls"
    window.contentView = NSHostingView(rootView: CallsView(settings: settings, library: library))
    window.orderFrontRegardless()
    RunLoop.main.run(until: Date().addingTimeInterval(2))

    let frame = window.contentView!.superview!
    frame.layoutSubtreeIfNeeded()
    let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds)!
    frame.cacheDisplay(in: frame.bounds, to: rep)
    window.orderOut(nil)
    try framed(rep, dark: appearance == .darkAqua).representation(using: .png, properties: [:])!.write(to: url)
}

/// The Settings window's toolbar tabs, as SwiftUI's Settings scene draws them.
final class SettingsTabs: NSObject, NSToolbarDelegate {
    static let tabs = [("General", "gearshape"), ("Calendar", "calendar"), ("Permissions", "lock"), ("Speech", "waveform"), ("AI apps", "sparkles")]
    var ids: [NSToolbarItem.Identifier] { Self.tabs.map { NSToolbarItem.Identifier($0.0) } }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { ids }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { ids }
    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { ids }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = id.rawValue
        item.image = NSImage(systemSymbolName: Self.tabs.first { $0.0 == id.rawValue }!.1, accessibilityDescription: nil)
        item.action = #selector(select)
        item.target = self
        return item
    }
    @objc func select() {}
}

@MainActor
func renderSettings(appearance: NSAppearance.Name, to url: URL) throws {
    NSApp.appearance = NSAppearance(named: appearance)
    let window = NSWindow(
        contentRect: NSRect(x: -10_000, y: -10_000, width: 620, height: 620),
        styleMask: [.titled, .closable],
        backing: .buffered,
        defer: false
    )
    window.title = "General"
    let tabs = SettingsTabs()
    let toolbar = NSToolbar(identifier: "settings")
    toolbar.delegate = tabs
    toolbar.displayMode = .iconAndLabel
    window.toolbar = toolbar
    window.toolbarStyle = .preference
    toolbar.selectedItemIdentifier = tabs.ids[0]
    window.contentView = NSHostingView(rootView: GeneralSettings(settings: AppSettings(), updates: .constant(true)))
    window.orderFrontRegardless()
    RunLoop.main.run(until: Date().addingTimeInterval(1))
    window.makeFirstResponder(nil)
    RunLoop.main.run(until: Date().addingTimeInterval(0.5))

    let frame = window.contentView!.superview!
    frame.layoutSubtreeIfNeeded()
    let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds)!
    frame.cacheDisplay(in: frame.bounds, to: rep)
    window.orderOut(nil)
    try framed(rep, dark: appearance == .darkAqua).representation(using: .png, properties: [:])!.write(to: url)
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
        try! renderMenu(CallMenu.duringCall, appearance: appearance, to: output.appendingPathComponent("menu-\(suffix).png"))
        try! renderMenu(CallMenu.betweenCalls, appearance: appearance, to: output.appendingPathComponent("upcoming-\(suffix).png"))
    }
    // Before the calls window, which points the notes folder at the sample calls.
    for (appearance, suffix) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
        try! renderSettings(appearance: appearance, to: output.appendingPathComponent("settings-\(suffix).png"))
    }
    let note = try! writeSampleCalls(to: sampleHome.appendingPathComponent("Documents/Work/Calls"))
    for (appearance, suffix) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
        try! renderCalls(showing: note, appearance: appearance, to: output.appendingPathComponent("calls-\(suffix).png"))
    }
}
UserDefaults.standard.removePersistentDomain(forName: Bundle.main.bundleIdentifier!)

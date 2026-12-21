import Foundation

/// The call apps Earshot watches.
struct WatchedApp {
    enum Kind {
        /// Mic use while running is a high-confidence call.
        case native
        /// Counts only while frontmost, or within 10 s of it: an open Phone or
        /// FaceTime window mustn't claim another app's mic use.
        case activationGated
        /// Medium confidence: a browser was frontmost when the mic came on.
        case browser
    }

    let bundleId: String
    let name: String
    let kind: Kind

    static let all: [WatchedApp] = [
        WatchedApp(bundleId: "us.zoom.xos", name: "Zoom", kind: .native),
        WatchedApp(bundleId: "com.microsoft.teams2", name: "Teams", kind: .native),
        WatchedApp(bundleId: "com.microsoft.teams", name: "Teams", kind: .native),
        WatchedApp(bundleId: "com.cisco.webex.meetingmanager", name: "Webex", kind: .native),
        WatchedApp(bundleId: "Cisco-Systems.Spark", name: "Webex", kind: .native),
        WatchedApp(bundleId: "com.tinyspeck.slackmacgap", name: "Slack", kind: .native),
        WatchedApp(bundleId: "io.aircall.phone", name: "Aircall", kind: .native),
        WatchedApp(bundleId: "com.dialpad.Dialpad", name: "Dialpad", kind: .native),
        WatchedApp(bundleId: "com.ringcentral.ringcentral", name: "RingCentral", kind: .native),
        WatchedApp(bundleId: "com.outreach.Outreach", name: "Outreach", kind: .native),
        WatchedApp(bundleId: "com.salesloft.Salesloft", name: "Salesloft", kind: .native),
        WatchedApp(bundleId: "com.apple.FaceTime", name: "FaceTime", kind: .activationGated),
        WatchedApp(bundleId: "com.apple.mobilephone", name: "Phone", kind: .activationGated),
        // Messaging apps stay open all day and also record voice messages, so
        // like Phone they only count while in front.
        WatchedApp(bundleId: "net.whatsapp.WhatsApp", name: "WhatsApp", kind: .activationGated),
        WatchedApp(bundleId: "org.whispersystems.signal-desktop", name: "Signal", kind: .activationGated),
        WatchedApp(bundleId: "com.hnc.Discord", name: "Discord", kind: .activationGated),
        WatchedApp(bundleId: "ru.keepcoder.Telegram", name: "Telegram", kind: .activationGated),
        WatchedApp(bundleId: "org.telegram.desktop", name: "Telegram", kind: .activationGated),
        WatchedApp(bundleId: "com.google.Chrome", name: "Chrome", kind: .browser),
        WatchedApp(bundleId: "com.apple.Safari", name: "Safari", kind: .browser),
        WatchedApp(bundleId: "org.mozilla.firefox", name: "Firefox", kind: .browser),
        WatchedApp(bundleId: "company.thebrowser.Browser", name: "Arc", kind: .browser),
        WatchedApp(bundleId: "com.microsoft.edgemac", name: "Edge", kind: .browser),
        WatchedApp(bundleId: "com.brave.Browser", name: "Brave", kind: .browser),
        WatchedApp(bundleId: "com.google.Chrome.beta", name: "Chrome Beta", kind: .browser),
        WatchedApp(bundleId: "com.google.Chrome.canary", name: "Chrome Canary", kind: .browser),
        WatchedApp(bundleId: "org.chromium.Chromium", name: "Chromium", kind: .browser),
        WatchedApp(bundleId: "com.vivaldi.Vivaldi", name: "Vivaldi", kind: .browser),
        WatchedApp(bundleId: "com.operasoftware.Opera", name: "Opera", kind: .browser),
        WatchedApp(bundleId: "company.thebrowser.dia", name: "Dia", kind: .browser),
        WatchedApp(bundleId: "app.zen-browser.zen", name: "Zen", kind: .browser),
        WatchedApp(bundleId: "org.mozilla.firefoxdeveloperedition", name: "Firefox", kind: .browser),
    ]

    static func named(_ bundleId: String) -> WatchedApp? {
        all.first { $0.bundleId == bundleId }
    }

    /// The provider family and target category `CallEndMonitor` expects.
    var callEndTarget: (providerFamily: String, targetCategory: String) {
        if kind == .browser { return ("other_meeting", "browser_meeting") }
        switch bundleId {
        case "us.zoom.xos": return ("zoom", "native_meeting_app")
        case "com.microsoft.teams2", "com.microsoft.teams": return ("teams", "native_meeting_app")
        case "com.cisco.webex.meetingmanager", "Cisco-Systems.Spark": return ("webex", "native_meeting_app")
        case "com.tinyspeck.slackmacgap": return ("slack", "native_meeting_app")
        default: return ("other_meeting", "native_meeting_app")
        }
    }
}

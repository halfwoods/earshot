import AppKit
import EventKit
import Foundation

struct Attendee: Equatable, Codable {
    let name: String?
    let email: String?
}

struct CalendarMatch: Codable, Equatable {
    let title: String
    let attendees: [Attendee]
}

/// A meeting coming up in the calendar, shown in the menu so its call can be
/// transcribed with one click.
struct UpcomingMeeting: Equatable, Identifiable {
    let id: String
    let title: String
    let start: Date
    let end: Date
    /// "Zoom", "Google Meet" and so on, when the invite has a call link.
    let platformName: String?
    /// Apps that could run the call, most likely first, for hang-up detection.
    let callApps: [String]
    /// The invite's Zoom, Teams, Meet, Webex or Slack link.
    var joinURL: URL? = nil
    let calendarColor: CGColor?
    let match: CalendarMatch
    /// A call link or someone else invited; a block of focus time is neither.
    let isCall: Bool

    /// The next `limit` calls that haven't ended, soonest first.
    static func select(_ meetings: [UpcomingMeeting], now: Date, limit: Int = 3) -> [UpcomingMeeting] {
        Array(meetings.filter { $0.isCall && $0.end > now }.sorted { $0.start < $1.start }.prefix(limit))
    }

    func when(now: Date, calendar: Calendar = .current) -> String {
        let time = DateFormatter()
        time.calendar = calendar
        time.timeZone = calendar.timeZone
        time.locale = calendar.locale ?? .current
        time.dateStyle = .none
        time.timeStyle = .short
        let range = "\(time.string(from: start))–\(time.string(from: end))"
        if start <= now { return "Now · until \(time.string(from: end))" }
        let minutes = Int((start.timeIntervalSince(now) / 60).rounded(.up))
        if minutes <= 60 { return "In \(minutes) min · \(range)" }
        if calendar.isDate(start, inSameDayAs: now) { return range }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(start, inSameDayAs: tomorrow) {
            return "Tomorrow \(range)"
        }
        let day = DateFormatter()
        day.calendar = calendar
        day.timeZone = calendar.timeZone
        day.locale = calendar.locale ?? .current
        day.setLocalizedDateFormatFromTemplate("EEE")
        return "\(day.string(from: start)) \(range)"
    }
}

/// Finds the Apple Calendar event behind a detected call. Accounts added in
/// System Settings → Internet Accounts (Google, Outlook, Exchange) show up
/// here too.
enum CalendarMatcher {
    static let window: TimeInterval = 15 * 60
    private static let store = EKEventStore()

    static var hasAccess: Bool {
        EKEventStore.authorizationStatus(for: .event) == .fullAccess
    }

    static var accessDenied: Bool {
        let status = EKEventStore.authorizationStatus(for: .event)
        return status == .denied || status == .restricted
    }

    static func requestAccess() async -> Bool {
        (try? await store.requestFullAccessToEvents()) ?? false
    }

    static var calendarCount: Int {
        hasAccess ? store.calendars(for: .event).count : 0
    }

    static func match(app: WatchedApp?, at now: Date = Date()) -> CalendarMatch? {
        guard hasAccess else { return nil }
        let predicate = store.predicateForEvents(
            withStart: now.addingTimeInterval(-window),
            end: now.addingTimeInterval(window),
            calendars: nil
        )
        let detected = app.flatMap(platform(forApp:))
        let candidates = store.events(matching: predicate).filter { event in
            !event.isAllDay && event.status != .canceled && !declined(event)
                && compatible(eventPlatform: platform(for: event), detected: detected, app: app)
        }
        let best = candidates.min { lhs, rhs in
            let lhsExact = detected != nil && platform(for: lhs) == detected
            let rhsExact = detected != nil && platform(for: rhs) == detected
            if lhsExact != rhsExact { return lhsExact }
            return abs(lhs.startDate.timeIntervalSince(now)) < abs(rhs.startDate.timeIntervalSince(now))
        }
        guard let best else { return nil }
        let title = best.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return CalendarMatch(title: title.isEmpty ? "Call" : title, attendees: attendees(of: best))
    }

    /// Calls in the next day, including ones already under way.
    static func upcoming(limit: Int = 3, now: Date = Date()) -> [UpcomingMeeting] {
        guard hasAccess else { return [] }
        let predicate = store.predicateForEvents(withStart: now, end: now.addingTimeInterval(24 * 60 * 60), calendars: nil)
        let meetings = store.events(matching: predicate)
            .filter { !$0.isAllDay && $0.status != .canceled && !declined($0) }
            .map { event -> UpcomingMeeting in
                let title = event.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let match = CalendarMatch(title: title.isEmpty ? "Call" : title, attendees: attendees(of: event))
                let platform = platform(for: event)
                return UpcomingMeeting(
                    id: (event.eventIdentifier ?? UUID().uuidString) + "@\(event.startDate.timeIntervalSince1970)",
                    title: match.title,
                    start: event.startDate,
                    end: event.endDate,
                    platformName: platform?.name,
                    callApps: platform.map(callApps(for:)) ?? [],
                    joinURL: joinURL(in: [event.url?.absoluteString, event.location, event.notes]),
                    calendarColor: event.calendar?.cgColor,
                    match: match,
                    isCall: platform != nil || !match.attendees.isEmpty
                )
            }
        return UpcomingMeeting.select(meetings, now: now, limit: limit)
    }

    /// The first call link in an invite's URL, location or notes.
    static func joinURL(in fields: [String?]) -> URL? {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return nil }
        for field in fields.compactMap({ $0 }) {
            let links = detector.matches(in: field, range: NSRange(field.startIndex..., in: field)).compactMap(\.url)
            if let link = links.first(where: isMeetingLink) { return link }
        }
        return nil
    }

    /// Invites can come from anyone, so only a meeting-shaped link on a call
    /// provider's own domain is opened, never any other page there. Dot
    /// segments, encoded slashes and backslashes are refused outright, since
    /// they let a link that looks like a meeting lead to another page.
    static func isMeetingLink(_ link: URL) -> Bool {
        guard link.scheme?.lowercased() == "https", let host = link.host?.lowercased(),
              let raw = URLComponents(url: link, resolvingAgainstBaseURL: false)?.percentEncodedPath.lowercased(),
              !raw.contains("%2f"), !raw.contains("%5c")
        else { return false }
        let path = link.path
        guard !path.contains("\\"),
              !path.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0 == "." || $0 == ".." })
        else { return false }
        func matches(_ pattern: String) -> Bool { path.range(of: pattern, options: .regularExpression) != nil }
        if host == "zoom.us" || host.hasSuffix(".zoom.us") { return matches(#"^/(j|w|my)/[A-Za-z0-9._-]+$"#) }
        if host == "teams.microsoft.com" || host == "teams.live.com" { return teamsMeetingPath(path) }
        if host == "meet.google.com" { return matches(#"^/[a-z]{3}-[a-z]{4}-[a-z]{3}$"#) }
        if host == "webex.com" || host.hasSuffix(".webex.com") {
            return matches(#"^/(meet|join)/[A-Za-z0-9._-]+$"#) || matches(#"^/[A-Za-z0-9_-]+/j\.php$"#)
        }
        if host == "app.slack.com" { return matches(#"^/huddle/[A-Z0-9]+/[A-Z0-9]+$"#) }
        return false
    }

    private static func teamsMeetingPath(_ path: String) -> Bool {
        path.range(of: #"^/l/meetup-join/[^/]+/[^/]+$"#, options: .regularExpression) != nil
            || path.range(of: #"^/meet/[A-Za-z0-9]+$"#, options: .regularExpression) != nil
    }

    /// Zoom and Teams links open their desktop app straight away with their
    /// own schemes, skipping the browser page that asks to open the app.
    static func appLink(for link: URL) -> URL? {
        guard isMeetingLink(link), let host = link.host?.lowercased() else { return nil }
        if host == "zoom.us" || host.hasSuffix(".zoom.us") {
            let parts = link.pathComponents
            guard parts.count == 3, parts[1] == "j", parts[2].allSatisfy(\.isASCIIDigit) else { return nil }
            let index = 1
            var components = URLComponents(string: "zoommtg://zoom.us/join")!
            var query = [URLQueryItem(name: "action", value: "join"), URLQueryItem(name: "confno", value: parts[index + 1])]
            if let password = URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "pwd" })?.value {
                query.append(URLQueryItem(name: "pwd", value: password))
            }
            components.queryItems = query
            return components.url
        }
        if host == "teams.microsoft.com" || host == "teams.live.com", teamsMeetingPath(link.path) {
            var components = URLComponents(url: link, resolvingAgainstBaseURL: false)
            components?.scheme = "msteams"
            return components?.url
        }
        return nil
    }

    private static func callApps(for platform: Platform) -> [String] {
        switch platform {
        case .zoom: return ["us.zoom.xos"]
        case .teams: return ["com.microsoft.teams2", "com.microsoft.teams"]
        case .webex: return ["com.cisco.webex.meetingmanager", "Cisco-Systems.Spark"]
        case .slack: return ["com.tinyspeck.slackmacgap"]
        case .meet:
            let browser = URL(string: "https://meet.google.com")
                .flatMap(NSWorkspace.shared.urlForApplication(toOpen:))
                .flatMap { Bundle(url: $0)?.bundleIdentifier }
            return browser.map { [$0] } ?? []
        }
    }

    private enum Platform {
        case zoom, teams, meet, webex, slack

        var name: String {
            switch self {
            case .zoom: return "Zoom"
            case .teams: return "Teams"
            case .meet: return "Google Meet"
            case .webex: return "Webex"
            case .slack: return "Slack huddle"
            }
        }
    }

    private static func platform(forApp app: WatchedApp) -> Platform? {
        switch app.callEndTarget.providerFamily {
        case "zoom": return .zoom
        case "teams": return .teams
        case "webex": return .webex
        case "slack": return .slack
        default: return nil
        }
    }

    private static func platform(for event: EKEvent) -> Platform? {
        let text = [event.url?.absoluteString, event.location, event.notes]
            .compactMap { $0?.lowercased() }
            .joined(separator: " ")
        if text.contains("zoom.us/") { return .zoom }
        if text.contains("teams.microsoft.com") || text.contains("teams.live.com") { return .teams }
        if text.contains("meet.google.com") { return .meet }
        if text.contains("webex.com") { return .webex }
        if text.contains("slack.com/huddle") { return .slack }
        return nil
    }

    /// An event linked to a different call app belongs to another call. A
    /// browser can run any of them, and an event without a link can be any call.
    private static func compatible(eventPlatform: Platform?, detected: Platform?, app: WatchedApp?) -> Bool {
        guard let eventPlatform, let detected, app?.kind != .browser else { return true }
        return eventPlatform == detected
    }

    private static func declined(_ event: EKEvent) -> Bool {
        event.attendees?.contains { $0.isCurrentUser && $0.participantStatus == .declined } ?? false
    }

    private static func attendees(of event: EKEvent) -> [Attendee] {
        var people = event.attendees ?? []
        if let organizer = event.organizer { people.insert(organizer, at: 0) }
        let participants = people.map { participant in
            Participant(
                name: participant.name,
                email: participant.url.absoluteString.lowercased().hasPrefix("mailto:")
                    ? String(participant.url.absoluteString.dropFirst("mailto:".count)).removingPercentEncoding
                    : nil,
                isCurrentUser: participant.isCurrentUser,
                isPerson: participant.participantType == .person || participant.participantType == .unknown
            )
        }
        // Accounts added in Internet Accounts are usually titled with their
        // address, which catches the user when the invite doesn't mark them.
        let own = [event.calendar?.title, event.calendar?.source?.title].compactMap { $0 }
        return attendees(from: participants, ownAddresses: own)
    }

    struct Participant {
        let name: String?
        let email: String?
        let isCurrentUser: Bool
        let isPerson: Bool
    }

    /// Everyone on the invite but the user, once each. The organizer is often
    /// listed again as an attendee, with or without a name, so people are
    /// matched by address first and then by name, keeping whichever name is known.
    static func attendees(from participants: [Participant], ownAddresses: [String] = []) -> [Attendee] {
        let own = Set(ownAddresses.map { $0.lowercased() }.filter { $0.contains("@") })
        var result: [Attendee] = []
        for participant in participants where participant.isPerson && !participant.isCurrentUser {
            let email = participant.email?.lowercased()
            if let email, own.contains(email) { continue }
            var name = participant.name?.trimmingCharacters(in: .whitespacesAndNewlines)
            if name?.isEmpty == true || name?.contains("@") == true { name = nil }
            guard name != nil || email != nil else { continue }
            let same = result.firstIndex { other in
                (email != nil && other.email?.lowercased() == email)
                    || (name != nil && other.name?.lowercased() == name?.lowercased())
            }
            if let same {
                let other = result[same]
                result[same] = Attendee(name: other.name ?? name, email: other.email ?? participant.email)
            } else {
                result.append(Attendee(name: name, email: participant.email))
            }
        }
        return result
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}

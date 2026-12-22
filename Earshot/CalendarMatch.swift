import EventKit
import Foundation

struct Attendee: Equatable, Codable {
    let name: String?
    let email: String?
}

struct CalendarMatch: Codable {
    let title: String
    let attendees: [Attendee]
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

    private enum Platform { case zoom, teams, meet, webex, slack }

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

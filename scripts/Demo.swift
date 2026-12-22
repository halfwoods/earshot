import AppKit
import SwiftUI

// Draws the README and website demo frame by frame: a call starts, Earshot
// asks, transcribes, and saves the note. The call and names are made up. The
// menu-bar icon is the app's own.

/// demo.sh sets a time zone where this is 14:xx. The panel's timer counts
/// from the real time, so the zone is shifted rather than the clock. Its
/// "since" time drifts by the seconds spent rendering, so rendering starts
/// early in a minute, where that drift stays in the note's minute.
let demoStart: Date = {
    while Calendar.current.component(.second, from: Date()) >= 15 { Thread.sleep(forTimeInterval: 1) }
    return Date()
}()
/// The call was 40 seconds old when Earshot asked about it, as the panel shows.
let callStart = demoStart.addingTimeInterval(-40)

func clock(_ date: Date, _ format: String = "HH:mm") -> String {
    let formatter = DateFormatter()
    formatter.dateFormat = format
    return formatter.string(from: date)
}

let framesPerSecond = 24.0
let duration = 13.0
let size = CGSize(width: 960, height: 540)

/// 0 before `start`, 1 after `start + length`, eased between.
func ramp(_ t: Double, _ start: Double, _ length: Double = 0.35) -> Double {
    let x = min(max((t - start) / length, 0), 1)
    return x * x * (3 - 2 * x)
}

func between(_ t: Double, _ start: Double, _ end: Double) -> Double {
    ramp(t, start) * (1 - ramp(t, end))
}

struct Demo: View {
    let t: Double

    // The story's beats, in seconds.
    private let callStarts = 0.3, asks = 1.3, transcribes = 3.2, menuOpens = 4.6, menuCloses = 7.0
    private let hangsUp = 8.0, saved = 8.7, opens = 10.0

    private var light: AppState.Light { t > transcribes + 0.3 && t < hangsUp + 0.4 ? .transcribing : .off }

    var body: some View {
        ZStack(alignment: .topLeading) {
            LinearGradient(colors: [Color(red: 0.16, green: 0.22, blue: 0.30), Color(red: 0.34, green: 0.30, blue: 0.38)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            call.opacity(between(t, callStarts, hangsUp + 0.2))
                .scaleEffect(0.96 + 0.04 * ramp(t, callStarts))
                .offset(x: 90, y: 92)
            note.opacity(ramp(t, opens + 0.2))
                .scaleEffect(0.96 + 0.04 * ramp(t, opens + 0.2))
                .offset(x: 190, y: 84)
            menuBar
            menu.opacity(between(t, menuOpens, menuCloses))
                .offset(x: 573, y: 36)
            notification(title: "Zoom call detected", text: "Transcribe it into your notes?", button: "Transcribe")
                .offset(x: slide(asks, transcribes + 0.1), y: 44)
            notification(title: "Call saved", text: "2026-12-19 \(clock(callStart, "HHmm")) Acme renewal", button: nil)
                .offset(x: slide(saved, opens + 0.1), y: 44)
            pointer
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .clipped()
        .environment(\.colorScheme, .dark)
    }

    private func slide(_ start: Double, _ end: Double) -> Double { 1000 - 424 * between(t, start, end) }

    private var menuBar: some View {
        HStack(spacing: 16) {
            Text("Calls").fontWeight(.semibold)
            Spacer()
            MenuBarIcon(light: light, isBusy: false)
            Image(systemName: "wifi")
            Image(systemName: "battery.100")
            Text("Fri 19 Dec  \(clock(demoStart.addingTimeInterval(t < hangsUp ? t : t + 32 * 60)))")
        }
        .font(.system(size: 14))
        .foregroundStyle(.white)
        .padding(.horizontal, 18)
        .frame(width: size.width, height: 30)
        .background(.black.opacity(0.35))
    }

    private var call: some View {
        VStack(spacing: 16) {
            HStack(spacing: 14) {
                tile("JS", "Jane Smith", Color(red: 0.36, green: 0.49, blue: 0.66), speaking: Int(t * 1.2) % 2 == 0)
                tile("Me", "You", Color(red: 0.47, green: 0.55, blue: 0.42), speaking: Int(t * 1.2) % 2 == 1)
            }
            Image(systemName: "phone.down.fill")
                .font(.system(size: 18))
                .foregroundStyle(.white)
                .frame(width: 64, height: 38)
                .background(Color(red: 0.86, green: 0.27, blue: 0.25), in: Capsule())
        }
        .padding(18)
        .frame(width: 500, height: 330)
        .background(Color(white: 0.13), in: RoundedRectangle(cornerRadius: 14))
        .shadow(color: .black.opacity(0.4), radius: 24, y: 10)
    }

    private func tile(_ initials: String, _ name: String, _ color: Color, speaking: Bool) -> some View {
        VStack(spacing: 12) {
            Text(initials)
                .font(.system(size: 28, weight: .medium))
                .frame(width: 84, height: 84)
                .background(color, in: Circle())
            Text(name).font(.system(size: 15))
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(white: 0.2), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.white.opacity(speaking ? 0.55 : 0), lineWidth: 2))
    }

    private func notification(title: String, text: String, button: String?) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "waveform")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(LinearGradient(colors: [Color(red: 0.55, green: 0.45, blue: 1), Color(red: 0.36, green: 0.27, blue: 0.85)], startPoint: .top, endPoint: .bottom), in: RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 14, weight: .semibold))
                Text(text).font(.system(size: 13)).foregroundStyle(.white.opacity(0.75))
            }
            .lineLimit(1)
            Spacer(minLength: 0)
            if let button {
                Text(button)
                    .font(.system(size: 13, weight: .medium))
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(.white.opacity(0.2), in: RoundedRectangle(cornerRadius: 7))
                    .fixedSize()
            }
        }
        .foregroundStyle(.white)
        .padding(12)
        .frame(width: 368, height: 68)
        .background(Color(white: 0.22), in: RoundedRectangle(cornerRadius: 16))
        .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
    }

    /// The real menu-bar panel, a moment into the call.
    private var menu: some View {
        let model = MenuPanelModel(
            call: .recording(title: "Acme renewal", since: Date().addingTimeInterval(-(t - transcribes) - 40), paused: false),
            light: .transcribing,
            myLines: 3,
            theirLines: 4,
            theirName: "Jane Smith",
            lastLine: "Two years could work, if finance approves it."
        )
        return MenuPanel(model: model, actions: MenuPanelActions())
            .background(Color(white: 0.17), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(.white.opacity(0.12)))
            .shadow(color: .black.opacity(0.4), radius: 16, y: 8)
    }

    private var note: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("Acme renewal — 2026-12-19 \(clock(callStart))").font(.system(size: 22, weight: .bold))
            Text("Attendees: \(Text("Jane Smith").foregroundColor(Color(red: 0.65, green: 0.60, blue: 0.98)))")
                .foregroundStyle(.white.opacity(0.7))
            Divider().overlay(.white.opacity(0.2))
            line("Jane Smith", "00:04", "Hi, thanks for making the time.", 0)
            line("Me", "00:07", "Of course. Shall we start with where things are?", 1)
            line("Jane Smith", "00:12", "Two years could work, if finance approves it.", 2)
            line("Me", "00:19", "I'll send the revised quote by Wednesday.", 3)
        }
        .font(.system(size: 15))
        .foregroundStyle(.white)
        .padding(28)
        .frame(width: 580, height: 370, alignment: .topLeading)
        .background(Color(white: 0.12), in: RoundedRectangle(cornerRadius: 14))
        .shadow(color: .black.opacity(0.45), radius: 26, y: 12)
    }

    private func line(_ speaker: String, _ time: String, _ text: String, _ index: Double) -> some View {
        Text("\(Text(speaker).bold()) \(Text("[\(time)]").foregroundColor(.white.opacity(0.5))): \(text)")
            .opacity(ramp(t, opens + 0.5 + index * 0.18))
    }

    private var pointer: some View {
        // Where the pointer is headed, and when it gets there.
        let stops: [(Double, CGPoint)] = [
            (0, CGPoint(x: 560, y: 470)), (transcribes, CGPoint(x: 888, y: 80)), (menuOpens, CGPoint(x: 738, y: 17)),
            (menuCloses, CGPoint(x: 738, y: 17)), (hangsUp, CGPoint(x: 342, y: 386)), (opens, CGPoint(x: 760, y: 80)),
            (duration, CGPoint(x: 800, y: 470)),
        ]
        var place = stops[0].1
        for (from, to) in zip(stops, stops.dropFirst()) where t >= from.0 {
            let travel = min(1.0, to.0 - from.0)
            let x = ramp(t, to.0 - travel, travel * 0.8)
            place = CGPoint(x: from.1.x + (to.1.x - from.1.x) * x, y: from.1.y + (to.1.y - from.1.y) * x)
        }
        let pressed = [transcribes, menuOpens, hangsUp, opens].contains { abs(t - $0) < 0.09 }
        return Image(systemName: "cursorarrow")
            .font(.system(size: 24))
            .foregroundStyle(.white)
            .shadow(color: .black, radius: 1.5)
            .scaleEffect(pressed ? 0.8 : 1, anchor: .topLeading)
            .offset(x: place.x - 8, y: place.y - 4)
    }
}

_ = demoStart
let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
_ = NSApplication.shared
MainActor.assumeIsolated {
    for frame in 0..<Int(duration * framesPerSecond) {
        autoreleasepool {
            let renderer = ImageRenderer(content: Demo(t: Double(frame) / framesPerSecond))
            renderer.scale = 2
            let rep = NSBitmapImageRep(cgImage: renderer.cgImage!)
            try! rep.representation(using: .png, properties: [:])!
                .write(to: output.appendingPathComponent(String(format: "%04d.png", frame)))
        }
    }
}

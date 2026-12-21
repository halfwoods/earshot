import AppKit
import SwiftUI

// Renders the 1280×640 image GitHub shows when the repository is linked.
// Upload it in the repository's Settings → Social preview.

let assets = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
func image(_ name: String) -> NSImage { NSImage(contentsOf: assets.appendingPathComponent(name))! }

struct Preview: View {
    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.16, green: 0.12, blue: 0.36), Color(red: 0.07, green: 0.05, blue: 0.16)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            RadialGradient(colors: [Color(red: 0.5, green: 0.4, blue: 1).opacity(0.45), .clear], center: .init(x: 0.82, y: 0.45), startRadius: 0, endRadius: 520)
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 26) {
                    Image(nsImage: image("icon.png")).resizable().frame(width: 150, height: 150).padding(-14)
                    Text("Earshot").font(.system(size: 96, weight: .bold)).foregroundStyle(.white)
                    Text("Your calls, transcribed on your Mac and saved as notes.")
                        .font(.system(size: 32, weight: .medium)).foregroundStyle(.white.opacity(0.88))
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Free for Mac  ·  Obsidian or any folder  ·  Works with Claude")
                        .font(.system(size: 21)).foregroundStyle(Color(red: 0.75, green: 0.7, blue: 1))
                }
                .frame(width: 600, alignment: .leading)
                Spacer(minLength: 0)
                Image(nsImage: image("menu-dark.png")).resizable().scaledToFit().frame(width: 600)
                    .padding(.trailing, 10)
            }
            .padding(.leading, 80)
        }
        .frame(width: 1280, height: 640)
    }
}

_ = NSApplication.shared
MainActor.assumeIsolated {
    let renderer = ImageRenderer(content: Preview().environment(\.colorScheme, .dark))
    renderer.scale = 1
    try! NSBitmapImageRep(cgImage: renderer.cgImage!).representation(using: .png, properties: [:])!
        .write(to: assets.appendingPathComponent("social-preview.png"))
}

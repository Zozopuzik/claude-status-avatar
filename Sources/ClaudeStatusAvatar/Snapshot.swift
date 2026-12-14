import AppKit
import StatusCore
import SwiftUI

/// Saves the board as PNGs, for checking the drawing without screen recording
/// permission. Rendered by SwiftUI at 2x, so rings, glows and badges show; the
/// glass backdrop is composited by the window server and does not.
@MainActor
enum Snapshot {
    static func capture(store: StatusStore, agent: AgentBridge, dispatcher: Dispatcher, panel: NSWindow, into dir: URL, shots: Int, every: TimeInterval) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for n in 0..<shots {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5 + Double(n) * every) {
                let renderer = ImageRenderer(content: StatusBoard(store: store, agent: agent, dispatcher: dispatcher)
                    .background(Color(white: 0.93))
                    .environment(\.colorScheme, .light))
                renderer.scale = 2
                let file = dir.appendingPathComponent("shot-\(n).png")
                if let image = renderer.nsImage, let tiff = image.tiffRepresentation,
                   let rep = NSBitmapImageRep(data: tiff) {
                    try? rep.representation(using: .png, properties: [:])?.write(to: file)
                    print("saved", file.path)
                }
                // The live window as AppKit draws it (labels included, no glass).
                if let view = panel.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                    view.cacheDisplay(in: view.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?
                        .write(to: dir.appendingPathComponent("window-\(n).png"))
                }
                saveMiniChats(into: dir, suffix: "\(n)")
                if n == shots - 1 { NSApp.terminate(nil) }
            }
        }
    }

    /// Every open mini chat window as AppKit draws it: mini-<i>-<suffix>.png.
    static func saveMiniChats(into dir: URL, suffix: String) {
        let minis = NSApp.windows.filter { $0 is MiniChatPanel && $0.isVisible }.sorted { $0.title < $1.title }
        for (i, w) in minis.enumerated() {
            // The frame view, so the title bar is in the picture too.
            guard let view = w.contentView?.superview ?? w.contentView,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            view.cacheDisplay(in: view.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?
                .write(to: dir.appendingPathComponent("mini-\(i)-\(suffix).png"))
        }
    }

    /// End-to-end tests: `CSA_TEST_SNAPSHOT=<dir>` saves the live window
    /// every `CSA_TEST_SNAPSHOT_EVERY` seconds (default 5) as window-<n>.png,
    /// up to 120 shots, and the app keeps running. No screen recording
    /// permission and no clicks needed.
    static func watch(panel: NSWindow, env: [String: String]) {
        guard let path = env["CSA_TEST_SNAPSHOT"], !path.isEmpty else { return }
        let dir = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let every = max(1, Double(env["CSA_TEST_SNAPSHOT_EVERY"] ?? "") ?? 5)
        var n = 0
        Timer.scheduledTimer(withTimeInterval: every, repeats: true) { timer in
            MainActor.assumeIsolated {
                guard let view = panel.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
                view.cacheDisplay(in: view.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?
                    .write(to: dir.appendingPathComponent(String(format: "window-%03d.png", n)))
                saveMiniChats(into: dir, suffix: String(format: "%03d", n))
                n += 1
                if n >= 120 { timer.invalidate() }
            }
        }
    }
}

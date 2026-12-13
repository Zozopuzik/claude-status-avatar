import AppKit
import Foundation
import StatusCore

/// What a launcher script would do, done by the app at launch and on a click on
/// its Dock icon: start `claude remote-control` for every project marked
/// `autostart` that has none running, through Warp, and leave no empty Warp
/// windows behind (see `WarpCleanup`).
@MainActor
final class SessionAutostart {
    private let store: StatusStore
    private var running = false
    private var logFile: URL { store.paths.supportDir.appendingPathComponent("autostart.log") }
    /// Asked for Accessibility once for this build of the app.
    private var askedKey: String {
        let exe = Bundle.main.executableURL.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path) }
        let stamp = (exe?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "askedAccessibility-\(Int(stamp))"
    }

    init(store: StatusStore) {
        self.store = store
    }

    /// Starts what is missing; does nothing while a run is in progress.
    func run(_ reason: String) {
        guard !running else { return }
        let folders = store.config.autostartFolders(warpConfigs: store.launcher.warpConfigs(fresh: true))
        guard !folders.isEmpty else {
            log("\(reason): no project has autostart")
            return
        }
        running = true
        Task { @MainActor in
            await self.start(folders, reason: reason)
            self.running = false
        }
    }

    private func start(_ folders: [String], reason: String) async {
        let alive = await Task.detached { ProcessScanner.remoteControlFolders() }.value
        let missing = folders.filter { !alive.contains($0) }
        guard !missing.isEmpty else {
            log("\(reason): all running (\(folders.map(Copy.tilde).joined(separator: ", ")))")
            return
        }
        guard WarpWindows.appURL != nil else {
            log("\(reason): Warp is not installed")
            StatusStore.alert("Warp не найден", "Сессии remote-control запускаются через launch configuration Warp.")
            return
        }

        // Warp not running: start it first and let it restore its windows, so
        // the restored empty ones can be told apart from the new session windows.
        var closeStartup = false
        if WarpWindows.app == nil, let url = WarpWindows.appURL {
            let toml = (try? String(contentsOf: FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".warp/settings.toml"), encoding: .utf8)) ?? ""
            closeStartup = WarpCleanup.closeStartupWindows(savedWindows: WarpSessionDB.savedWindowCount(),
                                                           restoreDisabled: WarpCleanup.restoreDisabled(settingsTOML: toml))
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = false
            _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
            await WarpWindows.settle()
        }

        var marked = 0
        var closed = 0
        if WarpWindows.trusted {
            // Warp comes forward now rather than with the first new window, so
            // the windows on its desktop are the ones Accessibility sees.
            await WarpWindows.activate()
            if closeStartup { marked += WarpWindows.moveToMark { _ in true } }
            let configs = store.launcher.warpConfigs(fresh: true)
            let starting = missing.compactMap { RemoteControl.existingLaunchConfig(for: $0, in: configs)?.windowTitle }
            // Every desktop's windows, by title, from the Window menu.
            let menuTitles = WarpWindows.windowMenuItems().map(WarpWindows.title)
            let everywhere = menuTitles + WarpWindows.titles()
            let dead = WarpCleanup.titlesToClose(windowTitles: everywhere, starting: starting,
                                                 singleTab: { WarpSessionDB.singleTabWindows(title: $0) })
            let total = WarpSessionDB.savedWindowCount() ?? 0
            log("\(reason): Warp windows in its Window menu \(menuTitles.filter(starting.contains).count) of ours, "
                + "on this desktop \(WarpWindows.titles().count), saved \(total); to clear: \(dead); "
                + "Warp frontmost: \(WarpWindows.app?.isActive == true)")
            for title in dead {
                let deadCount = menuTitles.filter { $0 == title }.count
                let result = await WarpWindows.clear(title: title, otherWindows: total - deadCount > 0)
                closed += result.closed
                marked += result.marked
            }
        } else if !UserDefaults.standard.bool(forKey: askedKey) {
            UserDefaults.standard.set(true, forKey: askedKey)
            WarpWindows.askForTrust()
        }

        for folder in missing {
            store.launcher.start(folder: folder) { [weak self] outcome in
                if case .failed(let message) = outcome { self?.log("\(folder): \(message)") }
            }
            try? await Task.sleep(for: .seconds(1))
        }

        if marked > 0 {
            // New windows first, so Warp never runs out of windows in between.
            try? await Task.sleep(for: .seconds(2.5))
            closed += WarpWindows.closeMarked()
        }
        log("\(reason): started \(missing.map(Copy.tilde).joined(separator: ", "))"
            + "; empty Warp windows closed \(closed) (marked for later: \(marked))"
            + (WarpWindows.trusted ? "" : "; no Accessibility, empty windows left as they are"))
    }

    private func log(_ line: String) {
        let fm = FileManager.default
        try? fm.createDirectory(at: store.paths.supportDir, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: logFile.path) { fm.createFile(atPath: logFile.path, contents: nil) }
        guard let h = try? FileHandle(forWritingTo: logFile) else { return }
        _ = try? h.seekToEnd()
        let stamp = ISO8601DateFormatter().string(from: Date())
        try? h.write(contentsOf: Data("\(stamp)\t\(line)\n".utf8))
        try? h.close()
    }
}

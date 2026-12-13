import Foundation

// Starting the remote-control sessions a launcher script would start, from
// the app itself: at launch and on a click on its Dock icon.

extension AppConfig {
    /// Folders whose remote-control starts with the app: the launch folder of
    /// every project marked `autostart`, each once, in config order.
    public func autostartFolders(warpConfigs: [WarpLaunchConfig], home: String = NSHomeDirectory()) -> [String] {
        var seen = Set<String>()
        return projects.indices.compactMap { i -> String? in
            guard projects[i].autostart == true,
                  let folder = RemoteControl.launchFolder(forProjectAt: i, in: self, warpConfigs: warpConfigs, home: home),
                  seen.insert(folder).inserted else { return nil }
            return folder
        }
    }

    public mutating func setAutostart(_ on: Bool, forProjectAt index: Int) {
        guard projects.indices.contains(index) else { return }
        projects[index].autostart = on ? true : nil
    }

    /// Takes a project out of the config (its tile, chat profile and
    /// autostart go with it), if the one at `index` is still `name`: the file
    /// may have changed since the tile was drawn. Returns whether it did.
    @discardableResult
    public mutating func removeProject(at index: Int, named name: String) -> Bool {
        guard projects.indices.contains(index), projects[index].name == name else { return false }
        projects.remove(at: index)
        return true
    }
}

/// Which Warp windows may go when sessions start, so that only session
/// windows are left (Warp restores old
/// "Claude RC …" windows as empty shells, and opens a window of its own when
/// it starts with nothing to restore).
public enum WarpCleanup {
    /// Titles of dead windows to close: those of the sessions about to start
    /// (nothing runs there, so their windows are empty), and only where each
    /// such window holds a single tab, so closing it closes nothing else.
    public static func titlesToClose(windowTitles: [String], starting: [String],
                                     singleTab: (String) -> Bool) -> [String] {
        let open = Set(windowTitles)
        var seen = Set<String>()
        return starting.filter { open.contains($0) && seen.insert($0).inserted && singleTab($0) }
    }

    /// On a cold start Warp opens a window of its own when it has nothing to
    /// restore: no saved windows, or restoration turned off. Unknown (the
    /// session database could not be read): keep the window.
    public static func closeStartupWindows(savedWindows: Int?, restoreDisabled: Bool) -> Bool {
        restoreDisabled || savedWindows == 0
    }

    /// `restore_session = false` in `~/.warp/settings.toml`.
    public static func restoreDisabled(settingsTOML: String) -> Bool {
        settingsTOML.components(separatedBy: .newlines).contains { line in
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            return parts.count == 2 && parts[0] == "restore_session" && parts[1].hasPrefix("false")
        }
    }
}

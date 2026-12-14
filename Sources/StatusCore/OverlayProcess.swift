import Foundation

/// Is a pid the overlay app? Used by csa-hook and the CLI to tell whether the
/// overlay that wrote `agents.json` still runs.
public enum OverlayProcess {
    public static let name = "ClaudeStatusAvatar"

    /// `pid` is alive and is the overlay app. By its file's path, and when
    /// that file is gone, by the process name: build-app.sh puts a new
    /// dist/ClaudeStatusAvatar.app in place while the old app keeps running,
    /// and `proc_pidpath` then fails for it (ENOENT). Taking that for "the
    /// overlay stopped" made the Director report a running task as cut off.
    public static func isOverlay(_ pid: Int32) -> Bool {
        guard pid > 0, kill(pid, 0) == 0 || errno == EPERM else { return false }
        var path = [CChar](repeating: 0, count: 4096)
        if proc_pidpath(pid, &path, UInt32(path.count)) > 0 {
            return String(cString: path).hasSuffix("/" + name)
        }
        var comm = [CChar](repeating: 0, count: 64)
        return proc_name(pid, &comm, UInt32(comm.count)) > 0 && String(cString: comm) == name
    }
}

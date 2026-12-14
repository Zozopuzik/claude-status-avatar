import Foundation

/// One overlay per support folder. The first one holds an `flock` on
/// `overlay.lock` for as long as it runs; the kernel lets go of it when the
/// process ends, crash included, so a stale lock cannot block the next launch.
/// A second overlay on the same folder (Dock, LaunchAgent, a bare binary)
/// would start a second set of remote-control instances and take inbox tasks
/// twice, so it leaves. A test copy with its own `CSA_SUPPORT_DIR` is another
/// folder and still runs.
public final class InstanceLock: @unchecked Sendable {
    public enum Outcome {
        case acquired(InstanceLock)
        /// Another process holds it; its pid when the file says so.
        case held(by: Int32?)
        /// The file could not be opened: the caller goes on unguarded.
        case failed(String)
    }

    private let fd: Int32

    private init(fd: Int32) { self.fd = fd }

    deinit { close(fd) }

    public static func file(_ paths: Paths) -> URL { paths.supportDir.appendingPathComponent("overlay.lock") }

    /// Tries for `wait` seconds: an overlay that is quitting (`build-app.sh
    /// --run`, a relaunch) lets go a moment later.
    public static func acquire(_ url: URL, pid: Int32 = getpid(), wait: TimeInterval = 0) -> Outcome {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // CLOEXEC: a child that inherited the descriptor (remote-control
        // outlives the app) would keep the lock after the overlay is gone.
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return .failed(String(cString: strerror(errno))) }
        let deadline = Date().addingTimeInterval(wait)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK, Date() < deadline else {
                let holder = holderPID(fd)
                close(fd)
                return .held(by: holder)
            }
            usleep(100_000)
        }
        let text = "\(pid)\n"
        ftruncate(fd, 0)
        _ = text.withCString { pwrite(fd, $0, strlen($0), 0) }
        return .acquired(InstanceLock(fd: fd))
    }

    static func holderPID(_ fd: Int32) -> Int32? {
        var buf = [CChar](repeating: 0, count: 32)
        let n = pread(fd, &buf, buf.count - 1, 0)
        guard n > 0 else { return nil }
        return Int32(String(cString: buf).trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

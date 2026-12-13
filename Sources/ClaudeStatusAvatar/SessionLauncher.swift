import AppKit
import Darwin
import StatusCore

/// Starts `claude remote-control` in a folder through a Warp launch
/// configuration, and remembers the folders it started until their first session
/// shows up, so the tile can say "запускается…" and a second click does not
/// open a second window.
@MainActor
final class SessionLauncher {
    enum Outcome {
        case started
        case alreadyRunning
        case failed(String)
    }

    /// A launch with no session after this long is forgotten (Warp closed, not
    /// logged in, ...), and the tile goes back to sleep.
    static let pendingFor: TimeInterval = 45

    /// A launch tells the store to redraw; `settle` runs inside the store's
    /// own refresh, so it changes this quietly.
    private(set) var pending: [String: Date] = [:] { didSet { if !settling { onChange?() } } }
    private var settling = false
    /// Folders being checked for a running instance right now.
    private var checking: Set<String> = []
    var onChange: (() -> Void)?
    let warpDir: URL

    init(warpDir: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".warp/launch_configurations")) {
        self.warpDir = warpDir
    }

    func isBusy(_ folder: String) -> Bool { pending[folder] != nil || checking.contains(folder) }

    /// One instance per folder: looks for a running `claude remote-control`
    /// there first (off the main thread, it reads every process), and opens
    /// Warp only when there is none.
    func start(folder: String, completion: @escaping (Outcome) -> Void) {
        guard !isBusy(folder) else { return }
        checking.insert(folder)
        DispatchQueue.global(qos: .userInitiated).async {
            let running = ProcessScanner.remoteControlFolders().contains(folder)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.checking.remove(folder)
                    if running {
                        completion(.alreadyRunning)
                    } else {
                        completion(self.openInWarp(folder: folder))
                    }
                }
            }
        }
    }

    /// Drops a folder once a remote-control session from it has started since
    /// the launch, or the launch is too old.
    func settle(records: [SessionRecord], now: Date) {
        guard !pending.isEmpty else { return }
        let next = RemoteControl.stillPending(pending, records: records, now: now, timeout: Self.pendingFor)
        guard next != pending else { return }
        settling = true
        pending = next
        settling = false
    }

    // MARK: - Warp

    private var cachedConfigs: [WarpLaunchConfig] = []
    private var cachedStamp: Date?

    /// The launch configurations in `warpDir`. Tooltips ask on every render,
    /// so the files are re-read only when the folder changed; `fresh` re-reads
    /// them regardless, right before a launch.
    func warpConfigs(fresh: Bool = false) -> [WarpLaunchConfig] {
        let stamp = (try? FileManager.default.attributesOfItem(atPath: warpDir.path))?[.modificationDate] as? Date
        if !fresh, let stamp, stamp == cachedStamp { return cachedConfigs }
        let files = (try? FileManager.default.contentsOfDirectory(at: warpDir, includingPropertiesForKeys: nil)) ?? []
        cachedConfigs = files.filter { ["yaml", "yml"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { (try? String(contentsOf: $0, encoding: .utf8)).flatMap(WarpLaunchConfig.parse) }
        cachedStamp = stamp
        return cachedConfigs
    }

    private func openInWarp(folder: String) -> Outcome {
        guard NSWorkspace.shared.urlForApplication(toOpen: URL(string: "warp://launch/x")!) != nil else {
            return .failed("Warp не установлен: remote-control запускается через его launch configuration.")
        }
        guard FileManager.default.fileExists(atPath: folder) else {
            return .failed("Папки \(folder) больше нет.")
        }
        let configs = warpConfigs(fresh: true)
        if let existing = RemoteControl.existingLaunchConfig(for: folder, in: configs) {
            pending[folder] = Date()
            NSWorkspace.shared.open(RemoteControl.launchURL(name: existing.name))
            return .started
        }
        // No configuration for this folder yet: write one next to the other
        // ones. Warp picks up a new file within a second, so wait that long.
        let files = Set((try? FileManager.default.contentsOfDirectory(atPath: warpDir.path)) ?? [])
        let plan = RemoteControl.newLaunchConfig(for: folder, existing: configs, fileNames: files)
        do {
            try FileManager.default.createDirectory(at: warpDir, withIntermediateDirectories: true)
            try plan.yaml.write(to: warpDir.appendingPathComponent(plan.fileName), atomically: true, encoding: .utf8)
        } catch {
            return .failed("Не получилось записать \(warpDir.path)/\(plan.fileName): \(error.localizedDescription)")
        }
        pending[folder] = Date()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            NSWorkspace.shared.open(RemoteControl.launchURL(name: plan.name))
        }
        return .started
    }
}

/// Which folders have a `claude remote-control` running: the shell's
/// `pgrep -f` plus `lsof -d cwd`, read from the kernel directly.
enum ProcessScanner {
    nonisolated static func remoteControlFolders() -> Set<String> {
        Set(remoteControlProcesses().values)
    }

    /// pid -> working folder of every running `claude remote-control`.
    nonisolated static func remoteControlProcesses() -> [pid_t: String] {
        var argmax: Int32 = 0
        var size = MemoryLayout<Int32>.size
        var mibMax: [Int32] = [CTL_KERN, KERN_ARGMAX]
        guard sysctl(&mibMax, 2, &argmax, &size, nil, 0) == 0, argmax > 0 else { return [:] }
        var buffer = [UInt8](repeating: 0, count: Int(argmax))
        var found: [pid_t: String] = [:]
        for pid in allPids() where pid > 1 {
            var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
            var length = buffer.count
            guard sysctl(&mib, 3, &buffer, &length, nil, 0) == 0,
                  let argv = RemoteControl.arguments(fromProcArgs: Array(buffer[0..<length])),
                  RemoteControl.isRemoteControl(argv: argv),
                  let cwd = workingDirectory(of: pid) else { continue }
            found[pid] = Aggregator.normalize(cwd)
        }
        return found
    }

    nonisolated static func allPids() -> [pid_t] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 32)
        let n = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        return Array(pids.prefix(Int(max(n, 0))))
    }

    nonisolated static func workingDirectory(of pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafeBytes(of: info.pvi_cdir.vip_path) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        return path.isEmpty ? nil : path
    }
}

import Darwin
import Foundation
import StatusCore

/// Everything the board needs, computed off the main thread: the config, the
/// live sessions (hooks reconciled with Claude Code's registry and the process
/// table), where remote-control runs, and the folder each tile launches in.
struct StatusSnapshot {
    var config: AppConfig
    var records: [SessionRecord]
    var projects: [ProjectStatus]
    var profiles: [AgentProfile]
    var remoteControlFolders: Set<String>
}

/// Lives on one serial queue (`StatusStore.worker`). Keeps the caches that
/// make a refresh cheap: the config and the Warp launch configurations are
/// re-read only when their files change, and the process table is scanned
/// for remote-control at most every few seconds.
final class StatusSnapshotter: @unchecked Sendable {
    let paths: Paths
    let warpDir: URL
    /// `--status --config <file>`: read the projects from here instead.
    var configOverride: URL?
    /// Delete the files of sessions whose process is gone (the app does;
    /// `--status` only looks).
    var prune = true
    private var config = AppConfig(projects: [])
    private var configStamp: Date?
    private var warpConfigs: [WarpLaunchConfig] = []
    private var warpStamp: Date?
    private var remote: Set<String> = []
    private var remoteScannedAt = Date.distantPast
    static let remoteScanEvery: TimeInterval = 3

    init(paths: Paths, warpDir: URL) {
        self.paths = paths
        self.warpDir = warpDir
    }

    func compute(now: Date, forceConfig: Bool, forceScan: Bool, demo: [SessionRecord]?,
                 agents: [String: AgentIdentity] = [:]) -> StatusSnapshot {
        reloadConfig(force: forceConfig)
        reloadWarp()
        if forceScan || now.timeIntervalSince(remoteScannedAt) >= Self.remoteScanEvery {
            remote = demo == nil ? Set(ProcessScanner.remoteControlProcesses().values) : []
            remoteScannedAt = now
        }
        let records = demo ?? liveRecords(now: now)
        var projects = Aggregator.build(config: config, records: records, now: now, supportDir: paths.supportDir,
                                        remoteControlFolders: remote, agents: agents)
        for i in projects.indices where projects[i].agent == nil {
            if let c = projects[i].configIndex {
                projects[i].launchFolder = RemoteControl.launchFolder(forProjectAt: c, in: config, warpConfigs: warpConfigs)
            } else {
                projects[i].launchFolder = projects[i].folder
            }
        }
        let profiles = AgentProfiles.build(config: config, warpConfigs: warpConfigs)
        return StatusSnapshot(config: config, records: records, projects: projects, profiles: profiles,
                              remoteControlFolders: remote)
    }

    // MARK: - Sessions

    private func liveRecords(now: Date) -> [SessionRecord] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: paths.sessionsDir, includingPropertiesForKeys: nil) else {
            return []
        }
        var result: [SessionRecord] = []
        for file in files where file.pathExtension == "json" && !file.lastPathComponent.hasPrefix(".") {
            guard let record = SessionRecord.load(from: file) else { continue }
            var alive: Bool?
            var parent: pid_t?
            if let pid = record.claudePid {
                let info = ProcessProbe.info(pid)
                alive = info.map { Reconciler.sameProcess(processStart: $0.start, sessionStart: record.startedAt) } ?? false
                parent = info?.ppid
            }
            let registry = record.claudePid.flatMap { RegistryEntry.load(from: paths.registryFile(pid: $0)) }
            guard var kept = Reconciler.reconcile(record, registry: registry, alive: alive, now: now) else {
                if prune { try? fm.removeItem(at: file) }
                continue
            }
            // A remote-control session whose remote-control is gone (its
            // parent is now launchd) cannot be reached from claude.ai: while
            // it does nothing it does not count as "on the line".
            if kept.remote, parent == 1, kept.state == .idle { continue }
            if kept.remote, parent == 1 { kept.bridgeSessionId = nil }
            result.append(kept)
        }
        return result
    }

    // MARK: - Files that rarely change

    private func reloadConfig(force: Bool) {
        let url = configOverride ?? paths.configFile
        let stamp = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        guard force || stamp != configStamp else { return }
        configStamp = stamp
        if let loaded = AppConfig.load(from: url) {
            config = loaded
        } else if stamp == nil {
            config = AppConfig(projects: [])
        }
        // A config that exists but does not parse keeps the last good one.
    }

    private func reloadWarp() {
        let stamp = (try? FileManager.default.attributesOfItem(atPath: warpDir.path))?[.modificationDate] as? Date
        guard stamp != warpStamp || warpStamp == nil else { return }
        warpStamp = stamp
        let files = (try? FileManager.default.contentsOfDirectory(at: warpDir, includingPropertiesForKeys: nil)) ?? []
        warpConfigs = files.filter { ["yaml", "yml"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { (try? String(contentsOf: $0, encoding: .utf8)).flatMap(WarpLaunchConfig.parse) }
    }
}

extension StatusSnapshotter {
    /// `ClaudeStatusAvatar --status [--config <file>]`: the tiles as the
    /// overlay sees them right now, one per line, from the live sessions.
    static func printStatus(arguments: [String]) {
        let snapper = StatusSnapshotter(paths: .default, warpDir: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".warp/launch_configurations"))
        snapper.prune = false
        if let i = arguments.firstIndex(of: "--config"), i + 1 < arguments.count {
            snapper.configOverride = URL(fileURLWithPath: arguments[i + 1])
        }
        let file = snapper.configOverride ?? snapper.paths.configFile
        if !FileManager.default.fileExists(atPath: file.path) {
            FileHandle.standardError.write(Data("нет файла \(file.path): проектов нет\n".utf8))
        } else if AppConfig.load(from: file) == nil {
            FileHandle.standardError.write(Data("\(file.path) не читается как config.json (ошибка JSON или не объект)\n".utf8))
        }
        let snap = snapper.compute(now: Date(), forceConfig: true, forceScan: true, demo: nil)
        print("remote-control running in: \(snap.remoteControlFolders.sorted().map(Copy.tilde).joined(separator: ", "))")
        for p in snap.projects {
            var line = "\(p.title) · \(p.projectName): \(Copy.statusLine(for: p))  [\(p.display.rawValue)]"
            if p.remoteControl { line += " rc" }
            print(line)
            for s in p.sessions {
                print("    \(s.sessionId.prefix(8)) \(s.state.rawValue)\(s.waitReason.map { "(\($0.rawValue))" } ?? "")"
                    + " \(s.remote ? "remote" : (s.entrypoint ?? "cli")) pid \(s.claudePid.map(String.init) ?? "-")"
                    + " \(s.lastEvent) \(Int(Date().timeIntervalSince(s.updatedAt)))s ago  \(Copy.tilde(s.cwd))")
            }
        }
    }
}

/// The kernel's view of one process: when it started and who its parent is.
enum ProcessProbe {
    struct Info {
        var start: Date
        var ppid: pid_t
    }

    static func info(_ pid: Int32) -> Info? {
        var bsd = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, size) == size else {
            // No access (another user's process) still means it exists.
            if kill(pid, 0) != 0, errno != EPERM { return nil }
            return Info(start: .distantPast, ppid: 0)
        }
        let start = Date(timeIntervalSince1970: Double(bsd.pbi_start_tvsec) + Double(bsd.pbi_start_tvusec) / 1_000_000)
        return Info(start: start, ppid: pid_t(bsd.pbi_ppid))
    }
}

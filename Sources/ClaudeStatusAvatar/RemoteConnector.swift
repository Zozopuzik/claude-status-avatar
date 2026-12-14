import AppKit
import Darwin
import Foundation
import StatusCore

/// "Подключить к Claude": keeps one `caffeinate -i claude remote-control
/// --spawn same-dir` running in every folder of `remoteControlFolders`, in
/// the background, with no terminal window, until "Отключить".
///
/// Each instance is started through the person's login shell (`zsh -lic
/// 'exec …'`), so the sessions it spawns have the PATH and variables of a
/// terminal, in a process group of its own; "Отключить" ends that group
/// (remote-control and the sessions it spawned) and nothing else. Instances
/// outlive the app: a restart of the overlay does not cut the phone off, and
/// the new app finds them in `remote-control.json` (pid plus the kernel's
/// start time, so a reused pid is not taken for ours). An instance someone
/// started in a terminal counts as connected and is never stopped from here.
/// One that ends by itself while connected starts again, with a growing pause
/// after quick failures (`RemoteConnection.retryDelay`).
@MainActor
final class RemoteConnector: ObservableObject {
    @Published private(set) var connected = false
    @Published private(set) var rows: [RemoteConnection.Row] = []
    @Published private(set) var loginEnabled = false

    let paths: Paths
    private let config: () -> AppConfig
    /// Writes config.json (backup, log line) and reloads it; false on failure.
    private let saveConfig: (AppConfig, String) -> Bool
    /// Demo and snapshots: shows the menu, starts nothing.
    private let inert: Bool
    private var ours: [RemoteConnection.Instance] = []
    private var failures: [String: Int] = [:]
    private var retryAfter: [String: Date] = [:]
    private var lastError: [String: String] = [:]
    /// Our instances being stopped, since when (SIGKILL after `killAfter`).
    private var stopping: [Int32: Date] = [:]
    private var timer: Timer?
    private var ticking = false
    private var tickAgain = false
    private var saved: RemoteStateFile?
    /// The folder dialog is open (a second click does not open another).
    private var picking = false

    static let every: TimeInterval = 3
    static let killAfter: TimeInterval = 6

    var logFile: URL { paths.supportDir.appendingPathComponent("remote-control.log") }
    var logsDir: URL { paths.supportDir.appendingPathComponent("remote-control-logs") }

    init(paths: Paths, inert: Bool = false, config: @escaping () -> AppConfig,
         saveConfig: @escaping (AppConfig, String) -> Bool = { _, _ in false }) {
        self.paths = paths
        self.inert = inert
        self.config = config
        self.saveConfig = saveConfig
        if !inert, let state = RemoteStateFile.load(paths) {
            connected = state.connected
            ours = state.instances
        }
        loginEnabled = LoginItem.isEnabled
        rows = RemoteConnection.folders(config()).map { .init(folder: $0, state: .off) }
    }

    var summary: String { RemoteConnection.summary(connected: connected, rows: rows) }

    /// Starts watching; `atLogin` (the app was opened by the LaunchAgent)
    /// connects whatever the last state was.
    func start(atLogin: Bool) {
        guard !inert else { return }
        if atLogin && !connected {
            connected = true
            log("login: connecting")
        }
        LoginItem.refreshIfStale()
        loginEnabled = LoginItem.isEnabled
        timer = Timer.scheduledTimer(withTimeInterval: Self.every, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        tick()
    }

    /// No folder in `remoteControlFolders` yet (a fresh install): the switch
    /// asks for one instead of connecting nothing.
    var needsFolders: Bool { RemoteConnection.folders(config()).isEmpty }

    func toggle() {
        if needsFolders {
            pickFolders(connect: true)
        } else {
            setConnected(!connected, reason: "menu")
        }
    }

    /// The standard folder dialog; the folders picked go into
    /// `remoteControlFolders` in config.json. `connect`: then switch on.
    func pickFolders(connect: Bool) {
        guard !inert, !picking else { return }
        picking = true
        NSApp.activate()
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = false
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        panel.message = "Папки, в которых Claude будет на связи (claude remote-control). Сессии оттуда видны на claude.ai и в приложении."
        panel.prompt = connect ? "Подключить" : "Добавить"
        log("folder dialog: open")
        panel.begin { [weak self] response in
            let urls = panel.urls
            MainActor.assumeIsolated {
                self?.picking = false
                self?.log("folder dialog: \(response == .OK ? "picked \(urls.count)" : "cancelled")")
                guard response == .OK, !urls.isEmpty else { return }
                self?.add(urls, connect: connect)
            }
        }
    }

    private func add(_ urls: [URL], connect: Bool) {
        // The file, not the copy in memory: it may have changed by hand.
        let current = AppConfig.load(from: paths.configFile) ?? (FileManager.default.fileExists(atPath: paths.configFile.path)
            ? nil : AppConfig(projects: []))
        guard let current else {
            StatusStore.alert("Папка не добавлена", "config.json не читается. Открой его через меню и поправь вручную.")
            return
        }
        let (cfg, added) = RemoteConnection.adding(urls.map(\.path), to: current)
        if !added.isEmpty {
            guard saveConfig(cfg, "remoteControlFolders: added \(added.joined(separator: ", "))") else { return }
            log("folders added: \(added.joined(separator: ", "))")
        }
        if connect {
            setConnected(true, reason: "folder picked")
        } else {
            tick()
        }
    }

    func setConnected(_ on: Bool, reason: String) {
        guard !inert else { return }
        if on != connected {
            connected = on
            failures = [:]
            retryAfter = [:]
            lastError = [:]
            log("\(reason): \(on ? "connect" : "disconnect")")
        }
        tick()
    }

    func setLoginEnabled(_ on: Bool) {
        do {
            try LoginItem.setEnabled(on)
        } catch {
            StatusStore.alert("Не получилось \(on ? "включить" : "выключить") запуск при входе", error.localizedDescription)
        }
        loginEnabled = LoginItem.isEnabled
        log("login item: \(loginEnabled ? "on" : "off")")
    }

    // MARK: - The loop

    /// Reads a request from `remote --connect/--disconnect`, looks at the
    /// processes off the main thread, then starts and stops what the plan says.
    func tick() {
        guard !inert else { return }
        guard !ticking else {
            tickAgain = true
            return
        }
        ticking = true
        if let request = RemoteRequest.load(paths) {
            try? FileManager.default.removeItem(at: RemoteStateFile.requestURL(paths))
            if request.connected != connected {
                connected = request.connected
                failures = [:]
                retryAfter = [:]
                lastError = [:]
                log("command line: \(request.connected ? "connect" : "disconnect")")
            }
        }
        let folders = RemoteConnection.folders(config())
        let known = ours
        DispatchQueue.global(qos: .utility).async {
            let running = ProcessScanner.remoteControlProcesses()
            var alive: [RemoteConnection.Instance] = []
            var exits: [Int32: String] = [:]
            for o in known {
                let c = Self.check(o)
                if c.alive { alive.append(o) } else if let e = c.exit { exits[o.pid] = e }
            }
            var exists: [String: Bool] = [:]
            for f in folders { exists[f] = DispatchCLI.isDirectory(f) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.reconcile(folders: folders, running: running, alive: alive, exits: exits, exists: exists)
                    self.ticking = false
                    if self.tickAgain {
                        self.tickAgain = false
                        self.tick()
                    }
                }
            }
        }
    }

    private func reconcile(folders: [String], running: [Int32: String], alive: [RemoteConnection.Instance],
                           exits: [Int32: String], exists: [String: Bool]) {
        let now = Date()
        // Ours that ended: on purpose (we stopped them) or by themselves.
        for gone in ours where !alive.contains(gone) {
            defer { stopping[gone.pid] = nil }
            guard stopping[gone.pid] == nil else {
                log("\(Copy.tilde(gone.folder)): stopped (pid \(gone.pid))")
                continue
            }
            let k = RemoteConnection.key(gone.folder)
            let lived = now.timeIntervalSince(gone.launchedAt)
            let error = RemoteConnection.endReason(exit: exits[gone.pid], lastLine: lastLine(gone.folder))
            lastError[k] = error
            if lived >= RemoteConnection.healthyAfter {
                failures[k] = 0
                retryAfter[k] = now.addingTimeInterval(2)
            } else {
                failures[k, default: 0] += 1
                retryAfter[k] = now.addingTimeInterval(RemoteConnection.retryDelay(failures: failures[k]!))
            }
            log("\(Copy.tilde(gone.folder)): ended by itself after \(Int(lived)) s (pid \(gone.pid))"
                + (error.map { ": \($0)" } ?? ""))
        }
        ours = ours.filter { alive.contains($0) }

        // Still the shell after the grace period: claude did not start.
        for o in ours where running[o.pid] == nil && stopping[o.pid] == nil
            && now.timeIntervalSince(o.launchedAt) > RemoteConnection.startGrace {
            let k = RemoteConnection.key(o.folder)
            lastError[k] = lastLine(o.folder) ?? "за \(Int(RemoteConnection.startGrace)) с не запустился claude remote-control"
            failures[k, default: 0] += 1
            retryAfter[k] = now.addingTimeInterval(RemoteConnection.retryDelay(failures: failures[k]!))
            log("\(Copy.tilde(o.folder)): no claude remote-control after \(Int(RemoteConnection.startGrace)) s, stopping pid \(o.pid)")
            Self.signal(o, SIGTERM)
            stopping[o.pid] = now
        }
        // Stopped but still there: the hard way.
        for (pid, since) in stopping where now.timeIntervalSince(since) > Self.killAfter {
            if let o = ours.first(where: { $0.pid == pid }) { Self.signal(o, SIGKILL) }
        }

        let plan = RemoteConnection.plan(connected: connected, folders: folders, ours: ours, running: running,
                                         retryAfter: retryAfter, now: now, exists: { exists[$0] ?? false })
        for o in plan.stop where stopping[o.pid] == nil {
            log("\(Copy.tilde(o.folder)): stopping pid \(o.pid)")
            Self.signal(o, SIGTERM)
            stopping[o.pid] = now
        }
        for folder in plan.start { launch(folder, now: now) }

        let next = RemoteConnection.rows(connected: connected, folders: folders, ours: ours, running: running,
                                         retryAfter: retryAfter, lastError: lastError, now: now,
                                         exists: { exists[$0] ?? false })
        if next != rows { rows = next }
        let login = LoginItem.isEnabled
        if login != loginEnabled { loginEnabled = login }
        save(now: now)
    }

    private func launch(_ folder: String, now: Date) {
        let k = RemoteConnection.key(folder)
        let log = logURL(folder)
        Self.rotate(log)
        let header = "\n=== \(ISO8601DateFormatter().string(from: now)) \(RemoteConnection.command) in \(folder)\n"
        Self.append(header, to: log)
        switch Self.spawn(folder: folder, shell: Self.loginShell, env: Self.childEnvironment(), log: log) {
        case .success(let pid):
            let start = ProcessScanner.startTime(pid) ?? 0
            ours.append(.init(folder: folder, pid: pid, processStart: start, launchedAt: now))
            retryAfter[k] = nil
            self.log("\(Copy.tilde(folder)): started pid \(pid)")
        case .failure(let e):
            failures[k, default: 0] += 1
            retryAfter[k] = now.addingTimeInterval(RemoteConnection.retryDelay(failures: failures[k]!))
            lastError[k] = e.message
            self.log("\(Copy.tilde(folder)): could not start: \(e.message)")
        }
    }

    private func save(now: Date) {
        let lines = rows.map { r -> RemoteStateFile.Line in
            let text: String
            if case .retrying(let at, let error) = r.state {
                text = "упал, новая попытка в \(DispatchReport.time(at, now: now))" + (error.map { ": \($0)" } ?? "")
            } else {
                text = RemoteConnection.describe(r.state, now: now)
            }
            return .init(folder: r.folder, status: text, up: r.state.isUp)
        }
        var file = RemoteStateFile(connected: connected, instances: ours, pid: getpid(), updatedAt: nil, lines: lines)
        guard file != saved else { return }
        saved = file
        file.updatedAt = now
        do {
            try file.save(paths)
        } catch {
            log("could not write remote-control.json: \(error.localizedDescription)")
        }
    }

    // MARK: - Logs

    func log(_ line: String) {
        ConfigFile.appendLine(paths: paths, "remote-control.log", line)
    }

    /// The output of a folder's instances: `remote-control-logs/<folder>-<hash>.log`.
    func logURL(_ folder: String) -> URL {
        var hash: UInt32 = 2166136261
        for b in folder.utf8 { hash = (hash ^ UInt32(b)) &* 16777619 }
        let name = (folder as NSString).lastPathComponent.map { $0.isLetter || $0.isNumber || "-_.".contains($0) ? $0 : "-" }
        return logsDir.appendingPathComponent("\(String(name))-\(String(format: "%08x", hash)).log")
    }

    private func lastLine(_ folder: String) -> String? {
        guard let h = try? FileHandle(forReadingFrom: logURL(folder)) else { return nil }
        defer { try? h.close() }
        let end = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: end > 4096 ? end - 4096 : 0)
        let tail = String(decoding: h.readDataToEndOfFile(), as: UTF8.self)
        // The header of the run is ours, not the instance's.
        return RemoteConnection.lastLine(of: tail.components(separatedBy: "\n=== ").last ?? tail)
            .flatMap { $0.hasPrefix("===") ? nil : $0 }
    }

    nonisolated private static func rotate(_ log: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        let size = (try? fm.attributesOfItem(atPath: log.path))?[.size] as? Int ?? 0
        guard size > 512 * 1024 else { return }
        let old = log.appendingPathExtension("old")
        try? fm.removeItem(at: old)
        try? fm.moveItem(at: log, to: old)
    }

    nonisolated private static func append(_ text: String, to url: URL) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        guard let h = try? FileHandle(forWritingTo: url) else { return }
        _ = try? h.seekToEnd()
        try? h.write(contentsOf: Data(text.utf8))
        try? h.close()
    }

    // MARK: - Processes

    struct SpawnFailure: Error { let message: String }

    /// The person's login shell (`zsh` on a stock Mac).
    nonisolated static var loginShell: String {
        if let pw = getpwuid(getuid()), let shell = pw.pointee.pw_shell, let s = String(validatingUTF8: shell),
           FileManager.default.isExecutableFile(atPath: s) {
            return s
        }
        return "/bin/zsh"
    }

    /// The app's environment without what marks a Claude Code session (when
    /// the app was started from one: its session id, socket and so on would
    /// confuse the new sessions). The login shell sets PATH itself.
    nonisolated static func childEnvironment() -> [String: String] {
        var env = RemoteConnection.childEnvironment(ProcessInfo.processInfo.environment)
        if env["HOME"] == nil { env["HOME"] = NSHomeDirectory() }
        return env
    }

    /// `<shell> -l -i -c 'exec caffeinate -i claude remote-control --spawn same-dir'`
    /// in `folder`, in a new process group, stdin from /dev/null, output to
    /// `log`, no other file descriptor of the app, default signal handlers
    /// (the app ignores SIGPIPE, and an ignored signal would carry over).
    nonisolated static func spawn(folder: String, shell: String, env: [String: String], log: URL) -> Result<pid_t, SpawnFailure> {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, log.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        posix_spawn_file_actions_adddup2(&actions, 1, 2)
        posix_spawn_file_actions_addchdir_np(&actions, folder)

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT
        posix_spawnattr_setflags(&attr, Int16(flags))
        posix_spawnattr_setpgroup(&attr, 0)
        var all = ~sigset_t(0)
        posix_spawnattr_setsigdefault(&attr, &all)
        var none = sigset_t(0)
        posix_spawnattr_setsigmask(&attr, &none)

        let argv: [UnsafeMutablePointer<CChar>?] = ([(shell as NSString).lastPathComponent] + RemoteConnection.shellArguments())
            .map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, shell, &actions, &attr, argv, envp)
        guard rc == 0 else { return .failure(SpawnFailure(message: "posix_spawn \(shell): \(String(cString: strerror(rc)))")) }
        return .success(pid)
    }

    /// Ours and running: the same pid with the same start time. Reaps our
    /// own children (instances this run of the app started), so an ended one
    /// does not stay a zombie that looks alive, and says how it ended.
    nonisolated static func check(_ o: RemoteConnection.Instance) -> (alive: Bool, exit: String?) {
        var status: Int32 = 0
        let r = waitpid(o.pid, &status, WNOHANG)
        if r == o.pid { return (false, RemoteConnection.exitDescription(status: status)) }
        guard r == 0 || errno == ECHILD else { return (false, nil) }
        guard kill(o.pid, 0) == 0 || errno == EPERM else { return (false, nil) }
        guard let start = ProcessScanner.startTime(o.pid) else { return (false, nil) }
        return (abs(start - o.processStart) < 0.5, nil)
    }

    /// Signals our instance's process group (remote-control and the sessions
    /// it spawned), and only when the pid is still ours.
    nonisolated static func signal(_ o: RemoteConnection.Instance, _ sig: Int32) {
        guard let start = ProcessScanner.startTime(o.pid), abs(start - o.processStart) < 0.5 else { return }
        if getpgid(o.pid) == o.pid {
            killpg(o.pid, sig)
        } else {
            kill(o.pid, sig)
        }
    }
}

extension ProcessScanner {
    /// When the process started, from the kernel (seconds since 1970).
    nonisolated static func startTime(_ pid: pid_t) -> Double? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000
    }
}

/// "Запускать при входе в систему": the LaunchAgent plist (`LoginAgent`) in
/// `~/Library/LaunchAgents` (`CSA_LAUNCH_AGENTS_DIR` for tests).
enum LoginItem {
    static var dir: URL {
        if let d = ProcessInfo.processInfo.environment["CSA_LAUNCH_AGENTS_DIR"], !d.isEmpty { return URL(fileURLWithPath: d) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents")
    }

    static var file: URL { dir.appendingPathComponent(LoginAgent.fileName()) }

    static var isEnabled: Bool { FileManager.default.fileExists(atPath: file.path) }

    /// The app to open at login: the one this binary is in.
    static var appPath: String? {
        let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let app = exe.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        if app.pathExtension == "app" { return app.path }
        let bundle = Bundle.main.bundleURL
        return bundle.pathExtension == "app" ? bundle.path : nil
    }

    static func setEnabled(_ on: Bool) throws {
        let fm = FileManager.default
        if on {
            guard let app = appPath else {
                throw DispatchError("приложение запущено не из .app: включи запуск из dist/ClaudeStatusAvatar.app", code: 1)
            }
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try LoginAgent.plistData(appPath: app).write(to: file, options: .atomic)
        } else if fm.fileExists(atPath: file.path) {
            try fm.removeItem(at: file)
            // If it was loaded this session, unload it too; nothing to do otherwise.
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            p.arguments = ["bootout", "gui/\(getuid())/\(LoginAgent.label)"]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try? p.run()
        }
    }

    /// On, but pointing at an app somewhere else (the repository moved): point it here.
    static func refreshIfStale() {
        guard isEnabled, let app = appPath, let data = try? Data(contentsOf: file),
              LoginAgent.appPath(fromPlist: data) != app else { return }
        try? LoginAgent.plistData(appPath: app).write(to: file, options: .atomic)
    }
}

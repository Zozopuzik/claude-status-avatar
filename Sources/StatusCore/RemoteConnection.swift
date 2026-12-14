import Foundation

// "Подключить к Claude": the overlay keeps one `claude remote-control` running
// in each folder of `remoteControlFolders` (config.json), in the background,
// with no terminal window, until "Отключить". It stops only what it started
// itself; an instance someone started in a terminal is left alone. This file
// is the part without processes: which folders, what to start and stop, what
// the menu says, the LaunchAgent and the `remote` command line.

public enum RemoteConnection {
    /// The command as a person would type it in a terminal. The overlay runs
    /// it through the login shell (`$SHELL -lic 'exec …'`), so the sessions it
    /// spawns get the same PATH and variables as in a terminal.
    public static let command = "caffeinate -i claude remote-control --spawn same-dir"

    /// Arguments for the login shell: interactive (reads .zshrc, like a
    /// terminal) and `exec`, so the process the overlay started becomes
    /// `caffeinate` and then `claude` with the same pid.
    public static func shellArguments() -> [String] { ["-l", "-i", "-c", "exec " + command] }

    /// The environment for an instance: the app's, minus what marks a running
    /// Claude Code session (`CLAUDECODE`, `CLAUDE_CODE_*` such as its session
    /// id and message socket, `CLAUDE_PID`): an app started from inside a
    /// session would otherwise hand them on, and the new sessions would take
    /// them for their own.
    public static func childEnvironment(_ env: [String: String]) -> [String: String] {
        env.filter { key, _ in
            !(key == "CLAUDECODE" || key.hasPrefix("CLAUDE_CODE_") || key == "CLAUDE_PID" || key == "CLAUDE_EFFORT")
        }
    }

    /// An instance that is still not `claude remote-control` after this long
    /// (the shell hangs, `claude` is not found) is stopped and counted as failed.
    public static let startGrace: TimeInterval = 30
    /// An instance that ran this long before it ended was not a failed start:
    /// the next one starts at once.
    public static let healthyAfter: TimeInterval = 60

    // MARK: - Folders

    /// The folders from config.json, `~` expanded, each once, in order.
    public static func folders(_ config: AppConfig, home: String = NSHomeDirectory()) -> [String] {
        var seen = Set<String>()
        return config.remoteControlFolders.compactMap { raw in
            let f = Aggregator.normalize(raw.trimmingCharacters(in: .whitespaces), home: home)
            guard f.hasPrefix("/"), seen.insert(key(f)).inserted else { return nil }
            return f
        }
    }

    /// Folders picked in the "Подключить к Claude" dialog, added to the list
    /// the way a person would write them (`~/…`); ones already there are skipped.
    public static func adding(_ picked: [String], to config: AppConfig,
                              home: String = NSHomeDirectory()) -> (config: AppConfig, added: [String]) {
        var cfg = config
        var have = Set(folders(config, home: home).map(key))
        var added: [String] = []
        for raw in picked {
            let f = Aggregator.normalize(raw, home: home)
            guard f.hasPrefix("/"), have.insert(key(f)).inserted else { continue }
            let written = f == home ? "~" : (f.hasPrefix(home + "/") ? "~" + f.dropFirst(home.count) : f)
            cfg.remoteControlFolders.append(written)
            added.append(written)
        }
        return (cfg, added)
    }

    /// macOS folders are case-insensitive: "~/Code/Shop" is "~/code/shop".
    public static func key(_ folder: String) -> String { folder.lowercased() }

    // MARK: - What runs

    /// An instance the overlay started.
    public struct Instance: Codable, Equatable, Sendable {
        public var folder: String
        public var pid: Int32
        /// The process's start time from the kernel (seconds since 1970), so a
        /// pid that a new process got later is not taken for ours.
        public var processStart: Double
        public var launchedAt: Date

        public init(folder: String, pid: Int32, processStart: Double, launchedAt: Date) {
            self.folder = folder
            self.pid = pid
            self.processStart = processStart
            self.launchedAt = launchedAt
        }
    }

    /// What a folder has, as the menu shows it.
    public enum FolderState: Equatable, Sendable {
        /// Ours, and `claude remote-control` runs.
        case connected(pid: Int32)
        /// Ours, started a moment ago: the shell has not reached `claude` yet.
        case starting
        /// A `claude remote-control` someone else started (a terminal, Warp).
        case external(pid: Int32)
        /// Ours ended; the next try is at `at`.
        case retrying(at: Date, error: String?)
        /// The folder is not on disk.
        case missing
        case off

        public var isUp: Bool {
            switch self {
            case .connected, .external: return true
            default: return false
            }
        }
    }

    public struct Row: Equatable, Sendable, Identifiable {
        public var folder: String
        public var state: FolderState
        public var id: String { folder }

        public init(folder: String, state: FolderState) {
            self.folder = folder
            self.state = state
        }
    }

    public struct Plan: Equatable, Sendable {
        /// Folders to start an instance in.
        public var start: [String]
        /// Our instances to stop.
        public var stop: [Instance]

        public init(start: [String] = [], stop: [Instance] = []) {
            self.start = start
            self.stop = stop
        }
    }

    /// What to do now.
    /// - `ours`: our instances that are alive (checked by the caller).
    /// - `running`: pid -> folder of every `claude remote-control` on the Mac, ours included.
    /// - `retryAfter`: folders whose instance ended, and when the next try is due.
    /// Connected: one instance in every folder that is on disk and has none,
    /// ours or someone else's; ours in folders taken out of the list, and
    /// second ones, stop. Disconnected: all of ours stop, others stay.
    public static func plan(connected: Bool, folders: [String], ours: [Instance], running: [Int32: String],
                            retryAfter: [String: Date], now: Date, exists: (String) -> Bool) -> Plan {
        guard connected else { return Plan(stop: ours) }
        let wanted = Set(folders.map(key))
        var keep = Set<String>()
        var stop: [Instance] = []
        for i in ours.sorted(by: { $0.launchedAt < $1.launchedAt }) {
            if wanted.contains(key(i.folder)) && keep.insert(key(i.folder)).inserted { continue }
            stop.append(i)
        }
        let ourPids = Set(ours.map(\.pid))
        let others = Set(running.filter { !ourPids.contains($0.key) }.values.map(key))
        let start = folders.filter { f in
            !keep.contains(key(f)) && !others.contains(key(f)) && exists(f)
                && (retryAfter[key(f)].map { $0 <= now } ?? true)
        }
        return Plan(start: start, stop: stop)
    }

    /// The menu's line for every folder.
    public static func rows(connected: Bool, folders: [String], ours: [Instance], running: [Int32: String],
                            retryAfter: [String: Date], lastError: [String: String], now: Date,
                            exists: (String) -> Bool) -> [Row] {
        folders.map { f in
            let k = key(f)
            if let mine = ours.first(where: { key($0.folder) == k }) {
                return Row(folder: f, state: running[mine.pid] != nil ? .connected(pid: mine.pid) : .starting)
            }
            if let other = running.filter({ key($0.value) == k }).keys.min() {
                return Row(folder: f, state: .external(pid: other))
            }
            if !exists(f) { return Row(folder: f, state: .missing) }
            if connected, let at = retryAfter[k] {
                return Row(folder: f, state: at > now ? .retrying(at: at, error: lastError[k]) : .starting)
            }
            return Row(folder: f, state: connected ? .starting : .off)
        }
    }

    /// The pause before the next start after `failures` failed ones in a row:
    /// 10 s, 30 s, 1 min, 2 min, then every 5 min.
    public static func retryDelay(failures: Int) -> TimeInterval {
        let steps: [TimeInterval] = [10, 30, 60, 120, 300]
        return steps[min(max(failures, 1), steps.count) - 1]
    }

    /// The last line of an instance's output worth showing (an error, usually).
    public static func lastLine(of log: String) -> String? {
        let lines = log.components(separatedBy: .newlines)
            .map { $0.replacingOccurrences(of: #"\u{1B}\[[0-9;?]*[A-Za-z]"#, with: "", options: .regularExpression) }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return lines.last.map { DispatchSummary.cut($0, 160) }
    }

    /// A `waitpid` status in words: "вышел с кодом 1", "остановлен сигналом 9".
    public static func exitDescription(status: Int32) -> String {
        let signal = status & 0x7f
        if signal == 0 { return "вышел с кодом \((status >> 8) & 0xff)" }
        return "остановлен сигналом \(signal)"
    }

    /// Why an instance ended, for the menu: how it exited, and its last line
    /// of output unless that is just its "connected" chatter.
    public static func endReason(exit: String?, lastLine: String?) -> String? {
        let routine = lastLine.map { $0.contains("Connected ·") || $0.contains("Serving ") || $0.contains("Code anywhere") } ?? true
        let parts = [exit, routine ? nil : lastLine].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: ": ")
    }

    // MARK: - Words

    /// "подключено 3 из 4", "не подключено".
    public static func summary(connected: Bool, rows: [Row]) -> String {
        let up = rows.filter { $0.state.isUp }.count
        if rows.isEmpty { return "папки не выбраны" }
        if !connected {
            return up == 0 ? "не подключено" : "отключено, вне оверлея работает \(up) из \(rows.count)"
        }
        return up == rows.count ? "подключено, \(up) из \(rows.count)" : "подключается, \(up) из \(rows.count)"
    }

    public static func describe(_ state: FolderState, now: Date = Date()) -> String {
        switch state {
        case .connected(let pid): return "на связи (pid \(pid))"
        case .starting: return "запускается…"
        case .external(let pid): return "на связи, запущен вне оверлея (pid \(pid)), оверлей его не трогает"
        case .retrying(let at, let error):
            let s = max(1, Int(at.timeIntervalSince(now).rounded()))
            return "упал, новая попытка через \(s) с" + (error.map { ": \($0)" } ?? "")
        case .missing: return "папки нет на диске"
        case .off: return "отключено"
        }
    }
}

// MARK: - The state file

/// `remote-control.json` in the support folder. Only the app writes it:
/// whether the person wants the folders connected, our instances (so a
/// restarted app still knows them as its own) and the menu's lines for
/// `remote --status`.
public struct RemoteStateFile: Codable, Equatable, Sendable {
    public struct Line: Codable, Equatable, Sendable {
        public var folder: String
        public var status: String
        public var up: Bool

        public init(folder: String, status: String, up: Bool) {
            self.folder = folder
            self.status = status
            self.up = up
        }
    }

    public var connected: Bool
    public var instances: [RemoteConnection.Instance]
    /// The overlay that wrote it.
    public var pid: Int32?
    public var updatedAt: Date?
    public var lines: [Line]?

    public init(connected: Bool, instances: [RemoteConnection.Instance] = [], pid: Int32? = nil, updatedAt: Date? = nil,
                lines: [Line]? = nil) {
        self.connected = connected
        self.instances = instances
        self.pid = pid
        self.updatedAt = updatedAt
        self.lines = lines
    }

    public static func url(_ paths: Paths) -> URL { paths.supportDir.appendingPathComponent("remote-control.json") }
    /// What `remote --connect` / `--disconnect` asks for; the app takes it and removes it.
    public static func requestURL(_ paths: Paths) -> URL { paths.supportDir.appendingPathComponent("remote-control-request.json") }

    public static func load(_ paths: Paths) -> RemoteStateFile? {
        guard let data = try? Data(contentsOf: url(paths)) else { return nil }
        return try? DispatchFiles.decoder.decode(RemoteStateFile.self, from: data)
    }

    public func save(_ paths: Paths) throws {
        try DispatchFiles.writeAtomically(self, to: Self.url(paths))
    }
}

public struct RemoteRequest: Codable, Equatable, Sendable {
    public var connected: Bool
    public var at: Date

    public init(connected: Bool, at: Date = Date()) {
        self.connected = connected
        self.at = at
    }

    public static func load(_ paths: Paths) -> RemoteRequest? {
        guard let data = try? Data(contentsOf: RemoteStateFile.requestURL(paths)) else { return nil }
        return try? DispatchFiles.decoder.decode(RemoteRequest.self, from: data)
    }
}

// MARK: - Start at login

/// "Запускать при входе в систему": a LaunchAgent in `~/Library/LaunchAgents`
/// that opens the app with `--login` when the person logs in. The app then
/// connects the folders by itself. The plist is the whole switch: present
/// means on.
public enum LoginAgent {
    public static let label = "local.claude-status-avatar.login"
    public static let loginFlag = "--login"

    public static func fileName() -> String { label + ".plist" }

    /// `open -g <app> --args --login`: through Launch Services, like a click,
    /// so the app is a normal app and not a child of launchd's job.
    public static func plist(appPath: String) -> [String: Any] {
        [
            "Label": label,
            "ProgramArguments": ["/usr/bin/open", "-g", appPath, "--args", loginFlag],
            "RunAtLoad": true,
            "LimitLoadToSessionType": "Aqua",
            "ProcessType": "Interactive",
        ]
    }

    public static func plistData(appPath: String) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: plist(appPath: appPath), format: .xml, options: 0)
    }

    /// The app a plist opens, if it is ours.
    public static func appPath(fromPlist data: Data) -> String? {
        guard let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              dict["Label"] as? String == label,
              let args = dict["ProgramArguments"] as? [String],
              let i = args.firstIndex(where: { $0.hasSuffix(".app") }) else { return nil }
        return args[i]
    }
}

// MARK: - Command line

public enum RemoteCommand: Equatable, Sendable {
    case status(json: Bool)
    case connect
    case disconnect
    case login(Bool?)
    case help
}

public enum RemoteCLI {
    public static let usage = """
    ClaudeStatusAvatar remote: claude remote-control в папках из config.json, в фоне, без окон терминала.

      remote [--status] [--json]   папки, что в каждой работает, подключено ли
      remote --connect             то же, что кнопка «Подключить к Claude»
      remote --disconnect          отключить: остановить экземпляры, которые запустил оверлей
      remote --login [on|off]      запуск оверлея при входе в систему (без значения: показать)

    Папки: "remoteControlFolders" в ~/Library/Application Support/ClaudeStatusAvatar/config.json.
    Команда в каждой папке: \(RemoteConnection.command)
    Подключает и отключает сам оверлей, через несколько секунд после команды.
    """

    public static func parse(_ args: [String]) throws -> RemoteCommand {
        var json = false
        var command: RemoteCommand?
        var i = 0
        func set(_ c: RemoteCommand) throws {
            if command != nil && command != c { throw DispatchError("одна команда за раз") }
            command = c
        }
        while i < args.count {
            switch args[i] {
            case "--status", "status": try set(.status(json: false))
            case "--json": json = true
            case "--connect", "connect", "on": try set(.connect)
            case "--disconnect", "disconnect", "off": try set(.disconnect)
            case "--login", "login":
                var value: Bool?
                if i + 1 < args.count, let v = onOff(args[i + 1]) {
                    value = v
                    i += 1
                }
                try set(.login(value))
            case "--help", "-h", "help": return .help
            default: throw DispatchError("непонятный аргумент «\(args[i])»")
            }
            i += 1
        }
        switch command {
        case nil, .status: return .status(json: json)
        case let c?: return c
        }
    }

    static func onOff(_ s: String) -> Bool? {
        switch s.lowercased() {
        case "on", "yes", "true", "1", "да", "вкл": return true
        case "off", "no", "false", "0", "нет", "выкл": return false
        default: return nil
        }
    }
}

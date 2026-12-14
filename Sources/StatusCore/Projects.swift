import Foundation

/// `config.json` in the support folder.
public struct AppConfig: Codable, Equatable, Sendable {
    public struct Project: Codable, Equatable, Sendable {
        public var name: String
        /// Folders that belong to this project; `~` is expanded. A session counts
        /// when its folder is one of these or sits inside one.
        public var paths: [String]
        /// Image file; relative paths resolve against the support folder.
        public var avatar: String?
        /// `#RRGGBB`, the tint of the ring and the glass.
        public var color: String?
        /// How the voice says the name, e.g. "Мой проект". Defaults to `name`.
        public var spokenName: String?
        /// Where a click on the sleeping tile starts `claude remote-control`.
        /// When unset: a Warp launch configuration that already runs it inside
        /// the project, else the first of `paths` (see `RemoteControl.launchFolder`).
        public var launchPath: String?
        /// Start `claude remote-control` in the launch folder when the app
        /// starts or its Dock icon is clicked, unless one already runs there.
        public var autostart: Bool?

        enum CodingKeys: String, CodingKey { case name, paths, avatar, color, spokenName, launchPath, autostart }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = try c.decode(String.self, forKey: .name)
            if let list = try? c.decode([String].self, forKey: .paths) {
                paths = list
            } else {
                paths = [try c.decode(String.self, forKey: .paths)]
            }
            avatar = try? c.decodeIfPresent(String.self, forKey: .avatar)
            color = try? c.decodeIfPresent(String.self, forKey: .color)
            spokenName = try? c.decodeIfPresent(String.self, forKey: .spokenName)
            launchPath = try? c.decodeIfPresent(String.self, forKey: .launchPath)
            if let b = try? c.decodeIfPresent(Bool.self, forKey: .autostart) {
                autostart = b
            } else if let s = try? c.decodeIfPresent(String.self, forKey: .autostart) {
                autostart = ["true", "yes", "1", "да"].contains(s.lowercased()) ? true : nil
            } else {
                autostart = nil
            }
        }

        public init(name: String, paths: [String], avatar: String? = nil, color: String? = nil,
                    spokenName: String? = nil, launchPath: String? = nil, autostart: Bool? = nil) {
            self.name = name
            self.paths = paths
            self.avatar = avatar
            self.color = color
            self.spokenName = spokenName
            self.launchPath = launchPath
            self.autostart = autostart
        }
    }

    public var projects: [Project]
    /// Show a temporary avatar for a project that is not in `projects` while a
    /// session there is working or waiting.
    public var showOtherProjects: Bool
    /// Count only sessions started by `claude remote-control`.
    public var onlyRemoteControl: Bool
    /// Opened on click when the project has no remote-control session to open.
    public var openURL: String
    /// Language of the voice that announces questions and finished tasks.
    public var speechLanguage: String
    /// A specific voice identifier; when unset, the best installed voice for
    /// `speechLanguage` is used.
    public var speechVoice: String?
    /// Folders where "Подключить к Claude" keeps a `claude remote-control`
    /// running in the background, one per folder (see `RemoteConnection`).
    /// `~` is expanded. Empty: the button has nothing to connect.
    public var remoteControlFolders: [String]

    public init(projects: [Project], showOtherProjects: Bool = true, onlyRemoteControl: Bool = false,
                openURL: String = "https://claude.ai/code", speechLanguage: String = "ru-RU",
                speechVoice: String? = nil, remoteControlFolders: [String] = []) {
        self.projects = projects
        self.showOtherProjects = showOtherProjects
        self.onlyRemoteControl = onlyRemoteControl
        self.openURL = openURL
        self.speechLanguage = speechLanguage
        self.speechVoice = speechVoice
        self.remoteControlFolders = remoteControlFolders
    }

    enum CodingKeys: String, CodingKey {
        case projects, showOtherProjects, onlyRemoteControl, openURL, speechLanguage, speechVoice, remoteControlFolders
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // One broken project (a typo in a field) drops that project, not the whole file.
        projects = (try c.decodeIfPresent([Lossy<Project>].self, forKey: .projects) ?? []).compactMap(\.value)
        showOtherProjects = (try? c.decodeIfPresent(Bool.self, forKey: .showOtherProjects)) ?? true
        onlyRemoteControl = (try? c.decodeIfPresent(Bool.self, forKey: .onlyRemoteControl)) ?? false
        openURL = try c.decodeIfPresent(String.self, forKey: .openURL) ?? "https://claude.ai/code"
        speechLanguage = try c.decodeIfPresent(String.self, forKey: .speechLanguage) ?? "ru-RU"
        speechVoice = try c.decodeIfPresent(String.self, forKey: .speechVoice)
        // A list of folders, or one folder as a string; a broken value means none.
        if let list = try? c.decodeIfPresent([String].self, forKey: .remoteControlFolders) {
            remoteControlFolders = list
        } else if let one = try? c.decodeIfPresent(String.self, forKey: .remoteControlFolders) {
            remoteControlFolders = [one]
        } else {
            remoteControlFolders = []
        }
    }

    public static func load(from url: URL) -> AppConfig? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(AppConfig.self, from: data)
    }
}

/// Decodes a value or nothing, so one bad element does not sink an array.
struct Lossy<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
}

/// One avatar on screen.
public struct ProjectStatus: Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    /// What the voice says; underscores and dashes read as spaces.
    public var spokenName: String
    public var color: String?
    /// Absolute path of the avatar image, if any.
    public var avatarPath: String?
    public var configured: Bool
    public var state: SessionState
    public var waitReason: WaitReason?
    public var tool: String?
    /// The last session stopped a few seconds ago.
    public var justFinished: Bool
    /// Live sessions in this project, most important first.
    public var sessions: [SessionRecord]
    public var openURL: URL
    /// Position in `AppConfig.projects`, for a configured project.
    public var configIndex: Int?
    /// The session folder, for a project that is not in the config.
    public var folder: String?
    /// A `claude remote-control` runs in one of the project's folders, so the
    /// project can be reached from claude.ai even with no session open.
    public var remoteControl: Bool = false
    /// Where a click on the sleeping tile starts remote-control (set by the app).
    public var launchFolder: String?
    /// What the avatar is called: the agent's role ("Кодзилла 2"), or
    /// "Claude" for sessions without a role. Never a folder.
    public var title: String
    /// The project the agent works on, as named in config.json.
    public var projectName: String
    /// The overlay agent this tile is, when it is one.
    public var agent: AgentIdentity?
    /// Position of the tile's project in `AppConfig.projects` (agent tiles
    /// included; `configIndex` is set only on the project's own tile).
    public var projectIndex: Int?

    /// Nothing is going on: no turn running, nobody waiting, no fresh check mark.
    public var isAsleep: Bool { state == .idle && !justFinished }

    /// Something can be reached: a live session, or a remote-control waiting
    /// for one. Otherwise the project is switched off.
    public var reachable: Bool { !sessions.isEmpty || remoteControl }

    /// What the tile shows.
    public var display: TileState {
        switch state {
        case .working: return .working
        case .waiting: return .waiting
        case .idle:
            if justFinished { return .done }
            return reachable ? .sleeping : .offline
        }
    }

    /// Everything the tile draws except the live tool name and the session
    /// times, which change on every hook event: a change here is redrawn at
    /// once, the rest at most once a second.
    public var structuralKey: String {
        [id, title, projectName, name, spokenName, color ?? "", avatarPath ?? "", display.rawValue, waitReason?.rawValue ?? "",
         String(sessions.count), remoteControl ? "rc" : "", launchFolder ?? "", openURL.absoluteString,
         configIndex.map(String.init) ?? "", sessions.map { "\($0.sessionId):\($0.state.rawValue)" }.joined(separator: ","),
         agent?.task ?? "", agent?.summary ?? "", agent?.failed == true ? "failed" : ""]
            .joined(separator: "|")
    }

    public init(id: String, name: String, spokenName: String? = nil, color: String?, avatarPath: String?,
                configured: Bool, state: SessionState, waitReason: WaitReason?, tool: String?,
                justFinished: Bool, sessions: [SessionRecord], openURL: URL,
                configIndex: Int? = nil, folder: String? = nil) {
        self.id = id
        self.name = name
        self.spokenName = spokenName
            ?? name.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
        self.color = color
        self.avatarPath = avatarPath
        self.configured = configured
        self.state = state
        self.waitReason = waitReason
        self.tool = tool
        self.justFinished = justFinished
        self.sessions = sessions
        self.openURL = openURL
        self.configIndex = configIndex
        self.folder = folder
        self.title = Aggregator.plainTitle
        self.projectName = name
        self.projectIndex = configIndex
    }
}

/// Which overlay agent a session belongs to (the app learns it from the sidecar).
public struct AgentIdentity: Equatable, Sendable {
    public var roleID: String
    public var roleName: String
    public var instance: Int
    public var color: String?
    /// The project folder of the agent's conversation.
    public var folder: String
    /// A one-question consult for another agent.
    public var consult: Bool
    /// What it was asked to do last (a dispatched task or a chat message).
    public var task: String?
    /// One short line on how its last turn ended; stays after it finishes.
    public var summary: String?
    /// The last turn ended with an error.
    public var failed: Bool

    public init(roleID: String, roleName: String, instance: Int = 1, color: String? = nil, folder: String, consult: Bool = false,
                task: String? = nil, summary: String? = nil, failed: Bool = false) {
        self.roleID = roleID
        self.roleName = roleName
        self.instance = max(1, instance)
        self.color = color
        self.folder = folder
        self.consult = consult
        self.task = task
        self.summary = summary
        self.failed = failed
    }

    /// "Кодзилла", "Кодзилла 2".
    public var label: String { instance > 1 ? "\(roleName) \(instance)" : roleName }
    var key: String { "\(roleID)#\(instance)#\(consult ? "c" : "")" }
}

public enum Aggregator {
    /// The avatar's name for sessions without a role.
    public static let plainTitle = "Claude"
    /// How long the "done" check mark stays after a turn ends.
    public static let finishedFor: TimeInterval = 8

    /// The tiles: per configured project the project's own avatar (sessions
    /// without a role, remote-control), then an avatar per overlay agent
    /// working there (`agents`: session id -> agent); then busy folders that
    /// are not in the config.
    public static func build(config: AppConfig, records: [SessionRecord], now: Date,
                             supportDir: URL, home: String = NSHomeDirectory(),
                             remoteControlFolders: Set<String> = [],
                             agents: [String: AgentIdentity] = [:]) -> [ProjectStatus] {
        let fallbackURL = URL(string: config.openURL) ?? URL(string: "https://claude.ai/code")!
        let considered = config.onlyRemoteControl ? records.filter { $0.remote || agents[$0.sessionId] != nil } : records
        var remoteProjects = Set<Int>()
        for folder in remoteControlFolders {
            if let i = projectIndex(for: folder, in: config.projects, home: home) { remoteProjects.insert(i) }
        }

        var byProject: [Int: [SessionRecord]] = [:]
        var others: [String: [SessionRecord]] = [:]
        for r in considered {
            // An agent belongs to the project of its chat, also when it works
            // in a worktree outside the project (Кодзилла 2 and 3).
            let place = agents[r.sessionId]?.folder ?? r.cwd
            if let i = projectIndex(for: place, in: config.projects, home: home) {
                byProject[i, default: []].append(r)
            } else if !place.isEmpty {
                others[place, default: []].append(r)
            }
        }

        /// The project's sessions split into its own and each agent's.
        func split(_ sessions: [SessionRecord]) -> (plain: [SessionRecord], agents: [(AgentIdentity, [SessionRecord])]) {
            var plain: [SessionRecord] = []
            var groups: [String: (AgentIdentity, [SessionRecord])] = [:]
            for r in sessions {
                if let a = agents[r.sessionId] {
                    groups[a.key, default: (a, [])].1.append(r)
                } else {
                    plain.append(r)
                }
            }
            let ordered = groups.values.sorted {
                ($0.0.consult ? 1 : 0, $0.0.roleName, $0.0.instance) < ($1.0.consult ? 1 : 0, $1.0.roleName, $1.0.instance)
            }
            return (plain, ordered)
        }
        func agentTile(_ a: AgentIdentity, _ sessions: [SessionRecord], scope: String, projectName: String,
                       spoken: String, color: String?, projectIndex: Int?, folder: String?) -> ProjectStatus {
            var t = status(id: "agent:\(scope):\(a.key)", name: projectName, spokenName: "\(a.label), \(spoken)",
                           color: a.color ?? color, avatarPath: nil, configured: projectIndex != nil, sessions: sessions,
                           now: now, fallbackURL: fallbackURL)
            t.title = a.label
            t.agent = a
            t.projectIndex = projectIndex
            t.folder = folder
            return t
        }

        var result: [ProjectStatus] = []
        for (i, p) in config.projects.enumerated() {
            let parts = split(byProject[i] ?? [])
            var s = status(id: projectID(i, p), name: p.name, spokenName: p.spokenName, color: p.color,
                           avatarPath: p.avatar.map { resolve($0, supportDir: supportDir, home: home) },
                           configured: true, sessions: parts.plain,
                           now: now, fallbackURL: fallbackURL)
            s.configIndex = i
            s.remoteControl = remoteProjects.contains(i)
            result.append(s)
            for (a, sessions) in parts.agents {
                result.append(agentTile(a, sessions, scope: "\(i)", projectName: p.name, spoken: s.spokenName,
                                        color: p.color, projectIndex: i, folder: nil))
            }
        }
        if config.showOtherProjects {
            let extra = others.flatMap { cwd, sessions -> [ProjectStatus] in
                let name = (cwd as NSString).lastPathComponent
                let parts = split(sessions)
                var s = status(id: otherID(cwd, home: home), name: name, spokenName: nil,
                               color: nil, avatarPath: nil, configured: false, sessions: parts.plain,
                               now: now, fallbackURL: fallbackURL)
                s.folder = normalize(cwd, home: home)
                return [s] + parts.agents.map {
                    agentTile($0.0, $0.1, scope: otherID(cwd, home: home), projectName: name, spoken: s.spokenName,
                              color: nil, projectIndex: nil, folder: normalize(cwd, home: home))
                }
            }
            .filter { $0.state != .idle || $0.justFinished }
            .sorted { ($0.projectName, $0.agent == nil ? 0 : 1, $0.title) < ($1.projectName, $1.agent == nil ? 0 : 1, $1.title) }
            result.append(contentsOf: extra)
        }
        return result
    }

    static func status(id: String, name: String, spokenName: String?, color: String?, avatarPath: String?, configured: Bool,
                       sessions: [SessionRecord], now: Date, fallbackURL: URL) -> ProjectStatus {
        let sorted = sessions.sorted {
            $0.state != $1.state ? $0.state > $1.state : $0.updatedAt > $1.updatedAt
        }
        let top = sorted.first
        let state = top?.state ?? .idle
        let justFinished = state == .idle && sorted.contains {
            $0.lastEvent == "Stop" && now.timeIntervalSince($0.updatedAt) < finishedFor
        }
        let url = sorted.lazy.compactMap(\.webURL).first ?? fallbackURL
        return ProjectStatus(id: id, name: name, spokenName: spokenName, color: color, avatarPath: avatarPath,
                             configured: configured, state: state, waitReason: top?.waitReason,
                             tool: top?.tool, justFinished: justFinished, sessions: sorted, openURL: url)
    }

    static func projectID(_ index: Int, _ project: AppConfig.Project) -> String {
        "cfg:\(index):\(project.name)"
    }

    static func otherID(_ cwd: String, home: String) -> String {
        "cwd:\(normalize(cwd, home: home))"
    }

    /// The id of the tile a session in `cwd` lands on, configured or not.
    public static func tileID(for cwd: String, config: AppConfig, home: String = NSHomeDirectory()) -> String {
        if let i = projectIndex(for: cwd, in: config.projects, home: home) {
            return projectID(i, config.projects[i])
        }
        return otherID(cwd, home: home)
    }

    /// The project whose folder contains `cwd`; the deepest folder wins.
    public static func projectIndex(for cwd: String, in projects: [AppConfig.Project],
                                    home: String = NSHomeDirectory()) -> Int? {
        // macOS folders are case-insensitive: "~/code/Shop" is "~/code/shop".
        let target = normalize(cwd, home: home).lowercased()
        var best: (index: Int, length: Int)?
        for (i, p) in projects.enumerated() {
            for raw in p.paths {
                let path = normalize(raw, home: home).lowercased()
                guard !path.isEmpty, target == path || target.hasPrefix(path + "/") else { continue }
                if best == nil || path.count > best!.length { best = (i, path.count) }
            }
        }
        return best?.index
    }

    /// `~` expanded, `.` and `..` resolved, trailing slashes dropped.
    /// The real path, as a process's cwd reports it: symlinks resolved and
    /// `/tmp` kept as `/private/tmp` (URL.resolvingSymlinksInPath drops
    /// "/private", and the session would not match its project).
    public static func realPath(_ path: String) -> String {
        guard let r = realpath(path, nil) else { return path }
        defer { free(r) }
        return String(cString: r)
    }

    public static func normalize(_ path: String, home: String = NSHomeDirectory()) -> String {
        var p = path
        if p == "~" { p = home } else if p.hasPrefix("~/") { p = home + p.dropFirst(1) }
        if p.hasPrefix("/") && (p.contains("/./") || p.contains("/../") || p.hasSuffix("/.") || p.hasSuffix("/..")) {
            p = (p as NSString).standardizingPath
        }
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }

    static func resolve(_ path: String, supportDir: URL, home: String) -> String {
        let p = normalize(path, home: home)
        return p.hasPrefix("/") ? p : supportDir.appendingPathComponent(p).path
    }
}

/// What a tile says, in the four states plus the short "done" flash.
public enum TileState: String, Sendable {
    /// A turn is running.
    case working
    /// Someone needs the user: a permission, a question, a plan.
    case waiting
    /// A turn just ended (a few seconds).
    case done
    /// A live session or a remote-control is there, doing nothing.
    case sleeping
    /// Nothing runs: no session, no remote-control. Nobody can reach it.
    case offline
}

/// Drops sessions whose process is gone and takes Claude Code's own status
/// (its session registry) over the hooks when that is newer: a turn that
/// ended without a Stop (an interrupt, an API error), a prompt answered while
/// the approved command still runs, a turn started without a prompt hook.
public enum Reconciler {
    /// A record without a known process is dropped after this long.
    public static let staleAfter: TimeInterval = 6 * 3600
    /// The registry has to be newer than the last hook by this much to win:
    /// both are written within a few milliseconds of each other.
    public static let registryMargin: TimeInterval = 1.5

    public static func reconcile(_ r: SessionRecord, registry: RegistryEntry?, alive: Bool?,
                                 now: Date) -> SessionRecord? {
        if let alive, !alive { return nil }
        if alive == nil, now.timeIntervalSince(r.updatedAt) > staleAfter { return nil }

        guard let reg = registry, reg.sessionId == r.sessionId, let status = reg.status,
              let ms = reg.statusUpdatedAt else { return r }
        let regAt = Date(timeIntervalSince1970: ms / 1000)
        guard regAt.timeIntervalSince(r.updatedAt) > registryMargin else { return r }
        // A stamp from the future (a clock jump) would beat every later hook.
        guard regAt.timeIntervalSince(now) < 5 else { return r }

        var fixed = r
        switch status {
        case "idle":
            guard r.state != .idle else { return r }
            fixed.state = .idle
            fixed.lastEvent = "RegistryIdle"
        case "busy":
            guard r.state != .working else { return r }
            fixed.state = .working
            fixed.lastEvent = "RegistryBusy"
        case "waiting":
            let reason = waitReason(registry: reg.waitingFor)
            guard r.state != .waiting || r.waitReason == nil else { return r }
            fixed.state = .waiting
            fixed.waitReason = r.waitReason ?? reason
            fixed.lastEvent = "RegistryWaiting"
        default:
            return r
        }
        if fixed.state != .waiting { fixed.waitReason = nil }
        fixed.tool = nil
        fixed.updatedAt = regAt
        return fixed
    }

    /// Claude Code's `waitingFor` in the overlay's words.
    static func waitReason(registry text: String?) -> WaitReason {
        switch text {
        case "permission prompt", "sandbox request": return .permission
        case "input needed": return .question
        case "goal proposal": return .plan
        default: return .other
        }
    }

    /// The process with a session's pid is still the one that wrote the
    /// session: it started before the session's first hook. A later start
    /// means the pid was handed to another process.
    public static func sameProcess(processStart: Date?, sessionStart: Date) -> Bool {
        guard let processStart else { return false }
        return processStart.timeIntervalSince(sessionStart) < 5
    }
}

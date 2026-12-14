import Foundation

// Tasks from outside: `ClaudeStatusAvatar dispatch --role … --project … --task …`
// puts a JSON file into `inbox/`; the overlay picks it up, gives it to an agent
// of that role on that project (as "+" → role → project would) and keeps a
// record of it in `tasks/<id>.json`. What the agents are doing goes to
// `agents.json`, so `dispatch --status` and `--result` can read it without
// talking to the app. This file is the part without a window or a process.

// MARK: - The task on disk

public struct DispatchTask: Codable, Equatable, Sendable, Identifiable {
    public enum Status: String, Codable, Sendable {
        /// In `inbox/`, or with the overlay waiting for a free agent of the role.
        case queued
        case running
        case done
        case failed
        /// The overlay could not start it (role or folder gone).
        case rejected
    }

    public var id: String
    /// Role id (`none` for plain Claude).
    public var role: String
    /// The project as config.json names it.
    public var project: String
    /// Where the agent works: the folder the project's chat profile uses.
    public var folder: String
    public var task: String
    /// Start a new dialog instead of continuing the agent's conversation.
    public var newDialog: Bool?
    public var source: String?
    public var createdAt: Date
    public var status: Status
    /// Which of the role's parallel agents took it.
    public var instance: Int?
    /// `ConversationKey.id` of that agent.
    public var conversation: String?
    public var sessionId: String?
    public var startedAt: Date?
    public var finishedAt: Date?
    /// The agent's last reply of the turn.
    public var answer: String?
    /// One short line for tiles and lists.
    public var summary: String?
    public var error: String?
    public var costUSD: Double?
    /// The Claude Code session that asked for it through "Директор Маскарада":
    /// that session's Stop hook waits for the result and passes it on
    /// (`DirectorReply`).
    public var replyTo: String?

    public init(id: String, role: String, project: String, folder: String, task: String, newDialog: Bool = false,
                source: String = "cli", createdAt: Date = Date(), status: Status = .queued) {
        self.id = id
        self.role = role
        self.project = project
        self.folder = folder
        self.task = task
        self.newDialog = newDialog
        self.source = source
        self.createdAt = createdAt
        self.status = status
    }

    enum CodingKeys: String, CodingKey {
        case id, role, project, folder, task, newDialog, source, createdAt, status, instance, conversation, sessionId,
             startedAt, finishedAt, answer, summary, error, costUSD, replyTo
    }

    /// Other names a hand-written inbox file may use.
    enum ShortKeys: String, CodingKey { case text, new }

    /// Reads both a full record and the short form a person or the Director
    /// session writes into `inbox/`: `{"role": "kodzilla", "folder":
    /// "~/code/shop", "task": "…"}` (`text` for `task`, `new` for
    /// `newDialog`, `project` instead of or with `folder`). What is missing
    /// is filled in: the id from the file name, the project from the folder
    /// (`Dispatcher.accept`), the time from now.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let short = try decoder.container(keyedBy: ShortKeys.self)
        id = (try? c.decodeIfPresent(String.self, forKey: .id)) ?? ""
        role = try c.decode(String.self, forKey: .role).trimmingCharacters(in: .whitespaces)
        project = ((try? c.decodeIfPresent(String.self, forKey: .project)) ?? "").trimmingCharacters(in: .whitespaces)
        folder = ((try? c.decodeIfPresent(String.self, forKey: .folder)) ?? "").trimmingCharacters(in: .whitespaces)
        if let t = try? c.decodeIfPresent(String.self, forKey: .task) {
            task = t
        } else {
            task = try short.decode(String.self, forKey: .text)
        }
        newDialog = (try? c.decodeIfPresent(Bool.self, forKey: .newDialog)) ?? (try? short.decodeIfPresent(Bool.self, forKey: .new))
        source = try? c.decodeIfPresent(String.self, forKey: .source)
        createdAt = (try? c.decodeIfPresent(Date.self, forKey: .createdAt)) ?? Date()
        status = (try? c.decodeIfPresent(Status.self, forKey: .status)) ?? .queued
        instance = try? c.decodeIfPresent(Int.self, forKey: .instance)
        conversation = try? c.decodeIfPresent(String.self, forKey: .conversation)
        sessionId = try? c.decodeIfPresent(String.self, forKey: .sessionId)
        startedAt = try? c.decodeIfPresent(Date.self, forKey: .startedAt)
        finishedAt = try? c.decodeIfPresent(Date.self, forKey: .finishedAt)
        answer = try? c.decodeIfPresent(String.self, forKey: .answer)
        summary = try? c.decodeIfPresent(String.self, forKey: .summary)
        error = try? c.decodeIfPresent(String.self, forKey: .error)
        costUSD = try? c.decodeIfPresent(Double.self, forKey: .costUSD)
        replyTo = try? c.decodeIfPresent(String.self, forKey: .replyTo)
        guard !role.isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .role, in: c, debugDescription: "empty role")
        }
        guard !project.isEmpty || !folder.isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .folder, in: c, debugDescription: "no folder and no project")
        }
    }

    /// A short-form task still needs its project worked out.
    public var needsResolving: Bool {
        project.isEmpty || folder.isEmpty || !folder.hasPrefix("/")
    }

    public var isFinished: Bool { status == .done || status == .failed || status == .rejected }

    /// "kodzilla-2@shop", the agent's id in `--status`.
    public var agentID: String? {
        instance.map { DispatchNames.agentID(role: role, instance: $0, project: project) }
    }
}

public enum DispatchNames {
    public static func agentID(role: String, instance: Int, project: String) -> String {
        "\(role)-\(max(1, instance))@\(project)"
    }

    /// "t-261212-213015-a1b2": sorts by time, short enough to type.
    public static func newTaskID(now: Date = Date(), random: UInt16 = .random(in: 0 ... .max)) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyMMdd-HHmmss"
        return "t-\(f.string(from: now))-\(String(format: "%04x", random))"
    }

    /// Ids that can safely name a file.
    public static func isValidTaskID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 80 && id.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil
            && !id.hasPrefix(".")
    }
}

/// What the overlay says about its agents (`agents.json`).
public struct AgentStatusFile: Codable, Equatable, Sendable {
    /// The overlay process; `--status` checks it is still alive.
    public var pid: Int32
    public var updatedAt: Date
    public var agents: [AgentStatusEntry]
    /// Tasks the overlay holds until an agent of their role is free.
    public var queued: [String]

    public init(pid: Int32, updatedAt: Date, agents: [AgentStatusEntry], queued: [String] = []) {
        self.pid = pid
        self.updatedAt = updatedAt
        self.agents = agents
        self.queued = queued
    }
}

public struct AgentStatusEntry: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable { case working, waiting, done, idle }

    /// "kodzilla-2@shop".
    public var id: String
    public var role: String
    public var roleName: String
    public var instance: Int
    public var project: String
    public var folder: String
    public var worktree: String?
    public var branch: String?
    public var state: State
    /// "читает src/app.ts", "ждёт разрешения: git push".
    public var activity: String?
    /// The request waiting for a click in the overlay, and its id.
    public var waitingFor: String?
    public var waitingId: String?
    /// The last message the agent got (a task or a chat message).
    public var task: String?
    /// The dispatched task it works on or finished last.
    public var taskId: String?
    public var summary: String?
    public var lastAnswer: String?
    public var finishedAt: Date?
    public var sessionId: String?

    public init(id: String, role: String, roleName: String, instance: Int, project: String, folder: String,
                state: State) {
        self.id = id
        self.role = role
        self.roleName = roleName
        self.instance = instance
        self.project = project
        self.folder = folder
        self.state = state
    }

    public var label: String { instance > 1 ? "\(roleName) \(instance)" : roleName }

    /// The state the overlay shows for a conversation.
    public static func state(of c: AgentConversation) -> State {
        if !c.requests.isEmpty { return .waiting }
        if c.busy { return .working }
        return c.lastAnswer != nil || c.finishedAt != nil ? .done : .idle
    }
}

// MARK: - Files

public enum DispatchFiles {
    public static func inboxDir(_ paths: Paths) -> URL { paths.supportDir.appendingPathComponent("inbox") }
    public static func tasksDir(_ paths: Paths) -> URL { paths.supportDir.appendingPathComponent("tasks") }
    public static func agentsFile(_ paths: Paths) -> URL { paths.supportDir.appendingPathComponent("agents.json") }
    public static func taskFile(_ id: String, _ paths: Paths) -> URL {
        tasksDir(paths).appendingPathComponent("\(id).json")
    }
    public static func inboxFile(_ id: String, _ paths: Paths) -> URL {
        inboxDir(paths).appendingPathComponent("\(id).json")
    }

    public static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return e
    }

    public static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    /// Writes through a hidden temporary file and a rename, so a reader (the
    /// overlay watching `inbox/`, `--status` reading `agents.json`) never sees
    /// half a file.
    public static func writeAtomically<T: Encodable>(_ value: T, to url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(getpid()).tmp")
        try encoder.encode(value).write(to: tmp)
        if fm.fileExists(atPath: url.path) {
            _ = try fm.replaceItemAt(url, withItemAt: tmp)
        } else {
            try fm.moveItem(at: tmp, to: url)
        }
    }

    /// Puts a new task where the overlay looks for it.
    public static func enqueue(_ task: DispatchTask, paths: Paths) throws {
        try writeAtomically(task, to: inboxFile(task.id, paths))
    }

    public static func load(_ url: URL) -> DispatchTask? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? decoder.decode(DispatchTask.self, from: data)
    }

    public static func loadAgents(_ paths: Paths) -> AgentStatusFile? {
        guard let data = try? Data(contentsOf: agentsFile(paths)) else { return nil }
        return try? decoder.decode(AgentStatusFile.self, from: data)
    }

    /// The id of an inbox file: its own `id`, else the file name when that
    /// is a valid id, else a new one.
    public static func inboxID(_ task: DispatchTask, fileName: String, now: Date = Date()) -> String {
        if DispatchNames.isValidTaskID(task.id) { return task.id }
        if DispatchNames.isValidTaskID(fileName) { return fileName }
        return DispatchNames.newTaskID(now: now)
    }

    /// Task files waiting in `inbox/`, oldest first.
    public static func inbox(_ paths: Paths) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: inboxDir(paths), includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" && !$0.lastPathComponent.hasPrefix(".") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Every task record, newest first.
    public static func allTasks(_ paths: Paths) -> [DispatchTask] {
        let files = (try? FileManager.default.contentsOfDirectory(at: tasksDir(paths), includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" && !$0.lastPathComponent.hasPrefix(".") }
            .compactMap(load)
            .sorted { $0.createdAt != $1.createdAt ? $0.createdAt > $1.createdAt : $0.id > $1.id }
    }

    /// A task by id: its record, or the request still waiting in `inbox/`.
    public static func find(_ id: String, paths: Paths) -> DispatchTask? {
        guard DispatchNames.isValidTaskID(id) else { return nil }
        return load(taskFile(id, paths)) ?? load(inboxFile(id, paths))
    }
}

// MARK: - Command line

public struct DispatchError: Error, Equatable, CustomStringConvertible {
    public var message: String
    /// The exit code: 2 for a bad call (unknown role or project), 1 otherwise.
    public var code: Int32
    public init(_ message: String, code: Int32 = 2) {
        self.message = message
        self.code = code
    }
    public var description: String { message }
}

public enum DispatchCommand: Equatable, Sendable {
    /// `task` "-" means: read the task from stdin.
    case dispatch(role: String, project: String, task: String, newDialog: Bool, wait: TimeInterval?, json: Bool)
    case status(json: Bool)
    case result(id: String, wait: TimeInterval?, json: Bool)
    case help
}

public enum DispatchCLI {
    /// How long `--wait` without a number waits.
    public static let defaultWait: TimeInterval = 1800

    public static let usage = """
    ClaudeStatusAvatar dispatch: задачи агентам оверлея без кликов.

      dispatch --role <роль> --project <имя или путь> --task "<текст>" [--new] [--wait [сек]] [--json]
          отдать задачу агенту роли на проекте; печатает id задачи.
          --task -     текст задачи из stdin
          --new        начать новый диалог, а не продолжать прошлый
          --wait [N]   дождаться ответа (по умолчанию до 1800 с) и напечатать его
      dispatch --status [--json]
          агенты оверлея, что они делают, и последние задачи
      dispatch --result <id задачи или агента> [--wait [сек]] [--json]
          последний ответ агента по задаче (или агента вида kodzilla-1@проект)

    Роли: kodzilla, bagoed, sherlock, doproschik, pridira, none (свои роли тоже).
    Проект: имя из config.json или путь к папке (новая папка добавится в config.json).
    Коды выхода: 0 готово, 1 ошибка задачи или не найдено, 2 неверный вызов, 3 ещё работает.
    """

    /// Arguments after `dispatch`.
    public static func parse(_ args: [String]) throws -> DispatchCommand {
        var role: String?, project: String?, task: String?, result: String?
        var newDialog = false, status = false, json = false
        var wait: TimeInterval?
        var i = 0
        func value(_ flag: String) throws -> String {
            guard i + 1 < args.count else { throw DispatchError("после \(flag) нужно значение") }
            i += 1
            return args[i]
        }
        while i < args.count {
            let a = args[i]
            switch a {
            case "--role", "-r": role = try value(a)
            case "--project", "-p": project = try value(a)
            case "--task", "-t": task = try value(a)
            case "--result": result = try value(a)
            case "--status": status = true
            case "--new": newDialog = true
            case "--json": json = true
            case "--wait", "-w":
                if i + 1 < args.count, let n = TimeInterval(args[i + 1]), n > 0 {
                    wait = n
                    i += 1
                } else {
                    wait = defaultWait
                }
            case "--help", "-h", "help": return .help
            default:
                if let eq = a.firstIndex(of: "="), a.hasPrefix("--") {
                    // --role=kodzilla
                    let flag = String(a[..<eq]), v = String(a[a.index(after: eq)...])
                    switch flag {
                    case "--role": role = v
                    case "--project": project = v
                    case "--task": task = v
                    case "--result": result = v
                    case "--wait": wait = TimeInterval(v) ?? defaultWait
                    default: throw DispatchError("непонятный флаг \(flag)")
                    }
                } else {
                    throw DispatchError("непонятный аргумент «\(a)»")
                }
            }
            i += 1
        }
        if status {
            guard role == nil, project == nil, task == nil, result == nil else {
                throw DispatchError("--status не сочетается с другими флагами, кроме --json")
            }
            return .status(json: json)
        }
        if let result {
            guard role == nil, project == nil, task == nil else {
                throw DispatchError("--result не сочетается с --role, --project и --task")
            }
            return .result(id: result.trimmingCharacters(in: .whitespaces), wait: wait, json: json)
        }
        if role == nil && project == nil && task == nil { return .help }
        guard let role, !role.trimmingCharacters(in: .whitespaces).isEmpty else { throw DispatchError("нужна --role") }
        guard let project, !project.trimmingCharacters(in: .whitespaces).isEmpty else { throw DispatchError("нужен --project") }
        guard let task, !task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DispatchError("нужна --task с текстом задачи")
        }
        return .dispatch(role: role.trimmingCharacters(in: .whitespaces), project: project.trimmingCharacters(in: .whitespaces),
                         task: task, newDialog: newDialog, wait: wait, json: json)
    }

    /// A role by id or by name, any case ("kodzilla", "Кодзилла", "none", "Claude").
    public static func resolveRole(_ s: String, roles: [AgentRole]) -> AgentRole? {
        let q = s.trimmingCharacters(in: .whitespaces).lowercased()
        return roles.first { $0.id.lowercased() == q } ?? roles.first { $0.name.lowercased() == q }
    }

    public struct Project: Equatable, Sendable {
        public var name: String
        /// Where the agent works (the project's launch folder, as for its chat).
        public var folder: String
        public var index: Int
        /// The config with the project in it; differs from the input when `added`.
        public var config: AppConfig
        public var added: Bool
    }

    /// The project by its config.json name (any case) or by a folder path.
    /// A folder no project starts in is added the way "+" → "Другая папка…"
    /// adds it.
    public static func resolveProject(_ arg: String, config: AppConfig, warpConfigs: [WarpLaunchConfig],
                                      cwd: String, home: String = NSHomeDirectory(),
                                      isDirectory: (String) -> Bool = DispatchCLI.isDirectory,
                                      realPath: (String) -> String = Aggregator.realPath)
        throws -> Project {
        let q = arg.trimmingCharacters(in: .whitespaces)
        if let i = config.projects.firstIndex(where: { $0.name.lowercased() == q.lowercased() }) {
            guard let folder = RemoteControl.launchFolder(forProjectAt: i, in: config, warpConfigs: warpConfigs, home: home),
                  isDirectory(folder) else {
                throw DispatchError("папка проекта «\(config.projects[i].name)» не найдена на диске")
            }
            return Project(name: config.projects[i].name, folder: folder, index: i, config: config, added: false)
        }
        let looksLikePath = q.hasPrefix("/") || q.hasPrefix("~") || q.hasPrefix(".") || q.contains("/")
        var path = q
        if path == "~" { path = home } else if path.hasPrefix("~/") { path = home + path.dropFirst(1) }
        if !path.hasPrefix("/") { path = (cwd as NSString).appendingPathComponent(path) }
        path = (path as NSString).standardizingPath
        guard isDirectory(path) else {
            if looksLikePath { throw DispatchError("папки \(q) нет") }
            let names = config.projects.map(\.name)
            throw DispatchError("проекта «\(q)» нет в config.json"
                + (names.isEmpty ? ", там пока пусто." : ". Есть: \(names.joined(separator: ", ")).")
                + " Можно указать путь к папке, она добавится проектом.")
        }
        let folder = Aggregator.normalize(realPath(path), home: home)
        var cfg = config
        var added = false
        let index: Int
        if let i = RemoteControl.projectIndex(launchingIn: folder, config: cfg, warpConfigs: warpConfigs, home: home) {
            index = i
        } else {
            index = cfg.addProject(forFolder: folder, home: home)
            added = true
        }
        let launch = RemoteControl.launchFolder(forProjectAt: index, in: cfg, warpConfigs: warpConfigs, home: home) ?? folder
        return Project(name: cfg.projects[index].name, folder: isDirectory(launch) ? launch : folder, index: index,
                       config: cfg, added: added)
    }

    public static func isDirectory(_ path: String) -> Bool {
        var dir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &dir) && dir.boolValue
    }
}

// MARK: - Which agent takes a task

public enum DispatchPlanner {
    public enum Pick: Equatable, Sendable {
        /// An agent that exists and is free.
        case use(Int)
        /// A new parallel agent with this number.
        case add(Int)
        /// All the role's agents are busy and there can be no more: wait.
        case wait
    }

    /// The first free agent of the role; a new one while the role allows more
    /// (Кодзилла 2 and 3 get their own worktrees); else the task waits.
    public static func pick(instances: Int, max: Int, isFree: (Int) -> Bool) -> Pick {
        let n = Swift.max(1, instances)
        if let free = (1...n).first(where: isFree) { return .use(free) }
        return n < max ? .add(n + 1) : .wait
    }

    /// The message the agent gets: the task, and a request for the closing
    /// line the tile and the list show.
    public static func message(for task: DispatchTask) -> String {
        task.task.trimmingCharacters(in: .whitespacesAndNewlines)
            + footerMark + "id \(task.id). Когда закончишь, последней строкой напиши «Итог: …», одно короткое предложение о результате.)"
    }

    static let footerMark = "\n\n(Задача от Директора Маскарада, "

    /// The task as the dispatcher wrote it, without the closing request.
    public static func withoutFooter(_ message: String) -> String {
        guard let r = message.range(of: footerMark, options: .backwards) else { return message }
        return String(message[..<r.lowerBound])
    }
}

// MARK: - Short summaries

public enum DispatchSummary {
    /// One short line from an answer: its "Итог: …" line if it has one, else
    /// its first line of prose, without markdown, cut at a word.
    public static func make(_ answer: String, limit: Int = 110) -> String? {
        let lines = answer.components(separatedBy: .newlines)
        let marker = #"^[\s>*_#-]*(итог|summary|резюме)[*_]*\s*[:：—–-]\s*"#
        for line in lines.reversed() {
            if let r = line.range(of: marker, options: [.regularExpression, .caseInsensitive]) {
                let rest = plain(String(line[r.upperBound...]))
                if !rest.isEmpty { return cut(rest, limit) }
            }
        }
        // Prose before headings: "## Результат" says less than the line under it.
        for headings in [false, true] {
            var inCode = false
            for line in lines {
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("```") { inCode.toggle(); continue }
                if inCode || t.isEmpty || t.hasPrefix("|") || t.allSatisfy({ "-=*_#".contains($0) }) { continue }
                if t.hasPrefix("#") != headings { continue }
                let p = plain(t)
                if !p.isEmpty { return cut(p, limit) }
            }
        }
        return nil
    }

    /// Markdown marks off: headings, bullets, emphasis, code ticks, links.
    public static func plain(_ s: String) -> String {
        var t = s
        t = t.replacingOccurrences(of: #"^\s*(#+|>+|[-*+]|\d+[.)])\s+"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\[([^\]]*)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
        t = t.replacingOccurrences(of: #"(\*\*|__|\*|`)"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return t.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "«»\"")))
    }

    public static func cut(_ s: String, _ limit: Int) -> String {
        guard s.count > limit else { return s }
        let head = String(s.prefix(limit))
        let atWord = head.range(of: " ", options: .backwards).map { String(head[..<$0.lowerBound]) } ?? head
        return atWord.trimmingCharacters(in: CharacterSet(charactersIn: " ,;:.—-")) + "…"
    }
}

// MARK: - What --status and --result print

public enum DispatchReport {
    public static func time(_ d: Date, now: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = Calendar.current.isDate(d, inSameDayAs: now) ? "HH:mm" : "d MMM HH:mm"
        return f.string(from: d)
    }

    public static func statusWord(_ s: AgentStatusEntry.State) -> String {
        switch s {
        case .working: return "работает"
        case .waiting: return "ждёт"
        case .done: return "готово"
        case .idle: return "свободен"
        }
    }

    public static func statusWord(_ s: DispatchTask.Status) -> String {
        switch s {
        case .queued: return "в очереди"
        case .running: return "работает"
        case .done: return "готово"
        case .failed: return "ошибка"
        case .rejected: return "не принята"
        }
    }

    static func one(_ s: String?, _ limit: Int) -> String {
        DispatchSummary.cut(DispatchSummary.plain(s ?? ""), limit)
    }

    /// `dispatch --status`: the agents first, then the recent tasks.
    public static func status(agents file: AgentStatusFile?, overlayRunning: Bool, tasks: [DispatchTask],
                              roleNames: [String: String] = [:], now: Date = Date(), taskLimit: Int = 12) -> String {
        var out: [String] = []
        if overlayRunning, let file {
            out.append("Оверлей работает (pid \(file.pid)).")
        } else {
            out.append("Оверлей не запущен: задачи ждут в inbox, статусы ниже могут быть старыми.")
        }
        let agents = file?.agents ?? []
        let working = agents.filter { $0.state == .working }.count
        let waiting = agents.filter { $0.state == .waiting }.count
        out.append("Агенты: \(agents.count), работают \(working), ждут \(waiting).")
        for a in agents {
            var line = "  \(a.id)  \(statusWord(a.state))"
            if let t = a.taskId { line += "  задача \(t)" }
            out.append(line)
            switch a.state {
            case .waiting:
                out.append("      ждёт в оверлее: \(one(a.waitingFor ?? a.activity, 140))")
            case .working:
                if let act = a.activity { out.append("      сейчас: \(one(act, 140))") }
            case .done, .idle:
                if let s = a.summary { out.append("      итог: \(one(s, 140))") }
            }
            if let task = a.task { out.append("      задача: \(one(task, 140))") }
            if let b = a.branch { out.append("      ветка: \(b)") }
        }
        let queued = Set(file?.queued ?? [])
        let shown = tasks.prefix(taskLimit)
        if !shown.isEmpty {
            out.append("Задачи (последние \(shown.count)):")
            for t in shown {
                let who = (roleNames[t.role] ?? t.role) + ((t.instance ?? 1) > 1 ? " \(t.instance!)" : "")
                var word = statusWord(t.status)
                if t.status == .queued, queued.contains(t.id) { word = "ждёт свободного агента" }
                out.append("  \(t.id)  \(time(t.createdAt, now: now))  \(who) · \(t.project)  \(word)")
                out.append("      \(one(t.task, 140))")
                if t.status == .done, let s = t.summary { out.append("      итог: \(one(s, 140))") }
                if let e = t.error, t.status == .failed || t.status == .rejected { out.append("      ошибка: \(one(e, 140))") }
            }
        }
        return out.joined(separator: "\n")
    }

    public enum Lookup: Equatable {
        case task(DispatchTask)
        case agent(AgentStatusEntry)
        case none
    }

    /// A task id, else an agent id ("kodzilla-1@shop", any case; "kodzilla@shop" means the first).
    public static func lookup(_ id: String, task: DispatchTask?, agents: [AgentStatusEntry]) -> Lookup {
        if let task { return .task(task) }
        let q = id.lowercased()
        if let a = agents.first(where: { $0.id.lowercased() == q }) { return .agent(a) }
        if let at = q.firstIndex(of: "@") {
            let role = q[..<at], project = q[q.index(after: at)...]
            if let a = agents.first(where: { $0.role.lowercased() == role && $0.instance == 1 && $0.project.lowercased() == project }) {
                return .agent(a)
            }
        }
        return .none
    }
}

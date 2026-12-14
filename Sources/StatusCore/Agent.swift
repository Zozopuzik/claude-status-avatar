import Foundation

// The overlay's own agent: a Claude Agent SDK conversation per project
// profile, run by the Node sidecar (`sidecar/agent-sidecar.mjs`). This file is
// the part that needs no process or window: which profiles there are, the
// JSON lines exchanged with the sidecar, and how events change a conversation.

// MARK: - Profiles

/// One project the overlay can talk to. Its folder is where the agent runs,
/// so it reads that folder's CLAUDE.md, `.claude/skills`, hooks and settings.
public struct AgentProfile: Identifiable, Equatable, Sendable {
    /// The folder: stable while the config is edited and reordered.
    public var id: String { folder }
    public var name: String
    public var color: String?
    public var folder: String
    public var configIndex: Int

    public init(name: String, color: String?, folder: String, configIndex: Int) {
        self.name = name
        self.color = color
        self.folder = folder
        self.configIndex = configIndex
    }
}

public enum AgentProfiles {
    /// A profile per configured project, in config order, working in the
    /// folder the project's tile starts remote-control in (`launchPath`, a
    /// Warp configuration inside the project, else its first folder). Two
    /// projects that resolve to one folder share the first one's profile.
    public static func build(config: AppConfig, warpConfigs: [WarpLaunchConfig],
                             home: String = NSHomeDirectory(),
                             exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> [AgentProfile] {
        var seen = Set<String>()
        var result: [AgentProfile] = []
        for (i, p) in config.projects.enumerated() {
            guard let folder = RemoteControl.launchFolder(forProjectAt: i, in: config, warpConfigs: warpConfigs, home: home),
                  exists(folder), seen.insert(folder).inserted else { continue }
            result.append(AgentProfile(name: p.name, color: p.color, folder: folder, configIndex: i))
        }
        return result
    }

    /// The profile to show: the remembered one if it still exists, else the
    /// first.
    public static func pick(_ remembered: String?, in profiles: [AgentProfile]) -> AgentProfile? {
        profiles.first { $0.id == remembered } ?? profiles.first
    }
}

// MARK: - Roles

/// A role from `roles/<id>/role.json` (the sidecar reads the same folders).
public struct AgentRole: Identifiable, Equatable, Sendable, Decodable {
    public var id: String
    public var name: String
    public var title: String
    public var color: String?
    public var symbol: String
    public var order: Int
    public var maxInstances: Int
    public var worktreePerInstance: Bool

    enum CodingKeys: String, CodingKey { case id, name, title, color, symbol, order, maxInstances, worktreePerInstance }

    public init(id: String, name: String, title: String = "", color: String? = nil, symbol: String = "person.fill",
                order: Int = 50, maxInstances: Int = 1, worktreePerInstance: Bool = false) {
        self.id = id
        self.name = name
        self.title = title
        self.color = color
        self.symbol = symbol
        self.order = order
        self.maxInstances = maxInstances
        self.worktreePerInstance = worktreePerInstance
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? id
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        color = try c.decodeIfPresent(String.self, forKey: .color)
        symbol = try c.decodeIfPresent(String.self, forKey: .symbol) ?? "person.fill"
        order = try c.decodeIfPresent(Int.self, forKey: .order) ?? 50
        let n = (try? c.decodeIfPresent(Double.self, forKey: .maxInstances)) ?? 1
        maxInstances = min(max(Int(n), 1), 5)
        worktreePerInstance = try c.decodeIfPresent(Bool.self, forKey: .worktreePerInstance) ?? false
    }

    /// Plain Claude Code: no role prompt, no limits beyond the critical list.
    public static let none = AgentRole(id: "none", name: "Claude", title: "без роли", color: "#D97757",
                                       symbol: "sparkles", order: 0)
}

public enum AgentRoles {
    /// Every role in `dirs` (later folders override earlier ones by id), with
    /// the plain agent first.
    public static func load(from dirs: [URL]) -> [AgentRole] {
        var byID: [String: AgentRole] = [:]
        let fm = FileManager.default
        for dir in dirs {
            let names = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
            for name in names where !name.hasPrefix(".") {
                let file = dir.appendingPathComponent(name).appendingPathComponent("role.json")
                guard let data = try? Data(contentsOf: file),
                      let role = try? JSONDecoder().decode(AgentRole.self, from: data),
                      isValidID(role.id) else { continue }
                byID[role.id] = role
            }
        }
        return [.none] + byID.values.sorted { ($0.order, $0.name) < ($1.order, $1.name) }
    }

    /// The "+" menu's order: the roles, then plain Claude last.
    public static func menuOrder(_ roles: [AgentRole]) -> [AgentRole] {
        roles.filter { $0.id != AgentRole.none.id } + roles.filter { $0.id == AgentRole.none.id }
    }

    /// The ids the sidecar accepts (lowercase latin, digits, dashes); `none`
    /// is the plain agent. A role the sidecar would refuse is not offered.
    public static func isValidID(_ id: String) -> Bool {
        id != "none" && !id.isEmpty && id.range(of: "^[a-z0-9-]+$", options: .regularExpression) != nil
    }
}

/// One chat: a project, a role, and which of the role's parallel agents.
public struct ConversationKey: Hashable, Sendable {
    public var folder: String
    public var role: String
    public var instance: Int

    public init(folder: String, role: String, instance: Int = 1) {
        self.folder = folder
        self.role = role
        self.instance = max(1, instance)
    }

    /// The id on the wire and on disk: `<folder>#<role>#<n>`.
    public var id: String { "\(folder)#\(role)#\(instance)" }

    public init?(id: String) {
        let parts = id.split(separator: "#", omittingEmptySubsequences: false)
        guard parts.count >= 3, let n = Int(parts[parts.count - 1]) else { return nil }
        folder = parts[0..<(parts.count - 2)].joined(separator: "#")
        role = String(parts[parts.count - 2])
        instance = max(1, n)
    }
}

// MARK: - Wire format

/// Something the agent needs from the user before it can go on.
public struct AgentRequest: Identifiable, Equatable, Sendable {
    public enum Kind: String, Sendable { case permission, question }

    public struct Question: Equatable, Sendable {
        public struct Option: Equatable, Sendable {
            public var label: String
            public var description: String
        }
        public var question: String
        public var header: String
        public var multiSelect: Bool
        public var options: [Option]
    }

    public var id: String
    public var kind: Kind
    public var tool: String
    /// The sentence to show, e.g. "Критичное действие: git push и force push".
    public var title: String
    /// The command, file or URL in question.
    public var detail: String
    public var description: String
    public var questions: [Question]
    /// The critical category (policy.mjs) when that is why it is asked.
    public var critical: String?

    public init(id: String, kind: Kind, tool: String, title: String, detail: String = "",
                description: String = "", questions: [Question] = [], critical: String? = nil) {
        self.id = id
        self.kind = kind
        self.tool = tool
        self.title = title
        self.detail = detail
        self.description = description
        self.questions = questions
        self.critical = critical
    }
}

public struct SlashCommand: Equatable, Sendable, Identifiable {
    public var id: String { name }
    public var name: String
    public var description: String
    public var argumentHint: String
    public init(name: String, description: String = "", argumentHint: String = "") {
        self.name = name
        self.description = description
        self.argumentHint = argumentHint
    }
}

public struct ModelChoice: Equatable, Sendable, Identifiable {
    public var id: String { value }
    public var value: String
    public var displayName: String
    public var description: String
    public init(value: String, displayName: String, description: String = "") {
        self.value = value
        self.displayName = displayName
        self.description = description
    }
}

public struct PastSession: Equatable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var lastModified: Date?
    public var branch: String?
    public init(id: String, title: String, lastModified: Date? = nil, branch: String? = nil) {
        self.id = id
        self.title = title
        self.lastModified = lastModified
        self.branch = branch
    }
}

/// Permission modes the chat offers, in Claude Code's names.
public enum AgentMode: String, CaseIterable, Sendable {
    case auto, `default`, acceptEdits, plan

    public var title: String {
        switch self {
        case .auto: return "Авто"
        case .default: return "Спрашивать"
        case .acceptEdits: return "Правки без вопросов"
        case .plan: return "План"
        }
    }

    public var help: String {
        switch self {
        case .auto: return "Работает сам, спрашивает только про критичное: push, rm -rf, удаление вне папки, деплой, секреты, платежи, сообщения людям, глобальные настройки"
        case .default: return "Спрашивает про каждое действие, которое не разрешено правилами"
        case .acceptEdits: return "Правки файлов без вопросов, остальное спрашивает"
        case .plan: return "Сначала план, без изменений; план приходит на одобрение"
        }
    }
}

public struct ConsultInfo: Equatable, Sendable {
    public enum Status: String, Sendable { case asking, answered, failed }
    public var id: String
    public var from: String
    public var to: String
    public var toRole: String
    public var question: String
    public var status: Status
    public var answer: String
    public var activity: String?

    public init(id: String, from: String, to: String, toRole: String, question: String, status: Status,
                answer: String = "", activity: String? = nil) {
        self.id = id
        self.from = from
        self.to = to
        self.toRole = toRole
        self.question = question
        self.status = status
        self.answer = answer
        self.activity = activity
    }
}

/// One line the sidecar writes.
public struct AgentEvent: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case ready
        case session(id: String?, model: String?, permissionMode: String?, skills: [String])
        case activity(String)
        case text(String)
        case request(AgentRequest)
        case requestClosed(id: String)
        case result(ok: Bool, text: String, error: String, costUSD: Double?, sessionId: String?)
        case error(String)
        case closed
        /// The sidecar dropped the conversation on a reset. A turn already
        /// running is a message sent after that reset, and goes on.
        case cleared
        case meta(commands: [SlashCommand]?, models: [ModelChoice]?, model: String?, mode: String?)
        case history([PastSession])
        case transcript(sessionId: String, messages: [(role: ChatMessage.Role, text: String)])
        case worktree(path: String, branch: String)
        case consult(ConsultInfo)
        case consultActivity(id: String, text: String)
        case autoAllowed(tool: String)
        /// A line for the chat (a worktree that could not be made, …).
        case notice(String)
        /// The saved SDK session is gone: start the next message afresh.
        case forget
        /// A consultant's session id, so its tile can carry its role.
        case consultSession(id: String, sessionId: String, role: String)

        public static func == (a: Kind, b: Kind) -> Bool {
            switch (a, b) {
            case (.ready, .ready), (.closed, .closed), (.cleared, .cleared): return true
            case let (.session(a1, a2, a3, a4), .session(b1, b2, b3, b4)): return a1 == b1 && a2 == b2 && a3 == b3 && a4 == b4
            case let (.activity(x), .activity(y)), let (.text(x), .text(y)), let (.error(x), .error(y)): return x == y
            case let (.request(x), .request(y)): return x == y
            case let (.requestClosed(x), .requestClosed(y)): return x == y
            case let (.result(a1, a2, a3, a4, a5), .result(b1, b2, b3, b4, b5)): return a1 == b1 && a2 == b2 && a3 == b3 && a4 == b4 && a5 == b5
            case let (.meta(a1, a2, a3, a4), .meta(b1, b2, b3, b4)): return a1 == b1 && a2 == b2 && a3 == b3 && a4 == b4
            case let (.history(x), .history(y)): return x == y
            case let (.transcript(a1, a2), .transcript(b1, b2)):
                return a1 == b1 && a2.map(\.role) == b2.map(\.role) && a2.map(\.text) == b2.map(\.text)
            case let (.worktree(a1, a2), .worktree(b1, b2)): return a1 == b1 && a2 == b2
            case let (.consult(x), .consult(y)): return x == y
            case let (.consultActivity(a1, a2), .consultActivity(b1, b2)): return a1 == b1 && a2 == b2
            case let (.autoAllowed(x), .autoAllowed(y)), let (.notice(x), .notice(y)): return x == y
            case (.forget, .forget): return true
            case let (.consultSession(a1, a2, a3), .consultSession(b1, b2, b3)): return a1 == b1 && a2 == b2 && a3 == b3
            default: return false
            }
        }
    }

    /// The conversation the event belongs to; nil for `ready`.
    public var profile: String?
    public var kind: Kind

    public init(profile: String?, kind: Kind) {
        self.profile = profile
        self.kind = kind
    }

    /// Parses one JSON line; nil for anything that is not a known event.
    public init?(line: String) {
        guard let data = line.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let event = o["event"] as? String else { return nil }
        let profile = o["profile"] as? String
        func s(_ k: String) -> String { o[k] as? String ?? "" }
        let kind: Kind
        switch event {
        case "ready":
            kind = .ready
        case "session":
            kind = .session(id: o["sessionId"] as? String, model: o["model"] as? String,
                            permissionMode: o["permissionMode"] as? String,
                            skills: o["skills"] as? [String] ?? [])
        case "activity":
            kind = .activity(s("text"))
        case "text":
            kind = .text(s("text"))
        case "permission", "question":
            guard !s("id").isEmpty else { return nil }
            let questions = (o["questions"] as? [[String: Any]] ?? []).map { q in
                AgentRequest.Question(
                    question: q["question"] as? String ?? "", header: q["header"] as? String ?? "",
                    multiSelect: q["multiSelect"] as? Bool ?? false,
                    options: (q["options"] as? [[String: Any]] ?? []).map {
                        .init(label: $0["label"] as? String ?? "", description: $0["description"] as? String ?? "")
                    })
            }
            kind = .request(AgentRequest(id: s("id"), kind: event == "question" ? .question : .permission,
                                         tool: s("tool"), title: s("title"), detail: s("detail"),
                                         description: s("description"), questions: questions,
                                         critical: o["critical"] as? String))
        case "request_closed":
            kind = .requestClosed(id: s("id"))
        case "result":
            kind = .result(ok: o["ok"] as? Bool ?? false, text: s("text"), error: s("error"),
                           costUSD: o["costUSD"] as? Double, sessionId: o["sessionId"] as? String)
        case "error":
            kind = .error(s("message"))
        case "closed":
            kind = o["reset"] as? Bool == true ? .cleared : .closed
        case "meta":
            let commands = (o["commands"] as? [[String: Any]])?.map {
                SlashCommand(name: $0["name"] as? String ?? "", description: $0["description"] as? String ?? "",
                             argumentHint: $0["argumentHint"] as? String ?? "")
            }.filter { !$0.name.isEmpty }
            let models = (o["models"] as? [[String: Any]])?.map {
                ModelChoice(value: $0["value"] as? String ?? "", displayName: $0["displayName"] as? String ?? "",
                            description: $0["description"] as? String ?? "")
            }.filter { !$0.value.isEmpty }
            kind = .meta(commands: commands, models: models, model: o["model"] as? String, mode: o["mode"] as? String)
        case "history":
            kind = .history((o["sessions"] as? [[String: Any]] ?? []).compactMap {
                guard let id = $0["id"] as? String else { return nil }
                return PastSession(id: id, title: $0["title"] as? String ?? id,
                                   lastModified: ($0["lastModified"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) },
                                   branch: $0["branch"] as? String)
            })
        case "transcript":
            kind = .transcript(sessionId: s("sessionId"), messages: (o["messages"] as? [[String: Any]] ?? []).compactMap {
                guard let text = $0["text"] as? String else { return nil }
                return ($0["role"] as? String == "user" ? ChatMessage.Role.user : .agent, text)
            })
        case "worktree":
            kind = .worktree(path: s("path"), branch: s("branch"))
        case "consult":
            guard !s("id").isEmpty else { return nil }
            kind = .consult(ConsultInfo(id: s("id"), from: s("from"), to: s("to"), toRole: s("toRole"), question: s("question"),
                                        status: ConsultInfo.Status(rawValue: s("status")) ?? .asking, answer: s("answer")))
        case "consult_activity":
            kind = .consultActivity(id: s("id"), text: s("text"))
        case "auto_allowed":
            kind = .autoAllowed(tool: s("tool"))
        case "notice":
            kind = .notice(s("text"))
        case "forget":
            kind = .forget
        case "consult_session":
            guard !s("sessionId").isEmpty else { return nil }
            kind = .consultSession(id: s("id"), sessionId: s("sessionId"), role: s("role"))
        default:
            return nil
        }
        if profile == nil && kind != .ready { return nil }
        self.init(profile: profile, kind: kind)
    }
}

/// One line the app writes.
public enum AgentCommand: Equatable, Sendable {
    case send(key: ConversationKey, text: String, attachments: [String], resume: String?, mode: String?, model: String?)
    case decide(profile: String, id: String, allow: Bool, answers: [String: String])
    case interrupt(profile: String)
    case reset(profile: String)
    case meta(key: ConversationKey, mode: String?, model: String?)
    case setModel(key: ConversationKey, model: String?)
    case setMode(key: ConversationKey, mode: String)
    case history(key: ConversationKey)
    case load(key: ConversationKey, sessionId: String)
    case shutdown

    private static func base(_ cmd: String, _ k: ConversationKey) -> [String: Any] {
        ["cmd": cmd, "profile": k.id, "cwd": k.folder, "role": k.role, "instance": k.instance]
    }

    /// The command as one line of JSON, newline included.
    public var line: String {
        var o: [String: Any]
        switch self {
        case let .send(key, text, attachments, resume, mode, model):
            o = Self.base("send", key)
            o["text"] = text
            if !attachments.isEmpty { o["attachments"] = attachments.map { ["path": $0] } }
            if let resume { o["resume"] = resume }
            if let mode { o["mode"] = mode }
            if let model { o["model"] = model }
        case let .decide(profile, id, allow, answers):
            o = ["cmd": "decide", "profile": profile, "id": id, "allow": allow]
            if !answers.isEmpty { o["answers"] = answers }
        case let .interrupt(profile):
            o = ["cmd": "interrupt", "profile": profile]
        case let .reset(profile):
            o = ["cmd": "reset", "profile": profile]
        case let .meta(key, mode, model):
            o = Self.base("meta", key)
            if let mode { o["mode"] = mode }
            if let model { o["model"] = model }
        case let .setModel(key, model):
            o = Self.base("set_model", key)
            o["model"] = model ?? NSNull()
        case let .setMode(key, mode):
            o = Self.base("set_mode", key)
            o["mode"] = mode
        case let .history(key):
            o = Self.base("history", key)
        case let .load(key, sessionId):
            o = Self.base("load", key)
            o["sessionId"] = sessionId
        case .shutdown:
            o = ["cmd": "shutdown"]
        }
        let data = (try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys])) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self) + "\n"
    }
}

// MARK: - Conversation

public struct ChatMessage: Identifiable, Equatable, Sendable {
    public enum Role: String, Sendable { case user, agent, notice, consult }
    public var id: Int
    public var role: Role
    public var text: String
    /// File names sent with a user message.
    public var attachments: [String] = []
    /// For `.consult`: one role asking another.
    public var consult: ConsultInfo?
}

/// One thing the agent did during a turn ("читает src/app.ts", "запускает:
/// swift test"), for the mini chat's live log. `after`: the message it came
/// after, so the log sits between the messages.
public struct AgentStep: Identifiable, Equatable, Sendable {
    public var id: Int
    public var text: String
    public var at: Date
    public var after: Int?
}

/// What the overlay shows for one conversation: the exchange so far, what the
/// agent is doing, what it is waiting for, and its settings.
public struct AgentConversation: Equatable, Sendable {
    public private(set) var messages: [ChatMessage] = []
    /// What the agent did, newest last (`keepSteps` of them).
    public private(set) var steps: [AgentStep] = []
    /// A turn is running.
    public private(set) var busy = false
    /// "читает src/main.js", "ждёт разрешения: …"; nil when idle.
    public private(set) var activity: String?
    public private(set) var requests: [AgentRequest] = []
    /// The SDK session, kept so the conversation can resume after a restart.
    public var sessionId: String?
    /// The model the person picked (nil: the default), and the one that answers.
    public var model: String?
    public private(set) var activeModel: String?
    public var mode: AgentMode = .auto
    public private(set) var skills: [String] = []
    public private(set) var costUSD: Double?
    public private(set) var commands: [SlashCommand] = []
    public private(set) var models: [ModelChoice] = []
    public private(set) var history: [PastSession]?
    /// The worktree this agent works in, when it has its own.
    public private(set) var worktree: (path: String, branch: String)?
    /// Calls that went ahead without asking in the current turn (auto mode).
    public private(set) var autoAllowed = 0
    /// The transcript of the saved session was asked for (after a restart).
    public var restoring = false
    /// The last message the person (or the dispatcher) sent.
    public private(set) var lastTask: String?
    /// The agent's last reply of a finished turn, and one short line of it.
    public private(set) var lastAnswer: String?
    public private(set) var summary: String?
    /// The last turn ended with an error.
    public private(set) var lastFailed = false
    public private(set) var finishedAt: Date?
    /// Messages kept on screen; older ones drop off the top.
    public static let keep = 80
    public static let keepSteps = 300
    private var nextStepID = 0
    private var nextID = 0
    /// The agent message the current turn writes into.
    private var replyID: Int?

    public init(sessionId: String? = nil) {
        self.sessionId = sessionId
    }

    public static func == (a: AgentConversation, b: AgentConversation) -> Bool {
        a.messages == b.messages && a.steps == b.steps && a.busy == b.busy && a.activity == b.activity && a.requests == b.requests
            && a.sessionId == b.sessionId && a.model == b.model && a.activeModel == b.activeModel && a.mode == b.mode
            && a.skills == b.skills && a.costUSD == b.costUSD && a.commands == b.commands && a.models == b.models
            && a.history == b.history && a.worktree?.path == b.worktree?.path && a.autoAllowed == b.autoAllowed
            && a.restoring == b.restoring && a.lastTask == b.lastTask && a.lastAnswer == b.lastAnswer
            && a.summary == b.summary && a.lastFailed == b.lastFailed && a.finishedAt == b.finishedAt
    }

    public var isEmpty: Bool { messages.isEmpty }

    /// The user pressed send.
    public mutating func userSent(_ text: String, attachments: [String] = []) {
        append(.user, text, attachments: attachments)
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { lastTask = text }
        busy = true
        activity = "отправлено…"
        replyID = nil
        autoAllowed = 0
    }

    public mutating func note(_ text: String) {
        append(.notice, text)
    }

    /// A conversation started over: the SDK session is forgotten too; the
    /// person's model and mode stay.
    public mutating func clear() {
        let (m, md) = (model, mode)
        self = AgentConversation()
        model = m
        mode = md
    }

    public mutating func apply(_ kind: AgentEvent.Kind) {
        switch kind {
        case .ready:
            break
        case let .session(id, model, mode, skills):
            if let id { sessionId = id }
            activeModel = model
            if let mode, let m = AgentMode(rawValue: mode) { self.mode = m }
            self.skills = skills
        case .activity(let text):
            activity = text
            step(text)
        case .text(let text):
            if let id = replyID, let i = messages.firstIndex(where: { $0.id == id }) {
                messages[i].text += "\n\n" + text
            } else {
                append(.agent, text)
                replyID = messages.last?.id
            }
        case .request(let request):
            requests.removeAll { $0.id == request.id }
            requests.append(request)
        case .requestClosed(let id):
            requests.removeAll { $0.id == id }
            // Answered: it is no longer waiting, until the agent says what it does next.
            if requests.isEmpty, activity?.hasPrefix("ждёт") == true { activity = busy ? "думает…" : nil }
        case let .result(ok, text, error, cost, sessionId):
            if let sessionId { self.sessionId = sessionId }
            if let cost { costUSD = cost }
            let reply = replyID.flatMap { id in messages.first { $0.id == id }?.text }
            if ok, replyID == nil, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                append(.agent, text)
            }
            if !ok { append(.notice, error.isEmpty ? "Ход завершился с ошибкой." : "Ошибка: \(error)") }
            let answer = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? reply : text
            if ok {
                lastAnswer = answer
                summary = answer.flatMap { DispatchSummary.make($0) }
            } else {
                summary = "не вышло: " + (DispatchSummary.make(error.isEmpty ? "ошибка хода" : error, limit: 90) ?? "ошибка хода")
            }
            lastFailed = !ok
            finishedAt = Date()
            finishTurn()
        case .error(let message):
            append(.notice, "Ошибка: \(message)")
            if busy {
                summary = "не вышло: " + (DispatchSummary.make(message, limit: 90) ?? "ошибка")
                lastFailed = true
                finishedAt = Date()
                finishTurn()
            }
        case .closed:
            requests = []
            if busy { finishTurn() }
        case .cleared:
            if !busy { requests = [] }
        case let .meta(commands, models, model, mode):
            if let commands { self.commands = commands }
            if let models { self.models = models }
            if model != nil || commands == nil { self.model = model }
            if let mode, let m = AgentMode(rawValue: mode) { self.mode = m }
        case .history(let list):
            history = list
        case let .transcript(sessionId, list):
            self.sessionId = sessionId
            restoring = false
            messages = []
            steps = []
            replyID = nil
            for m in list {
                // A dispatched task shows as the dispatcher wrote it, as when it was sent.
                let shown = m.role == .user ? DispatchPlanner.withoutFooter(m.text) : m.text
                if shown != m.text { append(.notice, "Задача от Директора Маскарада") }
                append(m.role, shown)
            }
            lastTask = list.last { $0.role == .user }.map { DispatchPlanner.withoutFooter($0.text) }
            lastAnswer = list.last { $0.role == .agent }?.text
            summary = lastAnswer.flatMap { DispatchSummary.make($0) }
            if !list.isEmpty { append(.notice, "Диалог восстановлен из истории: следующее сообщение продолжит его.") }
        case let .worktree(path, branch):
            worktree = (path, branch)
        case .consult(let info):
            if let i = messages.firstIndex(where: { $0.consult?.id == info.id }) {
                var updated = info
                updated.activity = info.status == .asking ? messages[i].consult?.activity : nil
                messages[i].consult = updated
                messages[i].text = info.answer
            } else {
                var m = ChatMessage(id: nextID, role: .consult, text: info.answer)
                m.consult = info
                messages.append(m)
                nextID += 1
                replyID = nil
            }
            if info.status == .asking { activity = "спрашивает: \(info.to)" }
        case let .consultActivity(id, text):
            if let i = messages.firstIndex(where: { $0.consult?.id == id }) {
                messages[i].consult?.activity = text
            }
        case .autoAllowed:
            autoAllowed += 1
        case .notice(let text):
            append(.notice, text)
        case .forget:
            sessionId = nil
            restoring = false
        case .consultSession:
            break
        }
    }

    /// Lines that say nothing new ("думает…" between tools) stay out of the log.
    static func isFiller(_ text: String) -> Bool {
        ["думает…", "отправлено…"].contains(text)
    }

    private mutating func step(_ text: String, at: Date = Date()) {
        guard !Self.isFiller(text), text != steps.last?.text else { return }
        steps.append(AgentStep(id: nextStepID, text: text, at: at, after: messages.last?.id))
        nextStepID += 1
        if steps.count > Self.keepSteps { steps.removeFirst(steps.count - Self.keepSteps) }
    }

    private mutating func finishTurn() {
        busy = false
        activity = nil
        replyID = nil
        requests = []
    }

    private mutating func append(_ role: ChatMessage.Role, _ text: String, attachments: [String] = []) {
        messages.append(ChatMessage(id: nextID, role: role, text: text, attachments: attachments))
        nextID += 1
        if messages.count > Self.keep {
            messages.removeFirst(messages.count - Self.keep)
            // Steps that came before the first message kept go with it.
            let first = messages[0].id
            steps.removeAll { ($0.after ?? -1) < first }
        }
    }
}

/// What the input box does with a line that starts with "/".
public enum SlashInput {
    public enum Action: Equatable, Sendable {
        /// Start over (`/clear`, `/new`).
        case clear
        /// `/model <name>`; nil: the default.
        case model(String?)
        /// `/mode auto|default|acceptEdits|plan`.
        case mode(AgentMode)
        /// Anything else goes to the agent as typed (skills, custom commands, /compact).
        case send
    }

    public static func action(for text: String) -> Action {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.hasPrefix("/") else { return .send }
        let parts = t.dropFirst().split(separator: " ", maxSplits: 1).map(String.init)
        let arg = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
        switch parts.first?.lowercased() ?? "" {
        // With an argument, /new and friends may be a project's own command.
        case "clear", "new", "reset": return arg.isEmpty ? .clear : .send
        case "model":
            let name = arg.split(separator: " ").first.map(String.init) ?? ""
            return .model(name.isEmpty || name == "default" ? nil : name)
        case "mode", "permissions":
            if let m = AgentMode(rawValue: arg) ?? AgentMode.allCases.first(where: { $0.title.lowercased() == arg.lowercased() }) {
                return .mode(m)
            }
            return .send
        default: return .send
        }
    }

    /// Commands that start with what is typed after "/", best first.
    public static func suggestions(for text: String, in commands: [SlashCommand], limit: Int = 8) -> [SlashCommand] {
        guard text.hasPrefix("/"), !text.contains(" ") else { return [] }
        let q = text.dropFirst().lowercased()
        let local = [SlashCommand(name: "clear", description: "Новый диалог"),
                     SlashCommand(name: "model", description: "Сменить модель", argumentHint: "<модель>"),
                     SlashCommand(name: "mode", description: "Режим: auto, default, acceptEdits, plan", argumentHint: "<режим>")]
        var seen = Set<String>()
        let all = (local + commands).filter { seen.insert($0.name).inserted }
        let prefix = all.filter { $0.name.lowercased().hasPrefix(q) }
        let rest = q.isEmpty ? [] : all.filter { !$0.name.lowercased().hasPrefix(q) && $0.name.lowercased().contains(q) }
        return Array((prefix + rest).prefix(limit))
    }
}

// MARK: - Finding Node and the sidecar

public enum AgentRuntime {
    /// Where to look for `node` when the app was opened from Finder or a launcher
    /// with launchd's short PATH.
    public static func nodeCandidates(home: String = NSHomeDirectory(), env: [String: String],
                                      loginPath: String?) -> [String] {
        var list: [String] = []
        if let explicit = env["CSA_NODE"], !explicit.isEmpty { list.append(explicit) }
        for dir in (loginPath ?? "").split(separator: ":") where !dir.isEmpty {
            list.append(String(dir) + "/node")
        }
        list += ["/opt/homebrew/bin/node", "/usr/local/bin/node", home + "/.volta/bin/node", "/usr/bin/node"]
        var seen = Set<String>()
        return list.filter { seen.insert($0).inserted }
    }

    /// PATH for the sidecar and everything the agent runs: the login shell's,
    /// then the usual tool folders, without repeats.
    public static func mergedPath(loginPath: String?, current: String?) -> String {
        let defaults = ["/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        var seen = Set<String>()
        let parts = (loginPath ?? "").split(separator: ":").map(String.init)
            + (current ?? "").split(separator: ":").map(String.init) + defaults
        return parts.filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: ":")
    }
}

import AppKit
import Combine
import Darwin
import Foundation
import StatusCore

/// "Директор Маскарада": takes the tasks `ClaudeStatusAvatar dispatch` puts
/// into `inbox/` and gives each to an agent of its role on its project, the
/// way "+" → role → project and the send button would, with no click. A free
/// agent of the role takes it; while all are busy a new parallel one starts
/// (as many as the role allows, Кодзилла 2 and 3 in their own worktrees),
/// else the task waits for one. Every task is kept in `tasks/<id>.json` as it
/// goes, and what the agents do goes to `agents.json`, which
/// `dispatch --status` and `--result` read.
@MainActor
final class Dispatcher: ObservableObject {
    /// Recent tasks, newest first.
    @Published private(set) var tasks: [DispatchTask] = []
    /// Agents with a turn running, and agents waiting for a click.
    @Published private(set) var working = 0
    @Published private(set) var waiting = 0
    /// The task list under the tiles is shown.
    @Published var listOpen = false
    /// A task finished a moment ago: the tile shows the check mark for as
    /// long as a project tile does.
    @Published private(set) var justFinished = false
    private var finishMark = 0

    let paths: Paths
    private let agent: AgentBridge
    private let store: StatusStore
    /// "Подключить к Claude", for the Director's menu.
    var remote: RemoteConnector? { store.remote }
    /// Opens an agent's mini chat (set by the app delegate).
    var openAgentChat: ((AgentIdentity) -> Void)?
    private let demo: Bool
    private var watcher: DispatchSourceFileSystemObject?
    private var timer: Timer?
    private var bag: Set<AnyCancellable> = []
    /// Conversation id -> the task it works on.
    private var running: [String: String] = [:]
    /// Tasks waiting for a free agent of their role, oldest first.
    private var queue: [String] = []
    private var writeQueued = false
    /// Tasks the tile and the list keep; files stay 30 days.
    static let keep = 60
    static let keepOnDisk: TimeInterval = 30 * 24 * 3600

    init(paths: Paths, agent: AgentBridge, store: StatusStore, demo: Bool) {
        self.paths = paths
        self.agent = agent
        self.store = store
        self.demo = demo
    }

    /// Reads the tasks kept from before, takes what waits in `inbox/` and
    /// starts watching it.
    func start() {
        agent.$conversations
            .map { Self.counts($0) }
            .removeDuplicates { $0 == $1 }
            .sink { [weak self] c in
                guard let self else { return }
                if self.working != c.working { self.working = c.working }
                if self.waiting != c.waiting { self.waiting = c.waiting }
            }
            .store(in: &bag)
        agent.$conversations
            .sink { [weak self] _ in self?.scheduleAgentsWrite() }
            .store(in: &bag)
        guard !demo else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: DispatchFiles.inboxDir(paths), withIntermediateDirectories: true)
        try? fm.createDirectory(at: DispatchFiles.tasksDir(paths), withIntermediateDirectories: true)
        loadKept()
        scanInbox()
        watch()
        // A fallback for a watcher that missed an event or lost its folder.
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.watcher == nil { self.watch() }
                self.scanInbox()
                self.drainQueue()
            }
        }
        writeAgents()
    }

    private static func counts(_ conversations: [String: AgentConversation]) -> (working: Int, waiting: Int) {
        let waiting = conversations.values.filter { !$0.requests.isEmpty }.count
        let working = conversations.values.filter { $0.busy && $0.requests.isEmpty }.count
        return (working, waiting)
    }

    // MARK: - Tasks kept on disk

    private func loadKept() {
        let now = Date()
        var kept: [DispatchTask] = []
        for var t in DispatchFiles.allTasks(paths) {
            if now.timeIntervalSince(t.createdAt) > Self.keepOnDisk {
                try? FileManager.default.removeItem(at: DispatchFiles.taskFile(t.id, paths))
                continue
            }
            switch t.status {
            case .running:
                // Its agent ended with the app that ran it.
                t.status = .failed
                t.error = "оверлей перезапустился, пока агент работал: ход прервался. Ответ, если был, в чате агента."
                t.finishedAt = now
                save(t)
            case .queued:
                queue.insert(t.id, at: 0)
            default:
                break
            }
            kept.append(t)
        }
        tasks = Array(kept.prefix(Self.keep))
        if !queue.isEmpty { drainQueue() }
    }

    private func save(_ t: DispatchTask) {
        do {
            try DispatchFiles.writeAtomically(t, to: DispatchFiles.taskFile(t.id, paths))
        } catch {
            log("could not save task \(t.id): \(error.localizedDescription)")
        }
        if let i = tasks.firstIndex(where: { $0.id == t.id }) {
            tasks[i] = t
        } else {
            tasks.insert(t, at: 0)
            if tasks.count > Self.keep { tasks.removeLast(tasks.count - Self.keep) }
        }
    }

    private func task(_ id: String) -> DispatchTask? {
        tasks.first { $0.id == id } ?? DispatchFiles.load(DispatchFiles.taskFile(id, paths))
    }

    private func log(_ line: String) {
        ConfigFile.appendLine(paths: paths, "dispatch.log", line)
    }

    // MARK: - Inbox

    private func watch() {
        let fd = open(DispatchFiles.inboxDir(paths).path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete],
                                                               queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if source.data.contains(.delete) || source.data.contains(.rename) {
                    // The folder itself went away: watch it again on the next tick.
                    if !FileManager.default.fileExists(atPath: DispatchFiles.inboxDir(self.paths).path) {
                        self.watcher?.cancel()
                        self.watcher = nil
                        try? FileManager.default.createDirectory(at: DispatchFiles.inboxDir(self.paths),
                                                                 withIntermediateDirectories: true)
                        return
                    }
                }
                self.scanInbox()
            }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        watcher = source
    }

    /// Every finished file in `inbox/`: its record is written first, then the
    /// inbox file goes, so a crash in between does not lose the task.
    func scanInbox() {
        let fm = FileManager.default
        for url in DispatchFiles.inbox(paths) {
            let name = url.deletingPathExtension().lastPathComponent
            guard var t = DispatchFiles.load(url) else {
                log("unreadable inbox file \(url.lastPathComponent): set aside")
                let bad = paths.supportDir.appendingPathComponent("inbox-rejected")
                try? fm.createDirectory(at: bad, withIntermediateDirectories: true)
                try? fm.moveItem(at: url, to: bad.appendingPathComponent(url.lastPathComponent))
                continue
            }
            // The CLI names the file after the id; a hand-written file may have neither.
            t.id = DispatchFiles.inboxID(t, fileName: name)
            if fm.fileExists(atPath: DispatchFiles.taskFile(t.id, paths).path) {
                // Already taken (the app stopped before removing the file).
                try? fm.removeItem(at: url)
                continue
            }
            accept(t)
            try? fm.removeItem(at: url)
        }
    }

    private func accept(_ incoming: DispatchTask) {
        var t = incoming
        t.status = .queued
        t.task = t.task.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.source == nil { t.source = "inbox" }
        func reject(_ why: String) {
            t.status = .rejected
            t.error = why
            t.finishedAt = Date()
            if t.project.isEmpty { t.project = t.folder.isEmpty ? "?" : (t.folder as NSString).lastPathComponent }
            save(t)
            log("rejected \(t.id): \(why)")
        }
        // A role by its name works too ("Кодзилла").
        if let role = DispatchCLI.resolveRole(t.role, roles: agent.roles) { t.role = role.id }
        guard t.role == AgentRole.none.id || agent.roles.contains(where: { $0.id == t.role }) else {
            return reject("роли «\(t.role)» нет в оверлее")
        }
        // The short form (role, folder, text): the project and its folder the
        // way `dispatch --project` finds them, a new folder added to config.json.
        if t.needsResolving {
            do {
                let p = try DispatchCLI.resolveProject(t.folder.isEmpty ? t.project : t.folder, config: store.config,
                                                       warpConfigs: store.launcher.warpConfigs(fresh: true),
                                                       cwd: NSHomeDirectory())
                if p.added {
                    try ConfigFile.save(p.config, paths: paths, reason: "inbox added folder: \(Copy.tilde(p.folder))")
                }
                t.project = p.name
                t.folder = p.folder
            } catch let e as DispatchError {
                return reject(e.message)
            } catch {
                return reject("config.json не записался: \(error.localizedDescription)")
            }
        }
        guard DispatchCLI.isDirectory(t.folder) else { return reject("папки \(t.folder) нет") }
        guard !t.task.isEmpty else { return reject("пустая задача") }
        if t.task.hasPrefix("/"), SlashInput.action(for: t.task) != .send {
            return reject("«\(t.task.prefix(30))» команда самого чата, а не задача")
        }
        save(t)
        log("accepted \(t.id): \(t.role) on \(t.project) (\(Copy.tilde(t.folder)))")
        // dispatch may have added the project: its tile and chat profile come with the next read.
        store.refresh(config: true)
        if !tryStart(t) {
            queue.append(t.id)
            log("queued \(t.id): every \(t.role) on \(t.project) is busy")
            scheduleAgentsWrite()
        }
    }

    // MARK: - Starting

    /// Gives the task to a free agent of its role, or a new one; false when
    /// it has to wait.
    @discardableResult
    private func tryStart(_ incoming: DispatchTask) -> Bool {
        let role = agent.role(incoming.role)
        let folder = incoming.folder
        let isFree = { (i: Int) -> Bool in
            let key = ConversationKey(folder: folder, role: role.id, instance: i)
            let c = self.agent.conversation(key)
            return !c.busy && c.requests.isEmpty && !c.restoring && self.running[key.id] == nil
        }
        let instance: Int
        switch DispatchPlanner.pick(instances: agent.instances(folder: folder, role: role.id), max: role.maxInstances,
                                    isFree: isFree) {
        case .use(let n):
            instance = n
        case .add(let n):
            guard agent.addInstance(folder: folder, role: role.id, show: false) == n else { return false }
            instance = n
        case .wait:
            return false
        }
        let key = ConversationKey(folder: folder, role: role.id, instance: instance)
        var t = incoming
        if t.newDialog == true { agent.reset(key) }
        t.status = .running
        t.instance = instance
        t.conversation = key.id
        t.startedAt = Date()
        running[key.id] = t.id
        save(t)
        log("started \(t.id) on \(role.id) \(instance)")
        agent.send(t.task, to: key, wire: DispatchPlanner.message(for: t),
                   notice: "Задача от Директора Маскарада · \(t.id)", withAttachments: false)
        scheduleAgentsWrite()
        // End-to-end tests: watch the agent work in its mini chat (CSA_TEST_SNAPSHOT saves it).
        if ProcessInfo.processInfo.environment["CSA_TEST_MINI_ON_TASK"] == "1" { openChat(for: t) }
        return true
    }

    /// Tasks waiting for an agent, in the order they came.
    private func drainQueue() {
        guard !queue.isEmpty else { return }
        var still: [String] = []
        for id in queue {
            guard let t = task(id), t.status == .queued else { continue }
            if !tryStart(t) { still.append(id) }
        }
        if still != queue {
            queue = still
            scheduleAgentsWrite()
        }
    }

    // MARK: - Following the agents

    /// Events from the sidecar, after they changed their conversations.
    func handle(_ events: [(id: String, kind: AgentEvent.Kind)]) {
        var ended = false
        for (id, kind) in events {
            guard let taskID = running[id], var t = task(taskID), t.status == .running else { continue }
            let c = agent.conversation(ConversationKey(id: id) ?? ConversationKey(folder: t.folder, role: t.role))
            switch kind {
            case .session(let sid?, _, _, _):
                if t.sessionId != sid {
                    t.sessionId = sid
                    save(t)
                }
            case let .result(ok, text, error, cost, sid):
                if let sid { t.sessionId = sid }
                t.costUSD = cost ?? t.costUSD
                let answer = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? c.lastAnswer : text
                finish(&t, ok: ok, answer: answer, summary: ok ? c.summary : nil,
                       error: ok ? nil : (error.isEmpty ? "ход завершился с ошибкой" : error), conversation: id)
                ended = true
            case .error(let message) where !c.busy:
                finish(&t, ok: false, answer: c.lastAnswer, summary: nil, error: message, conversation: id)
                ended = true
            case .closed where !c.busy:
                finish(&t, ok: false, answer: nil, summary: nil, error: "сессия агента закончилась до ответа", conversation: id)
                ended = true
            case .cleared where !c.busy:
                // "Новый диалог" (or the agent closed) in the overlay while it worked on the task.
                finish(&t, ok: false, answer: nil, summary: nil, error: "диалог агента начали заново в оверлее, задача прервана",
                       conversation: id)
                ended = true
            default:
                break
            }
        }
        if ended { drainQueue() }
        scheduleAgentsWrite()
    }

    private func finish(_ t: inout DispatchTask, ok: Bool, answer: String?, summary: String?, error: String?,
                        conversation: String) {
        t.status = ok ? .done : .failed
        t.finishedAt = Date()
        t.answer = answer
        t.summary = summary ?? answer.flatMap { DispatchSummary.make($0) }
            ?? (ok ? nil : "не вышло: " + (DispatchSummary.make(error ?? "", limit: 90) ?? "ошибка"))
        t.error = error
        running[conversation] = nil
        save(t)
        markFinished()
        log("\(ok ? "done" : "failed") \(t.id)\(error.map { ": \($0.prefix(200))" } ?? "")")
    }

    private func markFinished() {
        finishMark += 1
        let mark = finishMark
        justFinished = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Aggregator.finishedFor) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.finishMark == mark else { return }
                self.justFinished = false
            }
        }
    }

    // MARK: - agents.json

    private func scheduleAgentsWrite() {
        guard !demo, !writeQueued else { return }
        writeQueued = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.writeQueued = false
                self.writeAgents()
            }
        }
    }

    private func writeAgents() {
        let file = AgentStatusFile(pid: getpid(), updatedAt: Date(), agents: agentEntries(), queued: queue)
        do {
            try DispatchFiles.writeAtomically(file, to: DispatchFiles.agentsFile(paths))
        } catch {
            log("could not write agents.json: \(error.localizedDescription)")
        }
    }

    func projectName(folder: String) -> String {
        store.agentProfiles.first { $0.folder == folder }?.name
            ?? tasks.first { $0.folder == folder }?.project
            ?? (folder as NSString).lastPathComponent
    }

    /// Every agent that did something in this run of the app.
    func agentEntries() -> [AgentStatusEntry] {
        var out: [AgentStatusEntry] = []
        for (id, c) in agent.conversations where !c.isEmpty || c.busy {
            guard let key = ConversationKey(id: id) else { continue }
            let r = agent.role(key.role)
            let project = projectName(folder: key.folder)
            var e = AgentStatusEntry(id: DispatchNames.agentID(role: key.role, instance: key.instance, project: project),
                                     role: key.role, roleName: r.name, instance: key.instance, project: project,
                                     folder: key.folder, state: AgentStatusEntry.state(of: c))
            e.worktree = c.worktree?.path
            e.branch = c.worktree?.branch
            e.activity = c.activity
            e.waitingFor = c.requests.first.map { $0.detail.isEmpty ? $0.title : "\($0.title): \($0.detail.prefix(300))" }
            e.waitingId = c.requests.first?.id
            e.task = c.lastTask
            e.taskId = running[id] ?? tasks.first { $0.conversation == id }?.id
            e.summary = c.summary
            e.lastAnswer = c.lastAnswer
            e.finishedAt = c.finishedAt
            e.sessionId = c.sessionId
            out.append(e)
        }
        let order = Dictionary(uniqueKeysWithValues: agent.roles.map { ($0.id, $0.order) })
        return out.sorted { ($0.project, order[$0.role] ?? 99, $0.instance) < ($1.project, order[$1.role] ?? 99, $1.instance) }
    }

    // MARK: - For the views

    /// Opens the mini chat of the agent that took a task; the list stays.
    func openChat(for t: DispatchTask) {
        let instance = t.instance ?? 1
        let r = agent.role(t.role)
        let who = AgentIdentity(roleID: r.id, roleName: r.name, instance: instance, color: r.color, folder: t.folder)
        if let openAgentChat {
            openAgentChat(who)
        } else {
            agent.open(agent: who)
            listOpen = false
        }
    }

    /// What an unfinished task is doing now, from its agent's conversation.
    func activity(of t: DispatchTask) -> String? {
        guard t.status == .running, let id = t.conversation, let key = ConversationKey(id: id) else { return nil }
        let c = agent.conversation(key)
        if let r = c.requests.first { return "ждёт в оверлее: \(r.title)" }
        return c.activity
    }

    var queuedCount: Int { tasks.filter { $0.status == .queued }.count }

    /// "Кодзилла 2" for a task its second Кодзилла took.
    func roleName(_ t: DispatchTask) -> String {
        let name = agent.role(t.role).name
        return (t.instance ?? 1) > 1 ? "\(name) \(t.instance!)" : name
    }

    // MARK: - Demo

    /// `--demo --agent-demo`: tasks to look at without a live dispatcher.
    func seedDemo(folder: String, project: String) {
        let now = Date()
        func t(_ id: String, _ role: String, _ text: String, _ status: DispatchTask.Status, _ ago: TimeInterval,
               instance: Int = 1, summary: String? = nil) -> DispatchTask {
            var x = DispatchTask(id: id, role: role, project: project, folder: folder, task: text,
                                 createdAt: now.addingTimeInterval(-ago), status: status)
            x.instance = instance
            x.summary = summary
            if status == .failed { x.error = "сессия агента закончилась до ответа" }
            return x
        }
        tasks = [
            t("t-demo-4", "pridira", "Посмотри diff ветки overlay/kodzilla-2 перед мержем", .queued, 40),
            t("t-demo-3", "kodzilla", "Почини падающий тест в StatusCoreTests", .running, 300, instance: 2),
            t("t-demo-2", "sherlock", "Найди, как Warp открывает launch configuration по URL", .done, 1500,
              summary: "Через warp://launch/<имя>, файл берётся из ~/.warp/launch_configurations"),
            t("t-demo-1", "bagoed", "Прогони e2e на симуляторе после правок онбординга", .failed, 5400),
        ]
        if ProcessInfo.processInfo.arguments.contains("--director-demo") { listOpen = true }
        // --tiles-demo: a task from yesterday, whose time ("13 дек 14:05") makes the tile's line long.
        if ProcessInfo.processInfo.arguments.contains("--tiles-demo") { tasks[1].createdAt.addTimeInterval(-86_400) }
    }
}

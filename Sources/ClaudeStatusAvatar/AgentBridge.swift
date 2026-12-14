import AppKit
import Darwin
import Foundation
import StatusCore

/// Runs the Node sidecar (`sidecar/agent-sidecar.mjs`, Claude Agent SDK) and
/// keeps the overlay's conversations: one per project, role and parallel
/// instance. The sidecar starts on the first message (or when a saved
/// conversation is shown again) and ends with the app: when the app quits its
/// stdin closes, and the sidecar closes every conversation.
@MainActor
final class AgentBridge: ObservableObject {
    @Published private(set) var conversations: [String: AgentConversation] = [:]
    /// The project the panel shows (its folder).
    @Published var selectedID: String? {
        didSet { UserDefaults.standard.set(selectedID, forKey: Keys.profile) }
    }
    /// The role the panel shows.
    @Published var selectedRole: String {
        didSet { UserDefaults.standard.set(selectedRole, forKey: Keys.role) }
    }
    /// The chat panel under the tiles is shown. Only the person changes it
    /// (the chat button, the panel's hide button, "Написать агенту здесь"),
    /// and it is remembered between launches.
    @Published var isOpen: Bool {
        didSet { UserDefaults.standard.set(isOpen, forKey: Keys.open) }
    }
    /// Files waiting to go with the next message, per conversation.
    @Published private(set) var attachments: [String: [URL]] = [:]
    /// How many agents of a role run in a project ("<folder>#<role>"), and which one is shown.
    @Published private(set) var state: ChatState

    let roles: [AgentRole]
    /// Live SDK sessions of the overlay's agents: session id -> whose it is.
    /// The tiles use it to show the agent's role instead of the project's.
    private(set) var sessionAgents: [String: (key: ConversationKey, consult: Bool)] = [:] {
        didSet { onAgentsChange?() }
    }
    /// Called when `sessionAgents` changes, or what an agent's tile shows
    /// (its task, its summary): the store redraws the tiles.
    var onAgentsChange: (() -> Void)?
    /// Every event from the sidecar, after it changed its conversation (the
    /// dispatcher follows its tasks with it).
    var onEvents: (([(id: String, kind: AgentEvent.Kind)]) -> Void)?
    private var tileSignature = ""

    /// The tiles' view of `sessionAgents`: roles and numbers, no folders.
    var identities: [String: AgentIdentity] {
        var out: [String: AgentIdentity] = [:]
        for (session, v) in sessionAgents where v.key.role != "none" {
            let r = role(v.key.role)
            let c = v.consult ? nil : conversations[v.key.id]
            out[session] = AgentIdentity(roleID: r.id, roleName: r.name, instance: v.key.instance, color: r.color,
                                         folder: v.key.folder, consult: v.consult, task: c?.lastTask,
                                         summary: c?.busy == true ? nil : c?.summary, failed: c?.lastFailed ?? false)
        }
        return out
    }

    /// Redraws the tiles when what an agent's tile shows changed.
    private func notifyTilesIfChanged() {
        let sig = sessionAgents.values.filter { !$0.consult }.map(\.key.id).sorted().map { id in
            let c = conversations[id]
            return "\(id)|\(c?.lastTask ?? "")|\(c?.busy == true)|\(c?.summary ?? "")|\(c?.lastFailed == true)"
        }.joined(separator: "\n")
        guard sig != tileSignature else { return }
        tileSignature = sig
        onAgentsChange?()
    }

    /// The "+" menu: the chat of `role` on the project in `folder`, shown.
    func openChat(role: String, folder: String) {
        selectedRole = roles.contains { $0.id == role } ? role : AgentRole.none.id
        selectedID = folder
        isOpen = true
    }

    /// Shows a tile's agent in the chat panel.
    func open(agent: AgentIdentity) {
        selectedID = agent.folder
        selectedRole = agent.roleID
        if !agent.consult { show(instance: agent.instance, folder: agent.folder, role: agent.roleID) }
        isOpen = true
    }

    private enum Keys {
        static let profile = "agentProfile"
        static let role = "agentRole"
        static let open = "agentPanelOpen"
    }

    /// Kept on disk (`agent-chats.json`): the SDK session of each
    /// conversation, so it resumes after a restart, and the choices made in
    /// the panel.
    struct ChatState: Codable, Equatable {
        var sessions: [String: String] = [:]
        var models: [String: String] = [:]
        var modes: [String: String] = [:]
        var instances: [String: Int] = [:]
        var shown: [String: Int] = [:]
    }

    let paths: Paths
    private var process: Process?
    private var input: FileHandle?
    private var pendingLine = Data()
    private var loginPath: String?
    private var stateFile: URL { paths.supportDir.appendingPathComponent("agent-chats.json") }
    var logFile: URL { paths.supportDir.appendingPathComponent("agent-sidecar.log") }

    init(paths: Paths) {
        self.paths = paths
        selectedID = UserDefaults.standard.string(forKey: Keys.profile)
        isOpen = UserDefaults.standard.bool(forKey: Keys.open)
        roles = AgentRoles.load(from: Self.roleDirs(paths: paths))
        let remembered = UserDefaults.standard.string(forKey: Keys.role)
        selectedRole = roles.contains { $0.id == remembered } ? remembered! : (roles.dropFirst().first?.id ?? "none")
        state = Self.loadState(paths: paths)
        // A write to a sidecar that just died must not kill the app.
        signal(SIGPIPE, SIG_IGN)
        // The login shell's PATH, read once in the background: the app is
        // usually opened from Finder or the Dock with launchd's short PATH,
        // and the agent's Bash calls need the user's tools.
        DispatchQueue.global(qos: .utility).async {
            let path = Self.readLoginPath()
            DispatchQueue.main.async { MainActor.assumeIsolated { self.loginPath = path } }
        }
    }

    // MARK: - Keys and state

    func role(_ id: String) -> AgentRole { roles.first { $0.id == id } ?? .none }

    private func slot(_ folder: String, _ role: String) -> String { "\(folder)#\(role)" }

    /// How many agents of `role` run in `folder` (1 when only the first).
    func instances(folder: String, role: String) -> Int {
        min(max(state.instances[slot(folder, role)] ?? 1, 1), self.role(role).maxInstances)
    }

    func shownInstance(folder: String, role: String) -> Int {
        min(max(state.shown[slot(folder, role)] ?? 1, 1), instances(folder: folder, role: role))
    }

    func key(for profile: AgentProfile) -> ConversationKey {
        ConversationKey(folder: profile.folder, role: selectedRole,
                        instance: shownInstance(folder: profile.folder, role: selectedRole))
    }

    func show(instance: Int, folder: String, role: String) {
        state.shown[slot(folder, role)] = instance
        saveState()
    }

    /// One more parallel agent of the role (up to its maximum); it becomes
    /// the shown one, unless `show` is false (a dispatched task does not move
    /// the chat the person is looking at).
    @discardableResult
    func addInstance(folder: String, role: String, show: Bool = true) -> Int? {
        let n = instances(folder: folder, role: role)
        guard n < self.role(role).maxInstances else { return nil }
        state.instances[slot(folder, role)] = n + 1
        if show { state.shown[slot(folder, role)] = n + 1 }
        saveState()
        return n + 1
    }

    /// Called when a parallel agent is closed (its mini chat closes too).
    var onInstanceRemoved: ((ConversationKey) -> Void)?

    /// Closes the last parallel agent (its conversation ends; its worktree stays on disk).
    func removeLastInstance(folder: String, role: String) {
        let n = instances(folder: folder, role: role)
        guard n > 1 else { return }
        let key = ConversationKey(folder: folder, role: role, instance: n)
        reset(key)
        onInstanceRemoved?(key)
        state.instances[slot(folder, role)] = n - 1
        if shownInstance(folder: folder, role: role) >= n { state.shown[slot(folder, role)] = n - 1 }
        saveState()
    }

    func conversation(_ key: ConversationKey) -> AgentConversation {
        if let c = conversations[key.id] { return c }
        var c = AgentConversation(sessionId: state.sessions[key.id])
        c.model = state.models[key.id]
        if let m = state.modes[key.id].flatMap(AgentMode.init(rawValue:)) { c.mode = m }
        return c
    }

    /// Requests waiting anywhere, for the badge on the chat button.
    var waitingCount: Int { conversations.values.reduce(0) { $0 + $1.requests.count } }

    func busyCount(folder: String, role: String) -> Int {
        conversations.filter { $0.value.busy && $0.key.hasPrefix(slot(folder, role) + "#") }.count
    }

    // MARK: - Actions

    /// Sends a message. `wire`: what the agent gets instead of what the chat
    /// shows (a dispatched task with its closing request); `notice`: a line
    /// shown above it.
    /// `withAttachments` false leaves the files the person put on the chat for their own next message.
    func send(_ raw: String, to key: ConversationKey, wire: String? = nil, notice: String? = nil, withAttachments: Bool = true) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let files = withAttachments ? attachments[key.id] ?? [] : []
        guard !text.isEmpty || !files.isEmpty else { return }
        switch SlashInput.action(for: text) {
        case .clear:
            reset(key)
            return
        case .model(let m):
            setModel(m, for: key)
            update(key) { $0.note("Модель: \(m ?? "по умолчанию").") }
            return
        case .mode(let m):
            setMode(m, for: key)
            update(key) { $0.note("Режим: \(m.title).") }
            return
        case .send:
            break
        }
        var c = conversation(key)
        if c.isEmpty, c.sessionId != nil {
            c.note("Продолжаю прошлый диалог.")
        }
        if let notice { c.note(notice) }
        c.userSent(text, attachments: files.map(\.lastPathComponent))
        conversations[key.id] = c
        if withAttachments { attachments[key.id] = nil }
        notifyTilesIfChanged()
        if let problem = ensureRunning() {
            update(key) { $0.apply(.error(problem)) }
            onEvents?([(key.id, .error(problem))])
            return
        }
        let body = wire ?? text
        write(.send(key: key, text: body.isEmpty ? "См. вложения." : body, attachments: files.map(\.path),
                    resume: c.sessionId, mode: c.mode.rawValue, model: c.model))
    }

    func decide(_ request: AgentRequest, allow: Bool, answers: [String: String] = [:], in key: ConversationKey) {
        appendLog("decision from the overlay: \(allow ? "allow" : "deny") \(request.tool) \(request.id)\n")
        // Hide the card right away; the sidecar confirms with request_closed.
        update(key) { $0.apply(.requestClosed(id: request.id)) }
        write(.decide(profile: key.id, id: request.id, allow: allow, answers: answers))
    }

    func interrupt(_ key: ConversationKey) {
        write(.interrupt(profile: key.id))
    }

    /// Forgets the conversation: the next message starts a new SDK session.
    func reset(_ key: ConversationKey) {
        write(.reset(profile: key.id))
        var c = conversation(key)
        c.clear()
        c.sessionId = nil
        conversations[key.id] = c
        state.sessions[key.id] = nil
        saveState()
    }

    func setModel(_ model: String?, for key: ConversationKey) {
        update(key) { $0.model = model }
        state.models[key.id] = model
        saveState()
        if process?.isRunning == true { write(.setModel(key: key, model: model)) }
    }

    func setMode(_ mode: AgentMode, for key: ConversationKey) {
        update(key) { $0.mode = mode }
        state.modes[key.id] = mode == .auto ? nil : mode.rawValue
        saveState()
        if process?.isRunning == true { write(.setMode(key: key, mode: mode.rawValue)) }
    }

    /// Conversations whose command list was asked for and has not come yet.
    private var metaAsked: Set<String> = []

    /// Slash commands and models for the input's suggestions and the model menu.
    func requestMeta(_ key: ConversationKey) {
        let c = conversation(key)
        guard c.commands.isEmpty, metaAsked.insert(key.id).inserted else { return }
        if let problem = ensureRunning() {
            update(key) { $0.apply(.error(problem)) }
            return
        }
        write(.meta(key: key, mode: c.mode.rawValue, model: c.model))
    }

    func requestHistory(_ key: ConversationKey) {
        guard ensureRunning() == nil else { return }
        write(.history(key: key))
    }

    func load(_ sessionId: String, into key: ConversationKey) {
        guard ensureRunning() == nil else { return }
        update(key) { $0.restoring = true }
        write(.load(key: key, sessionId: sessionId))
    }

    /// A conversation shown again after a restart: its messages come back from
    /// Claude Code's own session file.
    func restoreIfNeeded(_ key: ConversationKey) {
        let c = conversation(key)
        guard c.isEmpty, !c.restoring, let id = c.sessionId else { return }
        load(id, into: key)
    }

    // MARK: - Attachments

    func attach(_ urls: [URL], to key: ConversationKey) {
        var list = attachments[key.id] ?? []
        for url in urls where !list.contains(url) { list.append(url) }
        attachments[key.id] = list
    }

    func detach(_ url: URL, from key: ConversationKey) {
        attachments[key.id]?.removeAll { $0 == url }
    }

    /// An image from the clipboard, saved as PNG in the support folder.
    func attachImage(_ image: NSImage, to key: ConversationKey) {
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { return }
        let dir = paths.supportDir.appendingPathComponent("attachments")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        let url = dir.appendingPathComponent("pasted-\(f.string(from: Date())).png")
        guard (try? png.write(to: url)) != nil else { return }
        attach([url], to: key)
    }

    /// Opens the panel on a project ("Написать агенту здесь" in a tile's menu).
    func open(_ profileID: String) {
        selectedID = profileID
        isOpen = true
    }

    func shutdown() {
        guard process?.isRunning == true else { return }
        write(.shutdown)
        try? input?.close()
    }

    // MARK: - Sidecar process

    /// Starts the sidecar when it is not running; returns a message for the
    /// chat when it cannot.
    private func ensureRunning() -> String? {
        if let p = process, p.isRunning { return nil }
        guard let script = Self.sidecarScript() else {
            return "не найден sidecar/agent-sidecar.mjs. Задай CSA_SIDECAR_DIR или пересобери приложение из репозитория."
        }
        let modules = script.deletingLastPathComponent().appendingPathComponent("node_modules/@anthropic-ai/claude-agent-sdk")
        guard FileManager.default.fileExists(atPath: modules.path) else {
            return "в \(script.deletingLastPathComponent().path) нет node_modules: запусти там npm install."
        }
        let env = ProcessInfo.processInfo.environment
        guard let node = AgentRuntime.nodeCandidates(env: env, loginPath: loginPath)
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return "не найден node. Поставь Node.js 18+ или укажи путь в переменной CSA_NODE."
        }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: node)
        p.arguments = [script.path]
        p.currentDirectoryURL = script.deletingLastPathComponent()
        var environment = env
        environment["PATH"] = AgentRuntime.mergedPath(loginPath: loginPath, current: env["PATH"])
        environment["CSA_SUPPORT_DIR"] = paths.supportDir.path
        // The agents run the same csa-hook: a Director message typed to an
        // agent still queues its tasks, but its Stop never holds the agent's turn.
        environment["CSA_DIRECTOR_WAIT"] = "0"
        if environment["CSA_ROLES_DIR"] == nil, let first = Self.roleDirs(paths: paths).first {
            environment["CSA_ROLES_DIR"] = first.path
        }
        p.environment = environment

        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        p.standardInput = stdin
        p.standardOutput = stdout
        p.standardError = stderr

        stdout.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.received(data) } }
        }
        let log = logHandle()
        stderr.fileHandleForReading.readabilityHandler = { h in
            let data = h.availableData
            if !data.isEmpty { try? log?.write(contentsOf: data) }
        }
        p.terminationHandler = { [weak self] proc in
            let status = proc.terminationStatus
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.sidecarExited(proc, status: status) } }
        }
        do {
            try p.run()
        } catch {
            return "не получилось запустить \(node): \(error.localizedDescription)"
        }
        process = p
        input = stdin.fileHandleForWriting
        pendingLine.removeAll()
        return nil
    }

    private func write(_ command: AgentCommand) {
        guard let input, process?.isRunning == true else { return }
        do {
            try input.write(contentsOf: Data(command.line.utf8))
        } catch {
            appendLog("write failed: \(error.localizedDescription)\n")
        }
    }

    private func received(_ data: Data) {
        guard !data.isEmpty else { return }
        pendingLine.append(data)
        var events: [AgentEvent] = []
        while let nl = pendingLine.firstIndex(of: 0x0A) {
            let lineData = pendingLine[pendingLine.startIndex..<nl]
            pendingLine.removeSubrange(pendingLine.startIndex...nl)
            let line = String(decoding: lineData, as: UTF8.self)
            if let event = AgentEvent(line: line) {
                events.append(event)
            } else if !line.trimmingCharacters(in: .whitespaces).isEmpty {
                appendLog("unparsed stdout: \(line.prefix(300))\n")
            }
        }
        guard !events.isEmpty else { return }
        // One publish for a chunk of events, not one per line.
        var next = conversations
        var changedState = false
        var agents = sessionAgents
        for event in events {
            guard let id = event.profile else { continue }
            if case .session(let sid?, _, _, _) = event.kind, let key = ConversationKey(id: id) {
                agents = agents.filter { $0.value.key != key || $0.value.consult }
                agents[sid] = (key, false)
            }
            if case let .consultSession(_, sid, roleID) = event.kind, let key = ConversationKey(id: id) {
                agents[sid] = (ConversationKey(folder: key.folder, role: roleID), true)
            }
            if case .meta(let commands, _, _, _) = event.kind, commands != nil { metaAsked.remove(id) }
            if case .error = event.kind { metaAsked.remove(id) }
            var c = next[id] ?? ConversationKey(id: id).map(conversation) ?? AgentConversation()
            c.apply(event.kind)
            next[id] = c
            if state.sessions[id] != c.sessionId {
                state.sessions[id] = c.sessionId
                changedState = true
            }
        }
        conversations = next
        if changedState { saveState() }
        if agents.keys.sorted() != sessionAgents.keys.sorted() { sessionAgents = agents }
        notifyTilesIfChanged()
        onEvents?(events.compactMap { e in e.profile.map { ($0, e.kind) } })
        // A hidden panel stays hidden: a waiting request shows as the orange
        // count on the chat button, and the tile turns orange and speaks.
    }

    private func sidecarExited(_ proc: Process, status: Int32) {
        guard proc === process else { return }
        process = nil
        input = nil
        metaAsked.removeAll()
        sessionAgents = [:]
        var gone: [(id: String, kind: AgentEvent.Kind)] = []
        for (id, c) in conversations where c.busy || !c.requests.isEmpty || c.restoring {
            guard let key = ConversationKey(id: id) else { continue }
            let error = AgentEvent.Kind.error("sidecar завершился (код \(status)). Подробности в agent-sidecar.log.")
            update(key) {
                $0.restoring = false
                $0.apply(error)
            }
            gone.append((id, error))
        }
        if !gone.isEmpty { onEvents?(gone) }
    }

    private func update(_ key: ConversationKey, _ change: (inout AgentConversation) -> Void) {
        var c = conversation(key)
        change(&c)
        conversations[key.id] = c
    }

    // MARK: - Disk

    private static func loadState(paths: Paths) -> ChatState {
        let file = paths.supportDir.appendingPathComponent("agent-chats.json")
        if let data = try? Data(contentsOf: file), let s = try? JSONDecoder().decode(ChatState.self, from: data) {
            return s
        }
        // Before roles: one conversation per folder in agent-sessions.json.
        var s = ChatState()
        let old = paths.supportDir.appendingPathComponent("agent-sessions.json")
        if let data = try? Data(contentsOf: old), let map = try? JSONDecoder().decode([String: String].self, from: data) {
            for (folder, session) in map { s.sessions[ConversationKey(folder: folder, role: "none").id] = session }
        }
        return s
    }

    private func saveState() {
        try? FileManager.default.createDirectory(at: paths.supportDir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: stateFile, options: .atomic)
        }
    }

    private func logHandle() -> FileHandle? {
        let fm = FileManager.default
        try? fm.createDirectory(at: paths.supportDir, withIntermediateDirectories: true)
        // Start over once it passes 1 MB.
        if let size = (try? fm.attributesOfItem(atPath: logFile.path))?[.size] as? Int, size > 1_000_000 {
            try? fm.removeItem(at: logFile)
        }
        if !fm.fileExists(atPath: logFile.path) { fm.createFile(atPath: logFile.path, contents: nil) }
        let h = try? FileHandle(forWritingTo: logFile)
        _ = try? h?.seekToEnd()
        try? h?.write(contentsOf: Data("--- sidecar started \(Date())\n".utf8))
        return h
    }

    private func appendLog(_ text: String) {
        let h = logHandle()
        try? h?.write(contentsOf: Data(text.utf8))
        try? h?.close()
    }

    // MARK: - Locations

    /// The repository this app was built from (the app lives in its dist/).
    static var repository: URL {
        // Sources/ClaudeStatusAvatar/AgentBridge.swift -> <repo>
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    /// `CSA_SIDECAR_DIR`, else the `sidecar` folder of the repository.
    static func sidecarScript() -> URL? {
        var dirs: [URL] = []
        if let env = ProcessInfo.processInfo.environment["CSA_SIDECAR_DIR"], !env.isEmpty {
            dirs.append(URL(fileURLWithPath: env))
        }
        dirs.append(repository.appendingPathComponent("sidecar"))
        return dirs.map { $0.appendingPathComponent("agent-sidecar.mjs") }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// `CSA_ROLES_DIR` or the repository's `roles/`, then the support folder's
    /// `roles/` (private roles; same id replaces a bundled one).
    static func roleDirs(paths: Paths) -> [URL] {
        let env = ProcessInfo.processInfo.environment["CSA_ROLES_DIR"].map { URL(fileURLWithPath: $0) }
        return [env ?? repository.appendingPathComponent("roles"), paths.supportDir.appendingPathComponent("roles")]
    }

    /// `$PATH` of a login zsh, or nil if it does not answer in 3 seconds.
    nonisolated static func readLoginPath() -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-lc", "printf %s \"$PATH\""]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let deadline = Date().addingTimeInterval(3)
        while p.isRunning && Date() < deadline { usleep(20_000) }
        if p.isRunning {
            p.terminate()
            return nil
        }
        let s = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    // MARK: - Demo

    /// `--demo`: a made-up exchange with a consultation and a critical
    /// action waiting, to look at the panel without a live agent.
    func seedDemo(profile: AgentProfile) {
        selectedRole = "kodzilla"
        let key = ConversationKey(folder: profile.folder, role: "kodzilla")
        var c = AgentConversation()
        c.userSent("Почини падающий тест в StatusCoreTests и отдай на ревью", attachments: ["failure.png"])
        c.apply(.activity("читает Tests/StatusCoreTests/RemoteControlTests.swift"))
        c.apply(.activity("ищет: warpLaunchConfig в Sources/"))
        c.apply(.activity("запускает: swift test --filter RemoteControlTests"))
        c.apply(.activity("правит Tests/StatusCoreTests/RemoteControlTests.swift"))
        c.apply(.text("Нашёл: тест ждёт старое имя Warp-конфигурации. Поправил ожидание, `swift test` зелёный."))
        c.apply(.consult(ConsultInfo(id: "c1", from: "Кодзилла", to: "Придира", toRole: "pridira",
                                     question: "Посмотри diff в Tests/: нет ли там лишнего?", status: .answered,
                                     answer: "Critical: нет. Warning: одна проверка дублирует соседнюю. Verdict: Merge after fixing.")))
        c.apply(.activity("ждёт разрешения: запускает: git push"))
        c.apply(.request(AgentRequest(id: "demo", kind: .permission, tool: "Bash",
                                      title: "Критичное действие: git push и force push",
                                      detail: "git push -u origin fix/warp-config-name", description: "git push",
                                      critical: "push")))
        conversations[key.id] = c
        selectedID = profile.folder
        isOpen = true
        // The first demo session is the second developer: its tile shows the
        // role and its task, a long one with an id in it, as Директор gives them.
        let second = ConversationKey(folder: profile.folder, role: "kodzilla", instance: 2)
        var c2 = AgentConversation()
        c2.userSent("В том же дереве, где сделана t-261214-124522-040a, поправь UI плиток, чтобы было аккуратно и красиво: отступы, обрезание статуса и папки.")
        c2.apply(.activity("спрашивает Придиру"))
        conversations[second.id] = c2
        sessionAgents["demo-0"] = (second, false)
    }
}

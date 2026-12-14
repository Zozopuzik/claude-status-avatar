import AppKit
import Darwin
import Foundation
import StatusCore

/// Reads the session files `csa-hook` writes and turns them into avatars.
/// The work (files, Claude Code's registry, the process table) runs on a
/// background queue; a burst of hook events makes one refresh, and the board
/// is redrawn only when something it shows changed (the tool name and the
/// session times at most once a second). Re-checks every 2 s for dead
/// processes, interrupted turns and the "done" mark running out.
@MainActor
final class StatusStore: ObservableObject {
    @Published private(set) var projects: [ProjectStatus] = []
    /// Tiles whose remote-control is starting and has no session yet.
    @Published private(set) var launchingIDs: Set<String> = []
    /// A chat profile per configured project, in the folder its tile starts in.
    @Published private(set) var agentProfiles: [AgentProfile] = []
    /// The newest computed tiles, published or not (the tile menu reads it).
    private(set) var latest: [ProjectStatus] = []

    let paths: Paths
    let launcher = SessionLauncher()
    /// "Подключить к Claude" (set by the app delegate, which keeps it).
    weak var remote: RemoteConnector?
    /// Opens the chat panel on a profile (set by the app delegate).
    var openAgent: ((String) -> Void)?
    /// Makes a profile the one the chat shows, without showing a hidden panel.
    var selectAgent: ((String) -> Void)?
    /// Session id -> overlay agent, from the chat (set by the app delegate).
    var agentIdentities: () -> [String: AgentIdentity] = { [:] }
    /// Opens the chat panel on a tile's agent.
    var openAgentTile: ((AgentIdentity) -> Void)?
    /// Whether "+" also starts remote-control in the new folder, as it always
    /// did; the checkbox in the folder picker remembers the last choice.
    private var launchOnAdd: Bool {
        get { UserDefaults.standard.object(forKey: "launchRemoteControlOnAdd") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "launchRemoteControlOnAdd") }
    }
    private(set) var config: AppConfig
    private var watcher: DispatchSourceFileSystemObject?
    private var timer: Timer?
    private let worker = DispatchQueue(label: "csa.status", qos: .utility)
    private let snapshotter: StatusSnapshotter
    private var refreshQueued = false
    private var refreshRunning = false
    private var forceConfigNext = false
    private var forceScanNext = false
    private var lastPublish = Date.distantPast
    private var trailingPublish: DispatchWorkItem?
    /// Projects taken out with "Убрать из оверлея", newest last, for "Вернуть".
    @Published private(set) var removed: [AppConfig.Project] = []
    private let demo: Bool
    private let demoStart = Date()
    let announcer: Announcer
    private var tracker = TransitionTracker()
    /// Speech in demo mode is off unless asked for: it changes state every 4 s.
    private let speakInDemo: Bool

    init(paths: Paths = .default, demo: Bool = false, speakInDemo: Bool = false, announcer: Announcer) {
        self.paths = paths
        self.demo = demo
        self.speakInDemo = speakInDemo
        self.announcer = announcer
        self.config = AppConfig(projects: [])
        self.snapshotter = StatusSnapshotter(paths: paths, warpDir: launcher.warpDir)
        try? FileManager.default.createDirectory(at: paths.sessionsDir, withIntermediateDirectories: true)
        // The first picture is computed right here, so the window opens with
        // its tiles instead of growing into them.
        apply(snapshotter.compute(now: Date(), forceConfig: true, forceScan: true,
                                  demo: demo ? demoRecords(now: Date(), config: AppConfig.load(from: paths.configFile) ?? config) : nil),
              now: Date(), publishAll: true)
        launcher.onChange = { [weak self] in self?.refresh(scan: true) }
        startWatching()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    /// Asks for a refresh; calls that come in while one is queued or running
    /// fold into one more run. `config`: re-read config.json even if its date
    /// did not change; `scan`: look for remote-control processes now.
    func refresh(config forceConfig: Bool = false, scan: Bool = false) {
        forceConfigNext = forceConfigNext || forceConfig
        forceScanNext = forceScanNext || scan
        guard !refreshQueued else { return }
        refreshQueued = true
        // A burst of hook events (a write and a rename per event, several
        // events per second) lands in one refresh.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            MainActor.assumeIsolated { self?.runRefresh() }
        }
    }

    private func runRefresh() {
        refreshQueued = false
        guard !refreshRunning else {
            refresh()
            return
        }
        refreshRunning = true
        let forceConfig = forceConfigNext, forceScan = forceScanNext
        forceConfigNext = false
        forceScanNext = false
        let now = Date()
        let demoRecords = demo ? demoRecords(now: now, config: config) : nil
        let snapshotter = self.snapshotter
        let agents = agentIdentities()
        worker.async {
            let snap = snapshotter.compute(now: now, forceConfig: forceConfig, forceScan: forceScan, demo: demoRecords,
                                           agents: agents)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.refreshRunning = false
                    self.apply(snap, now: now)
                }
            }
        }
    }

    private func apply(_ snap: StatusSnapshot, now: Date, publishAll: Bool = false) {
        config = snap.config
        launcher.settle(records: snap.records, now: now)
        let next = snap.projects
        latest = next
        let news = tracker.update(projects: next)
        if !news.isEmpty && (!demo || speakInDemo) {
            announcer.announce(news, config: config)
        }
        if snap.profiles != agentProfiles { agentProfiles = snap.profiles }
        let launching = Set(launcher.pending.keys.map { Aggregator.tileID(for: $0, config: config) })
        if launching != launchingIDs { launchingIDs = launching }

        guard next != projects else { return }
        let structural = next.map(\.structuralKey) != projects.map(\.structuralKey)
        if publishAll || structural || now.timeIntervalSince(lastPublish) >= 1 {
            publish(next)
        } else if trailingPublish == nil {
            // Only the tool name or the times moved: redraw within a second.
            let item = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.trailingPublish = nil
                    if self.latest != self.projects { self.publish(self.latest) }
                }
            }
            trailingPublish = item
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, 1 - now.timeIntervalSince(lastPublish)), execute: item)
        }
    }

    private func publish(_ next: [ProjectStatus]) {
        trailingPublish?.cancel()
        trailingPublish = nil
        lastPublish = Date()
        projects = next
    }

    /// The newest sessions of a tile, for its menu.
    func sessions(ofTile id: String) -> [SessionRecord] {
        latest.first { $0.id == id }?.sessions ?? []
    }

    // MARK: - Clicks

    /// A sleeping tile starts remote-control in its folder, unless one already
    /// runs there; then, and for a busy tile, the click opens the session as
    /// before.
    func tap(_ project: ProjectStatus) {
        if project.id == ProjectStatus.placeholder.id {
            chooseFolderAndStart()
            return
        }
        // An overlay agent's tile opens its chat.
        if let agent = project.agent {
            openAgentTile?(agent)
            return
        }
        guard project.isAsleep, !demo, let folder = launchFolder(for: project, fresh: true) else {
            NSWorkspace.shared.open(project.openURL)
            return
        }
        launcher.start(folder: folder) { [weak self] outcome in
            self?.handle(outcome, tileID: project.id, fallback: project.openURL)
        }
    }

    /// Where a click on this tile starts remote-control.
    func launchFolder(for project: ProjectStatus, fresh: Bool = false) -> String? {
        if let i = project.configIndex {
            return RemoteControl.launchFolder(forProjectAt: i, in: config, warpConfigs: launcher.warpConfigs(fresh: fresh))
        }
        return project.folder
    }

    private func handle(_ outcome: SessionLauncher.Outcome, tileID: String, fallback: URL) {
        switch outcome {
        case .started:
            break
        case .alreadyRunning:
            // Open the tile's session as it is now, not as it was at the click.
            NSWorkspace.shared.open(projects.first { $0.id == tileID }?.openURL ?? fallback)
        case .failed(let message):
            Self.alert("Не получилось запустить remote-control", message)
        }
    }

    // MARK: - Autostart

    /// Marks a project to start its remote-control with the app (and on a
    /// click on the Dock icon), or unmarks it. Edits config.json on disk.
    func setAutostart(_ on: Bool, for project: ProjectStatus) {
        guard let i = project.configIndex, var cfg = AppConfig.load(from: paths.configFile) else { return }
        cfg.setAutostart(on, forProjectAt: i)
        save(cfg, reason: "\(on ? "autostart on" : "autostart off"): \(project.name)")
    }

    /// Every change the app makes to config.json goes through here: the file
    /// as it was is copied to `config-backups/` first (the last 30 are kept),
    /// and a line saying what changed and why goes to `config-changes.log`.
    @discardableResult
    func save(_ cfg: AppConfig, reason: String) -> Bool {
        do {
            try ConfigFile.save(cfg, paths: paths, reason: reason)
        } catch {
            Self.alert("Не получилось сохранить config.json", error.localizedDescription)
            return false
        }
        refresh(config: true)
        return true
    }

    /// "Убрать из оверлея": after a confirmation, drops the project from
    /// config.json, and with it its tile, chat profile and autostart. Nothing
    /// is stopped or deleted on disk; "+" brings the folder back.
    func removeProject(_ project: ProjectStatus) {
        guard let i = project.configIndex else { return }
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Убрать \(project.name) из оверлея?"
        alert.informativeText = "Плитка, профиль в чате и автозапуск remote-control пропадут. Запущенные сессии продолжат работать, папка и Warp-конфигурации останутся. Вернуть проект можно кнопкой «+»."
        alert.addButton(withTitle: "Убрать")
        alert.addButton(withTitle: "Отмена")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard var cfg = AppConfig.load(from: paths.configFile), cfg.projects.indices.contains(i) else {
            Self.alert("Проект не убран", "config.json изменился или не читается. Открой его через меню и поправь вручную.")
            return
        }
        let gone = cfg.projects[i]
        guard cfg.removeProject(at: i, named: project.name) else {
            Self.alert("Проект не убран", "config.json изменился или не читается. Открой его через меню и поправь вручную.")
            return
        }
        if save(cfg, reason: "removed from the overlay: \(project.name)") {
            removed.append(gone)
        }
    }

    /// "Вернуть …": puts the last removed project back at the end, as it was.
    func restoreRemoved() {
        guard let project = removed.last else { return }
        guard var cfg = AppConfig.load(from: paths.configFile) ?? (FileManager.default.fileExists(atPath: paths.configFile.path)
            ? nil : AppConfig(projects: [])) else {
            Self.alert("Проект не возвращён", "config.json не читается.")
            return
        }
        if !cfg.projects.contains(where: { $0.name == project.name && $0.paths == project.paths }) {
            cfg.projects.append(project)
            guard save(cfg, reason: "restored: \(project.name)") else { return }
        }
        removed.removeLast()
    }

    func autostarts(_ project: ProjectStatus) -> Bool {
        guard let i = project.configIndex, config.projects.indices.contains(i) else { return false }
        return config.projects[i].autostart == true
    }

    // MARK: - Agent profiles

    func agentProfile(for project: ProjectStatus) -> AgentProfile? {
        guard let i = project.configIndex else { return nil }
        return agentProfiles.first { $0.configIndex == i }
    }

    // MARK: - New session

    /// "Другая папка…" in the "+" menu (and "Новая сессия в папке…"): pick a
    /// folder and remember it as a project in config.json, which gives it a
    /// tile and a chat profile; with the checkbox on, also start
    /// remote-control there. `open` gets the new project's chat profile id.
    func chooseFolderAndStart(open: ((String) -> Void)? = nil) {
        guard !demo else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "Добавить"
        panel.message = "Папка проекта: агент в чате будет работать в ней с её CLAUDE.md, скиллами, хуками и настройками"
        let checkbox = NSButton(checkboxWithTitle: "Запустить там и remote-control (окно Warp)", target: nil, action: nil)
        checkbox.state = launchOnAdd ? .on : .off
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 32))
        checkbox.frame = NSRect(x: 16, y: 6, width: 340, height: 20)
        accessory.addSubview(checkbox)
        panel.accessoryView = accessory
        panel.isAccessoryViewDisclosed = true
        // Where the last project was picked, so the next one is a click away.
        if let last = UserDefaults.standard.string(forKey: "lastProjectParent"),
           FileManager.default.fileExists(atPath: last) {
            panel.directoryURL = URL(fileURLWithPath: last)
        }
        NSApp.activate()
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                self.launchOnAdd = checkbox.state == .on
                UserDefaults.standard.set(url.deletingLastPathComponent().path, forKey: "lastProjectParent")
                self.startNewSession(in: url, launch: checkbox.state == .on, open: open)
            }
        }
    }

    func startNewSession(in url: URL, launch: Bool = true, open: ((String) -> Void)? = nil) {
        // The real path: that is what the session's cwd and the process scan report.
        let folder = Aggregator.normalize(Aggregator.realPath(url.path))
        let file = paths.configFile
        // Edit what is on disk now, not the copy read up to 2 s ago.
        let exists = FileManager.default.fileExists(atPath: file.path)
        guard var cfg = exists ? AppConfig.load(from: file) : AppConfig(projects: []) else {
            Self.alert("config.json не читается", "Папка не добавлена: сначала исправь \(file.path).")
            return
        }
        // A folder some tile already starts in gets no second tile.
        if RemoteControl.projectIndex(launchingIn: folder, config: cfg, warpConfigs: launcher.warpConfigs(fresh: true)) == nil {
            cfg.addProject(forFolder: folder)
            guard save(cfg, reason: "added folder: \(Copy.tilde(folder))") else { return }
        }
        // The new project's chat profile becomes the one the panel shows; a
        // hidden panel stays hidden.
        if let profile = AgentProfiles.build(config: cfg, warpConfigs: launcher.warpConfigs(fresh: true))
            .first(where: { $0.configIndex == RemoteControl.projectIndex(launchingIn: folder, config: cfg,
                                                                          warpConfigs: launcher.warpConfigs()) }) {
            if let open { open(profile.id) } else { selectAgent?(profile.id) }
        }
        guard launch else { return }
        let tileID = Aggregator.tileID(for: folder, config: cfg)
        let fallback = URL(string: cfg.openURL) ?? URL(string: "https://claude.ai/code")!
        launcher.start(folder: folder) { [weak self] outcome in
            self?.handle(outcome, tileID: tileID, fallback: fallback)
        }
    }

    static func alert(_ title: String, _ text: String) {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.alertStyle = .warning
        alert.runModal()
    }

    // MARK: - Watching

    private func startWatching() {
        let fd = open(paths.sessionsDir.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.refresh() }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        watcher = source
    }

    // MARK: - Demo

    /// `--demo`: cycles every project through working, waiting and idle, so the
    /// window can be looked at without a live session.
    private func demoRecords(now: Date, config: AppConfig) -> [SessionRecord] {
        if ProcessInfo.processInfo.arguments.contains("--tiles-demo") { return tilesDemo(config: config) }
        let step = Int(now.timeIntervalSince(demoStart) / 4)
        let states: [(SessionState, WaitReason?, String?)] = [
            (.working, nil, "Bash"), (.waiting, .question, nil), (.idle, nil, nil), (.working, nil, "Edit"),
        ]
        let home = NSHomeDirectory()
        var cwds = config.projects.compactMap { $0.paths.first.map { $0.replacingOccurrences(of: "~", with: home) } }
        if cwds.isEmpty { cwds = [home + "/demo-a", home + "/demo-b"] }
        return cwds.enumerated().map { i, cwd in
            let s = states[(step + i) % states.count]
            return SessionRecord(sessionId: "demo-\(i)", cwd: cwd, state: s.0, waitReason: s.1, tool: s.2,
                                 lastEvent: s.0 == .idle ? "Stop" : "PreToolUse",
                                 updatedAt: demoStart.addingTimeInterval(Double(step) * 4),
                                 startedAt: demoStart, remote: true)
        }
    }

    /// `--tiles-demo`: one still frame with every kind of tile, for checking
    /// the layout. The first project: an agent at work on a long tool name
    /// (demo-0, Кодзилла 2 with --agent-demo) and two sessions, one waiting.
    /// The second works on a tool too long for the line, the third sleeps,
    /// the rest have no session, so they are switched off.
    private func tilesDemo(config: AppConfig) -> [SessionRecord] {
        let cwds = config.projects.compactMap { $0.paths.first.map { ($0 as NSString).expandingTildeInPath } }
        guard let first = cwds.first else { return [] }
        func r(_ id: String, _ cwd: String, _ state: SessionState, _ reason: WaitReason? = nil, _ tool: String? = nil) -> SessionRecord {
            SessionRecord(sessionId: id, cwd: cwd, state: state, waitReason: reason, tool: tool,
                          lastEvent: state == .idle ? "Stop" : "PreToolUse",
                          updatedAt: demoStart, startedAt: demoStart, remote: true)
        }
        var out = [r("demo-0", first, .working, nil, "mcp__overlay__ask_role"),
                   r("demo-1", first, .waiting, .permission),
                   r("demo-1b", first, .idle)]
        if cwds.count > 1 { out.append(r("demo-2", cwds[1], .working, nil, "mcp__argent__gesture-tap")) }
        if cwds.count > 2 { out.append(r("demo-3", cwds[2], .idle)) }
        return out
    }
}

import AppKit
import StatusCore
import SwiftUI

/// `ClaudeStatusAvatar` shows the floating window. It is a regular app with a
/// Dock icon: launching it, or clicking the icon while it runs, also starts the
/// remote-control sessions of projects marked `autostart` (SessionAutostart).
/// Flags, for development:
///   --demo               cycle fake states every 4 s (silent)
///   --demo-speech        same, and speak the transitions
///   --snapshot <dir>     with --demo: save the window as PNGs, then quit
///   --speech-check       render a phrase with the voice silently, print, quit
///   --agent-demo         with --demo: open the chat panel on a made-up exchange
///   --make-icon <dir>    write AppIcon.iconset into <dir> and quit (build-app.sh)
///   --render-sprites <dir>  write the roles' pixel faces as PNGs and quit
///   --status [--config <file>]  print the tiles as computed from the live sessions, quit
///   dispatch …           tasks for the overlay's agents from outside (DispatchRunner, `dispatch --help`)
///   remote …             "Подключить к Claude" from outside (RemoteRunner, `remote --help`)
///   --login              opened by the LaunchAgent at login: connect the remote-control folders
///   --director-demo      with --demo --agent-demo: open the Director's task list
///   --mini-demo          with --demo --agent-demo: open the made-up agent's mini chat
///   --tiles-demo         with --demo: one still frame with every kind of tile (layout checks)
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let args = CommandLine.arguments
    private var demo: Bool { args.contains("--demo") || args.contains("--demo-speech") }
    private var store: StatusStore?
    private var panel: AvatarPanel?
    private var agent: AgentBridge?
    private var autostart: SessionAutostart?
    private var dispatcher: Dispatcher?
    private var remote: RemoteConnector?
    private var minis: MiniChats?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if args.contains("--speech-check") {
            let text = Announcement.finished(project: "Мой проект").phrase
            Announcer.renderCheck(text, language: "ru-RU") { frames in
                print("voice:", Announcer.voice(identifier: nil, language: "ru-RU")?.identifier ?? "none",
                      "frames:", frames)
                exit(frames > 0 ? 0 : 1)
            }
            return
        }

        let store = StatusStore(demo: demo, speakInDemo: args.contains("--demo-speech"), announcer: Announcer(logURL: demo ? nil : Paths.default.supportDir.appendingPathComponent("speech.log")))
        let remote = RemoteConnector(paths: store.paths, inert: demo,
                                     config: { [weak store] in store?.config ?? AppConfig(projects: []) },
                                     saveConfig: { [weak store] cfg, reason in store?.save(cfg, reason: reason) ?? false })
        store.remote = remote
        self.remote = remote
        let agent = AgentBridge(paths: demo ? Paths(supportDir: FileManager.default.temporaryDirectory
                .appendingPathComponent("csa-demo"), claudeDir: Paths.default.claudeDir) : .default)
        store.openAgent = { [weak agent] id in agent?.open(id) }
        store.agentIdentities = { [weak agent] in agent?.identities ?? [:] }
        // A click on an agent's tile opens its mini chat window.
        let minis = MiniChats(agent: agent, store: store)
        self.minis = minis
        store.openAgentTile = { [weak minis] a in minis?.open(a) }
        agent.onInstanceRemoved = { [weak minis] key in minis?.close(key) }
        agent.onAgentsChange = { [weak store] in store?.refresh() }
        store.selectAgent = { [weak agent] id in agent?.selectedID = id }
        let dispatcher = Dispatcher(paths: agent.paths, agent: agent, store: store, demo: demo)
        agent.onEvents = { [weak dispatcher] events in dispatcher?.handle(events) }
        dispatcher.openAgentChat = { [weak minis] a in minis?.open(a) }
        if demo, args.contains("--agent-demo"), let first = store.agentProfiles.first {
            agent.seedDemo(profile: first)
            dispatcher.seedDemo(folder: first.folder, project: first.name)
        }
        dispatcher.start()
        self.dispatcher = dispatcher
        let panel = AvatarPanel(rootView: StatusBoard(store: store, agent: agent, dispatcher: dispatcher))
        PanelMover.shared.window = panel
        panel.layoutIfNeeded()
        PanelMover.shared.restoreOrPlace()
        panel.orderFrontRegardless()
        if demo, args.contains("--mini-demo"), let first = store.agentProfiles.first {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                MainActor.assumeIsolated { minis.open(ConversationKey(folder: first.folder, role: "kodzilla")) }
            }
        }

        NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: panel,
                                               queue: .main) { _ in
            MainActor.assumeIsolated { PanelMover.shared.windowDidResize() }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { PanelMover.shared.restoreOrPlace() }
        }

        self.store = store
        self.panel = panel
        self.agent = agent
        NSApp.mainMenu = mainMenu()

        if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
            Snapshot.capture(store: store, agent: agent, dispatcher: dispatcher, panel: panel, into: URL(fileURLWithPath: args[i + 1]),
                             shots: args.contains("--agent-demo") ? 1 : 4, every: 4)
        } else if !demo {
            let autostart = SessionAutostart(store: store)
            self.autostart = autostart
            autostart.run("launch")
            remote.start(atLogin: args.contains(LoginAgent.loginFlag))
        }
        Snapshot.watch(panel: panel, env: ProcessInfo.processInfo.environment)
        // End-to-end tests: CSA_TEST_SEND sends one message to the agent the
        // panel shows, the way the send button would, without touching the keyboard.
        if let text = ProcessInfo.processInfo.environment["CSA_TEST_SEND"], !text.isEmpty {
            let delay = Double(ProcessInfo.processInfo.environment["CSA_TEST_SEND_DELAY"] ?? "") ?? 2
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                MainActor.assumeIsolated {
                    guard let profile = AgentProfiles.pick(agent.selectedID, in: store.agentProfiles) else { return }
                    agent.send(text, to: agent.key(for: profile))
                }
            }
        }
    }

    /// A click on the Dock icon while the app runs: the overlay comes forward
    /// and whatever autostart session is missing starts, like a launcher
    /// command did when run again.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        panel?.orderFrontRegardless()
        autostart?.run("dock")
        return false
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(item(remoteTitle, #selector(toggleRemote)))
        let login = item("Запускать при входе в систему", #selector(toggleLogin))
        login.state = remote?.loginEnabled == true ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        menu.addItem(item("Запустить сессии remote-control", #selector(startSessions)))
        menu.addItem(item(agent?.isOpen == true ? "Спрятать панель агента" : "Показать панель агента", #selector(togglePanel)))
        if !WarpWindows.trusted {
            menu.addItem(item("Разрешить закрывать пустые окна Warp…", #selector(askAccessibility)))
        }
        return menu
    }

    @objc private func startSessions() { autostart?.run("menu") }

    private var remoteTitle: String {
        guard let remote else { return "Подключить к Claude" }
        if remote.needsFolders { return "Подключить к Claude…" }
        return (remote.connected ? "Отключить от Claude" : "Подключить к Claude") + " (\(remote.summary))"
    }

    @objc private func toggleRemote() { remote?.toggle() }

    @objc private func toggleLogin() {
        guard let remote else { return }
        remote.setLoginEnabled(!remote.loginEnabled)
    }

    /// The menu bar's items follow the state each time the menu opens.
    @objc func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(toggleRemote) {
            menuItem.title = remoteTitle
            return remote != nil
        }
        if menuItem.action == #selector(toggleLogin) {
            menuItem.state = remote?.loginEnabled == true ? .on : .off
        }
        return true
    }

    @objc private func togglePanel() {
        guard let agent else { return }
        withAnimation(.spring(duration: 0.4, bounce: 0.2)) { agent.isOpen.toggle() }
    }

    @objc private func askAccessibility() {
        WarpWindows.askForTrust()
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    @objc private func openConfig() {
        if let store { NSWorkspace.shared.open(store.paths.configFile) }
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = self
        return i
    }

    /// The menu bar while the app is active (after a Dock click).
    private func mainMenu() -> NSMenu {
        let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Claude Status Avatar"
        let appMenu = NSMenu(title: name)
        appMenu.addItem(withTitle: "О программе \(name)", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(item("Подключить к Claude", #selector(toggleRemote)))
        appMenu.addItem(item("Запускать при входе в систему", #selector(toggleLogin)))
        appMenu.addItem(.separator())
        appMenu.addItem(item("Запустить сессии remote-control", #selector(startSessions), key: "r"))
        appMenu.addItem(item("Показать или спрятать панель агента", #selector(togglePanel), key: "j"))
        appMenu.addItem(item("Настройки (config.json)", #selector(openConfig), key: ","))
        appMenu.addItem(item("Доступ к Accessibility…", #selector(askAccessibility)))
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Скрыть \(name)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Выйти из \(name)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let top = NSMenuItem()
        top.submenu = appMenu
        let bar = NSMenu()
        bar.addItem(top)
        // Edit, so copy and paste work in the chat's text field.
        let edit = NSMenu(title: "Правка")
        edit.addItem(withTitle: "Отменить", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Повторить", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Вырезать", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Копировать", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Вставить", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Выбрать все", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let editItem = NSMenuItem()
        editItem.submenu = edit
        bar.addItem(editItem)
        return bar
    }

    func applicationWillTerminate(_ notification: Notification) {
        agent?.shutdown()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

if CommandLine.arguments.count > 1, CommandLine.arguments[1] == "dispatch" {
    let code = MainActor.assumeIsolated { DispatchRunner.run(Array(CommandLine.arguments.dropFirst(2))) }
    exit(code)
}

if CommandLine.arguments.count > 1, CommandLine.arguments[1] == "remote" {
    let code = MainActor.assumeIsolated { RemoteRunner.run(Array(CommandLine.arguments.dropFirst(2))) }
    exit(code)
}

if CommandLine.arguments.contains("--status") {
    MainActor.assumeIsolated { StatusSnapshotter.printStatus(arguments: CommandLine.arguments) }
    exit(0)
}

if let i = CommandLine.arguments.firstIndex(of: "--render-sprites"), i + 1 < CommandLine.arguments.count {
    do {
        try RoleSprites.renderAll(into: URL(fileURLWithPath: CommandLine.arguments[i + 1]))
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("render-sprites: \(error)\n".utf8))
        exit(1)
    }
}

if let i = CommandLine.arguments.firstIndex(of: "--make-icon"), i + 1 < CommandLine.arguments.count {
    do {
        try AppIcon.writeIconset(to: URL(fileURLWithPath: CommandLine.arguments[i + 1]))
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("make-icon: \(error)\n".utf8))
        exit(1)
    }
}

// One overlay per support folder (InstanceLock), checked before any window or
// Dock icon exists. The lock is held until the process ends.
let instanceLock: InstanceLock? = {
    let args = CommandLine.arguments
    guard !args.contains("--demo"), !args.contains("--demo-speech"), !args.contains("--speech-check") else { return nil }
    switch InstanceLock.acquire(InstanceLock.file(.default), wait: 3) {
    case .acquired(let lock):
        return lock
    case .held(let pid):
        // Already running on this data: its window is on screen, leave it be.
        FileHandle.standardError.write(Data("ClaudeStatusAvatar is already running\(pid.map { " (pid \($0))" } ?? ""), quitting\n".utf8))
        exit(0)
    case .failed(let why):
        FileHandle.standardError.write(Data("overlay.lock: \(why); running without the single-instance guard\n".utf8))
        return nil
    }
}()

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
// A Dock icon, like any app; the overlay panel itself still never activates it.
app.setActivationPolicy(.regular)
app.run()

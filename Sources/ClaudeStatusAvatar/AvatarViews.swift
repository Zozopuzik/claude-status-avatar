import AppKit
import StatusCore
import SwiftUI

// MARK: - Board

/// The row of avatar tiles. On macOS 26 every tile is a Liquid Glass shape in
/// one `GlassEffectContainer`, so neighbouring tiles blend and morph as they
/// appear and go; on older systems the row sits on a material instead.
struct StatusBoard: View {
    @ObservedObject var store: StatusStore
    /// Not observed here: the chat panel and the chat button observe it
    /// themselves, so the tiles are not redrawn on every chat event.
    let agent: AgentBridge
    let dispatcher: Dispatcher
    @Namespace private var glassSpace

    var body: some View {
        Group {
            if #available(macOS 26.0, *) {
                GlassEffectContainer(spacing: 14) { content }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    row
                        .background(DragZoneReader())
                        .padding(6)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 30, style: .continuous))
                    DirectorPanelHost(dispatcher: dispatcher, agent: agent, glassSpace: glassSpace)
                    AgentPanelHost(store: store, agent: agent, glassSpace: glassSpace)
                }
            }
        }
        // Room for the glass edge highlight and shadow inside the window.
        .padding(14)
        .animation(.spring(duration: 0.45, bounce: 0.25), value: store.projects.map(\.id))
    }

    /// The tiles, and under them the chat panel when it is open. Only the
    /// tiles drag the window, so text in the panel can be selected.
    private var content: some View {
        VStack(alignment: .leading, spacing: 12) {
            row.background(DragZoneReader())
            DirectorPanelHost(dispatcher: dispatcher, agent: agent, glassSpace: glassSpace)
            AgentPanelHost(store: store, agent: agent, glassSpace: glassSpace)
        }
    }

    private var row: some View {
        HStack(spacing: 10) {
            DirectorTile(dispatcher: dispatcher, glassSpace: glassSpace)
            if store.projects.isEmpty {
                AvatarTile(project: .placeholder, launching: false, launchFolder: nil, glassSpace: glassSpace, store: store)
            } else {
                ForEach(store.projects) { project in
                    AvatarTile(project: project, launching: store.launchingIDs.contains(project.id),
                               launchFolder: project.launchFolder, glassSpace: glassSpace, store: store)
                        .transition(.scale(scale: 0.6).combined(with: .opacity))
                }
            }
            if let remote = store.remote {
                // Two by two, so a fourth button does not make the row taller.
                Grid(horizontalSpacing: 8, verticalSpacing: 8) {
                    GridRow {
                        NewAgentButton(store: store, agent: agent, glassSpace: glassSpace)
                        ChatButton(agent: agent, glassSpace: glassSpace)
                    }
                    GridRow {
                        RemoteButton(remote: remote, glassSpace: glassSpace)
                        MuteButton(announcer: store.announcer, glassSpace: glassSpace)
                    }
                }
            } else {
                VStack(spacing: 8) {
                    NewAgentButton(store: store, agent: agent, glassSpace: glassSpace)
                    ChatButton(agent: agent, glassSpace: glassSpace)
                    MuteButton(announcer: store.announcer, glassSpace: glassSpace)
                }
            }
        }
        // Tiles as tall as the tallest one (an agent's tile has a line more).
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// "+": a new chat in two steps. First the agent (a role, or plain
/// Claude), then the project: one from config.json, or "Другая папка…",
/// which opens the folder picker and adds the folder as a project. The
/// chat of that role on that project opens.
struct NewAgentMenu<Label: View>: View {
    let store: StatusStore
    let agent: AgentBridge
    @ViewBuilder let label: () -> Label

    var body: some View {
        let projects = store.agentProfiles
        Menu {
            Text("Кого позвать?")
            ForEach(AgentRoles.menuOrder(agent.roles)) { role in
                Menu {
                    Text("Над каким проектом?")
                    ForEach(projects) { p in
                        Button(p.name) { agent.openChat(role: role.id, folder: p.folder) }
                    }
                    if !projects.isEmpty { Divider() }
                    Button("Другая папка…") {
                        store.chooseFolderAndStart { [weak agent] profileID in
                            agent?.openChat(role: role.id, folder: profileID)
                        }
                    }
                } label: {
                    SwiftUI.Label(role.title.isEmpty ? role.name : "\(role.name) · \(role.title)", systemImage: role.symbol)
                }
            }
        } label: {
            label()
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }
}

struct NewAgentButton: View {
    let store: StatusStore
    let agent: AgentBridge
    let glassSpace: Namespace.ID

    var body: some View {
        NewAgentMenu(store: store, agent: agent) {
            Image(systemName: "plus")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 36, height: 36)
                .contentShape(Circle())
        }
        .frame(width: 36, height: 36)
        .modifier(GlassCircle(id: "new-session", space: glassSpace))
        .help("Новый чат: выбрать агента, потом проект")
        .accessibilityLabel("Новый агент")
    }
}

/// Turns the voice on and off. Kept small next to the tiles.
struct MuteButton: View {
    @ObservedObject var announcer: Announcer
    let glassSpace: Namespace.ID

    var body: some View {
        Button {
            announcer.muted.toggle()
        } label: {
            Image(systemName: announcer.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(announcer.muted ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 36, height: 36)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .modifier(GlassCircle(id: "mute", space: glassSpace))
        .help(announcer.muted ? "Озвучка выключена. Нажми, чтобы включить" : "Озвучка включена. Нажми, чтобы выключить")
        .accessibilityLabel(announcer.muted ? "Включить озвучку" : "Выключить озвучку")
    }
}

struct GlassCircle: ViewModifier {
    let id: String
    let space: Namespace.ID

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
                .glassEffect(.regular.interactive(), in: .circle)
                .glassEffectID(id, in: space)
        } else {
            content.background(.regularMaterial, in: Circle())
        }
    }
}

/// Reports the tile row's frame to the window, which turns a drag that
/// starts there into a window move (`AvatarPanel.sendEvent`).
struct DragZoneReader: NSViewRepresentable {
    func makeNSView(context: Context) -> ZoneView { ZoneView() }
    func updateNSView(_ view: ZoneView, context: Context) { view.report() }

    final class ZoneView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func layout() {
            super.layout()
            report()
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            report()
        }
        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            report()
        }
        func report() {
            guard window != nil else { return }
            MainActor.assumeIsolated { PanelMover.shared.dragZone = convert(bounds, to: nil) }
        }
    }
}

// MARK: - Tile

struct AvatarTile: View {
    let project: ProjectStatus
    /// remote-control was started from this tile and has no session yet.
    let launching: Bool
    /// Where a click on the sleeping tile starts remote-control.
    let launchFolder: String?
    let glassSpace: Namespace.ID
    let store: StatusStore

    var body: some View {
        VStack(spacing: 7) {
            FaceWithBadges(project: shown, sprite: project.avatarPath == nil ? project.agent?.roleID : nil)
            VStack(spacing: 2) {
                // Who: the role ("Кодзилла 2"), or "Claude" without one. Never a folder.
                Text(project.title)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .lineLimit(1)
                // What it is doing now.
                Text(launching ? "запускается…" : Copy.statusLine(for: project))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(project.state == .waiting ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
                    .contentTransition(.opacity)
                // An agent's task while it works, its short result after.
                if let note = project.agent.flatMap({ Copy.agentNote($0, display: project.display) }) {
                    Text(note)
                        .font(.system(size: 9.5, weight: .regular))
                        .foregroundStyle(project.agent?.failed == true && project.state == .idle
                                         ? AnyShapeStyle(Color.red.opacity(0.8)) : AnyShapeStyle(.secondary))
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                // On which project: its name from config.json.
                Text(project.projectName)
                    .font(.system(size: 9.5, weight: .medium, design: .rounded))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .frame(width: 100)
        .padding(.top, 12)
        .padding(.bottom, 10)
        .frame(maxHeight: .infinity, alignment: .top)
        .opacity(shown.display == .offline ? 0.62 : 1)
        .contentShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .modifier(GlassTile(tint: tint, id: project.id, space: glassSpace))
        .onTapGesture { store.tap(project) }
        .contextMenu { TileMenu(project: project, store: store) }
        .help(Copy.tooltip(for: project, launchFolder: launchFolder, launching: launching))
        .animation(.easeInOut(duration: 0.35), value: shown.state)
    }

    /// While remote-control starts, the face spins its ring as if working: the
    /// click did something, and the session is on its way.
    private var shown: ProjectStatus {
        guard launching, project.isAsleep else { return project }
        var p = project
        p.state = .working
        p.tool = nil
        p.remoteControl = true
        return p
    }

    private var tint: Color? {
        switch shown.state {
        case .waiting: return .orange.opacity(0.55)
        case .working: return Color(hex: project.color)?.opacity(0.32) ?? .accentColor.opacity(0.28)
        case .idle: return project.justFinished ? .green.opacity(0.25) : nil
        }
    }
}

/// Liquid Glass where the system has it, a material where it does not.
struct GlassTile: ViewModifier {
    let tint: Color?
    let id: String
    let space: Namespace.ID

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
                .glassEffect(glass, in: .rect(cornerRadius: 26))
                .glassEffectID(id, in: space)
        } else {
            content
                .background(tint ?? .clear, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        }
    }

    @available(macOS 26.0, *)
    private var glass: Glass {
        var g = Glass.regular.interactive()
        if let tint { g = g.tint(tint) }
        return g
    }
}

// MARK: - Face

/// The layered avatar (AvatarLayerView.swift) with the state badges on top.
/// Badges are static, so SwiftUI draws them without per-frame work.
struct FaceWithBadges: View {
    let project: ProjectStatus
    /// A role's own face ("kodzilla", "director"); nil: the project's picture or the robot.
    var sprite: String? = nil
    /// The number in the corner; nil: the project's sessions, shown from two.
    var count: Int? = nil

    var body: some View {
        let n = count ?? project.sessions.count
        ZStack {
            AvatarFace(project: project, sprite: sprite)
                .frame(width: 60, height: 60)
            if let symbol = badgeSymbol {
                Badge(symbol: symbol, color: project.state == .waiting ? .orange : .green)
                    .offset(x: 22, y: -22)
                    .transition(.scale.combined(with: .opacity))
            }
            if n > (count == nil ? 1 : 0) {
                CountBadge(count: n)
                    .offset(x: 22, y: 22)
            }
        }
        .frame(width: 60, height: 60)
    }

    private var badgeSymbol: String? {
        switch project.state {
        case .waiting:
            switch project.waitReason {
            case .permission: return "hand.raised.fill"
            case .question: return "questionmark"
            case .plan: return "list.bullet"
            default: return "exclamationmark"
            }
        case .idle where project.justFinished: return "checkmark"
        default: return nil
        }
    }
}

struct Badge: View {
    let symbol: String
    let color: Color

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 10, weight: .heavy))
            .foregroundStyle(.white)
            .frame(width: 20, height: 20)
            .background(color.gradient, in: Circle())
            .overlay(Circle().stroke(.white.opacity(0.85), lineWidth: 1.5))
            .shadow(color: color.opacity(0.5), radius: 4)
    }
}

struct CountBadge: View {
    let count: Int

    var body: some View {
        Text("\(count)")
            .font(.system(size: 10, weight: .bold, design: .rounded))
            .foregroundStyle(.primary)
            .frame(minWidth: 18, minHeight: 18)
            .background(.thinMaterial, in: Capsule())
            .overlay(Capsule().stroke(.primary.opacity(0.15), lineWidth: 0.5))
    }
}

// MARK: - Menu

struct TileMenu: View {
    let project: ProjectStatus
    let store: StatusStore
    @ObservedObject var announcer: Announcer

    init(project: ProjectStatus, store: StatusStore) {
        self.project = project
        self.store = store
        self.announcer = store.announcer
    }

    var body: some View {
        let sessions = store.sessions(ofTile: project.id)
        Text("\(project.title) · \(project.projectName)")
        if let a = project.agent {
            Button(a.consult ? "Открыть чат \(a.roleName)" : "Открыть чат: \(a.label)") { store.openAgentTile?(a) }
        }
        if sessions.isEmpty {
            Text(project.remoteControl ? "Сессий нет, remote-control на связи" : "Отключена: нет ни сессий, ни remote-control")
        }
        ForEach(sessions, id: \.sessionId) { s in
            if let url = s.webURL {
                Button(Copy.sessionLine(s)) { NSWorkspace.shared.open(url) }
            } else {
                Text(Copy.sessionLine(s))
            }
        }
        Divider()
        Toggle("Озвучка", isOn: Binding(get: { !announcer.muted }, set: { announcer.muted = !$0 }))
        Button("Проверить голос") {
            store.announcer.speak(Announcement.finished(project: project.spokenName).phrase, config: store.config)
        }
        .disabled(announcer.muted)
        if project.agent == nil, let profile = store.agentProfile(for: project) {
            Button("Написать агенту здесь") { store.openAgent?(profile.id) }
        }
        if project.configIndex != nil {
            Toggle("Запускать remote-control с приложением",
                   isOn: Binding(get: { store.autostarts(project) }, set: { store.setAutostart($0, for: project) }))
        }
        if let remote = store.remote {
            Divider()
            RemoteTileItems(remote: remote)
        }
        Divider()
        Button("Открыть claude.ai/code") {
            NSWorkspace.shared.open(URL(string: store.config.openURL) ?? project.openURL)
        }
        if project.agent == nil {
            Button("Новая сессия в папке…") { store.chooseFolderAndStart() }
        }
        Button("Настройки (config.json)") {
            NSWorkspace.shared.open(store.paths.configFile)
        }
        if project.configIndex != nil {
            Divider()
            Button("Убрать из оверлея…", role: .destructive) { store.removeProject(project) }
        }
        if let last = store.removed.last {
            Button("Вернуть \(last.name)") { store.restoreRemoved() }
        }
        Divider()
        Button("Выйти") { NSApp.terminate(nil) }
    }
}

// MARK: - Text

enum Copy {
    static func statusLine(for p: ProjectStatus) -> String {
        switch p.display {
        case .working:
            if let tool = p.tool { return "работает · \(shortTool(tool))" }
            return "работает"
        case .waiting:
            switch p.waitReason {
            case .permission: return "ждёт: разрешение"
            case .question: return "ждёт: вопрос"
            case .plan: return "ждёт: план"
            default: return "ждёт тебя"
            }
        case .done: return "готово"
        case .sleeping: return "спит"
        case .offline: return "отключена"
        }
    }

    static func tooltip(for p: ProjectStatus, launchFolder: String?, launching: Bool) -> String {
        if p.id == ProjectStatus.placeholder.id {
            return "Проектов нет. Клик: выбрать папку и запустить там remote-control"
        }
        if let a = p.agent {
            if a.consult { return "\(a.roleName) отвечает на вопрос другого агента в проекте \(p.projectName)" }
            var lines = ["\(a.label) в проекте \(p.projectName)."]
            if let t = a.task { lines.append("Задача: \(DispatchPlanner.withoutFooter(t).prefix(400))") }
            if let s = a.summary { lines.append("Итог: \(s)") }
            lines.append("Клик: открыть его чат")
            return lines.joined(separator: "\n")
        }
        let n = p.sessions.count
        let rc = p.remoteControl ? ", remote-control на связи" : ""
        let head = n == 0
            ? (p.remoteControl ? "\(p.name): спит, сессий нет\(rc)" : "\(p.name): отключена, нет ни сессий, ни remote-control")
            : "\(p.name): сессий \(n)\(rc)"
        if let folder = launchFolder.map(tilde) {
            if launching { return "\(p.name): remote-control запускается в \(folder)" }
            if p.isAsleep {
                return n == 0 && !p.remoteControl
                    ? "\(head). Клик: запустить remote-control в \(folder)"
                    : "\(head). Клик: открыть сессию, а если remote-control в \(folder) не запущен, запустить его"
            }
        }
        return "\(head). Клик: \(p.openURL.absoluteString)"
    }

    static func tilde(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }

    static func sessionLine(_ s: SessionRecord) -> String {
        let state: String
        switch s.state {
        case .working: state = "работает"
        case .waiting: state = "ждёт"
        case .idle: state = "спит"
        }
        let kind = s.remote ? "remote-control" : (s.entrypoint ?? "cli")
        let mins = Int(Date().timeIntervalSince(s.updatedAt) / 60)
        let ago = mins < 1 ? "только что" : "\(mins) мин назад"
        return "\(state) · \(kind) · \(ago)"
    }

    /// The line under an agent's status: its task while it works or waits,
    /// then the short result ("✓ …", "✗ не вышло: …"), which stays.
    static func agentNote(_ a: AgentIdentity, display: TileState) -> String? {
        guard !a.consult else { return nil }
        let task = a.task.map { DispatchSummary.cut(DispatchSummary.plain(DispatchPlanner.withoutFooter($0)), 60) }
        switch display {
        case .working, .waiting:
            return task
        case .done, .sleeping, .offline:
            if let s = a.summary { return (a.failed ? "✗ " : "✓ ") + DispatchSummary.cut(s, 70) }
            return task
        }
    }

    /// `mcp__argent__gesture-tap` reads better as `gesture-tap`.
    static func shortTool(_ tool: String) -> String {
        if tool.hasPrefix("mcp__"), let last = tool.components(separatedBy: "__").last, !last.isEmpty {
            return last
        }
        return tool
    }
}

// MARK: - Helpers

extension ProjectStatus {
    static let placeholder = ProjectStatus(
        id: "placeholder", name: "Claude Code", color: "#D97757", avatarPath: nil, configured: false,
        state: .idle, waitReason: nil, tool: nil, justFinished: false, sessions: [],
        openURL: URL(string: "https://claude.ai/code")!)
}

extension Color {
    /// `#RRGGBB` or `RRGGBB`.
    init?(hex: String?) {
        guard var s = hex?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        self.init(red: Double((v >> 16) & 0xFF) / 255,
                  green: Double((v >> 8) & 0xFF) / 255,
                  blue: Double(v & 0xFF) / 255)
    }
}

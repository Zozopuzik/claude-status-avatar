import AppKit
import StatusCore
import SwiftUI

// The mini chat: a click on an agent's tile opens a small window of its own
// for that one agent. It shows the exchange with a live log of what the agent
// does (the sidecar's activity lines), its permission prompts and questions
// with «Разрешить», and an input to write to it. One window per agent; a
// second click brings it forward. The chat panel under the tiles stays as it
// was, for switching between projects and roles.

/// Opens and keeps the mini chat windows.
@MainActor
final class MiniChats: NSObject, NSWindowDelegate {
    private var windows: [String: MiniChatPanel] = [:]
    private let agent: AgentBridge
    private let store: StatusStore

    init(agent: AgentBridge, store: StatusStore) {
        self.agent = agent
        self.store = store
    }

    /// A tile's agent. One that only answers another agent's question has
    /// no conversation of its own: the chat panel shows its role instead.
    func open(_ a: AgentIdentity) {
        if a.consult {
            agent.open(agent: a)
            return
        }
        open(ConversationKey(folder: a.folder, role: a.roleID, instance: a.instance))
    }

    func open(_ key: ConversationKey) {
        // No folder, or a parallel agent that was closed: there is no one to
        // talk to; the panel under the tiles shows what is left.
        guard !key.folder.isEmpty else { return }
        guard key.instance <= agent.instances(folder: key.folder, role: key.role) else {
            let r = agent.role(key.role)
            agent.open(agent: AgentIdentity(roleID: r.id, roleName: r.name, instance: key.instance, color: r.color,
                                            folder: key.folder))
            return
        }
        if let w = windows[key.id] {
            w.orderFrontRegardless()
            w.makeKey()
            return
        }
        let profile = store.agentProfiles.first { $0.folder == key.folder }
            ?? AgentProfile(name: (key.folder as NSString).lastPathComponent, color: nil, folder: key.folder, configIndex: -1)
        let role = agent.role(key.role)
        let title = (key.instance > 1 ? "\(role.name) \(key.instance)" : role.name) + " · " + profile.name
        let view = MiniChatView(agent: agent, key: key, profile: profile) { [weak self] in
            guard let self else { return }
            let r = self.agent.role(key.role)
            withAnimation(.spring(duration: 0.4, bounce: 0.2)) {
                self.agent.open(agent: AgentIdentity(roleID: r.id, roleName: r.name, instance: key.instance,
                                                     color: r.color, folder: key.folder))
            }
        }
        let panel = MiniChatPanel(rootView: view, title: title)
        panel.identifier = NSUserInterfaceItemIdentifier(key.id)
        panel.delegate = self
        let name = "MiniChat \(key.id)"
        if !(panel.setFrameUsingName(name) && Self.onScreen(panel.frame)) { place(panel) }
        panel.setFrameAutosaveName(name)
        windows[key.id] = panel
        panel.orderFrontRegardless()
        panel.makeKey()
    }

    /// A parallel agent was closed: its window goes too.
    func close(_ key: ConversationKey) {
        windows[key.id]?.close()
    }

    /// The open mini chats (for snapshots in tests).
    var open: [NSWindow] { windows.values.sorted { $0.title < $1.title } }

    func windowWillClose(_ notification: Notification) {
        guard let w = notification.object as? NSWindow, let id = w.identifier?.rawValue else { return }
        windows[id] = nil
    }

    /// Next to the overlay: to its left when there is room, else under it;
    /// each further window a step down and to the side.
    private func place(_ panel: NSWindow) {
        let size = panel.frame.size
        let step = CGFloat(windows.count) * 26
        guard let overlay = PanelMover.shared.window?.frame,
              let screen = (NSScreen.screens.first { $0.frame.intersects(overlay) } ?? NSScreen.main)?.visibleFrame else {
            panel.center()
            return
        }
        var origin = NSPoint(x: overlay.minX - size.width - 12 - step, y: overlay.maxY - size.height - step)
        if origin.x < screen.minX {
            origin = NSPoint(x: overlay.minX + step, y: overlay.minY - size.height - 12 - step)
        }
        origin.x = min(max(origin.x, screen.minX), screen.maxX - size.width)
        origin.y = min(max(origin.y, screen.minY), screen.maxY - size.height)
        panel.setFrameOrigin(origin)
    }

    private static func onScreen(_ frame: NSRect) -> Bool {
        NSScreen.screens.contains { $0.visibleFrame.intersection(frame).width > 120 }
    }
}

/// A small floating window on every Space, like the overlay; it takes the
/// keyboard after a click without making the app active.
final class MiniChatPanel: NSPanel {
    init<Content: View>(rootView: Content, title: String) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 420, height: 540),
                   styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        self.title = title
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        isReleasedWhenClosed = false
        minSize = NSSize(width: 340, height: 320)
        let host = NSHostingController(rootView: rootView)
        // The person sizes the window; SwiftUI only sets the minimum.
        host.sizingOptions = [.minSize]
        contentViewController = host
        setContentSize(NSSize(width: 420, height: 540))
    }

    override var canBecomeKey: Bool { true }
}

struct MiniChatView: View {
    @ObservedObject var agent: AgentBridge
    let key: ConversationKey
    let profile: AgentProfile
    let openInPanel: () -> Void

    var body: some View {
        let c = agent.conversation(key)
        let role = agent.role(key.role)
        let tint = Color(hex: role.color ?? profile.color) ?? .accentColor
        VStack(alignment: .leading, spacing: 8) {
            header(c, role: role, tint: tint)
            MiniTranscript(conversation: c, profile: profile, role: role, tint: tint)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            ForEach(c.requests) { request in
                RequestCard(request: request) { allow, answers in
                    agent.decide(request, allow: allow, answers: answers, in: key)
                }
            }
            ChatInput(agent: agent, key: key, conversation: c, profile: profile)
                .id(key.id)
        }
        .padding(12)
        .frame(minWidth: 340, maxWidth: .infinity, minHeight: 320, maxHeight: .infinity, alignment: .top)
        .onAppear { agent.restoreIfNeeded(key) }
    }

    private func header(_ c: AgentConversation, role: AgentRole, tint: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: role.symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 26, height: 26)
                .background(tint.opacity(0.15), in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text((key.instance > 1 ? "\(role.name) \(key.instance)" : role.name) + " · " + profile.name)
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .lineLimit(1)
                HStack(spacing: 5) {
                    if !c.requests.isEmpty {
                        Image(systemName: "hand.raised.fill").font(.system(size: 9)).foregroundStyle(.orange)
                    } else if c.busy {
                        ProgressView().controlSize(.small).scaleEffect(0.55).frame(width: 10, height: 10)
                    } else {
                        Image(systemName: "circle.fill").font(.system(size: 6)).foregroundStyle(.green.opacity(0.8))
                    }
                    Text(Self.statusLine(c))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(c.requests.isEmpty ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.orange))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(Self.statusLine(c))
                }
            }
            Spacer(minLength: 4)
            Button(action: openInPanel) {
                Image(systemName: "rectangle.bottomhalf.inset.filled")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 24, height: 24)
                    .background(.primary.opacity(0.07), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Открыть в панели под плитками: модель, режим, история сессий")
            .accessibilityLabel("Открыть в панели под плитками")
        }
    }

    static func statusLine(_ c: AgentConversation) -> String {
        if c.restoring { return "восстанавливает диалог…" }
        if let r = c.requests.first { return "ждёт тебя: \(r.title)" }
        if let a = c.activity { return a }
        if c.busy { return "думает…" }
        if let s = c.summary { return (c.lastFailed ? "✗ " : "✓ ") + s }
        if let wt = c.worktree { return "готов · \(wt.branch)" }
        return c.isEmpty ? "готов" : "ждёт следующего сообщения"
    }
}

/// The exchange with the agent's steps between the messages, newest at the
/// bottom, following the agent as it works.
struct MiniTranscript: View {
    let conversation: AgentConversation
    let profile: AgentProfile
    let role: AgentRole
    let tint: Color?

    var body: some View {
        if conversation.isEmpty && conversation.steps.isEmpty {
            Text(role.id == "none"
                 ? "Claude в проекте \(profile.name). Сообщений пока нет."
                 : "\(role.name) (\(role.title)) в проекте \(profile.name). Сообщений пока нет.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            let groups = Dictionary(grouping: conversation.steps, by: { $0.after ?? -1 })
            let lastStep = conversation.steps.last?.id
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        if let first = groups[-1] {
                            StepsBlock(steps: first, live: conversation.busy && first.last?.id == lastStep)
                        }
                        ForEach(conversation.messages) { m in
                            VStack(alignment: .leading, spacing: 6) {
                                MessageRow(message: m, tint: tint)
                                if let steps = groups[m.id] {
                                    StepsBlock(steps: steps, live: conversation.busy && steps.last?.id == lastStep)
                                }
                            }
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .padding(.vertical, 2)
                    .padding(.trailing, 4)
                }
                .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
                .onChange(of: conversation.messages.count) { follow(proxy) }
                .onChange(of: lastStep) { follow(proxy) }
                .onChange(of: conversation.messages.last?.text.count) { follow(proxy) }
            }
        }
    }

    private func follow(_ proxy: ScrollViewProxy) {
        withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("bottom", anchor: .bottom) }
    }
}

/// What the agent did between two messages: the last few lines, the rest
/// behind "ещё N".
struct StepsBlock: View {
    let steps: [AgentStep]
    /// The agent is on the last of these right now.
    let live: Bool
    @State private var expanded = false

    static let shown = 6

    var body: some View {
        let hidden = expanded ? 0 : max(0, steps.count - Self.shown)
        VStack(alignment: .leading, spacing: 3) {
            if hidden > 0 {
                Button("ещё \(Self.plural(hidden)) раньше") { expanded = true }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            ForEach(steps.suffix(steps.count - hidden)) { s in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(Self.time.string(from: s.at))
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                    Text(s.text)
                        .font(.system(size: 11))
                        .foregroundStyle(s.text.hasPrefix("ждёт") ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    if live && s.id == steps.last?.id {
                        ProgressView().controlSize(.mini).scaleEffect(0.6).frame(width: 10, height: 10)
                    }
                }
            }
        }
        .padding(.leading, 9)
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 1).fill(Color.primary.opacity(0.12)).frame(width: 2)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Ход работы: \(steps.count) шагов")
    }

    static let time: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    /// "1 шаг", "3 шага", "11 шагов".
    static func plural(_ n: Int) -> String {
        let tens = n % 100, ones = n % 10
        let word = (11...14).contains(tens) ? "шагов" : ones == 1 ? "шаг" : (2...4).contains(ones) ? "шага" : "шагов"
        return "\(n) \(word)"
    }
}

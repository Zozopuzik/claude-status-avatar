import AppKit
import StatusCore
import SwiftUI

// The chat panel under the tiles: a profile switcher, what the agent is doing,
// the exchange, cards for permission prompts and questions, and the input.

/// Opens and closes the chat panel; shows how many requests wait.
struct ChatButton: View {
    @ObservedObject var agent: AgentBridge
    let glassSpace: Namespace.ID

    var body: some View {
        Button {
            withAnimation(.spring(duration: 0.4, bounce: 0.2)) { agent.isOpen.toggle() }
        } label: {
            Image(systemName: agent.isOpen ? "bubble.left.and.bubble.right.fill" : "bubble.left.and.bubble.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 36, height: 36)
                .contentShape(Circle())
                .overlay(alignment: .topTrailing) {
                    if agent.waitingCount > 0 {
                        Text("\(agent.waitingCount)")
                            .font(.system(size: 9, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                            .frame(minWidth: 15, minHeight: 15)
                            .background(Color.orange, in: Circle())
                            .offset(x: 3, y: -3)
                    }
                }
        }
        .buttonStyle(.plain)
        .modifier(GlassCircle(id: "chat", space: glassSpace))
        .help(agent.isOpen ? "Спрятать панель агента" : (agent.waitingCount > 0
            ? "Показать панель агента: ждёт запросов \(agent.waitingCount)" : "Показать панель агента"))
        .accessibilityLabel(agent.isOpen ? "Спрятать панель агента" : "Показать панель агента")
    }
}

/// Shows the chat panel when it is open. Kept apart from the tile row, so a
/// change in the chat redraws the chat and not the tiles.
struct AgentPanelHost: View {
    @ObservedObject var store: StatusStore
    @ObservedObject var agent: AgentBridge
    let glassSpace: Namespace.ID

    var body: some View {
        Group {
            if agent.isOpen {
                AgentPanel(store: store, agent: agent, glassSpace: glassSpace)
                    .transition(.scale(scale: 0.9, anchor: .top).combined(with: .opacity))
            }
        }
        .animation(.spring(duration: 0.4, bounce: 0.2), value: agent.isOpen)
    }
}

struct AgentPanel: View {
    @ObservedObject var store: StatusStore
    @ObservedObject var agent: AgentBridge
    let glassSpace: Namespace.ID
    @State private var showHistory = false
    @State private var dropTargeted = false

    static let width: CGFloat = 470

    var body: some View {
        let profiles = store.agentProfiles
        let current = AgentProfiles.pick(agent.selectedID, in: profiles)
        VStack(alignment: .leading, spacing: 9) {
            header(profiles: profiles, current: current)
            if let current {
                let key = agent.key(for: current)
                let c = agent.conversation(key)
                RoleBar(agent: agent, folder: current.folder)
                StatusLine(conversation: c, key: key, profile: current, agent: agent, showHistory: $showHistory)
                if showHistory {
                    HistoryList(conversation: c, onPick: { id in
                        agent.load(id, into: key)
                        showHistory = false
                    }, onClose: { showHistory = false })
                } else {
                    Transcript(conversation: c, profile: current, role: agent.role(key.role))
                }
                ForEach(c.requests) { request in
                    RequestCard(request: request) { allow, answers in
                        agent.decide(request, allow: allow, answers: answers, in: key)
                    }
                }
                ChatInput(agent: agent, key: key, conversation: c, profile: current)
                    .id(key.id)
                    .onAppear { agent.restoreIfNeeded(key) }
                    .onChange(of: key.id) { agent.restoreIfNeeded(key) }
            } else {
                Text("Проектов пока нет. Нажми «+» справа от плиток и выбери папку проекта: агент будет работать в ней со своими CLAUDE.md, скиллами и хуками.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(width: Self.width, alignment: .leading)
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .stroke(Color.accentColor.opacity(0.7), style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    .overlay(Text("Отпусти, чтобы приложить").font(.system(size: 12, weight: .semibold)).padding(6)
                        .background(.thinMaterial, in: Capsule()))
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            guard let current else { return false }
            let key = agent.key(for: current)
            for p in providers {
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    DispatchQueue.main.async { MainActor.assumeIsolated { agent.attach([url], to: key) } }
                }
            }
            return true
        }
        .modifier(GlassCard(id: "agent-panel", space: glassSpace))
    }

    // MARK: Header: project switcher

    private func header(profiles: [AgentProfile], current: AgentProfile?) -> some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(profiles) { p in
                        ProfileChip(profile: p, selected: p.id == current?.id,
                                    waiting: agent.conversations.contains { $0.key.hasPrefix(p.folder + "#") && !$0.value.requests.isEmpty },
                                    busy: agent.conversations.contains { $0.key.hasPrefix(p.folder + "#") && $0.value.busy }) {
                            agent.selectedID = p.id
                        }
                    }
                    NewAgentMenu(store: store, agent: agent) {
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .bold))
                            .frame(width: 24, height: 24)
                            .background(.primary.opacity(0.07), in: Circle())
                    }
                    .help("Новый чат: выбрать агента, потом проект")
                    .accessibilityLabel("Новый агент в чате")
                }
                .padding(.vertical, 1)
            }
            Button {
                withAnimation(.spring(duration: 0.4, bounce: 0.2)) { agent.isOpen = false }
            } label: {
                Image(systemName: "chevron.up")
                    .font(.system(size: 11, weight: .bold))
                    .frame(width: 24, height: 24)
                    .background(.primary.opacity(0.07), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Спрятать панель агента. Вернуть: кнопка с облачками справа от плиток")
            .accessibilityLabel("Спрятать панель агента")
        }
    }
}

// MARK: - Pieces

struct ProfileChip: View {
    let profile: AgentProfile
    let selected: Bool
    let waiting: Bool
    let busy: Bool
    let action: () -> Void

    var body: some View {
        let color = Color(hex: profile.color) ?? .accentColor
        Button(action: action) {
            HStack(spacing: 5) {
                Circle().fill(color).frame(width: 7, height: 7)
                Text(profile.name)
                    .font(.system(size: 11.5, weight: selected ? .semibold : .medium, design: .rounded))
                    .lineLimit(1)
                if waiting {
                    Image(systemName: "hand.raised.fill").font(.system(size: 9)).foregroundStyle(.orange)
                } else if busy {
                    ProgressView().controlSize(.mini).scaleEffect(0.7).frame(width: 10, height: 10)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(selected ? color.opacity(0.22) : Color.primary.opacity(0.05), in: Capsule())
            .overlay(Capsule().stroke(selected ? color.opacity(0.6) : .clear, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(Copy.tilde(profile.folder))
        .accessibilityLabel("Проект \(profile.name)")
    }
}

/// The roles, and the parallel agents of the selected one (Кодзилла 1, 2, 3).
struct RoleBar: View {
    @ObservedObject var agent: AgentBridge
    let folder: String

    var body: some View {
        let selected = agent.role(agent.selectedRole)
        VStack(alignment: .leading, spacing: 6) {
            FlowLayout(spacing: 5) {
                ForEach(agent.roles) { role in
                    roleChip(role, selected: role.id == selected.id)
                }
            }
            if selected.maxInstances > 1 {
                instances(selected)
            }
        }
    }

    private func roleChip(_ role: AgentRole, selected: Bool) -> some View {
        let color = Color(hex: role.color) ?? .accentColor
        let busy = agent.busyCount(folder: folder, role: role.id)
        return Button {
            agent.selectedRole = role.id
        } label: {
            HStack(spacing: 4) {
                Image(systemName: role.symbol).font(.system(size: 9.5, weight: .semibold)).foregroundStyle(color)
                Text(role.name).font(.system(size: 11, weight: selected ? .semibold : .regular, design: .rounded))
                if busy > 0 {
                    Text(busy > 1 ? "\(busy)" : "•").font(.system(size: 9, weight: .bold)).foregroundStyle(color)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(selected ? color.opacity(0.2) : Color.primary.opacity(0.04), in: Capsule())
            .overlay(Capsule().stroke(selected ? color.opacity(0.55) : .clear, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(role.id == "none" ? "Claude без роли: CLAUDE.md проекта и твои настройки" : "\(role.name): \(role.title)")
        .accessibilityLabel("Роль \(role.name)")
    }

    private func instances(_ role: AgentRole) -> some View {
        let n = agent.instances(folder: folder, role: role.id)
        let shown = agent.shownInstance(folder: folder, role: role.id)
        let color = Color(hex: role.color) ?? .accentColor
        return HStack(spacing: 5) {
            Text("параллельно:").font(.system(size: 10.5)).foregroundStyle(.secondary)
            ForEach(1...n, id: \.self) { i in
                let c = agent.conversation(ConversationKey(folder: folder, role: role.id, instance: i))
                Button {
                    agent.show(instance: i, folder: folder, role: role.id)
                } label: {
                    HStack(spacing: 3) {
                        Text("\(role.name) \(i)").font(.system(size: 10.5, weight: i == shown ? .semibold : .regular))
                        if !c.requests.isEmpty {
                            Image(systemName: "hand.raised.fill").font(.system(size: 8)).foregroundStyle(.orange)
                        } else if c.busy {
                            Circle().fill(color).frame(width: 5, height: 5)
                        }
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(i == shown ? color.opacity(0.18) : Color.primary.opacity(0.04), in: Capsule())
                }
                .buttonStyle(.plain)
                .help(i == 1 ? "Основная папка проекта"
                      : (role.worktreePerInstance ? "Свой git worktree и ветка overlay/\(role.id)-\(i)" : "Тот же проект, свой контекст"))
                .contextMenu {
                    if i == n && n > 1 {
                        Button("Закрыть \(role.name) \(i)") { agent.removeLastInstance(folder: folder, role: role.id) }
                    }
                }
            }
            if n < role.maxInstances {
                Button {
                    agent.addInstance(folder: folder, role: role.id)
                } label: {
                    Image(systemName: "plus").font(.system(size: 9, weight: .bold))
                        .frame(width: 18, height: 18)
                        .background(.primary.opacity(0.07), in: Circle())
                }
                .buttonStyle(.plain)
                .help("Ещё один \(role.name) со своим контекстом" + (role.worktreePerInstance ? " и своим git worktree" : ""))
            }
        }
    }
}

struct StatusLine: View {
    let conversation: AgentConversation
    let key: ConversationKey
    let profile: AgentProfile
    let agent: AgentBridge
    @Binding var showHistory: Bool

    var body: some View {
        HStack(spacing: 6) {
            if conversation.busy {
                ProgressView().controlSize(.small).scaleEffect(0.6).frame(width: 12, height: 12)
            } else {
                Image(systemName: "circle.fill").font(.system(size: 6)).foregroundStyle(.green.opacity(0.8))
            }
            Text(line)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(conversation.requests.isEmpty ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.orange))
                .lineLimit(1)
                .truncationMode(.tail)
                .contentTransition(.opacity)
                .help(line)
            Spacer(minLength: 4)
            Menu {
                ForEach(AgentMode.allCases, id: \.self) { m in
                    Button { agent.setMode(m, for: key) } label: {
                        if m == conversation.mode { Label(m.title, systemImage: "checkmark") } else { Text(m.title) }
                    }
                    .help(m.help)
                }
            } label: {
                Text(conversation.mode.title).font(.system(size: 10.5, weight: .medium))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(conversation.mode.help)
            Menu {
                Button { agent.setModel(nil, for: key) } label: {
                    if conversation.model == nil { Label("По умолчанию", systemImage: "checkmark") } else { Text("По умолчанию") }
                }
                if conversation.models.isEmpty {
                    Button("Загрузить список моделей") { agent.requestMeta(key) }
                }
                ForEach(conversation.models.filter { $0.value != "default" }) { m in
                    Button { agent.setModel(m.value, for: key) } label: {
                        if m.value == conversation.model { Label(m.displayName, systemImage: "checkmark") } else { Text(m.displayName) }
                    }
                }
            } label: {
                Text(conversation.model ?? conversation.activeModel.map(Self.shortModel) ?? "модель").font(.system(size: 10.5, weight: .medium))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Модель этого агента")
            Menu {
                Text("Папка: \(Copy.tilde(conversation.worktree?.path ?? profile.folder))")
                if let wt = conversation.worktree {
                    Text("Ветка: \(wt.branch)")
                }
                Divider()
                Button("Новый диалог") { agent.reset(key) }
                Button("История сессий…") {
                    showHistory = true
                    agent.requestHistory(key)
                }
                Button("Открыть папку в Finder") {
                    NSWorkspace.shared.open(URL(fileURLWithPath: conversation.worktree?.path ?? profile.folder))
                }
                Button("Лог сайдкара") { NSWorkspace.shared.open(agent.logFile) }
                if let m = conversation.activeModel {
                    Divider()
                    Text("Модель: \(m)")
                }
                if !conversation.skills.isEmpty {
                    Text("Скиллов загружено: \(conversation.skills.count)")
                }
                if let cost = conversation.costUSD {
                    Text(String(format: "Стоимость сессии: $%.2f", cost))
                }
            } label: {
                Image(systemName: "ellipsis.circle").font(.system(size: 13))
            }
            .accessibilityLabel("Меню диалога")
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
    }

    private var line: String {
        if conversation.restoring { return "восстанавливает диалог…" }
        if let a = conversation.activity { return a }
        if conversation.busy { return "думает…" }
        if let wt = conversation.worktree { return "готов · \(wt.branch)" }
        return conversation.isEmpty ? "готов" : "ждёт следующего сообщения"
    }

    static func shortModel(_ m: String) -> String {
        m.replacingOccurrences(of: "claude-", with: "").replacingOccurrences(of: #"-\d{8}$"#, with: "", options: .regularExpression)
    }
}

struct HistoryList: View {
    let conversation: AgentConversation
    let onPick: (String) -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("История сессий в этой папке").font(.system(size: 11.5, weight: .semibold))
                Spacer()
                Button("Закрыть", action: onClose).controlSize(.small)
            }
            if let list = conversation.history {
                if list.isEmpty {
                    Text("Сессий нет.").font(.system(size: 11)).foregroundStyle(.secondary)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(list) { s in
                            Button { onPick(s.id) } label: {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(s.title).font(.system(size: 11.5)).lineLimit(2)
                                    Text([s.lastModified.map(Self.date), s.branch].compactMap { $0 }.joined(separator: " · "))
                                        .font(.system(size: 10)).foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(6)
                                .background(s.id == conversation.sessionId ? Color.accentColor.opacity(0.15) : Color.primary.opacity(0.04),
                                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 240)
            } else {
                ProgressView().controlSize(.small)
            }
        }
    }

    static func date(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = Calendar.current.isDateInToday(d) ? "сегодня HH:mm" : "d MMM HH:mm"
        return f.string(from: d)
    }
}

struct Transcript: View {
    let conversation: AgentConversation
    let profile: AgentProfile
    let role: AgentRole

    var body: some View {
        if conversation.isEmpty {
            Text(role.id == "none"
                 ? "Агент работает в проекте \(profile.name) с его CLAUDE.md, скиллами, хуками и настройками."
                 : "\(role.name) (\(role.title)) работает в проекте \(profile.name)\(conversation.worktree.map { ", ветка \($0.branch)" } ?? "") с CLAUDE.md проекта. Без вопросов, кроме критичного: push, rm -rf, удаление вне папки, деплой, секреты, платежи, сообщения людям, глобальные настройки.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(conversation.messages) { MessageRow(message: $0, tint: Color(hex: role.color ?? profile.color)) }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .padding(.vertical, 2)
                }
                .frame(maxHeight: 300)
                .fixedSize(horizontal: false, vertical: true)
                .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
                .onChange(of: conversation.messages.count) {
                    withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("bottom", anchor: .bottom) }
                }
            }
        }
    }
}

struct MessageRow: View, Equatable {
    let message: ChatMessage
    let tint: Color?

    static func == (a: MessageRow, b: MessageRow) -> Bool { a.message == b.message && a.tint == b.tint }

    var body: some View {
        switch message.role {
        case .user:
            HStack {
                Spacer(minLength: 40)
                VStack(alignment: .trailing, spacing: 3) {
                    if !message.text.isEmpty {
                        Text(message.text)
                            .font(.system(size: 12.5))
                            .textSelection(.enabled)
                    }
                    if !message.attachments.isEmpty {
                        Text(message.attachments.map { "📎 \($0)" }.joined(separator: "  "))
                            .font(.system(size: 10.5)).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background((tint ?? .accentColor).opacity(0.22), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        case .agent:
            Text(Self.markdown(message.text))
                .font(.system(size: 12.5))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        case .notice:
            Text(message.text)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .consult:
            if let c = message.consult { ConsultRow(info: c) }
        }
    }

    /// Bold, italics, `code` and links; block markdown stays as written.
    static func markdown(_ s: String) -> AttributedString {
        (try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(s)
    }
}

/// One role asking another: the question, what the other one is doing, its answer.
struct ConsultRow: View {
    let info: ConsultInfo
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: "arrow.triangle.2.circlepath").font(.system(size: 10, weight: .semibold))
                Text("\(info.from) → \(info.to)").font(.system(size: 11, weight: .semibold))
                switch info.status {
                case .asking: ProgressView().controlSize(.mini).scaleEffect(0.7)
                case .answered: Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.green)
                case .failed: Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.red)
                }
                Spacer()
                if info.status != .asking {
                    Button(expanded ? "Свернуть" : "Ответ") { expanded.toggle() }
                        .buttonStyle(.plain).font(.system(size: 10.5)).foregroundStyle(.secondary)
                }
            }
            Text(info.question).font(.system(size: 11.5)).lineLimit(expanded ? nil : 2).textSelection(.enabled)
            if info.status == .asking, let a = info.activity {
                Text(a).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
            }
            if expanded && !info.answer.isEmpty {
                Text(MessageRow.markdown(info.answer)).font(.system(size: 11.5)).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(8)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.primary.opacity(0.08), lineWidth: 1))
    }
}

/// The input: its own view, so typing redraws only this and not the
/// transcript or the tiles.
struct ChatInput: View {
    @ObservedObject var agent: AgentBridge
    let key: ConversationKey
    let conversation: AgentConversation
    let profile: AgentProfile
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        let files = agent.attachments[key.id] ?? []
        let suggestions = SlashInput.suggestions(for: draft, in: conversation.commands)
        VStack(alignment: .leading, spacing: 6) {
            if !suggestions.isEmpty {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(suggestions) { cmd in
                        Button { complete(cmd) } label: {
                            HStack(spacing: 6) {
                                Text("/\(cmd.name)").font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                if !cmd.argumentHint.isEmpty {
                                    Text(cmd.argumentHint).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.secondary)
                                }
                                Text(cmd.description).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    if conversation.commands.isEmpty {
                        Text("загружает команды проекта…").font(.system(size: 10)).foregroundStyle(.tertiary).padding(.horizontal, 6)
                    }
                }
                .padding(4)
                .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            if !files.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(files, id: \.self) { url in
                            HStack(spacing: 4) {
                                Image(systemName: Self.isImage(url) ? "photo" : "doc").font(.system(size: 9.5))
                                Text(url.lastPathComponent).font(.system(size: 10.5)).lineLimit(1)
                                Button { agent.detach(url, from: key) } label: {
                                    Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(.primary.opacity(0.07), in: Capsule())
                            .help(url.path)
                        }
                    }
                }
            }
            HStack(alignment: .bottom, spacing: 7) {
                Button { pickFiles() } label: {
                    Image(systemName: "paperclip").font(.system(size: 14, weight: .medium))
                        .frame(width: 22, height: 26)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Приложить файлы или картинки. Можно перетащить на панель или вставить картинку ⌘V")
                TextField("\(agent.role(key.role).name) · \(profile.name)" + (key.instance > 1 ? " \(key.instance)" : "") + "  ( / команды )",
                          text: $draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .lineLimit(1...6)
                    .focused($focused)
                    .onSubmit { submit() }
                    .onExitCommand {
                        if conversation.busy { agent.interrupt(key) } else { focused = false }
                    }
                    .onKeyPress(.tab) {
                        guard let first = suggestions.first else { return .ignored }
                        complete(first)
                        return .handled
                    }
                    .onPasteCommand(of: [.fileURL, .png, .tiff, .image]) { providers in paste(providers) }
                    .onChange(of: draft) {
                        if draft.hasPrefix("/") && conversation.commands.isEmpty { agent.requestMeta(key) }
                    }
                    .onChange(of: focused) {
                        if focused && conversation.commands.isEmpty && conversation.sessionId != nil { agent.requestMeta(key) }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .accessibilityLabel("Сообщение агенту")
                if conversation.busy {
                    Button { agent.interrupt(key) } label: {
                        Image(systemName: "stop.circle.fill").font(.system(size: 24))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Остановить ход (Esc)")
                    .accessibilityLabel("Остановить")
                }
                Button { submit() } label: {
                    Image(systemName: "arrow.up.circle.fill").font(.system(size: 24))
                }
                .buttonStyle(.plain)
                .foregroundStyle(empty(files) ? AnyShapeStyle(.tertiary)
                                              : AnyShapeStyle(Color(hex: agent.role(key.role).color ?? profile.color) ?? .accentColor))
                .disabled(empty(files))
                .help(conversation.busy ? "Отправить: сообщение встанет в очередь к текущему ходу" : "Отправить (Return)")
                .accessibilityLabel("Отправить")
            }
        }
    }

    private func empty(_ files: [URL]) -> Bool {
        draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && files.isEmpty
    }

    private func submit() {
        guard !empty(agent.attachments[key.id] ?? []) else { return }
        agent.send(draft, to: key)
        draft = ""
    }

    private func complete(_ cmd: SlashCommand) {
        draft = "/\(cmd.name) "
        focused = true
    }

    private func pickFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: profile.folder)
        panel.prompt = "Приложить"
        NSApp.activate()
        panel.begin { response in
            guard response == .OK else { return }
            let urls = panel.urls
            MainActor.assumeIsolated { agent.attach(urls, to: key) }
        }
    }

    private func paste(_ providers: [NSItemProvider]) {
        for p in providers {
            if p.canLoadObject(ofClass: URL.self) {
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    guard let url, url.isFileURL else { return }
                    DispatchQueue.main.async { MainActor.assumeIsolated { agent.attach([url], to: key) } }
                }
            } else if p.canLoadObject(ofClass: NSImage.self) {
                _ = p.loadObject(ofClass: NSImage.self) { image, _ in
                    guard let image = image as? NSImage else { return }
                    DispatchQueue.main.async { MainActor.assumeIsolated { agent.attachImage(image, to: key) } }
                }
            }
        }
    }

    static func isImage(_ url: URL) -> Bool {
        ["png", "jpg", "jpeg", "gif", "webp", "heic", "tiff"].contains(url.pathExtension.lowercased())
    }
}

/// A permission prompt (allow / deny) or a question with options.
struct RequestCard: View {
    let request: AgentRequest
    let decide: (_ allow: Bool, _ answers: [String: String]) -> Void
    @State private var picked: [String: Set<String>] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: request.kind == .question ? "questionmark.bubble.fill"
                      : (request.critical != nil ? "exclamationmark.shield.fill" : "hand.raised.fill"))
                    .foregroundStyle(request.critical != nil ? .red : .orange)
                Text(request.title)
                    .font(.system(size: 12, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if request.kind == .permission {
                if !request.detail.isEmpty {
                    Text(request.detail)
                        .font(.system(size: 11.5, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(8)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                if !request.description.isEmpty {
                    Text(request.description).font(.system(size: 11)).foregroundStyle(.secondary)
                }
                HStack {
                    Spacer()
                    Button("Отклонить") { decide(false, [:]) }
                        .controlSize(.regular)
                    Button("Разрешить") { decide(true, [:]) }
                        .buttonStyle(.borderedProminent)
                        .tint(.green)
                        .controlSize(.regular)
                }
            } else {
                ForEach(request.questions, id: \.question) { q in
                    questionView(q)
                }
                HStack {
                    Spacer()
                    Button("Отклонить") { decide(false, [:]) }
                    Button("Ответить") { decide(true, answers) }
                        .buttonStyle(.borderedProminent)
                        .disabled(answers.count < request.questions.count)
                }
            }
        }
        .padding(10)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.orange.opacity(0.35), lineWidth: 1))
    }

    private func questionView(_ q: AgentRequest.Question) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(q.question).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
            ForEach(q.options, id: \.label) { o in
                let on = picked[q.question, default: []].contains(o.label)
                Button {
                    var set = picked[q.question, default: []]
                    if q.multiSelect {
                        if on { set.remove(o.label) } else { set.insert(o.label) }
                    } else {
                        set = [o.label]
                    }
                    picked[q.question] = set
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: on ? (q.multiSelect ? "checkmark.square.fill" : "largecircle.fill.circle")
                                             : (q.multiSelect ? "square" : "circle"))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(o.label).font(.system(size: 12, weight: .medium))
                            if !o.description.isEmpty {
                                Text(o.description).font(.system(size: 10.5)).foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    /// Question text -> chosen labels (comma-separated for multi-select).
    private var answers: [String: String] {
        var out: [String: String] = [:]
        for q in request.questions {
            let set = picked[q.question, default: []]
            guard !set.isEmpty else { continue }
            out[q.question] = q.options.map(\.label).filter(set.contains).joined(separator: ", ")
        }
        return out
    }
}

/// Liquid Glass card where the system has it, a material where it does not.
struct GlassCard: ViewModifier {
    let id: String
    let space: Namespace.ID

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
                .glassEffect(.regular, in: .rect(cornerRadius: 24))
                .glassEffectID(id, in: space)
        } else {
            content.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        }
    }
}

/// Chips in rows: as many as fit, then the next line.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let height = rows.reduce(0) { $0 + $1.height } + spacing * CGFloat(max(rows.count - 1, 0))
        let width = rows.map(\.width).max() ?? 0
        return CGSize(width: proposal.width ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for i in row.items {
                let size = subviews[i].sizeThatFits(.unspecified)
                subviews[i].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2), proposal: .unspecified)
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row { var items: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = [Row()]
        for i in subviews.indices {
            let size = subviews[i].sizeThatFits(.unspecified)
            let extra = rows[rows.count - 1].items.isEmpty ? size.width : size.width + spacing
            if rows[rows.count - 1].width + extra > width, !rows[rows.count - 1].items.isEmpty {
                rows.append(Row())
            }
            let r = rows.count - 1
            rows[r].width += rows[r].items.isEmpty ? size.width : size.width + spacing
            rows[r].height = max(rows[r].height, size.height)
            rows[r].items.append(i)
        }
        return rows
    }
}

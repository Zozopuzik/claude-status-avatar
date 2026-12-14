import AppKit
import StatusCore
import SwiftUI

// "Директор Маскарада": the tile of the tasks that come from outside
// (`ClaudeStatusAvatar dispatch`), and the list a click on it opens.

/// First in the row: how many agents work, the last task given out. A click
/// shows the task list under the tiles.
struct DirectorTile: View {
    @ObservedObject var dispatcher: Dispatcher
    let glassSpace: Namespace.ID

    static let name = "Директор Маскарада"
    static let color = "#A855F7"

    var body: some View {
        TileBody {
            FaceWithBadges(project: face, sprite: "director", count: dispatcher.working + dispatcher.waiting)
        } title: {
            // The one name wider than the tile: a little smaller, never cut.
            Text(verbatim: Self.name)
                .font(TileGrid.titleFont)
                .minimumScaleFactor(0.85)
        } status: {
            Text(verbatim: statusLine)
                .font(TileGrid.statusFont)
                .foregroundStyle(dispatcher.waiting > 0 ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
                .contentTransition(.opacity)
        } lines: {
            // The last tasks given out: role, project, time. A project name
            // too long for the line is left out rather than cut in the middle;
            // if even that is too long ("Допросчик · 13 дек 14:05"), the role
            // is cut and the time stays whole.
            ForEach(recent) { t in
                let who = dispatcher.roleName(t), time = DispatchReport.time(t.createdAt)
                ViewThatFits(in: .horizontal) {
                    Text(verbatim: "\(who) · \(t.project) · \(time)")
                    Text(verbatim: "\(who) · \(time)")
                    HStack(spacing: 0) {
                        Text(verbatim: who).truncationMode(.tail)
                        Text(verbatim: " · \(time)").fixedSize()
                    }
                }
                .font(TileGrid.smallFont)
                .foregroundStyle(.tertiary)
                .tileLine()
            }
            if recent.isEmpty {
                Text(verbatim: "задач пока нет")
                    .font(TileGrid.smallFont)
                    .foregroundStyle(.tertiary)
                    .tileLine()
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .modifier(GlassTile(tint: tint, id: "director", space: glassSpace))
        .onTapGesture {
            withAnimation(.spring(duration: 0.4, bounce: 0.2)) { dispatcher.listOpen.toggle() }
        }
        .contextMenu {
            Text(Self.name)
            Button(dispatcher.listOpen ? "Спрятать список задач" : "Показать список задач") {
                withAnimation(.spring(duration: 0.4, bounce: 0.2)) { dispatcher.listOpen.toggle() }
            }
            Button("Папка задач в Finder") {
                NSWorkspace.shared.open(DispatchFiles.tasksDir(dispatcher.paths))
            }
            Button("Лог диспетчера") {
                NSWorkspace.shared.open(dispatcher.paths.supportDir.appendingPathComponent("dispatch.log"))
            }
            if let remote = dispatcher.remote {
                Divider()
                RemoteTileItems(remote: remote)
            }
        }
        .help(tooltip)
        .accessibilityLabel("\(Self.name): \(statusLine)")
    }

    private var face: ProjectStatus {
        let state: SessionState = dispatcher.waiting > 0 ? .waiting : dispatcher.working > 0 ? .working : .idle
        var p = ProjectStatus(id: "director", name: Self.name, color: Self.color, avatarPath: nil, configured: true,
                              state: state, waitReason: dispatcher.waiting > 0 ? .permission : nil, tool: nil,
                              justFinished: state == .idle && dispatcher.justFinished, sessions: [],
                              openURL: URL(string: "https://claude.ai/code")!)
        // Asleep between tasks, never "switched off".
        p.remoteControl = true
        return p
    }

    private var statusLine: String {
        if dispatcher.waiting > 0 { return "ждут клика: \(dispatcher.waiting)" }
        return "работают: \(dispatcher.working)"
    }

    private var recent: [DispatchTask] { Array(dispatcher.tasks.prefix(2)) }

    private var tint: Color? {
        if dispatcher.waiting > 0 { return .orange.opacity(0.55) }
        if dispatcher.working > 0 { return Color(hex: Self.color)?.opacity(0.3) }
        return dispatcher.justFinished ? .green.opacity(0.25) : nil
    }

    private var tooltip: String {
        var parts = ["\(Self.name): задачи агентам от диспетчера (ClaudeStatusAvatar dispatch).",
                     "Работают \(dispatcher.working), ждут клика \(dispatcher.waiting)"]
        if dispatcher.queuedCount > 0 { parts[1] += ", в очереди \(dispatcher.queuedCount)" }
        parts[1] += "."
        parts.append("Клик: список задач.")
        return parts.joined(separator: " ")
    }
}

/// The task list under the tiles while it is open.
struct DirectorPanelHost: View {
    @ObservedObject var dispatcher: Dispatcher
    let agent: AgentBridge
    let glassSpace: Namespace.ID

    var body: some View {
        Group {
            if dispatcher.listOpen {
                DirectorPanel(dispatcher: dispatcher, agent: agent)
                    .modifier(GlassCard(id: "director-panel", space: glassSpace))
                    .transition(.scale(scale: 0.9, anchor: .top).combined(with: .opacity))
            }
        }
        .animation(.spring(duration: 0.4, bounce: 0.2), value: dispatcher.listOpen)
    }
}

struct DirectorPanel: View {
    @ObservedObject var dispatcher: Dispatcher
    /// Observed for what a running task's agent is doing right now.
    @ObservedObject var agent: AgentBridge

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Image(systemName: "theatermasks.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color(hex: DirectorTile.color) ?? .purple)
                VStack(alignment: .leading, spacing: 1) {
                    Text(DirectorTile.name).font(.system(size: 13, weight: .semibold, design: .rounded))
                    Text(counts).font(.system(size: 10.5)).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    withAnimation(.spring(duration: 0.4, bounce: 0.2)) { dispatcher.listOpen = false }
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 11, weight: .bold))
                        .frame(width: 24, height: 24)
                        .background(.primary.opacity(0.07), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Спрятать список задач")
                .accessibilityLabel("Спрятать список задач")
            }
            if dispatcher.tasks.isEmpty {
                Text("Задач пока нет. Их раздаёт диспетчер командой\nClaudeStatusAvatar dispatch --role kodzilla --project <проект> --task \"…\"\nили любая сессия Claude Code со скиллом masquerade-dispatch.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(dispatcher.tasks.prefix(25)) { t in
                            TaskRow(task: t, role: agent.role(t.role), roleName: dispatcher.roleName(t),
                                    activity: dispatcher.activity(of: t)) {
                                dispatcher.openChat(for: t)
                            }
                        }
                    }
                }
                .frame(maxHeight: 330)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(width: AgentPanel.width, alignment: .leading)
    }

    private var counts: String {
        var s = "работают \(dispatcher.working)"
        if dispatcher.waiting > 0 { s += " · ждут клика \(dispatcher.waiting)" }
        if dispatcher.queuedCount > 0 { s += " · в очереди \(dispatcher.queuedCount)" }
        return s + " · задач \(dispatcher.tasks.count)"
    }
}

/// One task: who took it, on which project, when; what it says; how it went.
struct TaskRow: View {
    let task: DispatchTask
    let role: AgentRole
    let roleName: String
    let activity: String?
    let open: () -> Void

    var body: some View {
        let color = Color(hex: role.color) ?? .accentColor
        Button(action: open) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: role.symbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(color)
                    .frame(width: 22, height: 22)
                    .background(color.opacity(0.15), in: Circle())
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Text(roleName).font(.system(size: 11.5, weight: .semibold))
                        Text("· \(task.project)").font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                        Spacer(minLength: 4)
                        Text(DispatchReport.time(task.createdAt)).font(.system(size: 10.5)).foregroundStyle(.secondary)
                    }
                    Text(task.task)
                        .font(.system(size: 11.5))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        StatusChip(status: task.status, waiting: activity?.hasPrefix("ждёт") == true)
                        if let note {
                            Text(note)
                                .font(.system(size: 10.5))
                                .foregroundStyle(task.status == .failed || task.status == .rejected ? AnyShapeStyle(Color.red.opacity(0.85))
                                                                                                    : AnyShapeStyle(.secondary))
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(task.conversation == nil)
        .help(help)
        .accessibilityLabel("\(roleName), \(task.project): \(DispatchReport.statusWord(task.status))")
    }

    private var note: String? {
        switch task.status {
        case .running: return activity
        case .done: return task.summary
        case .failed, .rejected: return task.error
        case .queued: return "ждёт свободного агента"
        }
    }

    private var help: String {
        var lines = ["\(task.id) · \(roleName) · \(task.project)", task.task]
        if let s = task.summary, task.status == .done { lines.append("Итог: \(s)") }
        if task.conversation != nil { lines.append("Клик: открыть чат агента") }
        return lines.joined(separator: "\n")
    }
}

struct StatusChip: View {
    let status: DispatchTask.Status
    let waiting: Bool

    var body: some View {
        let (text, color): (String, Color) = {
            switch status {
            case .queued: return ("в очереди", .secondary)
            case .running: return waiting ? ("ждёт клика", .orange) : ("работает", .blue)
            case .done: return ("готово", .green)
            case .failed: return ("ошибка", .red)
            case .rejected: return ("не принята", .red)
            }
        }()
        Text(text)
            .font(.system(size: 9.5, weight: .bold, design: .rounded))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
            .fixedSize()
    }
}

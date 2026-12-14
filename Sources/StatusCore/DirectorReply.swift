import Foundation

// The way back to whoever gave a task through "Директор Маскарада, задача".
// The UserPromptSubmit hook puts the tasks into the inbox and remembers them
// for that session (`director-replies/<session>.json`). When the session then
// tries to end its turn, the Stop hook (`csa-hook --director-wait N`) waits
// for those tasks and, once they are finished or one needs a click in the
// overlay, blocks the stop with their results as the reason: Claude Code
// continues the turn and the session passes the results on to the sender.
// No tool call and no permission prompt in the Director session is needed.
//
// One hook run waits at most N seconds (under the hook's timeout); if the
// agents are still working then, the session is told to end its turn again
// and the next Stop waits on. One turn is held for at most `defaultMaxHold`.

public enum DirectorReply {
    /// What the hook keeps per Director session.
    public struct Memory: Codable, Equatable, Sendable {
        /// Tasks this session gave, oldest first.
        public var tasks: [String] = []
        /// Task id -> what the session was already told: "final",
        /// "wait:<the request>", "offline"; "gone" when its record is no
        /// longer on disk (cleaned up after 30 days, or set aside unread).
        public var told: [String: String] = [:]
        /// When the current turn started waiting.
        public var holdingSince: Date?
        /// The session was told something in this turn: let the turn end.
        public var quiet = false

        public init(tasks: [String] = [], told: [String: String] = [:], holdingSince: Date? = nil, quiet: Bool = false) {
            self.tasks = tasks
            self.told = told
            self.holdingSince = holdingSince
            self.quiet = quiet
        }
    }

    /// Where one task stands, from the Director's side.
    public enum State: Equatable, Sendable {
        /// Done, failed or rejected.
        case final
        /// Its agent waits for a click in the overlay; what for.
        case waiting(String)
        /// The overlay is not running, so nothing moves.
        case offline
        /// Queued or working; what it does now.
        case active(String?)
    }

    public enum Decision: Equatable, Sendable {
        /// Nothing (new) to tell: the turn may end.
        case none
        /// Agents are still working: check again.
        case wait
        /// Block the stop with this text; keep this memory.
        case tell(String, Memory)
    }

    /// One turn is held for at most this long; then the session says the
    /// task still runs, and its next turn waits again.
    public static let defaultMaxHold: TimeInterval = 2 * 3600

    // MARK: - Memory on disk

    public static func memoryFile(_ session: String, paths: Paths) -> URL {
        paths.supportDir.appendingPathComponent("director-replies")
            .appendingPathComponent(Paths.safeFileName(session) + ".json")
    }

    public static func loadMemory(_ session: String, paths: Paths) -> Memory? {
        guard let data = try? Data(contentsOf: memoryFile(session, paths: paths)) else { return nil }
        return try? DispatchFiles.decoder.decode(Memory.self, from: data)
    }

    public static func saveMemory(_ m: Memory, session: String, paths: Paths) {
        try? DispatchFiles.writeAtomically(m, to: memoryFile(session, paths: paths))
    }

    /// The session needs to hear nothing more about this task.
    static func closed(_ mark: String?) -> Bool { mark == "final" || mark == "gone" }

    /// Called when the Director session gives tasks: its Stop hook follows them.
    public static func remember(_ ids: [String], session: String, paths: Paths, now: Date = Date()) {
        guard !ids.isEmpty, !session.isEmpty else { return }
        pruneMemories(paths: paths, now: now)
        var m = loadMemory(session, paths: paths) ?? Memory()
        for id in ids where !m.tasks.contains(id) { m.tasks.append(id) }
        // Kept small: the newest 100 tasks are plenty for one chat.
        if m.tasks.count > 100 {
            let gone = m.tasks.prefix(m.tasks.count - 100)
            m.tasks.removeFirst(gone.count)
            for id in gone { m.told[id] = nil }
        }
        saveMemory(m, session: session, paths: paths)
    }

    /// Sessions not heard from in 30 days, like the task records.
    static func pruneMemories(paths: Paths, now: Date) {
        let dir = paths.supportDir.appendingPathComponent("director-replies")
        let fm = FileManager.default
        for url in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            if let d = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
               now.timeIntervalSince(d) > 30 * 24 * 3600 {
                try? fm.removeItem(at: url)
            }
        }
    }

    // MARK: - Deciding

    public static func state(of t: DispatchTask, agents: AgentStatusFile?, overlayRunning: Bool) -> State {
        if t.isFinished { return .final }
        guard overlayRunning else { return .offline }
        let entry = agents?.agents.first { $0.taskId == t.id }
        if t.status == .running, let e = entry, e.state == .waiting {
            return .waiting(e.waitingFor ?? e.activity ?? "разрешение")
        }
        if t.status == .running { return .active(entry?.activity) }
        return .active(agents?.queued.contains(t.id) == true ? "ждёт свободного агента" : "в очереди оверлея")
    }

    /// What to do now with this session's tasks, in a turn that was told
    /// nothing yet. Finished tasks are told together, when none is left
    /// working; a click or the overlay being down is told at once, with how
    /// the rest stand. A click already told is said again only when nothing
    /// else is going on (the sender asked how it goes).
    public static func decide(tasks: [DispatchTask], agents: AgentStatusFile?, overlayRunning: Bool, memory: Memory,
                              now: Date, maxHold: TimeInterval = defaultMaxHold,
                              roleNames: [String: String] = [:]) -> Decision {
        var states: [String: State] = [:]
        var news: [String] = [], working: [String] = [], late: [String] = [], parked: [String] = []
        let overdue = memory.holdingSince.map { now.timeIntervalSince($0) >= maxHold } ?? false
        var waitMarks: [String: String] = [:]
        for t in tasks {
            let told = memory.told[t.id]
            if closed(told) { continue }
            let s = state(of: t, agents: agents, overlayRunning: overlayRunning)
            states[t.id] = s
            switch s {
            case .final: news.append(t.id)
            case .waiting(let what):
                // The request's id where the overlay gives it: the same action asked again is news.
                let mark = "wait:" + (agents?.agents.first { $0.taskId == t.id }?.waitingId ?? what)
                waitMarks[t.id] = mark
                if told == mark { parked.append(t.id) } else { news.append(t.id) }
            case .offline: if told == "offline" { parked.append(t.id) } else { news.append(t.id) }
            case .active: if overdue { late.append(t.id) } else { working.append(t.id) }
            }
        }
        let urgent = news.contains { states[$0] != .final }
        if news.isEmpty && late.isEmpty {
            if !working.isEmpty { return .wait }
            if parked.isEmpty { return .none }
        } else if !urgent && late.isEmpty && !working.isEmpty {
            return .wait
        }
        var m = memory
        for id in news {
            switch states[id] {
            case .final?: m.told[id] = "final"
            case .waiting?: m.told[id] = waitMarks[id]
            case .offline?: m.told[id] = "offline"
            default: break
            }
        }
        // Told once a turn: the session passes it on and the turn ends.
        // Tasks still working are waited for in its next turn.
        m.quiet = true
        let items = tasks.compactMap { t in states[t.id].map { (t, $0) } }
        return .tell(report(items, agents: agents, now: now, roleNames: roleNames, holdingSince: memory.holdingSince), m)
    }

    /// Context for any other message in a Director session while some of its
    /// tasks were not reported to the end: the hook answers at the end of the
    /// turn, the session need not (and cannot, without a permission) ask.
    public static func pendingContext(_ m: Memory) -> String? {
        let open = m.tasks.filter { !closed(m.told[$0]) }
        guard !open.isEmpty else { return nil }
        return """
        [Claude Status Avatar] Tasks this chat gave to the overlay's agents are not all reported yet: \
        \(open.joined(separator: ", ")). Do not check on them with tools: the dispatch commands need a permission nobody \
        can give here. Answer the message as usual and end your turn; the csa-hook then tells you how these tasks stand \
        (waiting for them while they work) and how to pass that on.
        """
    }

    // MARK: - The text for the session

    public static func report(_ items: [(DispatchTask, State)], agents: AgentStatusFile?, now: Date,
                              roleNames: [String: String], holdingSince: Date?) -> String {
        var s = """
        [Claude Status Avatar] Results from the overlay's agents for the tasks this chat gave. Reply to the sender in \
        Russian, for each task in this order: its id, who did it and the status; a short report in 2-4 sentences taken \
        from the agent's answer; then what was not checked or was left open, from the agent's answer (if the answer \
        says nothing about that, write «агент не написал»). For a task that waits for a click, say what it waits for: \
        only the person at the Mac can click «Разрешить» in the overlay. Pass on only what is below: run no tools, \
        read no files, add no advice of your own.
        """
        for (t, st) in items {
            s += "\n\n### " + head(t, st, now: now, roleNames: roleNames, holdingSince: holdingSince)
            s += "\nЗадача: " + DispatchSummary.cut(DispatchPlanner.withoutFooter(t.task).trimmingCharacters(in: .whitespacesAndNewlines), 400)
            let entry = agents?.agents.first { $0.taskId == t.id }
            if let b = entry?.branch { s += "\nВетка: \(b)" }
            switch st {
            case .final:
                if let e = t.error, t.status != .done { s += "\nОшибка: " + DispatchSummary.cut(e, 600) }
                if let a = t.answer?.trimmingCharacters(in: .whitespacesAndNewlines), !a.isEmpty {
                    s += "\nОтвет агента:\n" + clip(a, 6000)
                } else if t.status == .done {
                    s += "\nОтвет агента: пустой."
                }
            case .waiting(let what):
                s += "\nЖдёт клика в оверлее: " + DispatchSummary.cut(what, 500)
                s += "\nЭтот ход закончится. Когда на Маке нажмут «Разрешить» и агент закончит, итог придёт в следующем ходе "
                    + "этой сессии (любое сообщение сюда) или по `dispatch --result \(t.id)`."
            case .offline where t.status == .running:
                s += "\nОверлей на Маке остановился, пока агент работал над задачей: ход агента прервался. "
                    + "Когда оверлей запустится, он отметит задачу прерванной, ответ агента, если был, останется в его чате."
            case .offline:
                s += "\nОверлей на Маке не запущен: задача ждёт в inbox и уйдёт агенту, когда он запустится. "
                    + "Итог придёт в следующем ходе этой сессии после этого."
            case .active(let doing):
                if let doing { s += "\nСейчас: " + DispatchSummary.cut(doing, 300) }
                s += "\nИтог придёт в следующем ходе этой сессии (любое сообщение сюда) или по `dispatch --result \(t.id)`."
            }
        }
        return s
    }

    /// The reason for a stop while the agents still work: end the turn, the
    /// hook waits again.
    public static func stillWorking(_ tasks: [DispatchTask], agents: AgentStatusFile?, overlayRunning: Bool, now: Date,
                                    roleNames: [String: String]) -> String {
        let lines = tasks.compactMap { t -> String? in
            let st = state(of: t, agents: agents, overlayRunning: overlayRunning)
            guard case .active(let doing) = st else { return nil }
            return "- " + who(t, roleNames: roleNames) + (doing.map { ", сейчас: " + DispatchSummary.cut($0, 160) } ?? "")
        }
        return """
        [Claude Status Avatar] The overlay's agents are still working on this chat's tasks:
        \(lines.joined(separator: "\n"))
        The csa-hook keeps this turn open and waits again as soon as you stop. Reply with exactly «Агенты ещё работают, жду.» \
        and nothing else, and run no tools.
        """
    }

    static func who(_ t: DispatchTask, roleNames: [String: String]) -> String {
        let name = roleNames[t.role] ?? t.role
        let n = (t.instance ?? 1) > 1 ? " \(t.instance!)" : ""
        return "\(t.id) · \(name)\(n) · \(t.project.isEmpty ? (t.folder as NSString).lastPathComponent : t.project)"
    }

    static func head(_ t: DispatchTask, _ st: State, now: Date, roleNames: [String: String], holdingSince: Date?) -> String {
        let status: String
        switch st {
        case .final:
            let took = t.startedAt.flatMap { s in t.finishedAt.map { duration($0.timeIntervalSince(s)) } }
            switch t.status {
            case .done: status = "готово" + (took.map { " за \($0)" } ?? "")
            case .rejected: status = "не принята"
            default: status = "ошибка" + (took.map { " через \($0)" } ?? "")
            }
        case .waiting: status = "ждёт клика в оверлее"
        case .offline: status = t.status == .running ? "оверлей остановился" : "ждёт запуска оверлея"
        case .active:
            status = "ещё работает" + ((t.startedAt ?? holdingSince).map { " \(duration(now.timeIntervalSince($0)))" } ?? "")
        }
        return who(t, roleNames: roleNames) + " · " + status
    }

    /// "40 с", "14 мин", "2 ч 5 мин".
    public static func duration(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds.rounded()))
        if s < 60 { return "\(s) с" }
        let m = s / 60
        if m < 60 { return "\(m) мин" }
        return m % 60 == 0 ? "\(m / 60) ч" : "\(m / 60) ч \(m % 60) мин"
    }

    /// The first `limit` characters, cut at a line where it can be.
    static func clip(_ s: String, _ limit: Int) -> String {
        guard s.count > limit else { return s }
        let head = String(s.prefix(limit))
        let atLine = head.range(of: "\n", options: .backwards).map { String(head[..<$0.lowerBound]) } ?? head
        return atLine + "\n[…ответ обрезан, целиком: `dispatch --result`]"
    }

    // MARK: - The Stop hook

    /// Run by the Stop hook: waits up to `budget` seconds for this session's
    /// tasks and returns the reason to block the stop with, or nil to let the
    /// turn end. Sessions that gave no task return at once.
    /// `stopHookActive`: Claude Code is already continuing because of a Stop
    /// hook, so this is the same turn. `alive`: false once Claude Code has
    /// given up on the hook (its shell is gone); then nothing is marked told,
    /// since nobody hears it.
    public static func hold(session: String, stopHookActive: Bool, budget: TimeInterval, paths: Paths,
                            roleNames: [String: String] = [:], maxHold: TimeInterval = defaultMaxHold,
                            poll: TimeInterval = 2, overlayRunning: () -> Bool, alive: () -> Bool = { true },
                            now: () -> Date = Date.init,
                            sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) -> String? {
        guard var memory = loadMemory(session, paths: paths) else { return nil }
        let start = now()
        let before = memory
        var abandoned = false
        defer {
            if !abandoned && memory != before {
                // Read again: a message in the session may have added tasks while this one waited.
                var disk = loadMemory(session, paths: paths) ?? memory
                for (id, mark) in memory.told where before.told[id] != mark { disk.told[id] = mark }
                disk.quiet = memory.quiet
                disk.holdingSince = memory.holdingSince
                saveMemory(disk, session: session, paths: paths)
            }
        }
        if !stopHookActive {
            // A new turn: wait afresh.
            memory.quiet = false
            memory.holdingSince = nil
        }
        if memory.quiet { return nil }
        let ids = memory.tasks.filter { !closed(memory.told[$0]) }
        guard !ids.isEmpty else { return nil }
        if memory.holdingSince == nil { memory.holdingSince = start }
        while true {
            guard alive() else {
                abandoned = true
                return nil
            }
            var tasks: [DispatchTask] = []
            for id in ids {
                // The inbox file goes only after its record is written, so a task is never in neither.
                if let t = DispatchFiles.find(id, paths: paths) { tasks.append(t) } else { memory.told[id] = "gone" }
            }
            let agents = DispatchFiles.loadAgents(paths)
            let running = overlayRunning()
            switch decide(tasks: tasks, agents: agents, overlayRunning: running, memory: memory, now: now(),
                          maxHold: maxHold, roleNames: roleNames) {
            case .none:
                return nil
            case .tell(let text, let m):
                memory = m
                return text
            case .wait:
                if now().timeIntervalSince(start) + poll > budget {
                    return stillWorking(tasks, agents: agents, overlayRunning: running, now: now(), roleNames: roleNames)
                }
                sleep(poll)
            }
        }
    }
}

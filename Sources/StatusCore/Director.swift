import Foundation

// "Директор Маскарада, задача": how Claude in another chat gives work to the
// overlay's agents. It can reach this Mac only by a message into a Remote
// Control session; `csa-hook` reads every prompt (UserPromptSubmit), and a
// prompt in this form goes into the overlay's inbox before the model even
// sees it. The session only tells the sender the ids. The form:
//
//     Директор Маскарада, задача
//     роль: kodzilla
//     папка: ~/code/shop
//     новый диалог: да            (optional)
//     задача: Почини падающий тест в CartTests.
//     Можно в несколько строк.
//     ---
//     роль: pridira
//     ...
//
// Keys also in English (role, folder, project, new, task). `задача` takes
// the rest of its block. Blocks are split by a line of dashes.

public enum DirectorMessage {
    public struct Item: Equatable, Sendable {
        public var role: String
        /// A folder path (`~` allowed) or a project name from config.json.
        public var folder: String
        public var task: String
        public var newDialog: Bool

        public init(role: String, folder: String, task: String, newDialog: Bool = false) {
            self.role = role
            self.folder = folder
            self.task = task
            self.newDialog = newDialog
        }
    }

    public struct Parsed: Equatable, Sendable {
        public var items: [Item]
        /// Blocks that could not be read, in words for the sender.
        public var problems: [String]
    }

    /// The first line of a message for the Director.
    public static func isAddressed(_ text: String) -> Bool {
        guard let first = text.components(separatedBy: .newlines).first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
        else { return false }
        return first.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("директор маскарада")
    }

    /// The tasks in a message for the Director; nil when the message is not
    /// one, or is a task the overlay itself handed to an agent (that one ends
    /// with the dispatcher's footer and must not go round again).
    public static func parse(_ text: String) -> Parsed? {
        let t = text.replacingOccurrences(of: "\r\n", with: "\n")
        guard isAddressed(t), !t.contains(DispatchPlanner.footerMark) else { return nil }
        var lines = t.components(separatedBy: "\n")
        // Drop the address line; whatever follows it on that line ("…, задача") is not a field.
        if let i = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) { lines.removeSubrange(0...i) }
        var blocks: [[String]] = [[]]
        for line in lines {
            if line.trimmingCharacters(in: .whitespaces).range(of: #"^-{3,}$"#, options: .regularExpression) != nil {
                blocks.append([])
            } else {
                blocks[blocks.count - 1].append(line)
            }
        }
        var items: [Item] = []
        var problems: [String] = []
        for (n, block) in blocks.enumerated() where block.contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
            switch item(block) {
            case .success(let it): items.append(it)
            case .failure(let e): problems.append(blocks.count > 1 ? "блок \(n + 1): \(e.message)" : e.message)
            }
        }
        if items.isEmpty && problems.isEmpty {
            problems.append("нет ни одной задачи: нужны строки «роль:», «папка:» и «задача:»")
        }
        return Parsed(items: items, problems: problems)
    }

    enum Key { case role, folder, task, new }

    static func key(_ s: String) -> Key? {
        switch s.trimmingCharacters(in: .whitespaces).lowercased() {
        case "роль", "role", "агент", "agent": return .role
        case "папка", "folder", "проект", "project", "path": return .folder
        case "задача", "task", "текст", "text": return .task
        case "новый диалог", "new", "new dialog", "новый": return .new
        default: return nil
        }
    }

    static func yes(_ s: String) -> Bool {
        ["да", "yes", "true", "1", "y", "д"].contains(s.trimmingCharacters(in: .whitespaces).lowercased())
    }

    static func item(_ block: [String]) -> Result<Item, DispatchError> {
        var role = "", folder = "", newDialog = false
        var taskLines: [String]?
        for line in block {
            if var rest = taskLines {
                // "новый диалог: да" may come after the text too.
                if let (k, v) = field(line), k == .new { newDialog = yes(v); continue }
                rest.append(line)
                taskLines = rest
                continue
            }
            guard let (k, v) = field(line) else { continue }
            switch k {
            case .role: role = v
            case .folder: folder = v
            case .new: newDialog = yes(v)
            case .task: taskLines = [v]
            }
        }
        let task = (taskLines ?? []).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if role.isEmpty { return .failure(DispatchError("нет строки «роль:»")) }
        if folder.isEmpty { return .failure(DispatchError("нет строки «папка:»")) }
        if task.isEmpty { return .failure(DispatchError("нет текста после «задача:»")) }
        return .success(Item(role: role, folder: folder, task: task, newDialog: newDialog))
    }

    /// "роль: kodzilla" -> (.role, "kodzilla"); markdown bullets and bold are fine.
    static func field(_ line: String) -> (Key, String)? {
        var l = line.trimmingCharacters(in: .whitespaces)
        l = l.replacingOccurrences(of: #"^([-*•]\s+)"#, with: "", options: .regularExpression)
        l = l.replacingOccurrences(of: "**", with: "")
        guard let colon = l.firstIndex(where: { $0 == ":" || $0 == "：" }),
              let k = key(String(l[..<colon])) else { return nil }
        let v = String(l[l.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: "`"))
        return (k, v)
    }

    // MARK: - Into the inbox

    /// What the hook does with a parsed message: checks each task, puts the
    /// good ones into `inbox/` in the short form (the overlay works out the
    /// project), and returns the lines the Director session tells the sender.
    /// `projects`: the project names in config.json; a folder given by name
    /// must be one of them (nil: not checked).
    /// `replyTo`: the Director session; its Stop hook waits for these tasks
    /// and hands their results to it (`DirectorReply`).
    public static func enqueue(_ parsed: Parsed, roles: [AgentRole], projects: [String]? = nil, paths: Paths,
                               replyTo: String? = nil, home: String = NSHomeDirectory(), now: Date = Date(),
                               isDirectory: (String) -> Bool = DispatchCLI.isDirectory) -> [String] {
        var out = parsed.problems.map { "не принято: \($0)" }
        var given: [String] = []
        defer { if let replyTo { DirectorReply.remember(given, session: replyTo, paths: paths) } }
        for (i, it) in parsed.items.enumerated() {
            var role = it.role
            if !roles.isEmpty {
                guard let r = DispatchCLI.resolveRole(it.role, roles: roles) else {
                    out.append("не принято: роли «\(it.role)» нет. Есть: \(roles.map(\.id).joined(separator: ", "))")
                    continue
                }
                role = r.id
            }
            let looksLikePath = it.folder.hasPrefix("/") || it.folder.hasPrefix("~") || it.folder.contains("/")
            // A relative path is from the home folder, as the overlay reads it.
            var full = Aggregator.normalize(it.folder, home: home)
            if looksLikePath && !full.hasPrefix("/") { full = (home as NSString).appendingPathComponent(full) }
            if looksLikePath && !isDirectory(full) {
                out.append("не принято: папки \(it.folder) нет")
                continue
            }
            if !looksLikePath, let projects, !projects.contains(where: { $0.lowercased() == it.folder.lowercased() }) {
                out.append("не принято: проекта «\(it.folder)» нет в config.json"
                    + (projects.isEmpty ? "" : ". Есть: \(projects.joined(separator: ", "))")
                    + ". Можно указать путь к папке.")
                continue
            }
            let id = DispatchNames.newTaskID(now: now.addingTimeInterval(Double(i)))
            var t = DispatchTask(id: id, role: role, project: "", folder: looksLikePath ? full : "",
                                 task: it.task, newDialog: it.newDialog, source: "director", createdAt: now)
            if !looksLikePath { t.project = it.folder }
            t.replyTo = replyTo
            do {
                try DispatchFiles.enqueue(t, paths: paths)
                given.append(id)
                out.append("\(id): \(role) · \(it.folder) · в очереди оверлея")
            } catch {
                out.append("не принято: не записалось в inbox (\(error.localizedDescription))")
            }
        }
        return out
    }

    /// The context the Director session gets with the message. `holds`: the
    /// Stop hook is installed to wait for the results (`--director-wait`), so
    /// the turn goes on until the agents finish or need a click.
    public static func context(lines: [String], cli: String, overlayRunning: Bool, holds: Bool = false) -> String {
        var s = """
        [Claude Status Avatar] This message is a task for the overlay's agents. The csa-hook has already put it into the \
        overlay's inbox; the overlay starts the agents and shows them on tiles. Do not do the task yourself, do not read or \
        change any files. Reply to the sender with exactly these lines and nothing else:

        """
        s += lines.map { "- \($0)" }.joined(separator: "\n")
        if !overlayRunning {
            s += "\n- оверлей сейчас не запущен: задачи подождут в inbox и уйдут агентам, когда он запустится"
        }
        let accepted = lines.contains { !$0.hasPrefix("не принято") }
        if holds && accepted {
            s += """


            Then end your turn. The csa-hook keeps this turn open until the agents finish or need a click in the overlay, \
            and then tells you their results: pass those on to the sender the way it asks.
            """
        }
        s += """


        If the sender later asks how it goes: `"\(cli)" dispatch --status`, the answer: `"\(cli)" dispatch --result <id>`.
        """
        return s
    }
}

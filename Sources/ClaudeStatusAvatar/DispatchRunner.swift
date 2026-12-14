import Darwin
import Foundation
import StatusCore

/// `ClaudeStatusAvatar dispatch …`: runs without a window and exits. It never
/// talks to the app directly: a task goes into `inbox/` (the overlay picks it
/// up), statuses and answers are read from `agents.json` and `tasks/`.
/// Usage and exit codes: `DispatchCLI.usage`.
@MainActor
enum DispatchRunner {
    static func run(_ args: [String]) -> Int32 {
        let paths = Paths.default
        do {
            switch try DispatchCLI.parse(args) {
            case .help:
                print(DispatchCLI.usage)
                return 0
            case .status(let json):
                return status(paths: paths, json: json)
            case let .result(id, wait, json):
                return result(id, wait: wait, json: json, paths: paths)
            case let .dispatch(role, project, task, newDialog, wait, json):
                let id = try dispatch(role: role, project: project, task: task, newDialog: newDialog, json: json, paths: paths)
                guard let wait else { return 0 }
                return result(id, wait: wait, json: json, paths: paths)
            }
        } catch let e as DispatchError {
            err("dispatch: \(e.message)")
            if e.code == 2 { err("Справка: ClaudeStatusAvatar dispatch --help") }
            return e.code
        } catch {
            err("dispatch: \(error.localizedDescription)")
            return 1
        }
    }

    // MARK: - dispatch

    /// Checks the role and the project, adds a new folder to config.json,
    /// puts the task into `inbox/`; returns its id.
    static func dispatch(role roleArg: String, project projectArg: String, task rawTask: String, newDialog: Bool,
                         json: Bool, paths: Paths) throws -> String {
        let roles = AgentRoles.load(from: AgentBridge.roleDirs(paths: paths))
        guard let role = DispatchCLI.resolveRole(roleArg, roles: roles) else {
            throw DispatchError("роли «\(roleArg)» нет. Есть: \(roles.map(\.id).joined(separator: ", ")).")
        }
        var text = rawTask
        if text == "-" {
            text = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw DispatchError("пустая задача") }
        if text.hasPrefix("/"), SlashInput.action(for: text) != .send {
            throw DispatchError("«\(text.prefix(30))» команда самого чата (/clear, /model, /mode), а не задача")
        }

        let file = paths.configFile
        let exists = FileManager.default.fileExists(atPath: file.path)
        guard let config = exists ? AppConfig.load(from: file) : AppConfig(projects: []) else {
            throw DispatchError("\(file.path) не читается как config.json: поправь его, задача не отдана", code: 1)
        }
        let warp = SessionLauncher().warpConfigs(fresh: true)
        let project = try DispatchCLI.resolveProject(projectArg, config: config, warpConfigs: warp,
                                                     cwd: FileManager.default.currentDirectoryPath)
        if project.added {
            try ConfigFile.save(project.config, paths: paths, reason: "dispatch added folder: \(Copy.tilde(project.folder))")
            err("Папка \(Copy.tilde(project.folder)) добавлена в config.json проектом «\(project.name)».")
        }

        let task = DispatchTask(id: DispatchNames.newTaskID(), role: role.id, project: project.name, folder: project.folder,
                                task: text, newDialog: newDialog)
        try DispatchFiles.enqueue(task, paths: paths)

        if json {
            print(String(decoding: try DispatchFiles.encoder.encode(task), as: UTF8.self))
        } else {
            print(task.id)
        }
        err("Задача \(task.id): \(role.name) · \(project.name) (\(Copy.tilde(project.folder))).")
        if overlayPID(paths) == nil {
            err("Оверлей не запущен: задача ждёт в inbox и уйдёт агенту, когда он запустится. Запуск: open \"\(appPath)\"")
        } else {
            err("Ответ: ClaudeStatusAvatar dispatch --result \(task.id) [--wait]")
        }
        return task.id
    }

    // MARK: - --status

    static func status(paths: Paths, json: Bool) -> Int32 {
        let agents = DispatchFiles.loadAgents(paths)
        let running = overlayPID(paths) != nil
        var tasks = DispatchFiles.allTasks(paths)
        // Not taken yet: still in the inbox.
        let inbox = DispatchFiles.inbox(paths).compactMap(DispatchFiles.load).filter { t in !tasks.contains { $0.id == t.id } }
        tasks = (inbox + tasks).sorted { $0.createdAt > $1.createdAt }
        if json {
            struct Out: Encodable {
                var overlayRunning: Bool
                var pid: Int32?
                var updatedAt: Date?
                var agents: [AgentStatusEntry]
                var queued: [String]
                var tasks: [DispatchTask]
            }
            let out = Out(overlayRunning: running, pid: running ? agents?.pid : nil, updatedAt: agents?.updatedAt,
                          agents: agents?.agents ?? [], queued: agents?.queued ?? [], tasks: Array(tasks.prefix(30)))
            if let data = try? DispatchFiles.encoder.encode(out) { print(String(decoding: data, as: UTF8.self)) }
            return 0
        }
        let roles = AgentRoles.load(from: AgentBridge.roleDirs(paths: paths))
        print(DispatchReport.status(agents: agents, overlayRunning: running, tasks: tasks,
                                    roleNames: Dictionary(uniqueKeysWithValues: roles.map { ($0.id, $0.name) })))
        return 0
    }

    // MARK: - --result

    /// The answer of a task (or the last one of an agent). With `wait`, polls
    /// until it is there or the time is up.
    static func result(_ id: String, wait: TimeInterval?, json: Bool, paths: Paths) -> Int32 {
        let deadline = Date().addingTimeInterval(wait ?? 0)
        var told = false
        while true {
            let task = DispatchFiles.find(id, paths: paths)
            let file = DispatchFiles.loadAgents(paths)
            let lookup = DispatchReport.lookup(id, task: task, agents: file?.agents ?? [])
            switch lookup {
            case .none:
                err("dispatch: нет задачи или агента «\(id)». Список: ClaudeStatusAvatar dispatch --status")
                return 1
            case .task(let t) where t.isFinished:
                return printResult(t, json: json)
            case .agent(let a) where a.state == .done || a.state == .idle:
                if json {
                    print(String(decoding: (try? DispatchFiles.encoder.encode(a)) ?? Data(), as: UTF8.self))
                } else if let answer = a.lastAnswer {
                    err("\(a.label) · \(a.project): последний ответ\(a.finishedAt.map { " (\(DispatchReport.time($0)))" } ?? "").")
                    print(answer)
                } else {
                    err("\(a.label) · \(a.project): ответов ещё нет.")
                    return 3
                }
                return 0
            default:
                break
            }
            // Not finished.
            let running = overlayPID(paths) != nil
            if Date() < deadline && (running || !told) {
                if !told {
                    err(progress(lookup, file: file, overlayRunning: running) + " Жду ответа…")
                    told = true
                }
                if !running {
                    err("Оверлей не запущен, ждать нечего. Запуск: open \"\(appPath)\"")
                    return 3
                }
                Thread.sleep(forTimeInterval: 1)
                continue
            }
            if json, case .task(let t) = lookup {
                print(String(decoding: (try? DispatchFiles.encoder.encode(t)) ?? Data(), as: UTF8.self))
            } else if json, case .agent(let a) = lookup {
                print(String(decoding: (try? DispatchFiles.encoder.encode(a)) ?? Data(), as: UTF8.self))
            }
            err(wait == nil ? progress(lookup, file: file, overlayRunning: running)
                            : "Время ожидания вышло. " + progress(lookup, file: file, overlayRunning: running))
            return 3
        }
    }

    private static func printResult(_ t: DispatchTask, json: Bool) -> Int32 {
        if json {
            print(String(decoding: (try? DispatchFiles.encoder.encode(t)) ?? Data(), as: UTF8.self))
            return t.status == .done ? 0 : 1
        }
        let name = AgentRoles.load(from: AgentBridge.roleDirs(paths: .default)).first { $0.id == t.role }?.name ?? t.role
        let who = "\(name)\((t.instance ?? 1) > 1 ? " \(t.instance!)" : "") · \(t.project)"
        switch t.status {
        case .done:
            let took = t.startedAt.flatMap { s in t.finishedAt.map { Int($0.timeIntervalSince(s)) } }
            err("Задача \(t.id) готова (\(who)\(took.map { ", \(duration($0))" } ?? "")).")
            print(t.answer ?? t.summary ?? "(агент закончил без текста)")
            return 0
        default:
            err("Задача \(t.id) (\(who)): \(DispatchReport.statusWord(t.status)): \(t.error ?? "без подробностей").")
            if let a = t.answer, !a.isEmpty { print(a) }
            return 1
        }
    }

    /// One line on where an unfinished task or agent is.
    private static func progress(_ lookup: DispatchReport.Lookup, file: AgentStatusFile?, overlayRunning: Bool) -> String {
        switch lookup {
        case .task(let t):
            if t.status == .queued {
                if file?.queued.contains(t.id) == true { return "Задача \(t.id) ждёт свободного агента роли \(t.role)." }
                return overlayRunning ? "Задача \(t.id) в inbox, оверлей вот-вот её заберёт." : "Задача \(t.id) ждёт в inbox: оверлей не запущен."
            }
            let a = file?.agents.first { $0.taskId == t.id }
            if let a, a.state == .waiting {
                return sentence("Задача \(t.id): \(a.label) ждёт клика в оверлее: \(a.waitingFor ?? a.activity ?? "разрешение")")
            }
            return sentence("Задача \(t.id) выполняется (\(a?.label ?? t.role) · \(t.project))\(a?.activity.map { ", сейчас: \($0)" } ?? "")")
        case .agent(let a):
            if a.state == .waiting { return sentence("\(a.label) · \(a.project) ждёт клика в оверлее: \(a.waitingFor ?? "разрешение")") }
            return sentence("\(a.label) · \(a.project) работает\(a.activity.map { ": \($0)" } ?? "")")
        case .none:
            return ""
        }
    }

    /// A full stop, unless the text already ends in one ("думает…").
    private static func sentence(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        return [".", "…", "!", "?"].contains(where: t.hasSuffix) ? t : t + "."
    }

    private static func duration(_ s: Int) -> String {
        s < 60 ? "\(s) с" : s < 3600 ? "\(s / 60) мин" : "\(s / 3600) ч \(s % 3600 / 60) мин"
    }

    // MARK: - Helpers

    /// The overlay that serves this support folder, if it runs: the pid in
    /// `agents.json`, alive and still this app.
    static func overlayPID(_ paths: Paths) -> Int32? {
        guard let pid = DispatchFiles.loadAgents(paths)?.pid, isOverlay(pid) else { return nil }
        return pid
    }

    /// `pid` is alive and is this app.
    static func isOverlay(_ pid: Int32) -> Bool {
        guard pid > 0, kill(pid, 0) == 0 || errno == EPERM else { return false }
        var buf = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return false }
        return String(cString: buf).hasSuffix("/ClaudeStatusAvatar")
    }

    /// The app this binary belongs to (for "open …"), else the repository's dist/.
    static var appPath: String {
        let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let app = exe.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        if app.pathExtension == "app" { return app.path }
        return AgentBridge.repository.appendingPathComponent("dist/ClaudeStatusAvatar.app").path
    }

    static func err(_ s: String) {
        FileHandle.standardError.write(Data((s + "\n").utf8))
    }
}

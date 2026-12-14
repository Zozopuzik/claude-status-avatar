// Claude Code runs this on every registered hook event with the event JSON on
// stdin. It records the session's state in a file the app watches.
//
// Rules: print nothing to stdout (for UserPromptSubmit and SessionStart, stdout
// is added to Claude's context), never block, always exit 0. Two exceptions,
// both for "Директор Маскарада" (see DirectorMessage and DirectorReply): a
// prompt addressed to it is put into the overlay's inbox here, and the hook
// answers with JSON context that tells the session what to reply; and with
// `--director-wait N` the Stop of that session waits up to N seconds for the
// agents and blocks the stop with their results (install-hooks.sh gives the
// Stop hook a timeout above N).

import Darwin
import Foundation
import StatusCore

let input = FileHandle.standardInput.readDataToEndOfFile()
guard let payload = HookPayload(json: input) else { exit(0) }

let paths = Paths.default
let env = ProcessInfo.processInfo.environment
let now = Date()

/// Parent and short name of `pid`, from the kernel's process table.
func processInfo(_ pid: pid_t) -> (ppid: pid_t, name: String)? {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
    let name = withUnsafePointer(to: info.kp_proc.p_comm) {
        $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN) + 1) { String(cString: $0) }
    }
    return (info.kp_eproc.e_ppid, name)
}

let shells: Set<String> = ["sh", "bash", "zsh", "dash", "fish"]

/// The `claude` process that ran this hook. Preferred: an ancestor listed in
/// Claude Code's registry (`~/.claude/sessions/<pid>.json`) for this very
/// session. A registry entry for another session is skipped: when one claude
/// starts another, the outer one is also our ancestor. Fallback: the nearest
/// ancestor that is not a shell (hooks run as `sh -c ...` under claude).
func findClaudeProcess(sessionId: String) -> (pid: pid_t, entry: RegistryEntry?)? {
    var pid = getppid()
    var firstNonShell: pid_t?
    for _ in 0..<8 {
        guard pid > 1, let info = processInfo(pid) else { break }
        if let entry = RegistryEntry.load(from: paths.registryFile(pid: pid)),
           entry.sessionId == nil || entry.sessionId == sessionId {
            return (pid, entry)
        }
        if firstNonShell == nil, !shells.contains(info.name) { firstNonShell = pid }
        pid = info.ppid
    }
    return firstNonShell.map { ($0, nil) }
}

let found = findClaudeProcess(sessionId: payload.sessionId)
// The registry describes this session; environment variables can be inherited
// from an outer session (a claude started from another claude's shell), so
// they only fill in when there is no registry entry.
let context = HookContext(
    projectDir: env["CLAUDE_PROJECT_DIR"] ?? found?.entry?.cwd,
    claudePid: found?.pid,
    entrypoint: found?.entry?.entrypoint ?? env["CLAUDE_CODE_ENTRYPOINT"],
    remote: found?.entry.map { $0.bridgeSessionId != nil } ?? (env["CLAUDE_CODE_ENVIRONMENT_KIND"] == "bridge"),
    bridgeSessionId: found?.entry?.bridgeSessionId,
    registryStatus: found?.entry.flatMap { $0.sessionId == payload.sessionId ? $0.status : nil }
)

let file = paths.sessionFile(payload.sessionId)
let outcome = HookReducer.apply(payload, to: SessionRecord.load(from: file), context: context, now: now)
switch outcome {
case .write(let record):
    try? record.write(to: file)
case .delete:
    try? FileManager.default.removeItem(at: file)
case .ignore:
    break
}

// One line per event, metadata only (no prompts, no tool input), so it is easy
// to see which sessions fire hooks. Capped at ~256 KB.
if env["CSA_LOG"] != "0" {
    try? FileManager.default.createDirectory(at: paths.supportDir, withIntermediateDirectories: true)
    let fields = [
        ISO8601DateFormatter().string(from: now),
        payload.event,
        payload.sessionId,
        context.entrypoint ?? "-",
        context.remote ? "remote" : "local",
        context.claudePid.map { String($0) } ?? "-",
        payload.toolName ?? payload.notificationType ?? payload.source ?? "-",
        { switch outcome { case .write(let r): return r.state.rawValue; case .delete: return "deleted"; case .ignore: return "ignored" } }(),
    ]
    let line = fields.joined(separator: "\t") + "\n"
    let log = paths.logFile
    if let attrs = try? FileManager.default.attributesOfItem(atPath: log.path),
       let size = attrs[.size] as? Int, size > 256 * 1024 {
        try? FileManager.default.removeItem(at: log)
    }
    if let h = FileHandle(forWritingAtPath: log.path) ?? {
        FileManager.default.createFile(atPath: log.path, contents: nil)
        return FileHandle(forWritingAtPath: log.path)
    }() {
        h.seekToEndOfFile()
        h.write(Data(line.utf8))
        try? h.close()
    }
}

// MARK: - Director

/// `pid` is alive and is the overlay app.
func isOverlay(_ pid: Int32) -> Bool { OverlayProcess.isOverlay(pid) }

/// `--director-wait N`: how long one Stop may wait for the Director's agents.
/// Off inside the overlay's own agents (`CSA_DIRECTOR_WAIT=0` from the app):
/// a held turn there would keep the agent busy and its role's queue stuck.
let directorWait: TimeInterval? = {
    guard env["CSA_DIRECTOR_WAIT"] != "0" else { return nil }
    let args = CommandLine.arguments
    guard let i = args.firstIndex(of: "--director-wait"), i + 1 < args.count,
          let n = TimeInterval(args[i + 1]), n > 0 else { return nil }
    return n
}()

/// <repo>/Sources/csa-hook/main.swift -> <repo>/roles, as in the app.
func roleDirs() -> [URL] {
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return [env["CSA_ROLES_DIR"].map { URL(fileURLWithPath: $0) } ?? repo.appendingPathComponent("roles"),
            paths.supportDir.appendingPathComponent("roles")]
}

func overlayRunning() -> Bool { DispatchFiles.loadAgents(paths).map { isOverlay($0.pid) } ?? false }

func printJSON(_ obj: [String: Any]) {
    if let data = try? JSONSerialization.data(withJSONObject: obj) {
        FileHandle.standardOutput.write(data)
    }
}

/// A message for the Director goes into the inbox; the session is told the ids.
if payload.event == "UserPromptSubmit", env["CSA_DIRECTOR"] != "0",
   let obj = try? JSONSerialization.jsonObject(with: input) as? [String: Any],
   let prompt = obj["prompt"] as? String,
   let parsed = DirectorMessage.parse(prompt) {
    let projects = AppConfig.load(from: paths.configFile).map { $0.projects.map(\.name) }
    let lines = DirectorMessage.enqueue(parsed, roles: AgentRoles.load(from: roleDirs()), projects: projects,
                                        paths: paths, replyTo: directorWait == nil ? nil : payload.sessionId, now: now)
    let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    let cli = exe.deletingLastPathComponent().appendingPathComponent("ClaudeStatusAvatar").path
    printJSON(["hookSpecificOutput": [
        "hookEventName": "UserPromptSubmit",
        "additionalContext": DirectorMessage.context(lines: lines, cli: cli, overlayRunning: overlayRunning(),
                                                     holds: directorWait != nil),
    ]])
} else if payload.event == "UserPromptSubmit", env["CSA_DIRECTOR"] != "0", directorWait != nil,
          let memory = DirectorReply.loadMemory(payload.sessionId, paths: paths),
          let note = DirectorReply.pendingContext(memory) {
    // Another message in a Director session whose tasks are not all reported.
    printJSON(["hookSpecificOutput": ["hookEventName": "UserPromptSubmit", "additionalContext": note]])
}

/// The Director session ends its turn: wait for its agents, then hand it their results.
if payload.event == "Stop", env["CSA_DIRECTOR"] != "0", let budget = directorWait,
   DirectorReply.loadMemory(payload.sessionId, paths: paths) != nil {
    let obj = (try? JSONSerialization.jsonObject(with: input) as? [String: Any]) ?? [:]
    let names = Dictionary(AgentRoles.load(from: roleDirs()).map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
    // Claude Code runs the hook as `sh -c "csa-hook … || true"`; when it gives
    // up on the hook (Esc, timeout) and the shell goes, stop waiting.
    let parent = getppid()
    if let reason = DirectorReply.hold(session: payload.sessionId, stopHookActive: obj["stop_hook_active"] as? Bool ?? false,
                                       budget: budget, paths: paths, roleNames: names, overlayRunning: overlayRunning,
                                       alive: { getppid() == parent }) {
        printJSON(["decision": "block", "reason": reason])
    }
}
exit(0)

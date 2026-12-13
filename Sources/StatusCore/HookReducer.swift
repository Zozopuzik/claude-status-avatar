import Foundation

/// The part of the JSON Claude Code writes to a hook's stdin that we use.
public struct HookPayload: Equatable, Sendable {
    public var sessionId: String
    public var event: String
    public var cwd: String?
    public var toolName: String?
    public var notificationType: String?
    public var message: String?
    /// SessionStart: startup, resume, clear or compact.
    public var source: String?

    public init(sessionId: String, event: String, cwd: String? = nil, toolName: String? = nil,
                notificationType: String? = nil, message: String? = nil, source: String? = nil) {
        self.sessionId = sessionId
        self.event = event
        self.cwd = cwd
        self.toolName = toolName
        self.notificationType = notificationType
        self.message = message
        self.source = source
    }

    public init?(json data: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sid = obj["session_id"] as? String, !sid.isEmpty,
              let event = obj["hook_event_name"] as? String, !event.isEmpty
        else { return nil }
        self.init(sessionId: sid, event: event,
                  cwd: obj["cwd"] as? String,
                  toolName: obj["tool_name"] as? String,
                  notificationType: obj["notification_type"] as? String,
                  message: obj["message"] as? String,
                  source: obj["source"] as? String)
    }
}

/// What the hook process learned about the session from its environment and
/// from Claude Code's session registry.
public struct HookContext: Equatable, Sendable {
    public var projectDir: String?
    public var claudePid: Int32?
    public var entrypoint: String?
    public var remote: Bool
    public var bridgeSessionId: String?
    /// Claude Code's own status for this session from its registry (busy,
    /// idle, waiting), when the hook could read it.
    public var registryStatus: String?

    public init(projectDir: String? = nil, claudePid: Int32? = nil, entrypoint: String? = nil,
                remote: Bool = false, bridgeSessionId: String? = nil, registryStatus: String? = nil) {
        self.projectDir = projectDir
        self.claudePid = claudePid
        self.entrypoint = entrypoint
        self.remote = remote
        self.bridgeSessionId = bridgeSessionId
        self.registryStatus = registryStatus
    }
}

public enum HookOutcome: Equatable, Sendable {
    case write(SessionRecord)
    case delete
    case ignore
}

/// Turns one hook event into the next session record. Pure, so it is tested
/// without Claude Code.
public enum HookReducer {
    /// The hook events the installer registers.
    public static let events = [
        "SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse",
        "PermissionRequest", "Notification", "Stop", "SessionEnd",
    ]

    public static func apply(_ p: HookPayload, to existing: SessionRecord?,
                             context: HookContext, now: Date) -> HookOutcome {
        let current = existing?.state ?? .idle
        var state: SessionState
        var reason: WaitReason? = nil
        var tool: String? = nil

        switch p.event {
        case "SessionEnd":
            return .delete

        case "SessionStart":
            // A compaction can happen in the middle of a turn: keep what we had.
            if p.source == "compact", let existing {
                state = existing.state
                reason = existing.waitReason
                tool = existing.tool
            } else {
                state = .idle
            }

        case "UserPromptSubmit":
            state = .working

        case "PreToolUse":
            switch p.toolName {
            case "AskUserQuestion":
                state = .waiting; reason = .question
            case "ExitPlanMode":
                state = .waiting; reason = .plan
            default:
                state = .working; tool = p.toolName
            }

        case "PostToolUse":
            state = .working

        case "PermissionRequest":
            // Remote-control routes AskUserQuestion and ExitPlanMode through a
            // permission request too; that is still a question or a plan.
            state = .waiting; reason = reasonForPrompt(tool: p.toolName, existing: existing); tool = p.toolName

        case "Notification":
            switch classifyNotification(type: p.notificationType, message: p.message) {
            case .ignore:
                return .ignore
            case .idle:
                // "Waiting for your input" also fires while a question is open;
                // a pending question stays a question, unless Claude Code says
                // nothing is pending any more (the prompt was dismissed with Esc).
                if current == .waiting && context.registryStatus != "idle" {
                    state = .waiting; reason = existing?.waitReason
                } else {
                    state = .idle
                }
            case .waiting(let r):
                state = .waiting
                reason = r == .permission ? reasonForPrompt(tool: nil, existing: existing) : r
            }

        case "Stop":
            // A Stop with no turn running (a repeated Stop, one after an
            // interrupt the registry already noticed) ends nothing: no
            // "done" check mark, no "задача готова".
            // A turn the hooks did not see start (no prompt hook, no tools)
            // still counts when Claude Code says it was busy.
            if let existing, existing.state == .idle, context.registryStatus != "busy" { return .ignore }
            state = .idle

        default:
            return .ignore
        }

        let cwd = context.projectDir ?? existing?.cwd ?? p.cwd ?? ""
        let record = SessionRecord(
            sessionId: p.sessionId,
            cwd: cwd,
            state: state,
            waitReason: state == .waiting ? reason : nil,
            tool: state == .working ? tool : nil,
            lastEvent: p.event,
            updatedAt: now,
            startedAt: existing?.startedAt ?? now,
            claudePid: context.claudePid ?? existing?.claudePid,
            entrypoint: context.entrypoint ?? existing?.entrypoint,
            remote: context.remote || (existing?.remote ?? false),
            bridgeSessionId: context.bridgeSessionId ?? existing?.bridgeSessionId
        )
        return .write(record)
    }

    /// A permission prompt for a question or a plan keeps that reason.
    static func reasonForPrompt(tool: String?, existing: SessionRecord?) -> WaitReason {
        switch tool {
        case "AskUserQuestion": return .question
        case "ExitPlanMode": return .plan
        default: break
        }
        if let existing, existing.state == .waiting,
           let r = existing.waitReason, r == .question || r == .plan {
            return r
        }
        return .permission
    }

    enum NotificationKind: Equatable {
        case idle
        case waiting(WaitReason)
        case ignore
    }

    static func classifyNotification(type: String?, message: String?) -> NotificationKind {
        switch type {
        case "idle_prompt": return .idle
        case "permission_prompt": return .waiting(.permission)
        case "elicitation_dialog": return .waiting(.question)
        case "auth_success": return .ignore
        default: break
        }
        // Older builds send no type, only the text.
        let text = (message ?? "").lowercased()
        if text.contains("waiting for your input") { return .idle }
        if text.contains("permission") { return .waiting(.permission) }
        return .waiting(.other)
    }
}

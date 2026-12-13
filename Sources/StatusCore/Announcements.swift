import Foundation

/// Something worth saying out loud.
public enum Announcement: Equatable, Sendable {
    case waiting(project: String, reason: WaitReason?)
    case finished(project: String)

    public var project: String {
        switch self {
        case .waiting(let p, _), .finished(let p): return p
        }
    }

    /// The Russian phrase the voice reads.
    public var phrase: String {
        switch self {
        case .waiting(let p, let reason):
            switch reason {
            case .question: return "\(p): есть вопрос, нужен твой ответ."
            case .permission: return "\(p): нужно твоё разрешение."
            case .plan: return "\(p): план готов, нужно одобрение."
            case .other, .none: return "\(p): нужен твой ответ."
            }
        case .finished(let p):
            return "\(p): задача готова."
        }
    }
}

/// Watches the sessions between refreshes and reports the moments to announce:
/// a session starts waiting on the user, or a turn ends (a new Stop).
/// The first update only records what is already there, so starting the app
/// does not read out old news.
public struct TransitionTracker: Sendable {
    struct Seen: Equatable, Sendable {
        var state: SessionState
        var waitReason: WaitReason?
        var lastEvent: String
        var updatedAt: Date
    }

    private var seen: [String: Seen] = [:]
    private var primed = false

    public init() {}

    public mutating func update(projects: [ProjectStatus]) -> [Announcement] {
        var result: [Announcement] = []
        var next: [String: Seen] = [:]
        for project in projects {
            var waitingReason: WaitReason?? = nil   // .some(...) once some session starts waiting
            var finished = false
            for s in project.sessions {
                let now = Seen(state: s.state, waitReason: s.waitReason, lastEvent: s.lastEvent, updatedAt: s.updatedAt)
                let before = seen[s.sessionId]
                next[s.sessionId] = now
                guard primed else { continue }

                if s.state == .waiting {
                    if before?.state != .waiting || before?.waitReason != s.waitReason {
                        waitingReason = .some(s.waitReason)
                    }
                } else if s.lastEvent == "Stop", before?.updatedAt != s.updatedAt {
                    finished = true
                }
            }
            let name = project.spokenName
            // A project says one thing per refresh; needing the user beats news.
            if let reason = waitingReason {
                result.append(.waiting(project: name, reason: reason))
            } else if finished {
                result.append(.finished(project: name))
            }
        }
        seen = next
        primed = true
        return result
    }
}

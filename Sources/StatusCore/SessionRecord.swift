import Foundation

/// What one Claude Code session is doing, as far as the avatar cares.
public enum SessionState: String, Codable, Sendable, Comparable {
    case idle
    case working
    case waiting

    /// Higher wins when several sessions share one project avatar.
    var priority: Int {
        switch self {
        case .idle: return 0
        case .working: return 1
        case .waiting: return 2
        }
    }

    public static func < (lhs: SessionState, rhs: SessionState) -> Bool {
        lhs.priority < rhs.priority
    }
}

/// Why a session is waiting on the user.
public enum WaitReason: String, Codable, Sendable {
    case permission
    case question
    case plan
    case other
}

/// One file per session in `Paths.sessionsDir`, written by `csa-hook`.
public struct SessionRecord: Codable, Equatable, Sendable {
    public var sessionId: String
    public var cwd: String
    public var state: SessionState
    public var waitReason: WaitReason?
    /// The tool running right now, while working.
    public var tool: String?
    /// The hook event that produced this record.
    public var lastEvent: String
    public var updatedAt: Date
    public var startedAt: Date
    /// The `claude` process that owns the session, used to drop dead sessions.
    public var claudePid: Int32?
    /// `CLAUDE_CODE_ENTRYPOINT`: cli, sdk-cli, claude-vscode, claude-desktop...
    public var entrypoint: String?
    /// True when the session was spawned by `claude remote-control`.
    public var remote: Bool
    /// `session_...` id on claude.ai, when the session is a remote-control one.
    public var bridgeSessionId: String?

    public init(sessionId: String, cwd: String, state: SessionState, waitReason: WaitReason? = nil,
                tool: String? = nil, lastEvent: String, updatedAt: Date, startedAt: Date,
                claudePid: Int32? = nil, entrypoint: String? = nil, remote: Bool = false,
                bridgeSessionId: String? = nil) {
        self.sessionId = sessionId
        self.cwd = cwd
        self.state = state
        self.waitReason = waitReason
        self.tool = tool
        self.lastEvent = lastEvent
        self.updatedAt = updatedAt
        self.startedAt = startedAt
        self.claudePid = claudePid
        self.entrypoint = entrypoint
        self.remote = remote
        self.bridgeSessionId = bridgeSessionId
    }

    /// claude.ai page of this session, when it is a remote-control one.
    public var webURL: URL? {
        guard let id = bridgeSessionId, id.hasPrefix("session_") else { return nil }
        return URL(string: "https://claude.ai/code/\(id)")
    }

    // MARK: - Disk

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .millisecondsSince1970
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .millisecondsSince1970
        return d
    }()

    public static func load(from url: URL) -> SessionRecord? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? decoder.decode(SessionRecord.self, from: data)
    }

    /// Write to a temp file in the same folder, then rename over the target, so
    /// the app never reads a half-written record.
    public func write(to url: URL) throws {
        let data = try Self.encoder.encode(self)
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(getpid()).tmp")
        try data.write(to: tmp)
        if rename(tmp.path, url.path) != 0 {
            try? FileManager.default.removeItem(at: tmp)
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

import Foundation

/// Where everything lives. Runtime state stays out of the repo, in
/// `~/Library/Application Support/ClaudeStatusAvatar`.
public struct Paths: Sendable {
    public let supportDir: URL
    public let claudeDir: URL

    public init(supportDir: URL, claudeDir: URL) {
        self.supportDir = supportDir
        self.claudeDir = claudeDir
    }

    public static var `default`: Paths {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let env = ProcessInfo.processInfo.environment
        let support = env["CSA_SUPPORT_DIR"].map { URL(fileURLWithPath: $0) }
            ?? home.appendingPathComponent("Library/Application Support/ClaudeStatusAvatar")
        return Paths(supportDir: support, claudeDir: home.appendingPathComponent(".claude"))
    }

    public var sessionsDir: URL { supportDir.appendingPathComponent("sessions") }
    public var configFile: URL { supportDir.appendingPathComponent("config.json") }
    public var logFile: URL { supportDir.appendingPathComponent("hook-events.log") }

    public func sessionFile(_ sessionId: String) -> URL {
        sessionsDir.appendingPathComponent(Self.safeFileName(sessionId) + ".json")
    }

    /// Claude Code's own registry of running sessions, one `<pid>.json` each.
    /// Undocumented, so every read of it is best effort.
    public func registryFile(pid: Int32) -> URL {
        claudeDir.appendingPathComponent("sessions/\(pid).json")
    }

    static func safeFileName(_ s: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        let cleaned = String(s.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        return cleaned.isEmpty ? "unknown" : String(cleaned.prefix(120))
    }
}

/// The fields of `~/.claude/sessions/<pid>.json` the app reads.
public struct RegistryEntry: Decodable, Sendable {
    public let pid: Int32?
    public let sessionId: String?
    public let cwd: String?
    public let entrypoint: String?
    public let bridgeSessionId: String?
    /// What Claude Code's own UI says the session is doing: "busy", "idle" or
    /// "waiting" (then `waitingFor` says on what).
    public let status: String?
    /// "permission prompt", "input needed", "dialog open", ...
    public let waitingFor: String?
    /// Milliseconds since 1970.
    public let statusUpdatedAt: Double?

    public init(pid: Int32? = nil, sessionId: String? = nil, cwd: String? = nil, entrypoint: String? = nil,
                bridgeSessionId: String? = nil, status: String? = nil, waitingFor: String? = nil,
                statusUpdatedAt: Double? = nil) {
        self.pid = pid
        self.sessionId = sessionId
        self.cwd = cwd
        self.entrypoint = entrypoint
        self.bridgeSessionId = bridgeSessionId
        self.status = status
        self.waitingFor = waitingFor
        self.statusUpdatedAt = statusUpdatedAt
    }

    public static func load(from url: URL) -> RegistryEntry? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(RegistryEntry.self, from: data)
    }
}

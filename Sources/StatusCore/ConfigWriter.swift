import Foundation

extension AppConfig {
    /// Tile colours for folders added from the app. Orange and green are left
    /// out: they already mean "waiting" and "done".
    public static let palette = ["#EC4899", "#14B8A6", "#6366F1", "#0EA5E9", "#F43F5E", "#A855F7", "#84CC16", "#64748B"]

    /// Adds `folder` as a project of its own, the way a folder picked with
    /// "new session" is remembered: named after the folder, stored with `~`,
    /// in a colour no other project uses. Returns the new project's index.
    @discardableResult
    public mutating func addProject(forFolder folder: String, home: String = NSHomeDirectory()) -> Int {
        let path = Aggregator.normalize(folder, home: home)
        let last = (path as NSString).lastPathComponent
        var name = last.isEmpty ? path : last
        let names = Set(projects.map { $0.name.lowercased() })
        if names.contains(name.lowercased()) {
            let parent = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
            name = parent.isEmpty ? name : "\(parent)/\(name)"
            var n = 2
            let base = name
            while names.contains(name.lowercased()) { name = "\(base) \(n)"; n += 1 }
        }
        let used = Set(projects.compactMap { $0.color?.uppercased() })
        let color = Self.palette.first { !used.contains($0.uppercased()) }
            ?? Self.palette[projects.count % Self.palette.count]
        projects.append(Project(name: name, paths: [Self.tilde(path, home: home)], color: color))
        return projects.count - 1
    }

    static func tilde(_ path: String, home: String) -> String {
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }

    /// `config.json` as the app writes it: the keys in a fixed order, two-space
    /// indent, `"key": value`, so a file someone edits by hand stays readable
    /// (JSONEncoder would reorder the keys).
    public func jsonText() -> String {
        var top: [(String, JSONText)] = [("projects", .array(projects.map(\.json)))]
        top.append(("showOtherProjects", .bool(showOtherProjects)))
        top.append(("onlyRemoteControl", .bool(onlyRemoteControl)))
        top.append(("openURL", .string(openURL)))
        top.append(("speechLanguage", .string(speechLanguage)))
        if let speechVoice { top.append(("speechVoice", .string(speechVoice))) }
        if !remoteControlFolders.isEmpty {
            top.append(("remoteControlFolders", .array(remoteControlFolders.map(JSONText.string))))
        }
        return JSONText.object(top).render() + "\n"
    }
}

extension AppConfig.Project {
    var json: JSONText {
        var pairs: [(String, JSONText)] = [("name", .string(name)), ("paths", .array(paths.map(JSONText.string)))]
        if let avatar { pairs.append(("avatar", .string(avatar))) }
        if let color { pairs.append(("color", .string(color))) }
        if let spokenName { pairs.append(("spokenName", .string(spokenName))) }
        if let launchPath { pairs.append(("launchPath", .string(launchPath))) }
        if autostart == true { pairs.append(("autostart", .bool(true))) }
        return .object(pairs)
    }
}

/// Just enough JSON to write the config with its keys in order.
enum JSONText {
    case string(String)
    case bool(Bool)
    case array([JSONText])
    case object([(String, JSONText)])

    func render(indent: String = "") -> String {
        let inner = indent + "  "
        switch self {
        case .string(let s):
            return Self.quote(s)
        case .bool(let b):
            return b ? "true" : "false"
        case .array(let items):
            if items.isEmpty { return "[]" }
            return "[\n" + items.map { inner + $0.render(indent: inner) }.joined(separator: ",\n") + "\n" + indent + "]"
        case .object(let pairs):
            if pairs.isEmpty { return "{}" }
            return "{\n" + pairs.map { inner + Self.quote($0.0) + ": " + $0.1.render(indent: inner) }
                .joined(separator: ",\n") + "\n" + indent + "}"
        }
    }

    static func quote(_ s: String) -> String {
        var out = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if u.value < 0x20 { out += String(format: "\\u%04x", u.value) } else { out.unicodeScalars.append(u) }
            }
        }
        return out + "\""
    }
}

/// Every write of config.json, from the app or from `dispatch`: the file as
/// it was goes to `config-backups/` first (the last 30 are kept), and a line
/// saying what changed and why goes to `config-changes.log`.
public enum ConfigFile {
    public static func save(_ cfg: AppConfig, paths: Paths, reason: String, now: Date = Date()) throws {
        let fm = FileManager.default
        let file = paths.configFile
        let before = AppConfig.load(from: file)
        try fm.createDirectory(at: paths.supportDir, withIntermediateDirectories: true)
        if fm.fileExists(atPath: file.path) {
            let dir = paths.supportDir.appendingPathComponent("config-backups")
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyyMMdd-HHmmss.SSS"
            var target = dir.appendingPathComponent("config.json.\(f.string(from: now))")
            if fm.fileExists(atPath: target.path) { target = dir.appendingPathComponent(target.lastPathComponent + ".\(getpid())") }
            try fm.copyItem(at: file, to: target)
            let old = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasPrefix("config.json.") }.sorted()
            for name in old.dropLast(30) { try? fm.removeItem(at: dir.appendingPathComponent(name)) }
        }
        try Data(cfg.jsonText().utf8).write(to: file, options: .atomic)
        let names = { (c: AppConfig?) in (c?.projects.map(\.name) ?? []).joined(separator: ", ") }
        appendLine(paths: paths, "config-changes.log", "\(reason); projects: [\(names(before))] -> [\(names(cfg))]", now: now)
    }

    public static func appendLine(paths: Paths, _ name: String, _ line: String, now: Date = Date()) {
        let url = paths.supportDir.appendingPathComponent(name)
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        guard let h = try? FileHandle(forWritingTo: url) else { return }
        _ = try? h.seekToEnd()
        try? h.write(contentsOf: Data("\(ISO8601DateFormatter().string(from: now))\t\(line)\n".utf8))
        try? h.close()
    }
}

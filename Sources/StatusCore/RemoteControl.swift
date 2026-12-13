import Foundation

/// Starting `claude remote-control` in a folder the way
/// a launcher script would do: a Warp launch
/// configuration whose tab runs `command` in that folder, opened by name with a
/// `warp://launch/` URL, and never a second one where one already runs.
///
/// Warp opens launch configurations by their `name` from
/// `~/.warp/launch_configurations`, and notices a file added there while it
/// runs; an absolute path to a YAML file elsewhere does nothing (both checked
/// 12.12.2026).
public enum RemoteControl {
    public static let command = "caffeinate -i claude remote-control --spawn same-dir"

    // MARK: - Running instances

    /// The usual shell test, `pgrep -f '(^|/)claude remote-control( |$)'`,
    /// on a process's arguments: `claude` opens the command line or follows a
    /// slash. The `caffeinate -i claude remote-control` wrapper does not match.
    public static func isRemoteControl(argv: [String]) -> Bool {
        argv.joined(separator: " ").range(of: #"(^|/)claude remote-control( |$)"#, options: .regularExpression) != nil
    }

    /// The arguments in a `sysctl(KERN_PROCARGS2)` buffer: argc as a 32-bit
    /// integer, the executable path, NUL padding, then argc NUL-terminated
    /// strings (the environment follows and is not read).
    public static func arguments(fromProcArgs buf: [UInt8]) -> [String]? {
        guard buf.count >= 4 else { return nil }
        let argc = Int(UInt32(buf[0]) | UInt32(buf[1]) << 8 | UInt32(buf[2]) << 16 | UInt32(buf[3]) << 24)
        var i = 4
        while i < buf.count && buf[i] != 0 { i += 1 }
        while i < buf.count && buf[i] == 0 { i += 1 }
        var args: [String] = []
        while args.count < argc && i < buf.count {
            let start = i
            while i < buf.count && buf[i] != 0 { i += 1 }
            args.append(String(decoding: buf[start..<i], as: UTF8.self))
            i += 1
        }
        return args.count == argc ? args : nil
    }

    /// Launches still waiting for their first session: a folder is done once a
    /// remote-control session started there after the launch (2 s of slack for
    /// clocks), or once the launch is older than `timeout`.
    public static func stillPending(_ pending: [String: Date], records: [SessionRecord], now: Date,
                                    timeout: TimeInterval, home: String = NSHomeDirectory()) -> [String: Date] {
        pending.filter { folder, at in
            let arrived = records.contains {
                $0.remote && Aggregator.normalize($0.cwd, home: home) == folder && $0.startedAt >= at.addingTimeInterval(-2)
            }
            return !arrived && now.timeIntervalSince(at) < timeout
        }
    }

    // MARK: - Which folder a tile starts in

    /// The folder a configured project's tile starts remote-control in:
    /// `launchPath` when set; else the folder of a Warp launch configuration
    /// that runs remote-control inside this project (a project at
    /// `~/code/garden` whose configuration runs in `garden/garden-web`
    /// starts there); else
    /// the project's first folder.
    public static func launchFolder(forProjectAt index: Int, in config: AppConfig,
                                    warpConfigs: [WarpLaunchConfig], home: String = NSHomeDirectory()) -> String? {
        guard config.projects.indices.contains(index) else { return nil }
        let project = config.projects[index]
        if let explicit = project.launchPath, !explicit.isEmpty {
            return Aggregator.normalize(explicit, home: home)
        }
        let roots = project.paths.map { Aggregator.normalize($0, home: home) }.filter { !$0.isEmpty }
        // A folder that belongs to a deeper project is that project's, not ours.
        let candidates = Set(warpConfigs.filter(\.startsRemoteControl).flatMap(\.cwds)
            .map { Aggregator.normalize($0, home: home) }
            .filter { Aggregator.projectIndex(for: $0, in: config.projects, home: home) == index })
        if let exact = roots.first(where: candidates.contains) { return exact }
        if let inside = candidates.sorted().first { return inside }
        return roots.first
    }

    /// The project whose tile already starts remote-control in `folder`: one of
    /// its folders is exactly this one, or it launches here.
    public static func projectIndex(launchingIn folder: String, config: AppConfig,
                                    warpConfigs: [WarpLaunchConfig], home: String = NSHomeDirectory()) -> Int? {
        let target = Aggregator.normalize(folder, home: home)
        return config.projects.indices.first { i in
            config.projects[i].paths.contains { Aggregator.normalize($0, home: home) == target }
                || launchFolder(forProjectAt: i, in: config, warpConfigs: warpConfigs, home: home) == target
        }
    }

    // MARK: - Warp launch configurations

    /// An existing launch configuration that runs remote-control in `folder`.
    public static func existingLaunchConfig(for folder: String, in configs: [WarpLaunchConfig],
                                            home: String = NSHomeDirectory()) -> WarpLaunchConfig? {
        let target = Aggregator.normalize(folder, home: home)
        return configs
            .filter { $0.startsRemoteControl && $0.cwds.contains { Aggregator.normalize($0, home: home) == target } }
            .min { ($0.cwds.count, $0.name) < ($1.cwds.count, $1.name) }
    }

    /// A new launch configuration for `folder`, named `Claude RC <folder>`
    /// ("Claude RC shop"), with a name and file name nobody uses yet.
    public static func newLaunchConfig(for folder: String, existing: [WarpLaunchConfig],
                                       fileNames: Set<String>) -> (name: String, fileName: String, yaml: String) {
        let base = "Claude RC " + displayName(for: folder)
        let takenNames = Set(existing.map { $0.name.lowercased() })
        var name = base
        var n = 2
        while takenNames.contains(name.lowercased()) { name = "\(base) \(n)"; n += 1 }

        let slug = name.lowercased().map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined()
            .split(separator: "-").joined(separator: "-")
        let takenFiles = Set(fileNames.map { $0.lowercased() })
        var fileName = slug + ".yaml"
        n = 2
        while takenFiles.contains(fileName) { fileName = "\(slug)-\(n).yaml"; n += 1 }
        return (name, fileName, launchConfigYAML(name: name, folder: folder))
    }

    /// The usual shape of a remote-control configuration: one window, one tab in
    /// `folder`, running `command`.
    public static func launchConfigYAML(name: String, folder: String) -> String {
        """
        ---
        name: \(yamlQuoted(name))
        windows:
          - tabs:
              - title: \(yamlQuoted(name))
                layout:
                  cwd: \(yamlQuoted(folder))
                  commands:
                    - exec: \(command)

        """
    }

    /// `warp://launch/Claude%20RC%20shop`: Warp opens a configuration by name.
    public static func launchURL(name: String) -> URL {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let encoded = name.addingPercentEncoding(withAllowedCharacters: allowed) ?? name
        return URL(string: "warp://launch/" + encoded)!
    }

    /// The folder's own name, with anything that would need escaping in a URL
    /// or YAML replaced: it ends up in both.
    static func displayName(for folder: String) -> String {
        let last = (folder as NSString).lastPathComponent
        let cleaned = last.map { c -> Character in
            c.isLetter || c.isNumber || "-_. ".contains(c) ? c : "-"
        }
        let s = String(cleaned).trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? "folder" : s
    }

    static func yamlQuoted(_ s: String) -> String {
        var out = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\t": out += "\\t"
            default:
                if u.value < 0x20 { out += String(format: "\\x%02X", u.value) } else { out.unicodeScalars.append(u) }
            }
        }
        return out + "\""
    }
}

/// The fields of a Warp launch configuration the app reads: its name, the
/// folders its tabs open in, and the commands they run. The files are YAML,
/// but flat enough for a line reader; anything else in them is ignored.
public struct WarpLaunchConfig: Equatable, Sendable {
    public var name: String
    public var cwds: [String]
    public var commands: [String]
    /// `title:` of its tabs, in order.
    public var tabTitles: [String]

    public init(name: String, cwds: [String], commands: [String], tabTitles: [String] = []) {
        self.name = name
        self.cwds = cwds
        self.commands = commands
        self.tabTitles = tabTitles
    }

    /// The title its window shows: the first tab's title, else the name.
    public var windowTitle: String {
        tabTitles.first { !$0.isEmpty } ?? name
    }

    public var startsRemoteControl: Bool {
        commands.contains { $0.contains("claude remote-control") }
    }

    public static func parse(_ text: String) -> WarpLaunchConfig? {
        var name: String?
        var cwds: [String] = []
        var commands: [String] = []
        var titles: [String] = []
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if raw.hasPrefix("name:") {
                name = scalar(line.dropFirst("name:".count))
            } else if line.hasPrefix("- title:") {
                titles.append(scalar(line.dropFirst("- title:".count)))
            } else if line.hasPrefix("cwd:") {
                cwds.append(scalar(line.dropFirst("cwd:".count)))
            } else if line.hasPrefix("- exec:") {
                commands.append(scalar(line.dropFirst("- exec:".count)))
            } else if line.hasPrefix("exec:") {
                commands.append(scalar(line.dropFirst("exec:".count)))
            }
        }
        guard let name, !name.isEmpty else { return nil }
        return WarpLaunchConfig(name: name, cwds: cwds.filter { !$0.isEmpty }, commands: commands, tabTitles: titles)
    }

    /// A YAML scalar: double-quoted with escapes, single-quoted, or plain with
    /// an optional ` # comment`.
    static func scalar(_ s: Substring) -> String {
        let v = s.trimmingCharacters(in: .whitespaces)
        if v.count >= 2, v.hasPrefix("\""), v.hasSuffix("\"") {
            var out = ""
            var escaped = false
            for c in v.dropFirst().dropLast() {
                if escaped {
                    switch c {
                    case "n": out.append("\n")
                    case "t": out.append("\t")
                    default: out.append(c)
                    }
                    escaped = false
                } else if c == "\\" {
                    escaped = true
                } else {
                    out.append(c)
                }
            }
            return out
        }
        if v.count >= 2, v.hasPrefix("'"), v.hasSuffix("'") {
            return String(v.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
        }
        if let hash = v.range(of: " #") { return v[..<hash.lowerBound].trimmingCharacters(in: .whitespaces) }
        return v
    }
}

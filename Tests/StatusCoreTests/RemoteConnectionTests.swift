import Foundation
import XCTest
@testable import StatusCore

final class RemoteConnectionTests: XCTestCase {
    let home = "/Users/me"
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func instance(_ folder: String, pid: Int32, ago: TimeInterval = 100) -> RemoteConnection.Instance {
        .init(folder: folder, pid: pid, processStart: 1000 + Double(pid), launchedAt: now.addingTimeInterval(-ago))
    }

    // MARK: Config

    func testFoldersComeFromConfig() throws {
        let json = #"{"projects": [], "remoteControlFolders": ["~/code/shop", "~/code/Shop/", "/srv/site", "relative/x", "~"]}"#
        let cfg = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
        XCTAssertEqual(RemoteConnection.folders(cfg, home: home), ["/Users/me/code/shop", "/srv/site", "/Users/me"])
        // One folder as a plain string; a broken value is no folders, not a broken config.
        let one = try JSONDecoder().decode(AppConfig.self, from: Data(#"{"remoteControlFolders": "~/code/shop"}"#.utf8))
        XCTAssertEqual(one.remoteControlFolders, ["~/code/shop"])
        let bad = try JSONDecoder().decode(AppConfig.self, from: Data(#"{"remoteControlFolders": 5, "projects": []}"#.utf8))
        XCTAssertEqual(bad.remoteControlFolders, [])
    }

    /// The app rewrites config.json on every change from the menu: the list must survive it.
    func testConfigWriterKeepsTheFolders() throws {
        let cfg = AppConfig(projects: [.init(name: "shop", paths: ["~/code/shop"])], remoteControlFolders: ["~/code/shop", "~/code"])
        let back = try JSONDecoder().decode(AppConfig.self, from: Data(cfg.jsonText().utf8))
        XCTAssertEqual(back.remoteControlFolders, ["~/code/shop", "~/code"])
        XCTAssertFalse(AppConfig(projects: []).jsonText().contains("remoteControlFolders"))
    }

    /// The example in the repository: example folders only.
    func testExampleConfigHasExampleFoldersOnly() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("config.example.json")
        let cfg = try XCTUnwrap(AppConfig.load(from: url))
        XCTAssertFalse(cfg.remoteControlFolders.isEmpty)
        for f in cfg.remoteControlFolders + cfg.projects.flatMap(\.paths) {
            XCTAssertTrue(f.hasPrefix("~/code"), f)
        }
    }

    // MARK: Plan

    func testConnectedStartsWhatIsMissing() {
        let folders = ["/Users/me/code/shop", "/Users/me/code/site", "/Users/me/code"]
        let plan = RemoteConnection.plan(connected: true, folders: folders, ours: [instance(folders[0], pid: 10)],
                                         running: [10: folders[0], 77: "/Users/me/Code"], retryAfter: [:], now: now,
                                         exists: { _ in true })
        // shop is ours already; ~/code runs from a terminal (any case); site starts.
        XCTAssertEqual(plan, .init(start: ["/Users/me/code/site"], stop: []))
    }

    func testDisconnectedStopsOnlyOurs() {
        let ours = [instance("/Users/me/code/shop", pid: 10), instance("/Users/me/code/site", pid: 11)]
        let plan = RemoteConnection.plan(connected: false, folders: ["/Users/me/code/shop", "/Users/me/code/site"], ours: ours,
                                         running: [10: "/Users/me/code/shop", 11: "/Users/me/code/site", 77: "/Users/me/code"],
                                         retryAfter: [:], now: now, exists: { _ in true })
        XCTAssertEqual(plan, .init(start: [], stop: ours))
    }

    func testFolderTakenOutOfTheListAndSecondInstancesStop() {
        let keep = instance("/Users/me/code/shop", pid: 10, ago: 300)
        let second = instance("/Users/me/code/shop", pid: 12, ago: 10)
        let gone = instance("/Users/me/code/old", pid: 11)
        let plan = RemoteConnection.plan(connected: true, folders: ["/Users/me/code/shop"], ours: [second, gone, keep],
                                         running: [:], retryAfter: [:], now: now, exists: { _ in true })
        XCTAssertEqual(plan.start, [])
        XCTAssertEqual(Set(plan.stop.map(\.pid)), [11, 12])
    }

    func testRetryWaitsAndMissingFoldersAreSkipped() {
        let folders = ["/Users/me/code/shop", "/Users/me/code/site", "/Users/me/code/gone"]
        let plan = RemoteConnection.plan(connected: true, folders: folders, ours: [], running: [:],
                                         retryAfter: ["/users/me/code/shop": now.addingTimeInterval(20),
                                                      "/users/me/code/site": now.addingTimeInterval(-1)],
                                         now: now, exists: { !$0.hasSuffix("gone") })
        XCTAssertEqual(plan.start, ["/Users/me/code/site"])
    }

    func testRetryDelayGrows() {
        XCTAssertEqual((1...7).map(RemoteConnection.retryDelay), [10, 30, 60, 120, 300, 300, 300])
        XCTAssertEqual(RemoteConnection.retryDelay(failures: 0), 10)
    }

    // MARK: What the menu says

    func testRows() {
        let f = ["/Users/me/code/a", "/Users/me/code/b", "/Users/me/code/c", "/Users/me/code/d", "/Users/me/code/e"]
        let rows = RemoteConnection.rows(connected: true, folders: f,
                                         ours: [instance(f[0], pid: 10), instance(f[1], pid: 11)],
                                         running: [10: f[0], 77: f[2]],
                                         retryAfter: ["/users/me/code/d": now.addingTimeInterval(30)],
                                         lastError: ["/users/me/code/d": "Error: not logged in"], now: now,
                                         exists: { !$0.hasSuffix("/e") })
        XCTAssertEqual(rows.map(\.state), [.connected(pid: 10), .starting, .external(pid: 77),
                                           .retrying(at: now.addingTimeInterval(30), error: "Error: not logged in"), .missing])
        XCTAssertEqual(RemoteConnection.summary(connected: true, rows: rows), "подключается, 2 из 5")
        XCTAssertTrue(RemoteConnection.describe(rows[3].state, now: now).contains("через 30 с: Error: not logged in"))
        XCTAssertTrue(RemoteConnection.describe(rows[2].state).contains("оверлей его не трогает"))

        let off = RemoteConnection.rows(connected: false, folders: [f[0], f[2]], ours: [], running: [77: f[2]],
                                        retryAfter: [:], lastError: [:], now: now, exists: { _ in true })
        XCTAssertEqual(off.map(\.state), [.off, .external(pid: 77)])
        XCTAssertEqual(RemoteConnection.summary(connected: false, rows: off), "отключено, вне оверлея работает 1 из 2")
        XCTAssertEqual(RemoteConnection.summary(connected: false, rows: [.init(folder: f[0], state: .off)]), "не подключено")
        XCTAssertEqual(RemoteConnection.summary(connected: true, rows: [.init(folder: f[0], state: .connected(pid: 1))]),
                       "подключено, 1 из 1")
        XCTAssertEqual(RemoteConnection.summary(connected: true, rows: []), "папки не выбраны")
    }

    func testLastLineOfTheOutput() {
        let log = "\u{1B}[32m✔\u{1B}[0m Remote Control ready\n\nError: You are not logged in. Run claude login\n\n"
        XCTAssertEqual(RemoteConnection.lastLine(of: log), "Error: You are not logged in. Run claude login")
        XCTAssertNil(RemoteConnection.lastLine(of: "\n \n"))
    }

    func testWhyAnInstanceEnded() {
        XCTAssertEqual(RemoteConnection.exitDescription(status: 9), "остановлен сигналом 9")
        XCTAssertEqual(RemoteConnection.exitDescription(status: 1 << 8), "вышел с кодом 1")
        XCTAssertEqual(RemoteConnection.endReason(exit: "остановлен сигналом 9", lastLine: "[t] Connected · https://claude.ai/x"),
                       "остановлен сигналом 9")
        XCTAssertEqual(RemoteConnection.endReason(exit: "вышел с кодом 1", lastLine: "Error: not logged in"),
                       "вышел с кодом 1: Error: not logged in")
        XCTAssertEqual(RemoteConnection.endReason(exit: nil, lastLine: "Error: not logged in"), "Error: not logged in")
        XCTAssertNil(RemoteConnection.endReason(exit: nil, lastLine: nil))
    }

    // MARK: The process

    func testCommandAndEnvironment() {
        XCTAssertEqual(RemoteConnection.shellArguments(), ["-l", "-i", "-c", "exec caffeinate -i claude remote-control --spawn same-dir"])
        let env = RemoteConnection.childEnvironment(["HOME": "/Users/me", "PATH": "/usr/bin", "CLAUDECODE": "1",
                                                     "CLAUDE_CODE_SESSION_ID": "x", "CLAUDE_CODE_MESSAGING_SOCKET": "/tmp/s",
                                                     "CLAUDE_PID": "9", "CSA_SUPPORT_DIR": "/tmp/csa", "ANTHROPIC_MODEL": "m"])
        XCTAssertEqual(Set(env.keys), ["HOME", "PATH", "CSA_SUPPORT_DIR", "ANTHROPIC_MODEL"])
    }

    func testStateFileRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("csa-remote-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = Paths(supportDir: dir, claudeDir: dir)
        let state = RemoteStateFile(connected: true, instances: [instance("/Users/me/code/shop", pid: 10)], pid: 5,
                                    updatedAt: now, lines: [.init(folder: "/Users/me/code/shop", status: "на связи", up: true)])
        try state.save(paths)
        XCTAssertEqual(RemoteStateFile.load(paths), state)
    }

    // MARK: Login item

    func testLaunchAgentOpensTheAppWithTheLoginFlag() throws {
        let data = try LoginAgent.plistData(appPath: "/Users/me/code/csa/dist/ClaudeStatusAvatar.app")
        let dict = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertEqual(dict["Label"] as? String, LoginAgent.label)
        XCTAssertEqual(dict["ProgramArguments"] as? [String],
                       ["/usr/bin/open", "-g", "/Users/me/code/csa/dist/ClaudeStatusAvatar.app", "--args", "--login"])
        XCTAssertEqual(dict["RunAtLoad"] as? Bool, true)
        XCTAssertEqual(LoginAgent.appPath(fromPlist: data), "/Users/me/code/csa/dist/ClaudeStatusAvatar.app")
        XCTAssertNil(LoginAgent.appPath(fromPlist: Data("not a plist".utf8)))
    }

    // MARK: Command line

    func testParseRemote() throws {
        XCTAssertEqual(try RemoteCLI.parse([]), .status(json: false))
        XCTAssertEqual(try RemoteCLI.parse(["--status", "--json"]), .status(json: true))
        XCTAssertEqual(try RemoteCLI.parse(["--connect"]), .connect)
        XCTAssertEqual(try RemoteCLI.parse(["off"]), .disconnect)
        XCTAssertEqual(try RemoteCLI.parse(["--login"]), .login(nil))
        XCTAssertEqual(try RemoteCLI.parse(["--login", "on"]), .login(true))
        XCTAssertEqual(try RemoteCLI.parse(["--login", "выкл"]), .login(false))
        XCTAssertEqual(try RemoteCLI.parse(["--help"]), .help)
        XCTAssertThrowsError(try RemoteCLI.parse(["--connect", "--disconnect"]))
        XCTAssertThrowsError(try RemoteCLI.parse(["--bogus"]))
    }

    // MARK: Director's short tasks

    func testShortInboxTask() throws {
        let t = try DispatchFiles.decoder.decode(DispatchTask.self, from: Data(
            #"{"role": "kodzilla", "folder": "~/code/shop", "task": "Почини тест"}"#.utf8))
        XCTAssertEqual(t.role, "kodzilla")
        XCTAssertEqual(t.folder, "~/code/shop")
        XCTAssertEqual(t.project, "")
        XCTAssertEqual(t.task, "Почини тест")
        XCTAssertEqual(t.status, .queued)
        XCTAssertTrue(t.needsResolving)
        XCTAssertEqual(DispatchFiles.inboxID(t, fileName: "fix-cart"), "fix-cart")
        XCTAssertTrue(DispatchNames.isValidTaskID(DispatchFiles.inboxID(t, fileName: "a b c")))

        let alt = try DispatchFiles.decoder.decode(DispatchTask.self, from: Data(
            #"{"role": "Шерлок", "project": "shop", "text": "Найди, где считается скидка", "new": true}"#.utf8))
        XCTAssertEqual(alt.task, "Найди, где считается скидка")
        XCTAssertEqual(alt.newDialog, true)
        XCTAssertTrue(alt.needsResolving)

        for bad in [#"{"role": "kodzilla", "task": "x"}"#, #"{"role": " ", "folder": "~/code/shop", "task": "x"}"#,
                    #"{"folder": "~/code/shop", "task": "x"}"#, #"{"role": "kodzilla", "folder": "~/code/shop"}"#] {
            XCTAssertThrowsError(try DispatchFiles.decoder.decode(DispatchTask.self, from: Data(bad.utf8)), bad)
        }
    }

    func testFullRecordStillRoundTrips() throws {
        var t = DispatchTask(id: "t-1", role: "kodzilla", project: "shop", folder: "/Users/me/code/shop", task: "x",
                             createdAt: now, status: .running)
        t.instance = 2
        t.summary = "готово"
        let back = try DispatchFiles.decoder.decode(DispatchTask.self, from: DispatchFiles.encoder.encode(t))
        XCTAssertEqual(back, t)
        XCTAssertFalse(back.needsResolving)
        XCTAssertEqual(DispatchFiles.inboxID(back, fileName: "whatever"), "t-1")
    }

    /// A fresh install has no folders: the button asks for one and adds it.
    func testPickedFoldersAreAddedOnce() {
        let home = "/Users/me"
        var cfg = AppConfig(projects: [])
        XCTAssertTrue(RemoteConnection.folders(cfg, home: home).isEmpty)
        let first = RemoteConnection.adding(["/Users/me/code"], to: cfg, home: home)
        XCTAssertEqual(first.added, ["~/code"])
        XCTAssertEqual(first.config.remoteControlFolders, ["~/code"])
        cfg = first.config
        let second = RemoteConnection.adding(["/Users/me/Code/", "/Users/me/code/shop", "/Users/me", "/opt/work", "rel"],
                                             to: cfg, home: home)
        XCTAssertEqual(second.added, ["~/code/shop", "~", "/opt/work"])
        XCTAssertEqual(second.config.remoteControlFolders, ["~/code", "~/code/shop", "~", "/opt/work"])
        XCTAssertEqual(RemoteConnection.folders(second.config, home: home), ["/Users/me/code", "/Users/me/code/shop", "/Users/me", "/opt/work"])
    }
}

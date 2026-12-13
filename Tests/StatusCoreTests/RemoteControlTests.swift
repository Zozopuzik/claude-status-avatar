import Foundation
import XCTest
@testable import StatusCore

final class RemoteControlTests: XCTestCase {
    let home = "/Users/me"

    /// Two Warp launch configurations, as they are on disk.
    let shopYAML = """
    ---
    name: Claude RC shop
    windows:
      - tabs:
          - title: Claude RC shop
            layout:
              cwd: /Users/me/code/acme/shop
              commands:
                - exec: caffeinate -i claude remote-control --spawn same-dir
            color: magenta
    """
    let gardenYAML = """
    ---
    name: Claude RC garden-web
    windows:
      - tabs:
          - title: Claude RC garden-web
            layout:
              cwd: /Users/me/code/garden/garden-web
              commands:
                - exec: caffeinate -i claude remote-control --spawn same-dir
            color: cyan
    """

    var warp: [WarpLaunchConfig] { [shopYAML, gardenYAML].compactMap(WarpLaunchConfig.parse) }

    var config: AppConfig {
        AppConfig(projects: [
            .init(name: "shop", paths: ["~/code/acme/shop"]),
            .init(name: "Garden", paths: ["~/code/garden"]),
        ])
    }

    func testRecognizesTheRemoteControlProcess() {
        XCTAssertTrue(RemoteControl.isRemoteControl(argv: ["claude", "remote-control", "--spawn", "same-dir"]))
        XCTAssertTrue(RemoteControl.isRemoteControl(argv: ["/Users/me/.local/bin/claude", "remote-control"]))
        // The caffeinate wrapper around it, a spawned session, look-alikes: no.
        XCTAssertFalse(RemoteControl.isRemoteControl(argv: ["caffeinate", "-i", "claude", "remote-control", "--spawn", "same-dir"]))
        XCTAssertFalse(RemoteControl.isRemoteControl(argv: ["/Users/me/.local/share/claude/versions/2.1.325", "--print"]))
        XCTAssertFalse(RemoteControl.isRemoteControl(argv: ["claude", "remote-controlled"]))
        XCTAssertFalse(RemoteControl.isRemoteControl(argv: ["myclaude", "remote-control"]))
    }

    func testProcArgsBuffer() {
        var buf: [UInt8] = [3, 0, 0, 0]
        buf += Array("/Users/me/.local/share/claude/versions/2.1.325".utf8) + [0, 0, 0, 0]
        for arg in ["claude", "remote-control", ""] { buf += Array(arg.utf8) + [0] }
        buf += Array("HOME=/Users/me".utf8) + [0]
        XCTAssertEqual(RemoteControl.arguments(fromProcArgs: buf), ["claude", "remote-control", ""])
        XCTAssertNil(RemoteControl.arguments(fromProcArgs: [5, 0, 0, 0, 0x61, 0]))
        XCTAssertNil(RemoteControl.arguments(fromProcArgs: [1, 0]))
    }

    func testWarpConfigParsing() {
        let c = WarpLaunchConfig.parse(shopYAML)
        XCTAssertEqual(c?.name, "Claude RC shop")
        XCTAssertEqual(c?.cwds, ["/Users/me/code/acme/shop"])
        XCTAssertEqual(c?.startsRemoteControl, true)
        let quoted = WarpLaunchConfig.parse("name: 'It''s mine'\nwindows:\n  - tabs:\n      - layout:\n          cwd: \"/a \\\"b\\\"\" \n          commands:\n            - exec: npm test # unit\n")
        XCTAssertEqual(quoted?.name, "It's mine")
        XCTAssertEqual(quoted?.cwds, ["/a \"b\""])
        XCTAssertEqual(quoted?.commands, ["npm test"])
        XCTAssertEqual(quoted?.startsRemoteControl, false)
        XCTAssertNil(WarpLaunchConfig.parse("windows: []"))
    }

    func testTileFolders() {
        // shop: its own folder. Garden: ~/code/garden holds the Warp
        // configuration's folder, so that is where it starts.
        XCTAssertEqual(RemoteControl.launchFolder(forProjectAt: 0, in: config, warpConfigs: warp, home: home),
                       "/Users/me/code/acme/shop")
        XCTAssertEqual(RemoteControl.launchFolder(forProjectAt: 1, in: config, warpConfigs: warp, home: home),
                       "/Users/me/code/garden/garden-web")
        // Without Warp configurations: the first folder.
        XCTAssertEqual(RemoteControl.launchFolder(forProjectAt: 1, in: config, warpConfigs: [], home: home),
                       "/Users/me/code/garden")
        // launchPath wins.
        var cfg = config
        cfg.projects[1].launchPath = "~/code/garden/other/"
        XCTAssertEqual(RemoteControl.launchFolder(forProjectAt: 1, in: cfg, warpConfigs: warp, home: home),
                       "/Users/me/code/garden/other")
        // A deeper project owns its folder: Garden does not take it.
        cfg = config
        cfg.projects.append(.init(name: "web", paths: ["~/code/garden/garden-web"]))
        XCTAssertEqual(RemoteControl.launchFolder(forProjectAt: 1, in: cfg, warpConfigs: warp, home: home),
                       "/Users/me/code/garden")
        XCTAssertNil(RemoteControl.launchFolder(forProjectAt: 9, in: cfg, warpConfigs: warp, home: home))
    }

    func testPickedFolderReusesTheTileThatStartsThere() {
        XCTAssertEqual(RemoteControl.projectIndex(launchingIn: "/Users/me/code/garden/garden-web",
                                                  config: config, warpConfigs: warp, home: home), 1)
        XCTAssertEqual(RemoteControl.projectIndex(launchingIn: "/Users/me/code/acme/shop/",
                                                  config: config, warpConfigs: warp, home: home), 0)
        XCTAssertEqual(RemoteControl.projectIndex(launchingIn: "/Users/me/code/garden",
                                                  config: config, warpConfigs: warp, home: home), 1)
        XCTAssertNil(RemoteControl.projectIndex(launchingIn: "/Users/me/code/garden/other",
                                                config: config, warpConfigs: warp, home: home))
    }

    func testExistingWarpConfigIsReused() {
        XCTAssertEqual(RemoteControl.existingLaunchConfig(for: "/Users/me/code/garden/garden-web/",
                                                          in: warp, home: home)?.name,
                       "Claude RC garden-web")
        XCTAssertNil(RemoteControl.existingLaunchConfig(for: "/Users/me/code/garden", in: warp, home: home))
    }

    func testLaunchWaitsForItsOwnFirstSession() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let folder = "/Users/me/code/sideproject"
        let pending = [folder: t0]
        func session(_ cwd: String, startedAt: Date, remote: Bool = true) -> SessionRecord {
            SessionRecord(sessionId: UUID().uuidString, cwd: cwd, state: .idle, lastEvent: "SessionStart",
                          updatedAt: startedAt, startedAt: startedAt, remote: remote)
        }
        // Nothing yet, an older session, a local CLI one, another folder: still starting.
        XCTAssertEqual(RemoteControl.stillPending(pending, records: [], now: t0 + 5, timeout: 45, home: home), pending)
        XCTAssertEqual(RemoteControl.stillPending(pending, records: [
            session(folder, startedAt: t0 - 600),
            session(folder, startedAt: t0 + 3, remote: false),
            session(folder + "/api", startedAt: t0 + 3),
        ], now: t0 + 5, timeout: 45, home: home), pending)
        // Its session arrived (written with a trailing slash), or it took too long: done.
        XCTAssertEqual(RemoteControl.stillPending(pending, records: [session(folder + "/", startedAt: t0 + 4)],
                                                  now: t0 + 5, timeout: 45, home: home), [:])
        XCTAssertEqual(RemoteControl.stillPending(pending, records: [], now: t0 + 46, timeout: 45, home: home), [:])
    }

    func testNewWarpConfig() {
        let plan = RemoteControl.newLaunchConfig(for: "/Users/me/code/my app", existing: warp,
                                                 fileNames: ["claude-rc-shop.yaml"])
        XCTAssertEqual(plan.name, "Claude RC my app")
        XCTAssertEqual(plan.fileName, "claude-rc-my-app.yaml")
        XCTAssertEqual(RemoteControl.launchURL(name: plan.name).absoluteString, "warp://launch/Claude%20RC%20my%20app")
        // What Warp will read back: the same name, folder and command.
        let back = WarpLaunchConfig.parse(plan.yaml)
        XCTAssertEqual(back?.name, plan.name)
        XCTAssertEqual(back?.cwds, ["/Users/me/code/my app"])
        XCTAssertEqual(back?.commands, [RemoteControl.command])

        // Name and file already taken: numbered.
        let again = RemoteControl.newLaunchConfig(for: "/Users/me/Other/shop", existing: warp,
                                                  fileNames: ["claude-rc-shop.yaml"])
        XCTAssertEqual(again.name, "Claude RC shop 2")
        XCTAssertEqual(again.fileName, "claude-rc-shop-2.yaml")
        // Odd characters stay out of the name, the path keeps them.
        let odd = RemoteControl.newLaunchConfig(for: "/tmp/a\"b/c:d", existing: [], fileNames: [])
        XCTAssertEqual(odd.name, "Claude RC c-d")
        XCTAssertEqual(WarpLaunchConfig.parse(RemoteControl.launchConfigYAML(name: "x", folder: "/tmp/a\"b\\c"))?.cwds,
                       ["/tmp/a\"b\\c"])
    }
}

final class ConfigWriterTests: XCTestCase {
    let home = "/Users/me"

    func testRoundTrip() throws {
        var cfg = AppConfig(projects: [
            .init(name: "Ünïcode \"quoted\" \\ name", paths: ["~/a", "/b/c"], avatar: "avatars/x.png", color: "#123456",
                  spokenName: "Юникод", launchPath: "~/a/b"),
            .init(name: "plain", paths: []),
        ], showOtherProjects: false, onlyRemoteControl: true, openURL: "https://claude.ai/code",
           speechLanguage: "en-US", speechVoice: "com.apple.voice.x")
        cfg.projects[1].color = nil
        let decoded = try JSONDecoder().decode(AppConfig.self, from: Data(cfg.jsonText().utf8))
        XCTAssertEqual(decoded, cfg)
    }

    /// The writer's output is the format of the shipped example, key for key,
    /// so adding a folder from the app changes nothing else in the file.
    func testExampleConfigIsInTheWritersFormat() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("config.example.json")
        let text = try String(contentsOf: url, encoding: .utf8)
        let cfg = try XCTUnwrap(AppConfig.load(from: url))
        XCTAssertEqual(cfg.jsonText(), text)
    }

    func testAddFolder() {
        var cfg = AppConfig(projects: [
            .init(name: "shop", paths: ["~/code/acme/shop"], color: "#EC4899"),
        ])
        let i = cfg.addProject(forFolder: "/Users/me/code/sideproject/", home: home)
        XCTAssertEqual(i, 1)
        XCTAssertEqual(cfg.projects[1].name, "sideproject")
        XCTAssertEqual(cfg.projects[1].paths, ["~/code/sideproject"])
        XCTAssertEqual(cfg.projects[1].color, "#14B8A6", "the first palette colour nobody uses")
        // Same folder name elsewhere: the parent tells them apart.
        cfg.addProject(forFolder: "/Volumes/ext/shop", home: home)
        XCTAssertEqual(cfg.projects[2].name, "ext/shop")
        XCTAssertEqual(cfg.projects[2].paths, ["/Volumes/ext/shop"])
        // The new tile owns sessions in its folder.
        XCTAssertEqual(Aggregator.projectIndex(for: "/Users/me/code/sideproject/api", in: cfg.projects, home: home), 1)
        cfg.addProject(forFolder: home, home: home)
        XCTAssertEqual(cfg.projects[3].paths, ["~"])
    }
}

final class TileIDTests: XCTestCase {
    func testTileIDsMatchTheBoard() {
        let home = "/Users/me"
        let cfg = AppConfig(projects: [.init(name: "Garden", paths: ["~/code/garden"])])
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let records = [
            SessionRecord(sessionId: "a", cwd: "/Users/me/code/garden/garden-web", state: .idle,
                          lastEvent: "SessionStart", updatedAt: now, startedAt: now),
            SessionRecord(sessionId: "b", cwd: "/Users/me/code/sideproject", state: .working,
                          lastEvent: "PreToolUse", updatedAt: now, startedAt: now),
        ]
        let board = Aggregator.build(config: cfg, records: records, now: now,
                                     supportDir: URL(fileURLWithPath: "/tmp/csa"), home: home)
        XCTAssertEqual(board.map(\.id), [
            Aggregator.tileID(for: "/Users/me/code/garden/garden-web", config: cfg, home: home),
            Aggregator.tileID(for: "/Users/me/code/sideproject/", config: cfg, home: home),
        ])
        XCTAssertEqual(board[0].configIndex, 0)
        XCTAssertNil(board[0].folder)
        XCTAssertEqual(board[1].folder, "/Users/me/code/sideproject")
        XCTAssertTrue(board[0].isAsleep)
        XCTAssertFalse(board[1].isAsleep)
    }
}

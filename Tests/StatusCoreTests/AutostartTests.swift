import Foundation
import XCTest
@testable import StatusCore

final class AutostartTests: XCTestCase {
    let home = "/Users/me"
    let garden = WarpLaunchConfig.parse("""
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
    """)!

    func testAutostartFoldersComeFromAutostartProjects() {
        let config = AppConfig(projects: [
            .init(name: "shop", paths: ["~/code/acme/shop"], autostart: true),
            .init(name: "Garden", paths: ["~/code/garden"], autostart: true),
            .init(name: "Develop", paths: ["~/code"]),
            .init(name: "Twin", paths: ["~/code/acme/shop"], autostart: true),
        ])
        XCTAssertEqual(config.autostartFolders(warpConfigs: [garden], home: home), [
            "/Users/me/code/acme/shop",
            "/Users/me/code/garden/garden-web",
        ])
    }

    func testAutostartIsWrittenOnlyWhenOn() throws {
        var config = AppConfig(projects: [.init(name: "a", paths: ["~/a"]), .init(name: "b", paths: ["~/b"])])
        config.setAutostart(true, forProjectAt: 1)
        config.setAutostart(true, forProjectAt: 7) // no such project: nothing happens
        let text = config.jsonText()
        XCTAssertEqual(text.components(separatedBy: "\"autostart\": true").count - 1, 1)
        let back = try JSONDecoder().decode(AppConfig.self, from: Data(text.utf8))
        XCTAssertNil(back.projects[0].autostart)
        XCTAssertEqual(back.projects[1].autostart, true)
        config.setAutostart(false, forProjectAt: 1)
        XCTAssertFalse(config.jsonText().contains("autostart"))
    }

    func testWindowTitleIsTheFirstTabTitle() {
        XCTAssertEqual(garden.tabTitles, ["Claude RC garden-web"])
        XCTAssertEqual(garden.windowTitle, "Claude RC garden-web")
        let untitled = WarpLaunchConfig(name: "Claude RC x", cwds: [], commands: [])
        XCTAssertEqual(untitled.windowTitle, "Claude RC x")
    }

    func testOnlyDeadSingleTabWindowsOfStartingSessionsGo() {
        let titles = ["Claude RC shop", "caffeinate", "Claude RC garden-web", "Claude RC shop"]
        let close = WarpCleanup.titlesToClose(windowTitles: titles,
                                              starting: ["Claude RC shop", "Claude RC nowhere", "Claude RC garden-web"],
                                              singleTab: { $0 != "Claude RC garden-web" })
        // garden shares its window with other tabs; "nowhere" has no window.
        XCTAssertEqual(close, ["Claude RC shop"])
        XCTAssertEqual(WarpCleanup.titlesToClose(windowTitles: titles, starting: [], singleTab: { _ in true }), [])
    }

    func testWarpsOwnStartupWindow() {
        XCTAssertTrue(WarpCleanup.closeStartupWindows(savedWindows: 0, restoreDisabled: false))
        XCTAssertTrue(WarpCleanup.closeStartupWindows(savedWindows: 3, restoreDisabled: true))
        XCTAssertFalse(WarpCleanup.closeStartupWindows(savedWindows: 3, restoreDisabled: false))
        XCTAssertFalse(WarpCleanup.closeStartupWindows(savedWindows: nil, restoreDisabled: false))
        XCTAssertTrue(WarpCleanup.restoreDisabled(settingsTOML: "[general]\nrestore_session = false\n"))
        XCTAssertFalse(WarpCleanup.restoreDisabled(settingsTOML: "[general]\nrestore_session = true\n"))
        XCTAssertFalse(WarpCleanup.restoreDisabled(settingsTOML: "# restore_session_x = false"))
    }
}

final class RemoveProjectTests: XCTestCase {
    func testRemovingTakesTheAutostartAlong() throws {
        var config = AppConfig(projects: [
            .init(name: "shop", paths: ["~/code/acme/shop"], autostart: true),
            .init(name: "Garden", paths: ["~/code/garden"], autostart: true),
        ])
        // A stale tile (the file changed since): nothing happens.
        XCTAssertFalse(config.removeProject(at: 1, named: "shop"))
        XCTAssertFalse(config.removeProject(at: 5, named: "shop"))
        XCTAssertTrue(config.removeProject(at: 0, named: "shop"))
        XCTAssertEqual(config.projects.map(\.name), ["Garden"])
        let text = config.jsonText()
        XCTAssertFalse(text.contains("shop"))
        XCTAssertEqual(try JSONDecoder().decode(AppConfig.self, from: Data(text.utf8)).projects.first?.autostart, true)
        XCTAssertEqual(config.autostartFolders(warpConfigs: [], home: "/Users/me"), ["/Users/me/code/garden"])
    }
}

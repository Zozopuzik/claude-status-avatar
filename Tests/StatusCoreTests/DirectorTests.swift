import XCTest
@testable import StatusCore

final class DirectorTests: XCTestCase {
    private let roles = [AgentRole.none,
                         AgentRole(id: "kodzilla", name: "Кодзилла"),
                         AgentRole(id: "sherlock", name: "Шерлок")]

    private func tempPaths() throws -> Paths {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("csa-director-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return Paths(supportDir: dir, claudeDir: dir.appendingPathComponent(".claude"))
    }

    func testOnlyAddressedMessages() {
        XCTAssertNil(DirectorMessage.parse("Почини тест в ~/code/shop"))
        XCTAssertNil(DirectorMessage.parse("роль: kodzilla\nпапка: ~/code\nзадача: x"))
        XCTAssertTrue(DirectorMessage.isAddressed("\n  Директор Маскарада, задача\nроль: x"))
        XCTAssertTrue(DirectorMessage.isAddressed("директор маскарада: две задачи"))
        XCTAssertFalse(DirectorMessage.isAddressed("Скажи, директор маскарада работает?"))
    }

    func testOneTask() {
        let p = DirectorMessage.parse("""
        Директор Маскарада, задача
        роль: kodzilla
        папка: ~/code/shop
        задача: Почини падающий тест в CartTests.
        Вторая строка.

        Третья после пустой.
        """)
        XCTAssertEqual(p?.problems, [])
        XCTAssertEqual(p?.items, [DirectorMessage.Item(role: "kodzilla", folder: "~/code/shop",
                                                       task: "Почини падающий тест в CartTests.\nВторая строка.\n\nТретья после пустой.")])
    }

    func testSeveralBlocksEnglishKeysAndMarkdown() {
        let p = DirectorMessage.parse("""
        Директор Маскарада, задачи
        - **Role:** sherlock
        - **Folder:** `~/code`
        - **New:** yes
        - **Task:** Find where prices are rounded.
        ---
        агент: Кодзилла
        проект: Shop
        задача: Добавь тест.
        новый диалог: нет
        ---
        роль: kodzilla
        задача: без папки
        """)
        XCTAssertEqual(p?.items, [
            DirectorMessage.Item(role: "sherlock", folder: "~/code", task: "Find where prices are rounded.", newDialog: true),
            DirectorMessage.Item(role: "Кодзилла", folder: "Shop", task: "Добавь тест."),
        ])
        XCTAssertEqual(p?.problems, ["блок 3: нет строки «папка:»"])
    }

    func testNothingUsable() {
        XCTAssertEqual(DirectorMessage.parse("Директор Маскарада, привет")?.problems,
                       ["нет ни одной задачи: нужны строки «роль:», «папка:» и «задача:»"])
        XCTAssertEqual(DirectorMessage.parse("Директор Маскарада\nроль: kodzilla\nпапка: ~/code\nзадача:   ")?.problems,
                       ["нет текста после «задача:»"])
    }

    /// A task the overlay hands to an agent ends with the dispatcher's footer;
    /// it must not go into the inbox again.
    func testOverlayOwnTaskIsSkipped() {
        let t = DispatchTask(id: "t-1", role: "kodzilla", project: "shop", folder: "/x",
                             task: "Директор Маскарада, задача\nроль: kodzilla\nпапка: ~/code\nзадача: снова")
        XCTAssertNil(DirectorMessage.parse(DispatchPlanner.message(for: t)))
    }

    func testEnqueueWritesShortTasks() throws {
        let paths = try tempPaths()
        let home = "/Users/me"
        let p = DirectorMessage.Parsed(items: [
            .init(role: "Шерлок", folder: "~/code/shop", task: "Найди округление.", newDialog: true),
            .init(role: "kodzilla", folder: "shop", task: "Добавь тест."),
            .init(role: "kodzilla", folder: "code/lib", task: "Из домашней папки."),
            .init(role: "nobody", folder: "~/code", task: "x"),
            .init(role: "kodzilla", folder: "~/code/gone", task: "x"),
            .init(role: "kodzilla", folder: "Unknown", task: "x"),
        ], problems: ["блок 7: нет строки «роль:»"])
        let dirs: Set<String> = ["/Users/me/code/shop", "/Users/me/code/lib", "/Users/me/code"]
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let lines = DirectorMessage.enqueue(p, roles: roles, projects: ["Shop"], paths: paths, home: home, now: now,
                                            isDirectory: { dirs.contains($0) })
        XCTAssertEqual(lines.count, 7)
        XCTAssertEqual(lines[0], "не принято: блок 7: нет строки «роль:»")
        XCTAssertTrue(lines[1].hasSuffix(": sherlock · ~/code/shop · в очереди оверлея"), lines[1])
        XCTAssertTrue(lines[2].hasSuffix(": kodzilla · shop · в очереди оверлея"), lines[2])
        XCTAssertTrue(lines[3].hasSuffix(": kodzilla · code/lib · в очереди оверлея"), lines[3])
        XCTAssertTrue(lines[4].hasPrefix("не принято: роли «nobody» нет. Есть: none, kodzilla, sherlock"), lines[4])
        XCTAssertEqual(lines[5], "не принято: папки ~/code/gone нет")
        XCTAssertEqual(lines[6], "не принято: проекта «Unknown» нет в config.json. Есть: Shop. Можно указать путь к папке.")

        let tasks = DispatchFiles.inbox(paths).compactMap(DispatchFiles.load).sorted { $0.id < $1.id }
        XCTAssertEqual(tasks.count, 3)
        XCTAssertEqual(Set(tasks.map(\.id)).count, 3)
        XCTAssertEqual(tasks.map(\.role), ["sherlock", "kodzilla", "kodzilla"])
        XCTAssertEqual(tasks.map(\.folder), ["/Users/me/code/shop", "", "/Users/me/code/lib"])
        XCTAssertEqual(tasks.map(\.project), ["", "shop", ""])
        XCTAssertEqual(tasks.map(\.newDialog), [true, false, false])
        XCTAssertEqual(tasks.map(\.source), ["director", "director", "director"])
        XCTAssertTrue(tasks.allSatisfy { $0.status == .queued && $0.needsResolving })
        XCTAssertTrue(lines[1].hasPrefix(tasks[0].id + ":"))
    }

    func testEnqueueWithoutRolesKeepsTheName() throws {
        let paths = try tempPaths()
        let lines = DirectorMessage.enqueue(.init(items: [.init(role: "Кодзилла", folder: "/tmp", task: "x")], problems: []),
                                            roles: [], paths: paths, isDirectory: { _ in true })
        XCTAssertTrue(lines[0].hasSuffix(": Кодзилла · /tmp · в очереди оверлея"), lines[0])
    }

    func testContext() {
        let s = DirectorMessage.context(lines: ["t-1: kodzilla · ~/code · в очереди оверлея"], cli: "/A/ClaudeStatusAvatar",
                                        overlayRunning: false)
        XCTAssertTrue(s.contains("Do not do the task yourself"))
        XCTAssertTrue(s.contains("- t-1: kodzilla · ~/code · в очереди оверлея"))
        XCTAssertTrue(s.contains("оверлей сейчас не запущен"))
        XCTAssertTrue(s.contains("\"/A/ClaudeStatusAvatar\" dispatch --status"))
        XCTAssertFalse(DirectorMessage.context(lines: [], cli: "c", overlayRunning: true).contains("не запущен"))
    }
}

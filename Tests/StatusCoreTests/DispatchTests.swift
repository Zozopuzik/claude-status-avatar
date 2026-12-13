import Foundation
import XCTest
@testable import StatusCore

final class DispatchTests: XCTestCase {
    let home = "/Users/me"
    let roles = [AgentRole.none,
                 AgentRole(id: "kodzilla", name: "Кодзилла", title: "разработчик", maxInstances: 3, worktreePerInstance: true),
                 AgentRole(id: "sherlock", name: "Шерлок", title: "ресерч", maxInstances: 2)]

    // MARK: Command line

    func testParseADispatch() throws {
        XCTAssertEqual(try DispatchCLI.parse(["--role", "kodzilla", "--project", "shop", "--task", "Почини тест"]),
                       .dispatch(role: "kodzilla", project: "shop", task: "Почини тест", newDialog: false, wait: nil, json: false))
        XCTAssertEqual(try DispatchCLI.parse(["--role=sherlock", "--project=~/code/x", "--task=-", "--new", "--wait", "--json"]),
                       .dispatch(role: "sherlock", project: "~/code/x", task: "-", newDialog: true,
                                 wait: DispatchCLI.defaultWait, json: true))
        XCTAssertEqual(try DispatchCLI.parse(["-r", "none", "-p", "shop", "-t", "hi", "--wait", "90"]),
                       .dispatch(role: "none", project: "shop", task: "hi", newDialog: false, wait: 90, json: false))
    }

    func testParseStatusResultAndHelp() throws {
        XCTAssertEqual(try DispatchCLI.parse(["--status"]), .status(json: false))
        XCTAssertEqual(try DispatchCLI.parse(["--status", "--json"]), .status(json: true))
        XCTAssertEqual(try DispatchCLI.parse(["--result", "t-1", "--wait", "30"]), .result(id: "t-1", wait: 30, json: false))
        XCTAssertEqual(try DispatchCLI.parse(["--result", "kodzilla-1@shop"]), .result(id: "kodzilla-1@shop", wait: nil, json: false))
        XCTAssertEqual(try DispatchCLI.parse([]), .help)
        XCTAssertEqual(try DispatchCLI.parse(["--help"]), .help)
    }

    func testBadCallsAreUsageErrors() {
        func code(_ args: [String]) -> Int32? {
            do { _ = try DispatchCLI.parse(args); return nil } catch let e as DispatchError { return e.code } catch { return -1 }
        }
        XCTAssertEqual(code(["--role", "kodzilla", "--project", "shop"]), 2) // no task
        XCTAssertEqual(code(["--role", "kodzilla", "--task", "x"]), 2) // no project
        XCTAssertEqual(code(["--role", "kodzilla", "--project", "shop", "--task", "   "]), 2)
        XCTAssertEqual(code(["--role"]), 2)
        XCTAssertEqual(code(["--status", "--role", "kodzilla"]), 2)
        XCTAssertEqual(code(["--result", "t-1", "--task", "x"]), 2)
        XCTAssertEqual(code(["--bogus"]), 2)
        XCTAssertEqual(code(["--colour=red"]), 2)
    }

    func testRolesByIdOrName() {
        XCTAssertEqual(DispatchCLI.resolveRole("kodzilla", roles: roles)?.id, "kodzilla")
        XCTAssertEqual(DispatchCLI.resolveRole("KODZILLA", roles: roles)?.id, "kodzilla")
        XCTAssertEqual(DispatchCLI.resolveRole("Шерлок", roles: roles)?.id, "sherlock")
        XCTAssertEqual(DispatchCLI.resolveRole("none", roles: roles)?.id, "none")
        XCTAssertEqual(DispatchCLI.resolveRole("Claude", roles: roles)?.id, "none")
        XCTAssertNil(DispatchCLI.resolveRole("pridira", roles: roles))
        XCTAssertNil(DispatchCLI.resolveRole("", roles: roles))
    }

    // MARK: Projects

    private let dirs: Set<String> = ["/Users/me/code/shop", "/Users/me/code/shop/app", "/Users/me/code/new",
                                     "/Users/me/code/tools", "/Users/me/code"]
    private var config: AppConfig {
        AppConfig(projects: [.init(name: "Shop", paths: ["~/code/shop"], color: "#EC4899", launchPath: "~/code/shop/app"),
                             .init(name: "tools", paths: ["~/code/tools"])])
    }

    private func resolve(_ arg: String, _ cfg: AppConfig? = nil, cwd: String = "/Users/me/code") throws -> DispatchCLI.Project {
        try DispatchCLI.resolveProject(arg, config: cfg ?? config, warpConfigs: [], cwd: cwd, home: home,
                                       isDirectory: { self.dirs.contains($0) }, realPath: { $0 })
    }

    func testProjectByNameWorksInItsLaunchFolder() throws {
        let p = try resolve("shop")
        XCTAssertEqual(p.name, "Shop")
        XCTAssertEqual(p.folder, "/Users/me/code/shop/app")
        XCTAssertEqual(p.index, 0)
        XCTAssertFalse(p.added)
        XCTAssertEqual(p.config, config)
    }

    func testProjectByPathOfAConfiguredProject() throws {
        let p = try resolve("~/code/tools")
        XCTAssertEqual(p.name, "tools")
        XCTAssertEqual(p.folder, "/Users/me/code/tools")
        XCTAssertFalse(p.added)
        // The folder a project starts in is that project, as for "+".
        XCTAssertEqual(try resolve("/Users/me/code/shop/app/").name, "Shop")
    }

    func testANewFolderIsAddedAsAProject() throws {
        let p = try resolve("new") // relative to the working directory
        XCTAssertTrue(p.added)
        XCTAssertEqual(p.name, "new")
        XCTAssertEqual(p.folder, "/Users/me/code/new")
        XCTAssertEqual(p.index, 2)
        XCTAssertEqual(p.config.projects.map(\.name), ["Shop", "tools", "new"])
        XCTAssertEqual(p.config.projects[2].paths, ["~/code/new"])
        XCTAssertNotNil(p.config.projects[2].color)
        XCTAssertEqual(try resolve("./new", cwd: "/Users/me/code").folder, "/Users/me/code/new")
        XCTAssertEqual(try resolve("../new", cwd: "/Users/me/code/tools").folder, "/Users/me/code/new")
    }

    func testUnknownProjectsAreErrorsAndChangeNothing() {
        XCTAssertThrowsError(try resolve("nothing")) { e in
            let m = (e as? DispatchError)?.message ?? ""
            XCTAssertTrue(m.contains("Shop, tools"), m)
            XCTAssertEqual((e as? DispatchError)?.code, 2)
        }
        XCTAssertThrowsError(try resolve("~/code/missing"))
        XCTAssertThrowsError(try resolve("x", AppConfig(projects: []))) { e in
            XCTAssertTrue(((e as? DispatchError)?.message ?? "").contains("пусто"))
        }
        // A configured project whose folder is gone.
        let gone = AppConfig(projects: [.init(name: "gone", paths: ["~/code/gone"])])
        XCTAssertThrowsError(try resolve("gone", gone))
    }

    // MARK: Which agent

    func testPlannerUsesAFreeAgentThenAddsThenWaits() {
        XCTAssertEqual(DispatchPlanner.pick(instances: 1, max: 3, isFree: { _ in true }), .use(1))
        XCTAssertEqual(DispatchPlanner.pick(instances: 3, max: 3, isFree: { $0 == 2 }), .use(2))
        XCTAssertEqual(DispatchPlanner.pick(instances: 1, max: 3, isFree: { _ in false }), .add(2))
        XCTAssertEqual(DispatchPlanner.pick(instances: 2, max: 3, isFree: { _ in false }), .add(3))
        XCTAssertEqual(DispatchPlanner.pick(instances: 3, max: 3, isFree: { _ in false }), .wait)
        XCTAssertEqual(DispatchPlanner.pick(instances: 1, max: 1, isFree: { _ in false }), .wait)
        XCTAssertEqual(DispatchPlanner.pick(instances: 0, max: 1, isFree: { _ in true }), .use(1))
    }

    func testTheMessageAsksForASummaryAndComesOffForTheTile() {
        let t = DispatchTask(id: "t-1", role: "kodzilla", project: "shop", folder: "/p", task: "  Почини тест\n")
        let m = DispatchPlanner.message(for: t)
        XCTAssertTrue(m.hasPrefix("Почини тест\n\n(Задача от Директора Маскарада, id t-1."))
        XCTAssertTrue(m.contains("«Итог: …»"))
        XCTAssertEqual(DispatchPlanner.withoutFooter(m), "Почини тест")
        XCTAssertEqual(DispatchPlanner.withoutFooter("просто текст"), "просто текст")
    }

    // MARK: Summaries

    func testSummaryTakesTheClosingLine() {
        XCTAssertEqual(DispatchSummary.make("Сделал правку.\n\nИтог: тест зелёный, причина в старом имени."),
                       "тест зелёный, причина в старом имени.")
        XCTAssertEqual(DispatchSummary.make("…\n**Итог:** `swift test` проходит"), "swift test проходит")
        XCTAssertEqual(DispatchSummary.make("Summary: done\nlater text"), "done")
        XCTAssertEqual(DispatchSummary.make("- Итог — три бага"), "три бага")
    }

    func testSummaryFallsBackToTheFirstLineOfProse() {
        XCTAssertEqual(DispatchSummary.make("## Результат\n\nНашёл **две** проблемы в [README](x.md).\n- одна"),
                       "Нашёл две проблемы в README.")
        XCTAssertEqual(DispatchSummary.make("```\ncode\n```\n| a | b |\nТекст после"), "Текст после")
        XCTAssertEqual(DispatchSummary.make("# Только заголовок"), "Только заголовок")
        XCTAssertNil(DispatchSummary.make("   \n\n"))
        let long = String(repeating: "слово ", count: 60)
        let s = DispatchSummary.make(long, limit: 40)!
        XCTAssertTrue(s.hasSuffix("…"))
        XCTAssertLessThanOrEqual(s.count, 41)
        XCTAssertFalse(s.contains("  "))
    }

    // MARK: Conversations keep the task and the result

    func testAConversationKeepsItsTaskAndResult() {
        var c = AgentConversation()
        c.userSent("Почини тест")
        XCTAssertEqual(c.lastTask, "Почини тест")
        XCTAssertEqual(AgentStatusEntry.state(of: c), .working)
        c.apply(.text("Смотрю."))
        c.apply(.result(ok: true, text: "Поправил.\nИтог: тест зелёный.", error: "", costUSD: 0.01, sessionId: "s"))
        XCTAssertEqual(c.lastAnswer, "Поправил.\nИтог: тест зелёный.")
        XCTAssertEqual(c.summary, "тест зелёный.")
        XCTAssertFalse(c.lastFailed)
        XCTAssertNotNil(c.finishedAt)
        XCTAssertEqual(AgentStatusEntry.state(of: c), .done)
        // The next turn keeps the old summary until it ends.
        c.userSent("Ещё")
        XCTAssertEqual(c.summary, "тест зелёный.")
        c.apply(.result(ok: false, text: "", error: "error_during_execution", costUSD: nil, sessionId: nil))
        XCTAssertTrue(c.lastFailed)
        XCTAssertEqual(c.summary, "не вышло: error_during_execution")
        XCTAssertEqual(c.lastAnswer, "Поправил.\nИтог: тест зелёный.")
    }

    func testTheStreamedReplyIsTheAnswerWhenTheResultHasNoText() {
        var c = AgentConversation()
        c.userSent("q")
        c.apply(.text("Первое."))
        c.apply(.text("Итог: второе."))
        c.apply(.result(ok: true, text: "", error: "", costUSD: nil, sessionId: nil))
        XCTAssertEqual(c.lastAnswer, "Первое.\n\nИтог: второе.")
        XCTAssertEqual(c.summary, "второе.")
    }

    func testAClickedRequestStopsSayingItWaits() {
        var c = AgentConversation()
        c.userSent("q")
        c.apply(.request(AgentRequest(id: "r1", kind: .permission, tool: "Bash", title: "Критичное действие: rm -rf")))
        c.apply(.activity("ждёт разрешения: запускает: rm -rf out1"))
        c.apply(.requestClosed(id: "r1"))
        XCTAssertEqual(c.activity, "думает…")
        XCTAssertEqual(AgentStatusEntry.state(of: c), .working)
        c.apply(.activity("читает record.mjs"))
        c.apply(.requestClosed(id: "other"))
        XCTAssertEqual(c.activity, "читает record.mjs")
    }

    func testAnErrorMidTurnIsAFailedResult() {
        var c = AgentConversation()
        c.userSent("q")
        c.apply(.error("sidecar завершился (код 1)"))
        XCTAssertFalse(c.busy)
        XCTAssertTrue(c.lastFailed)
        XCTAssertTrue(c.summary?.hasPrefix("не вышло: sidecar") == true)
    }

    func testAResetConfirmationDoesNotEndATurnStartedAfterIt() throws {
        XCTAssertEqual(AgentEvent(line: #"{"event":"closed","profile":"/p#none#1","reset":true}"#)?.kind, .cleared)
        XCTAssertEqual(AgentEvent(line: #"{"event":"closed","profile":"/p#none#1"}"#)?.kind, .closed)
        var c = AgentConversation()
        c.userSent("новая задача после сброса")
        c.apply(.cleared)
        XCTAssertTrue(c.busy)
        c.apply(.closed) // a session that really ended does end it
        XCTAssertFalse(c.busy)
    }

    func testARestoredTranscriptGivesTheTaskWithoutTheFooter() {
        var c = AgentConversation()
        let t = DispatchTask(id: "t-9", role: "kodzilla", project: "p", folder: "/p", task: "Сделай X")
        c.apply(.transcript(sessionId: "s", messages: [(.user, DispatchPlanner.message(for: t)), (.agent, "Сделал.\nИтог: X готов.")]))
        XCTAssertEqual(c.lastTask, "Сделай X")
        XCTAssertEqual(c.summary, "X готов.")
        XCTAssertEqual(c.messages.map(\.text).prefix(3), ["Задача от Директора Маскарада", "Сделай X", "Сделал.\nИтог: X готов."])
    }

    // MARK: Files

    private func tempPaths() throws -> Paths {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("csa-dispatch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return Paths(supportDir: dir, claudeDir: dir.appendingPathComponent(".claude"))
    }

    func testTaskIDs() {
        let d = Date(timeIntervalSince1970: 1_800_000_000)
        let id = DispatchNames.newTaskID(now: d, random: 0xab)
        XCTAssertTrue(id.hasPrefix("t-") && id.hasSuffix("-00ab"), id)
        XCTAssertTrue(DispatchNames.isValidTaskID(id))
        XCTAssertFalse(DispatchNames.isValidTaskID("../etc/passwd"))
        XCTAssertFalse(DispatchNames.isValidTaskID(".hidden"))
        XCTAssertFalse(DispatchNames.isValidTaskID(""))
        XCTAssertEqual(DispatchNames.agentID(role: "kodzilla", instance: 2, project: "shop"), "kodzilla-2@shop")
    }

    func testInboxAndTaskFilesRoundTrip() throws {
        let paths = try tempPaths()
        let a = DispatchTask(id: "t-a", role: "kodzilla", project: "shop", folder: "/p", task: "one",
                             createdAt: Date(timeIntervalSince1970: 100))
        var b = DispatchTask(id: "t-b", role: "sherlock", project: "shop", folder: "/p", task: "two",
                             createdAt: Date(timeIntervalSince1970: 200))
        try DispatchFiles.enqueue(a, paths: paths)
        XCTAssertEqual(DispatchFiles.inbox(paths).map(\.lastPathComponent), ["t-a.json"])
        XCTAssertEqual(DispatchFiles.find("t-a", paths: paths), a)
        // Nothing half-written or hidden is offered.
        try Data("{".utf8).write(to: DispatchFiles.inboxDir(paths).appendingPathComponent(".t-x.json.1.tmp"))
        XCTAssertEqual(DispatchFiles.inbox(paths).count, 1)

        b.status = .done
        b.answer = "ответ"
        try DispatchFiles.writeAtomically(b, to: DispatchFiles.taskFile(b.id, paths))
        try DispatchFiles.writeAtomically(a, to: DispatchFiles.taskFile(a.id, paths))
        b.summary = "второй раз"
        try DispatchFiles.writeAtomically(b, to: DispatchFiles.taskFile(b.id, paths)) // replaces
        XCTAssertEqual(DispatchFiles.allTasks(paths).map(\.id), ["t-b", "t-a"])
        XCTAssertEqual(DispatchFiles.find("t-b", paths: paths)?.summary, "второй раз")
        XCTAssertNil(DispatchFiles.find("../t-b", paths: paths))

        var e = AgentStatusEntry(id: "kodzilla-1@shop", role: "kodzilla", roleName: "Кодзилла", instance: 1,
                                 project: "shop", folder: "/p", state: .working)
        e.taskId = "t-a"
        let file = AgentStatusFile(pid: 42, updatedAt: Date(timeIntervalSince1970: 300), agents: [e], queued: ["t-c"])
        try DispatchFiles.writeAtomically(file, to: DispatchFiles.agentsFile(paths))
        XCTAssertEqual(DispatchFiles.loadAgents(paths), file)
    }

    func testOldTaskFilesStillDecode() throws {
        let json = #"{"id":"t-1","role":"none","project":"p","folder":"/p","task":"x","createdAt":"2026-12-12T10:00:00Z","status":"queued"}"#
        let t = try DispatchFiles.decoder.decode(DispatchTask.self, from: Data(json.utf8))
        XCTAssertNil(t.newDialog)
        XCTAssertNil(t.instance)
        XCTAssertNil(t.agentID)
        XCTAssertFalse(t.isFinished)
    }

    func testConfigSavesKeepABackupAndALogLine() throws {
        let paths = try tempPaths()
        let one = AppConfig(projects: [.init(name: "a", paths: ["~/a"])])
        try ConfigFile.save(one, paths: paths, reason: "first")
        var two = one
        two.addProject(forFolder: "/Users/me/b", home: home)
        try ConfigFile.save(two, paths: paths, reason: "dispatch added folder: ~/b")
        XCTAssertEqual(AppConfig.load(from: paths.configFile)?.projects.map(\.name), ["a", "b"])
        let backups = try FileManager.default.contentsOfDirectory(atPath: paths.supportDir.appendingPathComponent("config-backups").path)
        XCTAssertEqual(backups.count, 1)
        let log = try String(contentsOf: paths.supportDir.appendingPathComponent("config-changes.log"), encoding: .utf8)
        XCTAssertTrue(log.contains("dispatch added folder: ~/b; projects: [a] -> [a, b]"), log)
    }

    // MARK: What the command prints

    func testLookupByTaskThenAgent() {
        let t = DispatchTask(id: "t-1", role: "kodzilla", project: "Shop", folder: "/p", task: "x")
        var a1 = AgentStatusEntry(id: "kodzilla-1@Shop", role: "kodzilla", roleName: "Кодзилла", instance: 1,
                                  project: "Shop", folder: "/p", state: .done)
        a1.lastAnswer = "готово"
        let a2 = AgentStatusEntry(id: "kodzilla-2@Shop", role: "kodzilla", roleName: "Кодзилла", instance: 2,
                                  project: "Shop", folder: "/p", state: .working)
        XCTAssertEqual(DispatchReport.lookup("t-1", task: t, agents: [a1]), .task(t))
        XCTAssertEqual(DispatchReport.lookup("KODZILLA-2@shop", task: nil, agents: [a1, a2]), .agent(a2))
        XCTAssertEqual(DispatchReport.lookup("kodzilla@shop", task: nil, agents: [a2, a1]), .agent(a1))
        XCTAssertEqual(DispatchReport.lookup("pridira@shop", task: nil, agents: [a1]), .none)
    }

    func testStatusTextNamesAgentsAndTasks() {
        let now = Date()
        var working = AgentStatusEntry(id: "kodzilla-2@Shop", role: "kodzilla", roleName: "Кодзилла", instance: 2,
                                       project: "Shop", folder: "/p", state: .working)
        working.activity = "читает src/app.ts"
        working.taskId = "t-2"
        working.task = "Почини тест"
        working.branch = "overlay/kodzilla-2"
        var waiting = AgentStatusEntry(id: "pridira-1@Shop", role: "pridira", roleName: "Придира", instance: 1,
                                       project: "Shop", folder: "/p", state: .waiting)
        waiting.waitingFor = "Критичное действие: git push"
        var done = AgentStatusEntry(id: "sherlock-1@Shop", role: "sherlock", roleName: "Шерлок", instance: 1,
                                    project: "Shop", folder: "/p", state: .done)
        done.summary = "нашёл ответ"
        var t2 = DispatchTask(id: "t-2", role: "kodzilla", project: "Shop", folder: "/p", task: "Почини тест", createdAt: now)
        t2.status = .running
        t2.instance = 2
        let t3 = DispatchTask(id: "t-3", role: "pridira", project: "Shop", folder: "/p", task: "Ревью", createdAt: now)
        var t1 = DispatchTask(id: "t-1", role: "sherlock", project: "Shop", folder: "/p", task: "Найди", createdAt: now)
        t1.status = .failed
        t1.error = "сессия агента закончилась до ответа"
        let file = AgentStatusFile(pid: 7, updatedAt: now, agents: [working, waiting, done], queued: ["t-3"])
        let text = DispatchReport.status(agents: file, overlayRunning: true, tasks: [t3, t2, t1],
                                         roleNames: ["kodzilla": "Кодзилла", "pridira": "Придира", "sherlock": "Шерлок"], now: now)
        for needle in ["Оверлей работает (pid 7).", "Агенты: 3, работают 1, ждут 1.",
                       "kodzilla-2@Shop  работает  задача t-2", "сейчас: читает src/app.ts", "ветка: overlay/kodzilla-2",
                       "pridira-1@Shop  ждёт", "ждёт в оверлее: Критичное действие: git push",
                       "sherlock-1@Shop  готово", "итог: нашёл ответ",
                       "t-3", "Придира · Shop  ждёт свободного агента", "Кодзилла 2 · Shop  работает",
                       "ошибка: сессия агента закончилась до ответа"] {
            XCTAssertTrue(text.contains(needle), "no «\(needle)» in:\n\(text)")
        }
        let off = DispatchReport.status(agents: nil, overlayRunning: false, tasks: [])
        XCTAssertTrue(off.contains("Оверлей не запущен"))
        XCTAssertTrue(off.contains("Агенты: 0"))
    }
}

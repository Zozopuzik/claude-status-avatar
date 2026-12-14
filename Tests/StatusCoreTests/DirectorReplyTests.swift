import XCTest
@testable import StatusCore

final class DirectorReplyTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let names = ["kodzilla": "Кодзилла", "sherlock": "Шерлок"]

    private func tempPaths() throws -> Paths {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("csa-reply-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return Paths(supportDir: dir, claudeDir: dir.appendingPathComponent(".claude"))
    }

    private func task(_ id: String, _ status: DispatchTask.Status, role: String = "kodzilla", answer: String? = nil,
                      error: String? = nil, startedAgo: TimeInterval = 300, took: TimeInterval = 300) -> DispatchTask {
        var t = DispatchTask(id: id, role: role, project: "shop", folder: "/code/shop", task: "Почини тест",
                             createdAt: t0.addingTimeInterval(-startedAgo), status: status)
        t.instance = 1
        t.replyTo = "director-1"
        if status != .queued { t.startedAt = t0.addingTimeInterval(-startedAgo) }
        if status == .done || status == .failed { t.finishedAt = t0.addingTimeInterval(-startedAgo + took) }
        t.answer = answer
        t.error = error
        return t
    }

    private func agents(_ entries: [(task: String, state: AgentStatusEntry.State, waiting: String?)]) -> AgentStatusFile {
        AgentStatusFile(pid: 1, updatedAt: t0, agents: entries.enumerated().map { i, e in
            var a = AgentStatusEntry(id: "kodzilla-\(i + 1)@shop", role: "kodzilla", roleName: "Кодзилла", instance: i + 1,
                                     project: "shop", folder: "/code/shop", state: e.state)
            a.taskId = e.task
            a.waitingFor = e.waiting
            a.activity = e.state == .working ? "запускает: swift test" : nil
            return a
        })
    }

    private func text(_ d: DirectorReply.Decision) -> String? {
        if case .tell(let s, _) = d { return s }
        return nil
    }

    private func memory(_ d: DirectorReply.Decision) -> DirectorReply.Memory? {
        if case .tell(_, let m) = d { return m }
        return nil
    }

    func testWaitsWhileTheAgentWorks() {
        let d = DirectorReply.decide(tasks: [task("t-1", .running)], agents: agents([("t-1", .working, nil)]),
                                     overlayRunning: true, memory: .init(tasks: ["t-1"], holdingSince: t0), now: t0)
        XCTAssertEqual(d, .wait)
        let queued = DirectorReply.decide(tasks: [task("t-1", .queued)], agents: nil, overlayRunning: true,
                                          memory: .init(tasks: ["t-1"]), now: t0)
        XCTAssertEqual(queued, .wait)
    }

    func testFinishedTaskIsToldOnceWithTheAnswer() throws {
        let done = task("t-1", .done, answer: "Починил CartTests.\nНе проверено: e2e.\nИтог: тест зелёный.", took: 840)
        let d = DirectorReply.decide(tasks: [done], agents: nil, overlayRunning: true,
                                     memory: .init(tasks: ["t-1"], holdingSince: t0), now: t0, roleNames: names)
        let s = try XCTUnwrap(text(d))
        XCTAssertTrue(s.contains("### t-1 · Кодзилла · shop · готово за 14 мин"), s)
        XCTAssertTrue(s.contains("Ответ агента:\nПочинил CartTests.\nНе проверено: e2e."), s)
        XCTAssertTrue(s.contains("«агент не написал»"), s)
        let m = try XCTUnwrap(memory(d))
        XCTAssertEqual(m.told["t-1"], "final")
        XCTAssertTrue(m.quiet)
        XCTAssertEqual(DirectorReply.decide(tasks: [done], agents: nil, overlayRunning: true, memory: m, now: t0), .none)
    }

    func testFinishedOnesWaitForTheRestThenGoTogether() throws {
        let mem = DirectorReply.Memory(tasks: ["t-1", "t-2"], holdingSince: t0)
        let first = DirectorReply.decide(tasks: [task("t-1", .done, answer: "A"), task("t-2", .running)],
                                         agents: agents([("t-2", .working, nil)]), overlayRunning: true, memory: mem, now: t0)
        XCTAssertEqual(first, .wait)
        let both = DirectorReply.decide(tasks: [task("t-1", .done, answer: "A"), task("t-2", .failed, error: "упал билд")],
                                        agents: nil, overlayRunning: true, memory: mem, now: t0)
        let s = try XCTUnwrap(text(both))
        XCTAssertTrue(s.contains("### t-1 ") && s.contains("### t-2 "), s)
        XCTAssertTrue(s.contains("· ошибка через 5 мин"), s)
        XCTAssertTrue(s.contains("Ошибка: упал билд"), s)
    }

    func testAClickIsToldAtOnceAndEndsTheTurn() throws {
        let mem = DirectorReply.Memory(tasks: ["t-1", "t-2"], holdingSince: t0)
        let tasks = [task("t-1", .running), task("t-2", .running)]
        let file = agents([("t-1", .waiting, "Критичное действие: git push"), ("t-2", .working, nil)])
        let d = DirectorReply.decide(tasks: tasks, agents: file, overlayRunning: true, memory: mem, now: t0)
        let s = try XCTUnwrap(text(d))
        XCTAssertTrue(s.contains("Ждёт клика в оверлее: Критичное действие: git push"), s)
        XCTAssertTrue(s.contains("### t-2 · kodzilla · shop · ещё работает 5 мин"), s)
        XCTAssertTrue(s.contains("Сейчас: запускает: swift test"), s)
        let m = try XCTUnwrap(memory(d))
        XCTAssertTrue(m.quiet)
        XCTAssertEqual(m.told["t-1"], "wait:Критичное действие: git push")
        XCTAssertNil(m.told["t-2"])
        // The same click is not news: while it waits, the working one holds the next turn...
        var next = m
        next.quiet = false
        XCTAssertEqual(DirectorReply.decide(tasks: tasks, agents: file, overlayRunning: true, memory: next, now: t0), .wait)
        // ...and with nothing else going on it is said again, as how things stand.
        let again = DirectorReply.decide(tasks: [tasks[0]], agents: file, overlayRunning: true, memory: next, now: t0)
        XCTAssertTrue(try XCTUnwrap(text(again)).contains("Ждёт клика в оверлее: Критичное действие: git push"))
        XCTAssertEqual(memory(again)?.told, m.told)
        // Another request is news again.
        let other = agents([("t-1", .waiting, "Критичное действие: rm -rf build")])
        XCTAssertNotNil(text(DirectorReply.decide(tasks: [tasks[0]], agents: other, overlayRunning: true, memory: next, now: t0)))
    }

    func testOverlayDownIsToldAtOnce() throws {
        let mem = DirectorReply.Memory(tasks: ["t-1"], holdingSince: t0)
        let d = DirectorReply.decide(tasks: [task("t-1", .queued)], agents: nil, overlayRunning: false, memory: mem, now: t0)
        let s = try XCTUnwrap(text(d))
        XCTAssertTrue(s.contains("ждёт запуска оверлея"), s)
        let m = try XCTUnwrap(memory(d))
        XCTAssertEqual(m.told["t-1"], "offline")
        XCTAssertTrue(m.quiet)
        // With the overlay up again the task is waited for.
        XCTAssertEqual(DirectorReply.decide(tasks: [task("t-1", .queued)], agents: nil, overlayRunning: true, memory: m, now: t0), .wait)
    }

    func testOneTurnIsHeldAtMostMaxHold() throws {
        let mem = DirectorReply.Memory(tasks: ["t-1"], holdingSince: t0.addingTimeInterval(-7300))
        let d = DirectorReply.decide(tasks: [task("t-1", .running, startedAgo: 7400)], agents: agents([("t-1", .working, nil)]),
                                     overlayRunning: true, memory: mem, now: t0, maxHold: 7200)
        let s = try XCTUnwrap(text(d))
        XCTAssertTrue(s.contains("ещё работает 2 ч 3 мин"), s)
        XCTAssertTrue(s.contains("в следующем ходе этой сессии"), s)
        XCTAssertEqual(memory(d)?.quiet, true)
        XCTAssertNil(memory(d)?.told["t-1"])
    }

    func testDurations() {
        XCTAssertEqual(DirectorReply.duration(40), "40 с")
        XCTAssertEqual(DirectorReply.duration(840), "14 мин")
        XCTAssertEqual(DirectorReply.duration(7200), "2 ч")
        XCTAssertEqual(DirectorReply.duration(7500), "2 ч 5 мин")
    }

    func testLongAnswersAreCutAtALine() {
        let s = DirectorReply.clip(String(repeating: "строка\n", count: 2000), 100)
        XCTAssertTrue(s.hasSuffix("[…ответ обрезан, целиком: `dispatch --result`]"), s)
        XCTAssertLessThan(s.count, 160)
    }

    // MARK: - The Stop hook

    func testHoldWaitsUntilTheTaskIsDone() throws {
        let paths = try tempPaths()
        DirectorReply.remember(["t-1"], session: "director-1", paths: paths)
        try DispatchFiles.writeAtomically(task("t-1", .running), to: DispatchFiles.taskFile("t-1", paths))
        var clock = t0
        var polls = 0
        let reason = DirectorReply.hold(session: "director-1", stopHookActive: false, budget: 60, paths: paths,
                                        roleNames: names, overlayRunning: { true }, now: { clock },
                                        sleep: { s in
                                            clock = clock.addingTimeInterval(s)
                                            polls += 1
                                            if polls == 3 {
                                                try? DispatchFiles.writeAtomically(self.task("t-1", .done, answer: "Готово, тесты зелёные."),
                                                                                   to: DispatchFiles.taskFile("t-1", paths))
                                            }
                                        })
        XCTAssertEqual(polls, 3)
        XCTAssertTrue(try XCTUnwrap(reason).contains("Готово, тесты зелёные."))
        let m = try XCTUnwrap(DirectorReply.loadMemory("director-1", paths: paths))
        XCTAssertEqual(m.told["t-1"], "final")
        // The session told the sender and stops again: the turn ends.
        XCTAssertNil(DirectorReply.hold(session: "director-1", stopHookActive: true, budget: 60, paths: paths,
                                        overlayRunning: { true }, now: { clock }, sleep: { _ in XCTFail("no wait") }))
    }

    func testHoldGivesUpAfterTheBudgetAndWaitsInTheNextStop() throws {
        let paths = try tempPaths()
        DirectorReply.remember(["t-1"], session: "director-1", paths: paths)
        try DispatchFiles.writeAtomically(task("t-1", .running), to: DispatchFiles.taskFile("t-1", paths))
        var clock = t0
        let reason = DirectorReply.hold(session: "director-1", stopHookActive: false, budget: 10, paths: paths,
                                        roleNames: names, overlayRunning: { true }, now: { clock },
                                        sleep: { clock = clock.addingTimeInterval($0) })
        let s = try XCTUnwrap(reason)
        XCTAssertTrue(s.contains("Агенты ещё работают, жду."), s)
        XCTAssertTrue(s.contains("- t-1 · Кодзилла · shop"), s)
        XCTAssertLessThanOrEqual(clock.timeIntervalSince(t0), 10)
        // The turn's start is kept for the cap.
        XCTAssertEqual(DirectorReply.loadMemory("director-1", paths: paths)?.holdingSince, t0)
    }

    func testOtherSessionsReturnAtOnce() throws {
        let paths = try tempPaths()
        XCTAssertNil(DirectorReply.hold(session: "someone-else", stopHookActive: false, budget: 60, paths: paths,
                                        overlayRunning: { XCTFail("not asked"); return true },
                                        sleep: { _ in XCTFail("no wait") }))
    }

    func testANewTurnWaitsAgainAfterAClick() throws {
        let paths = try tempPaths()
        DirectorReply.saveMemory(.init(tasks: ["t-1"], told: ["t-1": "wait:git push"], holdingSince: t0, quiet: true),
                                 session: "director-1", paths: paths)
        try DispatchFiles.writeAtomically(task("t-1", .running), to: DispatchFiles.taskFile("t-1", paths))
        // Same turn, after telling about the click: let it end.
        XCTAssertNil(DirectorReply.hold(session: "director-1", stopHookActive: true, budget: 60, paths: paths,
                                        overlayRunning: { true }, sleep: { _ in XCTFail("no wait") }))
        // The next message to the session: the click was made, the agent works on, the turn waits for it.
        var clock = t0.addingTimeInterval(600)
        let reason = DirectorReply.hold(session: "director-1", stopHookActive: false, budget: 4, paths: paths,
                                        overlayRunning: { true }, now: { clock }, sleep: { clock = clock.addingTimeInterval($0) })
        XCTAssertTrue(try XCTUnwrap(reason).contains("Агенты ещё работают"))
    }

    func testAClickStillWaitingIsSaidOnceInANewTurn() throws {
        let paths = try tempPaths()
        DirectorReply.saveMemory(.init(tasks: ["t-1"], told: ["t-1": "wait:git push"], holdingSince: t0, quiet: true),
                                 session: "director-1", paths: paths)
        try DispatchFiles.writeAtomically(task("t-1", .running), to: DispatchFiles.taskFile("t-1", paths))
        try DispatchFiles.writeAtomically(agents([("t-1", .waiting, "git push")]), to: DispatchFiles.agentsFile(paths))
        let reason = DirectorReply.hold(session: "director-1", stopHookActive: false, budget: 60, paths: paths,
                                        roleNames: names, overlayRunning: { true }, sleep: { _ in XCTFail("no wait") })
        XCTAssertTrue(try XCTUnwrap(reason).contains("Ждёт клика в оверлее: git push"))
        XCTAssertNil(DirectorReply.hold(session: "director-1", stopHookActive: true, budget: 60, paths: paths,
                                        overlayRunning: { true }, sleep: { _ in XCTFail("no wait") }))
    }

    func testPendingContextNamesTheOpenTasks() throws {
        XCTAssertNil(DirectorReply.pendingContext(.init(tasks: ["t-1"], told: ["t-1": "final"])))
        let s = try XCTUnwrap(DirectorReply.pendingContext(.init(tasks: ["t-1", "t-2", "t-3"],
                                                                 told: ["t-1": "final", "t-2": "wait:git push"])))
        XCTAssertTrue(s.contains("t-2, t-3"), s)
        XCTAssertTrue(s.contains("Do not check on them with tools"), s)
    }

    func testTasksAddedWhileWaitingAreKept() throws {
        let paths = try tempPaths()
        DirectorReply.remember(["t-1"], session: "director-1", paths: paths)
        try DispatchFiles.writeAtomically(task("t-1", .running), to: DispatchFiles.taskFile("t-1", paths))
        var clock = t0
        var once = false
        let reason = DirectorReply.hold(session: "director-1", stopHookActive: false, budget: 60, paths: paths,
                                        overlayRunning: { true }, now: { clock },
                                        sleep: { s in
                                            clock = clock.addingTimeInterval(s)
                                            guard !once else { return }
                                            once = true
                                            DirectorReply.remember(["t-2"], session: "director-1", paths: paths)
                                            try? DispatchFiles.writeAtomically(self.task("t-1", .done, answer: "A"),
                                                                               to: DispatchFiles.taskFile("t-1", paths))
                                        })
        XCTAssertNotNil(reason)
        let m = try XCTUnwrap(DirectorReply.loadMemory("director-1", paths: paths))
        XCTAssertEqual(m.tasks, ["t-1", "t-2"])
        XCTAssertEqual(m.told["t-1"], "final")
    }

    func testAHookClaudeCodeGaveUpOnMarksNothing() throws {
        let paths = try tempPaths()
        DirectorReply.remember(["t-1"], session: "director-1", paths: paths)
        try DispatchFiles.writeAtomically(task("t-1", .done, answer: "A"), to: DispatchFiles.taskFile("t-1", paths))
        let before = try Data(contentsOf: DirectorReply.memoryFile("director-1", paths: paths))
        XCTAssertNil(DirectorReply.hold(session: "director-1", stopHookActive: false, budget: 60, paths: paths,
                                        overlayRunning: { true }, alive: { false }))
        XCTAssertEqual(try Data(contentsOf: DirectorReply.memoryFile("director-1", paths: paths)), before)
        // Heard in the next turn instead.
        XCTAssertNotNil(DirectorReply.hold(session: "director-1", stopHookActive: false, budget: 60, paths: paths,
                                           overlayRunning: { true }))
    }

    func testATaskWhoseRecordIsGoneIsDropped() throws {
        let paths = try tempPaths()
        DirectorReply.remember(["t-old"], session: "director-1", paths: paths)
        XCTAssertNil(DirectorReply.hold(session: "director-1", stopHookActive: false, budget: 60, paths: paths,
                                        overlayRunning: { true }, sleep: { _ in XCTFail("no wait") }))
        let m = try XCTUnwrap(DirectorReply.loadMemory("director-1", paths: paths))
        XCTAssertEqual(m.told["t-old"], "gone")
        XCTAssertNil(DirectorReply.pendingContext(m))
    }

    func testTheSameActionAskedAgainIsNews() throws {
        func file(_ requestID: String) -> AgentStatusFile {
            var f = agents([("t-1", .waiting, "Критичное действие: git push"), ("t-2", .working, nil)])
            f.agents[0].waitingId = requestID
            return f
        }
        let tasks = [task("t-1", .running), task("t-2", .running)]
        let first = DirectorReply.decide(tasks: tasks, agents: file("r1"), overlayRunning: true,
                                         memory: .init(tasks: ["t-1", "t-2"], holdingSince: t0), now: t0)
        var m = try XCTUnwrap(memory(first))
        XCTAssertEqual(m.told["t-1"], "wait:r1")
        m.quiet = false
        XCTAssertEqual(DirectorReply.decide(tasks: tasks, agents: file("r1"), overlayRunning: true, memory: m, now: t0), .wait)
        XCTAssertNotNil(text(DirectorReply.decide(tasks: tasks, agents: file("r2"), overlayRunning: true, memory: m, now: t0)))
    }

    func testOverlayStoppedMidTaskSaysSo() throws {
        let d = DirectorReply.decide(tasks: [task("t-1", .running)], agents: nil, overlayRunning: false,
                                     memory: .init(tasks: ["t-1"], holdingSince: t0), now: t0)
        let s = try XCTUnwrap(text(d))
        XCTAssertTrue(s.contains("· оверлей остановился"), s)
        XCTAssertTrue(s.contains("ход агента прервался"), s)
        XCTAssertFalse(s.contains("ждёт в inbox"), s)
    }

    // MARK: - From the Director's message

    func testEnqueueRemembersTheSessionAndTheTaskKeepsIt() throws {
        let paths = try tempPaths()
        let lines = DirectorMessage.enqueue(.init(items: [.init(role: "kodzilla", folder: "/tmp", task: "x"),
                                                          .init(role: "nobody", folder: "/tmp", task: "y")], problems: []),
                                            roles: [.none, AgentRole(id: "kodzilla", name: "Кодзилла")], paths: paths,
                                            replyTo: "director-1", isDirectory: { _ in true })
        let tasks = DispatchFiles.inbox(paths).compactMap(DispatchFiles.load)
        XCTAssertEqual(tasks.map(\.replyTo), ["director-1"])
        XCTAssertEqual(DirectorReply.loadMemory("director-1", paths: paths)?.tasks, tasks.map(\.id))
        XCTAssertTrue(lines[0].hasPrefix(tasks[0].id))
        // Round trip through the record the overlay keeps.
        let data = try DispatchFiles.encoder.encode(tasks[0])
        XCTAssertEqual(try DispatchFiles.decoder.decode(DispatchTask.self, from: data).replyTo, "director-1")
        // Without a session nothing is remembered.
        let other = try tempPaths()
        _ = DirectorMessage.enqueue(.init(items: [.init(role: "kodzilla", folder: "/tmp", task: "x")], problems: []),
                                    roles: [], paths: other, isDirectory: { _ in true })
        XCTAssertNil(DispatchFiles.inbox(other).compactMap(DispatchFiles.load).first?.replyTo)
        XCTAssertFalse(FileManager.default.fileExists(atPath: other.supportDir.appendingPathComponent("director-replies").path))
    }

    func testContextSaysTheTurnIsHeld() {
        let held = DirectorMessage.context(lines: ["t-1: kodzilla · ~/code · в очереди оверлея"], cli: "c",
                                           overlayRunning: true, holds: true)
        XCTAssertTrue(held.contains("keeps this turn open"))
        XCTAssertFalse(DirectorMessage.context(lines: ["t-1: x"], cli: "c", overlayRunning: true).contains("keeps this turn open"))
        XCTAssertFalse(DirectorMessage.context(lines: ["не принято: роли «x» нет"], cli: "c", overlayRunning: true, holds: true)
            .contains("keeps this turn open"))
    }
}

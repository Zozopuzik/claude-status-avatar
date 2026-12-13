import Foundation
import XCTest
@testable import StatusCore

/// The four tile states and Claude Code's registry overriding stale hooks.
final class LiveStateTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let home = "/Users/me"
    let support = URL(fileURLWithPath: "/tmp/csa")

    func rec(_ state: SessionState, reason: WaitReason? = nil, ago: TimeInterval = 30, event: String = "PreToolUse",
             cwd: String = "/Users/me/code/shop", remote: Bool = true) -> SessionRecord {
        SessionRecord(sessionId: "s1", cwd: cwd, state: state, waitReason: reason, tool: state == .working ? "Bash" : nil,
                      lastEvent: event, updatedAt: now.addingTimeInterval(-ago), startedAt: now.addingTimeInterval(-600),
                      claudePid: 10, remote: remote)
    }

    func registry(_ status: String, waitingFor: String? = nil, ago: TimeInterval = 5, session: String = "s1") -> RegistryEntry {
        RegistryEntry(pid: 10, sessionId: session, status: status, waitingFor: waitingFor,
                      statusUpdatedAt: now.addingTimeInterval(-ago).timeIntervalSince1970 * 1000)
    }

    // MARK: - Registry over hooks

    func testAnsweredPromptWhileTheCommandRunsIsWorking() {
        // PermissionRequest, then the person allowed it: the command runs for
        // minutes and PostToolUse comes only at its end.
        let fixed = Reconciler.reconcile(rec(.waiting, reason: .permission), registry: registry("busy"), alive: true, now: now)
        XCTAssertEqual(fixed?.state, .working)
        XCTAssertNil(fixed?.waitReason)
        XCTAssertEqual(fixed?.lastEvent, "RegistryBusy")
    }

    func testTurnWithoutPromptHookIsWorking() {
        XCTAssertEqual(Reconciler.reconcile(rec(.idle, event: "Stop"), registry: registry("busy"), alive: true, now: now)?.state, .working)
    }

    func testDeniedThenInterruptedPromptFallsAsleep() {
        let fixed = Reconciler.reconcile(rec(.waiting, reason: .permission), registry: registry("idle"), alive: true, now: now)
        XCTAssertEqual(fixed?.state, .idle)
        XCTAssertNil(fixed?.waitReason)
    }

    func testRegistryWaitingMapsTheReason() {
        XCTAssertEqual(Reconciler.reconcile(rec(.working), registry: registry("waiting", waitingFor: "permission prompt"),
                                            alive: true, now: now)?.waitReason, .permission)
        XCTAssertEqual(Reconciler.reconcile(rec(.working), registry: registry("waiting", waitingFor: "input needed"),
                                            alive: true, now: now)?.waitReason, .question)
        XCTAssertEqual(Reconciler.reconcile(rec(.working), registry: registry("waiting", waitingFor: "dialog open"),
                                            alive: true, now: now)?.waitReason, .other)
        // A question the hooks already know stays a question.
        XCTAssertEqual(Reconciler.reconcile(rec(.waiting, reason: .question), registry: registry("waiting", waitingFor: "permission prompt"),
                                            alive: true, now: now)?.waitReason, .question)
    }

    func testOlderOrForeignRegistryChangesNothing() {
        let r = rec(.waiting, reason: .permission, ago: 3)
        XCTAssertEqual(Reconciler.reconcile(r, registry: registry("busy", ago: 10), alive: true, now: now), r)
        XCTAssertEqual(Reconciler.reconcile(r, registry: registry("busy", ago: 2), alive: true, now: now), r)
        XCTAssertEqual(Reconciler.reconcile(r, registry: registry("busy", session: "other"), alive: true, now: now), r)
        XCTAssertEqual(Reconciler.reconcile(r, registry: registry("weird"), alive: true, now: now), r)
    }

    func testReusedPidIsNotTheSession() {
        let start = now.addingTimeInterval(-600)
        XCTAssertTrue(Reconciler.sameProcess(processStart: start.addingTimeInterval(-3600), sessionStart: start))
        XCTAssertTrue(Reconciler.sameProcess(processStart: start.addingTimeInterval(2), sessionStart: start))
        XCTAssertFalse(Reconciler.sameProcess(processStart: start.addingTimeInterval(60), sessionStart: start))
        XCTAssertFalse(Reconciler.sameProcess(processStart: nil, sessionStart: start))
    }

    // MARK: - Stop

    func testStopWithNoTurnRunningIsIgnored() {
        let ctx = HookContext(projectDir: "/Users/me/code/shop", claudePid: 10)
        let idle = rec(.idle, event: "Notification")
        XCTAssertEqual(HookReducer.apply(HookPayload(sessionId: "s1", event: "Stop"), to: idle, context: ctx, now: now), .ignore)
        guard case .write(let done) = HookReducer.apply(HookPayload(sessionId: "s1", event: "Stop"), to: rec(.working),
                                                        context: ctx, now: now) else { return XCTFail("Stop after work") }
        XCTAssertEqual(done.state, .idle)
        XCTAssertEqual(done.lastEvent, "Stop")
        // A session the hook sees for the first time still gets its Stop.
        guard case .write = HookReducer.apply(HookPayload(sessionId: "s1", event: "Stop"), to: nil, context: ctx, now: now)
        else { return XCTFail("first Stop") }
    }

    // MARK: - Tiles

    var config: AppConfig {
        AppConfig(projects: [.init(name: "shop", paths: ["~/code/shop"]), .init(name: "lab", paths: ["~/code/lab"])])
    }

    func build(_ records: [SessionRecord], remote: Set<String> = []) -> [ProjectStatus] {
        Aggregator.build(config: config, records: records, now: now, supportDir: support, home: home,
                         remoteControlFolders: remote)
    }

    func testFourStates() {
        XCTAssertEqual(build([rec(.working)])[0].display, .working)
        XCTAssertEqual(build([rec(.waiting, reason: .question)])[0].display, .waiting)
        XCTAssertEqual(build([rec(.idle, ago: 2, event: "Stop")])[0].display, .done)
        XCTAssertEqual(build([rec(.idle, ago: 60, event: "Stop")])[0].display, .sleeping)
        XCTAssertEqual(build([])[0].display, .offline)
    }

    func testRemoteControlWithoutSessionsIsSleepingNotOffline() {
        let p = build([], remote: ["/Users/me/code/shop/app"])
        XCTAssertTrue(p[0].remoteControl)
        XCTAssertEqual(p[0].display, .sleeping)
        XCTAssertFalse(p[1].remoteControl)
        XCTAssertEqual(p[1].display, .offline)
        // A remote-control outside every project lights none of them.
        XCTAssertEqual(build([], remote: ["/Users/me/elsewhere"]).map(\.display), [.offline, .offline])
    }

    func testStructuralKeyIgnoresToolAndTimes() {
        let a = build([rec(.working, ago: 5)])[0]
        var b = build([rec(.working, ago: 1)])[0]
        b.tool = "Read"
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(a.structuralKey, b.structuralKey)
        XCTAssertNotEqual(a.structuralKey, build([rec(.waiting, reason: .plan)])[0].structuralKey)
    }
}

/// Regression tests for the independent edge-case review.
final class EdgeCaseTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func rec(_ state: SessionState, reason: WaitReason? = nil, event: String = "PermissionRequest", ago: TimeInterval = 30) -> SessionRecord {
        SessionRecord(sessionId: "s1", cwd: "/x", state: state, waitReason: reason, lastEvent: event,
                      updatedAt: now.addingTimeInterval(-ago), startedAt: now.addingTimeInterval(-600), claudePid: 10)
    }

    func testIdlePromptAfterEscFallsAsleepWhenClaudeCodeSaysIdle() {
        let waiting = rec(.waiting, reason: .permission)
        let payload = HookPayload(sessionId: "s1", event: "Notification", notificationType: "idle_prompt")
        guard case .write(let r) = HookReducer.apply(payload, to: waiting, context: HookContext(registryStatus: "idle"), now: now)
        else { return XCTFail("write") }
        XCTAssertEqual(r.state, .idle)
        guard case .write(let kept) = HookReducer.apply(payload, to: waiting, context: HookContext(registryStatus: "waiting"), now: now)
        else { return XCTFail("write") }
        XCTAssertEqual(kept.state, .waiting, "an open question stays open")
    }

    func testStopCountsWhenClaudeCodeSawATurnTheHooksMissed() {
        let idle = rec(.idle, event: "Stop", ago: 60)
        let stop = HookPayload(sessionId: "s1", event: "Stop")
        guard case .write(let r) = HookReducer.apply(stop, to: idle, context: HookContext(registryStatus: "busy"), now: now)
        else { return XCTFail("Stop after a busy turn") }
        XCTAssertEqual(r.lastEvent, "Stop")
        XCTAssertEqual(HookReducer.apply(stop, to: idle, context: HookContext(registryStatus: "idle"), now: now), .ignore)
    }

    func testRegistryFromTheFutureIsIgnoredAndAMissingReasonIsFilled() {
        let future = RegistryEntry(sessionId: "s1", status: "idle", statusUpdatedAt: now.addingTimeInterval(3600).timeIntervalSince1970 * 1000)
        XCTAssertEqual(Reconciler.reconcile(rec(.working, event: "PreToolUse"), registry: future, alive: true, now: now)?.state, .working)
        let waiting = RegistryEntry(sessionId: "s1", status: "waiting", waitingFor: "input needed",
                                    statusUpdatedAt: now.addingTimeInterval(-2).timeIntervalSince1970 * 1000)
        XCTAssertEqual(Reconciler.reconcile(rec(.waiting, reason: nil), registry: waiting, alive: true, now: now)?.waitReason, .question)
    }

    func testPathsWithDotsAndOtherCaseMatch() {
        XCTAssertEqual(Aggregator.normalize("/Users/me/code/app/../shop/"), "/Users/me/code/shop")
        let projects = [AppConfig.Project(name: "shop", paths: ["~/code/shop"])]
        XCTAssertEqual(Aggregator.projectIndex(for: "/Users/me/code/Shop/src", in: projects, home: "/Users/me"), 0)
        XCTAssertEqual(Aggregator.projectIndex(for: "/Users/me/code/x/../shop", in: projects, home: "/Users/me"), 0)
        XCTAssertNil(Aggregator.projectIndex(for: "/Users/me/code/shop-old", in: projects, home: "/Users/me"))
    }

    func testOneBrokenProjectDoesNotSinkTheConfig() throws {
        let json = #"{"projects":[{"name":"ok","paths":["~/a"]},{"name":"no paths"},{"name":"str","paths":"~/b","autostart":"yes"},{"name":"t","paths":["~/c"],"color":5}],"showOtherProjects":"nope"}"#
        let cfg = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
        XCTAssertEqual(cfg.projects.map(\.name), ["ok", "str", "t"])
        XCTAssertEqual(cfg.projects[1].paths, ["~/b"])
        XCTAssertEqual(cfg.projects[1].autostart, true)
        XCTAssertNil(cfg.projects[2].color)
        XCTAssertTrue(cfg.showOtherProjects)
    }

    func testRolesTheSidecarWouldRefuseAreNotOffered() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("roles-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        for (folder, json) in [("a", #"{"id":"my_reader"}"#), ("b", #"{"id":"QA"}"#), ("c", #"{"id":"none"}"#),
                               ("d", #"{"id":"ok-1","maxInstances":2.5}"#)] {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent(folder), withIntermediateDirectories: true)
            try Data(json.utf8).write(to: dir.appendingPathComponent(folder).appendingPathComponent("role.json"))
        }
        let roles = AgentRoles.load(from: [dir])
        XCTAssertEqual(roles.map(\.id), ["none", "ok-1"])
        XCTAssertEqual(roles[1].maxInstances, 2)
    }

    func testSlashCommandsWithArgumentsGoToTheAgent() {
        XCTAssertEqual(SlashInput.action(for: "/new component Button"), .send)
        XCTAssertEqual(SlashInput.action(for: "/new"), .clear)
        XCTAssertEqual(SlashInput.action(for: "/model haiku please and rerun"), .model("haiku"))
    }

    func testNoticeAndForget() {
        XCTAssertEqual(AgentEvent(line: #"{"profile":"p","event":"notice","text":"общая папка"}"#)?.kind, .notice("общая папка"))
        XCTAssertEqual(AgentEvent(line: #"{"profile":"p","event":"forget"}"#)?.kind, .forget)
        var c = AgentConversation(sessionId: "gone")
        c.restoring = true
        c.apply(.forget)
        XCTAssertNil(c.sessionId)
        XCTAssertFalse(c.restoring)
        c.apply(.notice("общая папка"))
        XCTAssertEqual(c.messages.last?.role, .notice)
    }
}

/// Avatars name the agent (its role), and say which project it works on.
final class AgentTileTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let config = AppConfig(projects: [.init(name: "Магазин", paths: ["~/code/shop"], color: "#111111"),
                                      .init(name: "lab", paths: ["~/code/lab"])])

    func rec(_ id: String, _ cwd: String, _ state: SessionState) -> SessionRecord {
        SessionRecord(sessionId: id, cwd: cwd, state: state, tool: state == .working ? "Edit" : nil, lastEvent: "PreToolUse",
                      updatedAt: now, startedAt: now.addingTimeInterval(-60), claudePid: 1)
    }

    func testEachAgentGetsATileNamedByItsRole() {
        let agents = [
            "k2": AgentIdentity(roleID: "kodzilla", roleName: "Кодзилла", instance: 2, color: "#10B981", folder: "/Users/me/code/shop"),
            "k1": AgentIdentity(roleID: "kodzilla", roleName: "Кодзилла", instance: 1, color: "#10B981", folder: "/Users/me/code/shop"),
            "s": AgentIdentity(roleID: "sherlock", roleName: "Шерлок", folder: "/Users/me/code/shop", consult: true),
        ]
        let tiles = Aggregator.build(config: config, records: [
            rec("cli", "/Users/me/code/shop", .idle), rec("k2", "/Users/me/code/shop/src", .working),
            rec("k1", "/Users/me/code/shop", .idle), rec("s", "/Users/me/code/shop", .working),
        ], now: now, supportDir: URL(fileURLWithPath: "/tmp"), home: "/Users/me", agents: agents)
        XCTAssertEqual(tiles.map(\.title), ["Claude", "Кодзилла", "Кодзилла 2", "Шерлок", "Claude"])
        XCTAssertEqual(tiles.map(\.projectName), ["Магазин", "Магазин", "Магазин", "Магазин", "lab"])
        // The project's own tile keeps only sessions without a role.
        XCTAssertEqual(tiles[0].sessions.map(\.sessionId), ["cli"])
        XCTAssertEqual(tiles[0].configIndex, 0)
        let k2 = tiles[2]
        XCTAssertEqual(k2.display, .working)
        XCTAssertEqual(k2.tool, "Edit")
        XCTAssertNil(k2.configIndex, "no project menu items on an agent's tile")
        XCTAssertEqual(k2.projectIndex, 0)
        XCTAssertEqual(k2.color, "#10B981")
        XCTAssertEqual(k2.spokenName, "Кодзилла 2, Магазин")
        XCTAssertTrue(tiles[3].agent?.consult == true)
        XCTAssertNotEqual(tiles[1].structuralKey, tiles[2].structuralKey)
        XCTAssertFalse(tiles.contains { $0.title.contains("/") }, "no folders on avatars")
    }

    func testAnAgentInAWorktreeStaysOnItsProjectWithItsTaskAndSummary() {
        let agents = [
            "k2": AgentIdentity(roleID: "kodzilla", roleName: "Кодзилла", instance: 2, color: "#10B981",
                                folder: "/Users/me/code/shop", task: "Почини тест", summary: "тест зелёный"),
        ]
        let wt = "/Users/me/Library/Application Support/ClaudeStatusAvatar/worktrees/shop-1a2b/kodzilla-2"
        let tiles = Aggregator.build(config: config, records: [rec("k2", wt, .idle)],
                                     now: now, supportDir: URL(fileURLWithPath: "/tmp"), home: "/Users/me", agents: agents)
        let k2 = tiles.first { $0.agent != nil }
        XCTAssertEqual(k2?.projectName, "Магазин")
        XCTAssertEqual(k2?.projectIndex, 0)
        // Asleep, it stays: a project's agent tiles are not the passing ones of unknown folders.
        XCTAssertEqual(k2?.display, .sleeping)
        XCTAssertEqual(k2?.agent?.summary, "тест зелёный")
        var changed = agents
        changed["k2"]?.summary = "другой итог"
        let again = Aggregator.build(config: config, records: [rec("k2", wt, .idle)],
                                     now: now, supportDir: URL(fileURLWithPath: "/tmp"), home: "/Users/me", agents: changed)
        XCTAssertNotEqual(again.first { $0.agent != nil }?.structuralKey, k2?.structuralKey, "a new summary redraws the tile")
    }

    func testWithoutAgentsTheProjectTileIsClaude() {
        let tiles = Aggregator.build(config: config, records: [rec("a", "/Users/me/code/lab", .working)],
                                     now: now, supportDir: URL(fileURLWithPath: "/tmp"), home: "/Users/me")
        XCTAssertEqual(tiles.map(\.title), ["Claude", "Claude"])
        XCTAssertEqual(tiles[1].display, .working)
        XCTAssertEqual(tiles[1].projectName, "lab")
    }

    func testConsultSessionEventParses() {
        XCTAssertEqual(AgentEvent(line: #"{"profile":"/p#kodzilla#1","event":"consult_session","id":"c","sessionId":"s9","role":"sherlock"}"#)?.kind,
                       .consultSession(id: "c", sessionId: "s9", role: "sherlock"))
        XCTAssertNil(AgentEvent(line: #"{"profile":"/p#kodzilla#1","event":"consult_session","id":"c"}"#))
    }
}

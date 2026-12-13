import Foundation
import XCTest
@testable import StatusCore

final class HookReducerTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let ctx = HookContext(projectDir: "/Users/me/code/app", claudePid: 4242, entrypoint: "sdk-cli",
                          remote: true, bridgeSessionId: "session_01ABC")

    func run(_ event: String, tool: String? = nil, type: String? = nil, message: String? = nil,
             source: String? = nil, on existing: SessionRecord? = nil) -> HookOutcome {
        HookReducer.apply(HookPayload(sessionId: "s1", event: event, cwd: "/elsewhere", toolName: tool,
                                      notificationType: type, message: message, source: source),
                          to: existing, context: ctx, now: t0)
    }

    func record(_ o: HookOutcome) -> SessionRecord? {
        if case .write(let r) = o { return r }
        return nil
    }

    func testTurnLifecycle() {
        let start = record(run("SessionStart", source: "startup"))
        XCTAssertEqual(start?.state, .idle)
        let prompt = record(run("UserPromptSubmit", on: start))
        XCTAssertEqual(prompt?.state, .working)
        let tool = record(run("PreToolUse", tool: "Bash", on: prompt))
        XCTAssertEqual(tool?.state, .working)
        XCTAssertEqual(tool?.tool, "Bash")
        let after = record(run("PostToolUse", tool: "Bash", on: tool))
        XCTAssertEqual(after?.state, .working)
        XCTAssertNil(after?.tool)
        let stop = record(run("Stop", on: after))
        XCTAssertEqual(stop?.state, .idle)
        XCTAssertEqual(stop?.lastEvent, "Stop")
        XCTAssertEqual(run("SessionEnd", on: stop), .delete)
    }

    func testQuestionsAndPlansWait() {
        XCTAssertEqual(record(run("PreToolUse", tool: "AskUserQuestion"))?.waitReason, .question)
        XCTAssertEqual(record(run("PreToolUse", tool: "ExitPlanMode"))?.waitReason, .plan)
        let perm = record(run("PermissionRequest", tool: "Bash"))
        XCTAssertEqual(perm?.state, .waiting)
        XCTAssertEqual(perm?.waitReason, .permission)
        // Answering the question lets the tool finish: back to working.
        XCTAssertEqual(record(run("PostToolUse", tool: "AskUserQuestion", on: perm))?.state, .working)
    }

    func testRemoteControlQuestionStaysAQuestion() {
        // What a remote-control session sent on 2026-12-11 for one AskUserQuestion.
        let asked = record(run("PreToolUse", tool: "AskUserQuestion"))
        let prompt = record(run("PermissionRequest", tool: "AskUserQuestion", on: asked))
        XCTAssertEqual(prompt?.waitReason, .question)
        let note = record(run("Notification", type: "permission_prompt", on: prompt))
        XCTAssertEqual(note?.waitReason, .question)
        XCTAssertEqual(record(run("PermissionRequest", tool: "ExitPlanMode"))?.waitReason, .plan)
        // A real permission prompt for another tool is still a permission.
        XCTAssertEqual(record(run("PermissionRequest", tool: "Bash", on: record(run("PreToolUse", tool: "Bash"))))?.waitReason, .permission)
    }

    func testNotifications() {
        XCTAssertEqual(record(run("Notification", type: "permission_prompt"))?.waitReason, .permission)
        XCTAssertEqual(record(run("Notification", type: "elicitation_dialog"))?.waitReason, .question)
        XCTAssertEqual(record(run("Notification", type: "idle_prompt"))?.state, .idle)
        XCTAssertEqual(run("Notification", type: "auth_success"), .ignore)
        // No type: fall back to the text.
        XCTAssertEqual(record(run("Notification", message: "Claude needs your permission to use Bash"))?.state, .waiting)
        XCTAssertEqual(record(run("Notification", message: "Claude is waiting for your input"))?.state, .idle)
    }

    func testIdlePromptKeepsAnOpenQuestion() {
        let asking = record(run("PreToolUse", tool: "AskUserQuestion"))
        let later = record(run("Notification", type: "idle_prompt", on: asking))
        XCTAssertEqual(later?.state, .waiting)
        XCTAssertEqual(later?.waitReason, .question)
    }

    func testCompactionMidTurnKeepsWorking() {
        let working = record(run("PreToolUse", tool: "Edit"))
        XCTAssertEqual(record(run("SessionStart", source: "compact", on: working))?.state, .working)
        XCTAssertEqual(record(run("SessionStart", source: "clear", on: working))?.state, .idle)
    }

    func testContextAndFirstFolderWin() {
        let r = record(run("UserPromptSubmit"))
        XCTAssertEqual(r?.cwd, "/Users/me/code/app")
        XCTAssertEqual(r?.claudePid, 4242)
        XCTAssertEqual(r?.remote, true)
        XCTAssertEqual(r?.webURL?.absoluteString, "https://claude.ai/code/session_01ABC")
        XCTAssertEqual(r?.startedAt, t0)
    }

    func testUnknownEventsAreIgnored() {
        XCTAssertEqual(run("SubagentStop"), .ignore)
        XCTAssertEqual(run("SomethingNew"), .ignore)
    }

    func testPayloadParsing() {
        let json = #"{"session_id":"abc","hook_event_name":"PreToolUse","cwd":"/x","tool_name":"Bash","tool_input":{"command":"ls"}}"#
        let p = HookPayload(json: Data(json.utf8))
        XCTAssertEqual(p?.sessionId, "abc")
        XCTAssertEqual(p?.toolName, "Bash")
        XCTAssertNil(HookPayload(json: Data("not json".utf8)))
        XCTAssertNil(HookPayload(json: Data(#"{"hook_event_name":"Stop"}"#.utf8)))
    }
}

final class AggregatorTests: XCTestCase {
    let home = "/Users/me"
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let support = URL(fileURLWithPath: "/tmp/csa")

    var config: AppConfig {
        AppConfig(projects: [
            .init(name: "shop", paths: ["~/code/acme/shop"], avatar: "avatars/me.png", color: "#8B5CF6"),
            .init(name: "Garden", paths: ["~/code/garden"]),
        ])
    }

    func rec(_ id: String, _ cwd: String, _ state: SessionState, ago: TimeInterval = 0, event: String = "PreToolUse",
             remote: Bool = true, bridge: String? = nil) -> SessionRecord {
        SessionRecord(sessionId: id, cwd: cwd, state: state, lastEvent: event,
                      updatedAt: now.addingTimeInterval(-ago), startedAt: now.addingTimeInterval(-600),
                      remote: remote, bridgeSessionId: bridge)
    }

    func build(_ records: [SessionRecord], config: AppConfig? = nil) -> [ProjectStatus] {
        Aggregator.build(config: config ?? self.config, records: records, now: now, supportDir: support, home: home)
    }

    func testConfiguredProjectsAlwaysShowAndResolveAvatars() {
        let p = build([])
        XCTAssertEqual(p.map(\.name), ["shop", "Garden"])
        XCTAssertEqual(p.map(\.state), [.idle, .idle])
        XCTAssertEqual(p[0].avatarPath, "/tmp/csa/avatars/me.png")
        XCTAssertEqual(p[0].openURL.absoluteString, "https://claude.ai/code")
    }

    func testSubfoldersAndDeepestMatch() {
        XCTAssertEqual(Aggregator.projectIndex(for: "/Users/me/code/garden/garden-web", in: config.projects, home: home), 1)
        XCTAssertNil(Aggregator.projectIndex(for: "/Users/me/code/gardenOther", in: config.projects, home: home))
        let nested = [AppConfig.Project(name: "all", paths: ["~/code"]), .init(name: "garden", paths: ["~/code/garden/"])]
        XCTAssertEqual(Aggregator.projectIndex(for: "/Users/me/code/garden/x", in: nested, home: home), 1)
    }

    func testWaitingBeatsWorkingBeatsIdle() {
        let p = build([
            rec("a", "/Users/me/code/garden/garden-web", .working),
            rec("b", "/Users/me/code/garden", .waiting, bridge: "session_B"),
            rec("c", "/Users/me/code/garden", .idle),
        ])
        XCTAssertEqual(p[1].state, .waiting)
        XCTAssertEqual(p[1].sessions.count, 3)
        XCTAssertEqual(p[1].openURL.absoluteString, "https://claude.ai/code/session_B")
    }

    func testJustFinishedFadesAfterAFewSeconds() {
        XCTAssertTrue(build([rec("a", "/Users/me/code/garden", .idle, ago: 2, event: "Stop")])[1].justFinished)
        XCTAssertFalse(build([rec("a", "/Users/me/code/garden", .idle, ago: 30, event: "Stop")])[1].justFinished)
    }

    func testOtherProjectsShowOnlyWhileBusy() {
        let busy = build([rec("x", "/Users/me/code/sideproject", .working)])
        XCTAssertEqual(busy.map(\.name), ["shop", "Garden", "sideproject"])
        XCTAssertEqual(build([rec("x", "/Users/me/code/sideproject", .idle)]).count, 2)
        var hidden = config
        hidden.showOtherProjects = false
        XCTAssertEqual(build([rec("x", "/Users/me/code/sideproject", .working)], config: hidden).count, 2)
    }

    func testOnlyRemoteControlFilter() {
        var cfg = config
        cfg.onlyRemoteControl = true
        let p = build([rec("v", "/Users/me/code/acme/shop", .working, remote: false)], config: cfg)
        XCTAssertEqual(p[0].state, .idle)
    }

    func testConfigDefaultsWhenKeysMissing() throws {
        let cfg = try JSONDecoder().decode(AppConfig.self, from: Data(#"{"projects":[]}"#.utf8))
        XCTAssertTrue(cfg.showOtherProjects)
        XCTAssertFalse(cfg.onlyRemoteControl)
        XCTAssertEqual(cfg.openURL, "https://claude.ai/code")
    }
}

final class ReconcilerTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func working(ago: TimeInterval) -> SessionRecord {
        SessionRecord(sessionId: "s1", cwd: "/x", state: .working, tool: "Bash", lastEvent: "PreToolUse",
                      updatedAt: now.addingTimeInterval(-ago), startedAt: now.addingTimeInterval(-ago), claudePid: 1)
    }

    func registry(_ status: String, at: Date, session: String = "s1") -> RegistryEntry {
        let json = #"{"sessionId":"\#(session)","status":"\#(status)","statusUpdatedAt":\#(at.timeIntervalSince1970 * 1000)}"#
        return try! JSONDecoder().decode(RegistryEntry.self, from: Data(json.utf8))
    }

    func testDeadProcessIsDropped() {
        XCTAssertNil(Reconciler.reconcile(working(ago: 5), registry: nil, alive: false, now: now))
        XCTAssertNotNil(Reconciler.reconcile(working(ago: 5), registry: nil, alive: true, now: now))
    }

    func testUnknownProcessExpires() {
        XCTAssertNotNil(Reconciler.reconcile(working(ago: 3600), registry: nil, alive: nil, now: now))
        XCTAssertNil(Reconciler.reconcile(working(ago: 7 * 3600), registry: nil, alive: nil, now: now))
    }

    func testInterruptedTurnFallsAsleep() {
        let r = working(ago: 60)
        let fixed = Reconciler.reconcile(r, registry: registry("idle", at: now.addingTimeInterval(-10)), alive: true, now: now)
        XCTAssertEqual(fixed?.state, .idle)
        XCTAssertNil(fixed?.tool)
        // An idle mark older than our last event, or another session's, changes nothing.
        XCTAssertEqual(Reconciler.reconcile(r, registry: registry("idle", at: now.addingTimeInterval(-120)), alive: true, now: now)?.state, .working)
        XCTAssertEqual(Reconciler.reconcile(r, registry: registry("idle", at: now, session: "other"), alive: true, now: now)?.state, .working)
        XCTAssertEqual(Reconciler.reconcile(r, registry: registry("busy", at: now), alive: true, now: now)?.state, .working)
    }

    func testRecordRoundTripsThroughDisk() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("csa-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("s1.json")
        let r = working(ago: 0)
        try r.write(to: url)
        XCTAssertEqual(SessionRecord.load(from: url), r)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["s1.json"])
    }

    func testFileNamesAreSafe() {
        XCTAssertEqual(Paths.safeFileName("../../etc/passwd"), ".._.._etc_passwd")
        XCTAssertEqual(Paths.safeFileName(""), "unknown")
    }
}

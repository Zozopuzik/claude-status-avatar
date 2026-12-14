import Foundation
import XCTest
@testable import StatusCore

final class AgentTests: XCTestCase {
    let home = "/Users/me"

    // MARK: Profiles

    func testProfilePerProjectInItsLaunchFolder() {
        let config = AppConfig(projects: [
            .init(name: "shop", paths: ["~/code/acme/shop"], color: "#8B5CF6"),
            .init(name: "Garden", paths: ["~/code/garden"]),
            .init(name: "Game", paths: ["~/code/game"], launchPath: "~/code/game/app"),
            .init(name: "Gone", paths: ["~/code/deleted"]),
            .init(name: "Twin", paths: ["~/code/acme/shop"]),
        ])
        let warp = WarpLaunchConfig(name: "Claude RC garden-web", cwds: ["/Users/me/code/garden/garden-web"],
                                    commands: ["caffeinate -i claude remote-control --spawn same-dir"])
        let profiles = AgentProfiles.build(config: config, warpConfigs: [warp], home: home,
                                           exists: { !$0.hasSuffix("/deleted") })
        XCTAssertEqual(profiles.map(\.name), ["shop", "Garden", "Game"])
        XCTAssertEqual(profiles.map(\.folder), [
            "/Users/me/code/acme/shop",
            "/Users/me/code/garden/garden-web", // the folder its tile starts in
            "/Users/me/code/game/app",
        ])
        XCTAssertEqual(profiles[0].color, "#8B5CF6")
        XCTAssertEqual(profiles.map(\.configIndex), [0, 1, 2])
        // The folder is the id: it survives renames and reordering.
        XCTAssertEqual(profiles[0].id, "/Users/me/code/acme/shop")
    }

    func testPickKeepsTheRememberedProfile() {
        let a = AgentProfile(name: "a", color: nil, folder: "/a", configIndex: 0)
        let b = AgentProfile(name: "b", color: nil, folder: "/b", configIndex: 1)
        XCTAssertEqual(AgentProfiles.pick("/b", in: [a, b]), b)
        XCTAssertEqual(AgentProfiles.pick("/gone", in: [a, b]), a)
        XCTAssertNil(AgentProfiles.pick(nil, in: []))
    }

    // MARK: Wire format

    func testCommandsAreSingleJSONLines() throws {
        let key = ConversationKey(folder: "/p", role: "kodzilla", instance: 2)
        let send = AgentCommand.send(key: key, text: "line 1\nline \"2\"", attachments: ["/tmp/a.png"], resume: "s-1",
                                     mode: "auto", model: nil).line
        XCTAssertTrue(send.hasSuffix("\n"))
        XCTAssertEqual(send.filter { $0 == "\n" }.count, 1)
        let o = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(send.utf8)) as? [String: Any])
        XCTAssertEqual(o["cmd"] as? String, "send")
        XCTAssertEqual(o["profile"] as? String, "/p#kodzilla#2")
        XCTAssertEqual(o["cwd"] as? String, "/p")
        XCTAssertEqual(o["role"] as? String, "kodzilla")
        XCTAssertEqual(o["instance"] as? Int, 2)
        XCTAssertEqual(o["text"] as? String, "line 1\nline \"2\"")
        XCTAssertEqual(o["resume"] as? String, "s-1")
        XCTAssertEqual((o["attachments"] as? [[String: String]])?.first?["path"], "/tmp/a.png")
        XCTAssertNil(o["model"])

        let decide = AgentCommand.decide(profile: "/p#none#1", id: "r1", allow: false, answers: [:]).line
        let d = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(decide.utf8)) as? [String: Any])
        XCTAssertEqual(d["allow"] as? Bool, false)
        XCTAssertNil(d["answers"])
        let plain = AgentCommand.send(key: ConversationKey(folder: "p", role: "none"), text: "t", attachments: [], resume: nil, mode: nil, model: nil)
        let po = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(plain.line.utf8)) as? [String: Any])
        XCTAssertNil(po["resume"])
        XCTAssertNil(po["attachments"])
        let load = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(AgentCommand.load(key: key, sessionId: "old").line.utf8)) as? [String: Any])
        XCTAssertEqual(load["cmd"] as? String, "load")
        XCTAssertEqual(load["sessionId"] as? String, "old")
        let model = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(AgentCommand.setModel(key: key, model: nil).line.utf8)) as? [String: Any])
        XCTAssertTrue(model["model"] is NSNull)
    }

    func testConversationKeysRoundTrip() {
        let k = ConversationKey(folder: "/Users/me/my#odd folder", role: "pridira", instance: 3)
        XCTAssertEqual(ConversationKey(id: k.id), k)
        XCTAssertNil(ConversationKey(id: "/no/role"))
        XCTAssertEqual(ConversationKey(folder: "/a", role: "x", instance: 0).instance, 1)
    }

    func testRolesLoadFromFolders() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("roles-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        for (id, json) in [("b", #"{"id":"b","name":"Бэ","order":20,"maxInstances":9}"#), ("a", #"{"id":"a","name":"А","order":10}"#)] {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent(id), withIntermediateDirectories: true)
            try Data(json.utf8).write(to: dir.appendingPathComponent(id).appendingPathComponent("role.json"))
        }
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("broken"), withIntermediateDirectories: true)
        try Data("{".utf8).write(to: dir.appendingPathComponent("broken/role.json"))
        let roles = AgentRoles.load(from: [dir, dir.appendingPathComponent("missing")])
        XCTAssertEqual(roles.map(\.id), ["none", "a", "b"])
        XCTAssertEqual(roles[2].maxInstances, 5)
        XCTAssertEqual(roles[1].symbol, "person.fill")
    }

    func testTheBundledRolesParse() {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let roles = AgentRoles.load(from: [repo.appendingPathComponent("roles")])
        XCTAssertEqual(roles.map(\.id), ["none", "kodzilla", "bagoed", "sherlock", "doproschik", "pridira"])
        XCTAssertEqual(roles.first { $0.id == "kodzilla" }?.maxInstances, 3)
        XCTAssertEqual(roles.first { $0.id == "kodzilla" }?.worktreePerInstance, true)
    }

    func testSlashInput() {
        XCTAssertEqual(SlashInput.action(for: "/clear"), .clear)
        XCTAssertEqual(SlashInput.action(for: "/model haiku"), .model("haiku"))
        XCTAssertEqual(SlashInput.action(for: "/model"), .model(nil))
        XCTAssertEqual(SlashInput.action(for: "/mode plan"), .mode(.plan))
        XCTAssertEqual(SlashInput.action(for: "/mode план"), .mode(.plan))
        XCTAssertEqual(SlashInput.action(for: "/mode nope"), .send)
        XCTAssertEqual(SlashInput.action(for: "/compact keep the API notes"), .send)
        XCTAssertEqual(SlashInput.action(for: "hello /clear"), .send)
        let cmds = [SlashCommand(name: "compact"), SlashCommand(name: "review"), SlashCommand(name: "kodzilla:finish-task")]
        XCTAssertEqual(SlashInput.suggestions(for: "/co", in: cmds).map(\.name), ["compact"])
        XCTAssertEqual(SlashInput.suggestions(for: "/finish", in: cmds).map(\.name), ["kodzilla:finish-task"])
        XCTAssertEqual(SlashInput.suggestions(for: "/", in: cmds).prefix(3).map(\.name), ["clear", "model", "mode"])
        XCTAssertTrue(SlashInput.suggestions(for: "/compact now", in: cmds).isEmpty)
        XCTAssertTrue(SlashInput.suggestions(for: "plain", in: cmds).isEmpty)
    }

    func testEventsParse() {
        XCTAssertEqual(AgentEvent(line: #"{"event":"ready","pid":1}"#)?.kind, .ready)
        XCTAssertEqual(AgentEvent(line: #"{"profile":"/p","event":"activity","text":"читает a.swift"}"#),
                       AgentEvent(profile: "/p", kind: .activity("читает a.swift")))
        let perm = AgentEvent(line: #"{"profile":"/p","event":"permission","id":"r1","tool":"Bash","title":"Claude wants to run ls","detail":"ls -la"}"#)
        guard case .request(let r)? = perm?.kind else { return XCTFail("not a request") }
        XCTAssertEqual(r.kind, .permission)
        XCTAssertEqual(r.detail, "ls -la")
        let q = AgentEvent(line: #"{"profile":"/p","event":"question","id":"q1","tool":"AskUserQuestion","title":"t","questions":[{"question":"Which?","header":"H","multiSelect":false,"options":[{"label":"A","description":"a"},{"label":"B","description":"b"}]}]}"#)
        guard case .request(let qr)? = q?.kind else { return XCTFail("not a question") }
        XCTAssertEqual(qr.kind, .question)
        XCTAssertEqual(qr.questions.first?.options.map(\.label), ["A", "B"])
        XCTAssertEqual(AgentEvent(line: #"{"profile":"/p","event":"result","ok":true,"text":"done","error":"","costUSD":0.25,"sessionId":"s"}"#)?.kind,
                       .result(ok: true, text: "done", error: "", costUSD: 0.25, sessionId: "s"))
        // Not ours, broken, or missing the profile: dropped.
        XCTAssertNil(AgentEvent(line: "garbage"))
        XCTAssertNil(AgentEvent(line: #"{"profile":"/p","event":"mystery"}"#))
        XCTAssertNil(AgentEvent(line: #"{"event":"text","text":"no profile"}"#))
        XCTAssertNil(AgentEvent(line: #"{"profile":"/p","event":"permission","tool":"Bash"}"#)) // no id
    }

    // MARK: Conversation

    func testATurnFromSendToResult() {
        var c = AgentConversation()
        c.userSent("сделай X")
        XCTAssertTrue(c.busy)
        c.apply(.session(id: "s-1", model: "m", permissionMode: "default", skills: ["greeter"]))
        c.apply(.activity("читает a.swift"))
        XCTAssertEqual(c.activity, "читает a.swift")
        c.apply(.text("Первая часть."))
        c.apply(.activity("правит a.swift"))
        c.apply(.text("Готово."))
        c.apply(.result(ok: true, text: "Готово.", error: "", costUSD: 0.1, sessionId: "s-1"))
        XCTAssertFalse(c.busy)
        XCTAssertNil(c.activity)
        XCTAssertEqual(c.sessionId, "s-1")
        XCTAssertEqual(c.skills, ["greeter"])
        // One agent reply per turn, its text blocks joined; the result text is not repeated.
        XCTAssertEqual(c.messages.map(\.role), [.user, .agent])
        XCTAssertEqual(c.messages.last?.text, "Первая часть.\n\nГотово.")
    }

    func testResultTextShowsWhenTheTurnWroteNothing() {
        var c = AgentConversation()
        c.userSent("q")
        c.apply(.result(ok: true, text: "only here", error: "", costUSD: nil, sessionId: nil))
        XCTAssertEqual(c.messages.last?.text, "only here")
        c.userSent("q2")
        c.apply(.result(ok: false, text: "", error: "rate limited", costUSD: nil, sessionId: nil))
        XCTAssertEqual(c.messages.last?.role, .notice)
        XCTAssertEqual(c.messages.last?.text, "Ошибка: rate limited")
    }

    func testRequestsComeAndGo() {
        var c = AgentConversation()
        c.userSent("run it")
        let r = AgentRequest(id: "r1", kind: .permission, tool: "Bash", title: "t", detail: "ls")
        c.apply(.request(r))
        c.apply(.request(r)) // the same request twice is one card
        XCTAssertEqual(c.requests, [r])
        c.apply(.requestClosed(id: "r1"))
        XCTAssertTrue(c.requests.isEmpty)
        c.apply(.request(r))
        c.apply(.closed) // the session ended under it
        XCTAssertTrue(c.requests.isEmpty)
        XCTAssertFalse(c.busy)
    }

    func testErrorsEndTheTurnAndTheHistoryIsCapped() {
        var c = AgentConversation()
        c.userSent("x")
        c.apply(.error("sidecar завершился"))
        XCTAssertFalse(c.busy)
        XCTAssertEqual(c.messages.last?.text, "Ошибка: sidecar завершился")
        for i in 0..<(AgentConversation.keep + 10) { c.note("n\(i)") }
        XCTAssertEqual(c.messages.count, AgentConversation.keep)
        XCTAssertEqual(c.messages.last?.text, "n\(AgentConversation.keep + 9)")
        c.clear()
        XCTAssertTrue(c.isEmpty)
        XCTAssertNil(c.sessionId)
    }

    func testConsultsMetaHistoryTranscriptAndWorktree() {
        var c = AgentConversation()
        c.userSent("сделай и спроси ревьюера", attachments: ["shot.png"])
        XCTAssertEqual(c.messages.first?.attachments, ["shot.png"])
        let ask = ConsultInfo(id: "c1", from: "Кодзилла", to: "Придира", toRole: "pridira", question: "ок?", status: .asking)
        c.apply(.consult(ask))
        XCTAssertEqual(c.activity, "спрашивает: Придира")
        c.apply(.consultActivity(id: "c1", text: "читает a.swift"))
        XCTAssertEqual(c.messages.last?.consult?.activity, "читает a.swift")
        var done = ask
        done.status = .answered
        done.answer = "Verdict: Ready to merge"
        c.apply(.consult(done))
        XCTAssertEqual(c.messages.filter { $0.role == .consult }.count, 1)
        XCTAssertEqual(c.messages.last?.consult?.status, .answered)
        XCTAssertNil(c.messages.last?.consult?.activity)
        // Text after a consult starts a new agent message.
        c.apply(.text("Ревью прошло."))
        XCTAssertEqual(c.messages.last?.role, .agent)

        c.apply(.meta(commands: [SlashCommand(name: "compact")], models: [ModelChoice(value: "haiku", displayName: "Haiku")], model: nil, mode: "plan"))
        XCTAssertEqual(c.commands.map(\.name), ["compact"])
        XCTAssertEqual(c.mode, .plan)
        c.model = "haiku"
        c.apply(.meta(commands: nil, models: nil, model: "haiku", mode: "auto"))
        XCTAssertEqual(c.model, "haiku")
        XCTAssertEqual(c.commands.map(\.name), ["compact"], "a model switch keeps the command list")
        c.apply(.worktree(path: "/wt/kodzilla-2", branch: "overlay/kodzilla-2"))
        XCTAssertEqual(c.worktree?.branch, "overlay/kodzilla-2")
        c.apply(.history([PastSession(id: "old", title: "Earlier")]))
        XCTAssertEqual(c.history?.first?.id, "old")
        c.restoring = true
        c.apply(.transcript(sessionId: "old", messages: [(.user, "hi"), (.agent, "hello")]))
        XCTAssertFalse(c.restoring)
        XCTAssertEqual(c.sessionId, "old")
        XCTAssertEqual(c.messages.map(\.role), [.user, .agent, .notice])
        c.clear()
        XCTAssertEqual(c.model, "haiku", "clearing keeps the chosen model")
    }

    func testNewEventsParse() {
        XCTAssertEqual(AgentEvent(line: #"{"profile":"/p#a#1","event":"permission","id":"r","tool":"Bash","title":"t","detail":"git push","critical":"push"}"#)?.kind,
                       .request(AgentRequest(id: "r", kind: .permission, tool: "Bash", title: "t", detail: "git push", critical: "push")))
        XCTAssertEqual(AgentEvent(line: #"{"profile":"p","event":"consult","id":"c","from":"A","to":"B","toRole":"b","question":"q","status":"answered","answer":"x"}"#)?.kind,
                       .consult(ConsultInfo(id: "c", from: "A", to: "B", toRole: "b", question: "q", status: .answered, answer: "x")))
        XCTAssertEqual(AgentEvent(line: #"{"profile":"p","event":"worktree","path":"/w","branch":"overlay/x-2","created":true}"#)?.kind,
                       .worktree(path: "/w", branch: "overlay/x-2"))
        XCTAssertEqual(AgentEvent(line: #"{"profile":"p","event":"history","sessions":[{"id":"s","title":"T","lastModified":1800000000000,"branch":"main"}]}"#)?.kind,
                       .history([PastSession(id: "s", title: "T", lastModified: Date(timeIntervalSince1970: 1_800_000_000), branch: "main")]))
        XCTAssertEqual(AgentEvent(line: #"{"profile":"p","event":"meta","model":"haiku","mode":"auto"}"#)?.kind,
                       .meta(commands: nil, models: nil, model: "haiku", mode: "auto"))
        XCTAssertEqual(AgentEvent(line: #"{"profile":"p","event":"auto_allowed","tool":"Bash"}"#)?.kind, .autoAllowed(tool: "Bash"))
        XCTAssertNil(AgentEvent(line: #"{"profile":"p","event":"consult","from":"A"}"#)) // no id
    }

    // MARK: Runtime lookup

    func testNodeAndPathLookup() {
        let list = AgentRuntime.nodeCandidates(home: home, env: ["CSA_NODE": "/custom/node"],
                                               loginPath: "/opt/homebrew/bin:/Users/me/.volta/bin")
        XCTAssertEqual(list.first, "/custom/node")
        XCTAssertEqual(list.filter { $0 == "/opt/homebrew/bin/node" }.count, 1)
        XCTAssertTrue(list.contains("/usr/local/bin/node"))
        XCTAssertEqual(AgentRuntime.mergedPath(loginPath: "/a:/opt/homebrew/bin", current: "/usr/bin:/a"),
                       "/a:/opt/homebrew/bin:/usr/bin:/opt/homebrew/sbin:/usr/local/bin:/bin:/usr/sbin:/sbin")
        XCTAssertTrue(AgentRuntime.mergedPath(loginPath: nil, current: nil).hasPrefix("/opt/homebrew/bin"))
    }
}

final class PanelFitTests: XCTestCase {
    let screen = CGRect(x: 0, y: 0, width: 3440, height: 1415)

    func testStaysPutWhenItFits() {
        XCTAssertEqual(PanelFit.topLeft(anchor: CGPoint(x: 2899, y: 1290), size: CGSize(width: 394, height: 147), visible: screen),
                       CGPoint(x: 2899, y: 1290))
    }

    func testMovesLeftAndUpJustEnough() {
        // The chat panel opened next to the right edge, low on the screen.
        XCTAssertEqual(PanelFit.topLeft(anchor: CGPoint(x: 3200, y: 300), size: CGSize(width: 460, height: 420), visible: screen),
                       CGPoint(x: 2980, y: 420))
    }

    func testTooBigKeepsTheTopLeftOnScreen() {
        XCTAssertEqual(PanelFit.topLeft(anchor: CGPoint(x: 100, y: 500), size: CGSize(width: 4000, height: 2000), visible: screen),
                       CGPoint(x: 0, y: 1415))
    }
}

final class NewAgentMenuTests: XCTestCase {
    func testRolesFirstPlainClaudeLast() {
        let roles = [AgentRole.none, AgentRole(id: "kodzilla", name: "Кодзилла"), AgentRole(id: "pridira", name: "Придира")]
        XCTAssertEqual(AgentRoles.menuOrder(roles).map(\.id), ["kodzilla", "pridira", "none"])
        XCTAssertEqual(AgentRoles.menuOrder([.none]).map(\.id), ["none"])
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        XCTAssertEqual(AgentRoles.menuOrder(AgentRoles.load(from: [repo.appendingPathComponent("roles")])).map(\.name),
                       ["Кодзилла", "Багоед", "Шерлок", "Допросчик", "Придира", "Claude"])
    }

    func testStepsLogWhatTheAgentDidBetweenMessages() {
        var c = AgentConversation()
        c.userSent("Почини тест")
        c.apply(.activity("думает…"))
        c.apply(.activity("читает Tests/CartTests.swift"))
        c.apply(.activity("читает Tests/CartTests.swift"))
        c.apply(.activity("думает…"))
        c.apply(.text("Нашёл причину."))
        c.apply(.activity("запускает: swift test"))
        c.apply(.activity("ждёт разрешения: git push"))
        XCTAssertEqual(c.steps.map(\.text), ["читает Tests/CartTests.swift", "запускает: swift test", "ждёт разрешения: git push"])
        let user = c.messages[0].id, reply = c.messages[1].id
        XCTAssertEqual(c.steps.map(\.after), [user, reply, reply])
        XCTAssertEqual(Set(c.steps.map(\.id)).count, 3)
        // A restored transcript has no steps; a new dialog neither.
        var restored = c
        restored.apply(.transcript(sessionId: "s", messages: [(role: .user, text: "x")]))
        XCTAssertTrue(restored.steps.isEmpty)
        c.clear()
        XCTAssertTrue(c.steps.isEmpty)
    }

    func testStepsGoWithTheMessagesThatDropOff() {
        var c = AgentConversation()
        c.userSent("first")
        c.apply(.activity("читает a"))
        for i in 0..<AgentConversation.keep { c.note("n\(i)") }
        c.apply(.activity("читает b"))
        XCTAssertEqual(c.steps.map(\.text), ["читает b"])
    }
}

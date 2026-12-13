import Foundation
import XCTest
@testable import StatusCore

final class AnnouncementTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func project(_ name: String, _ sessions: [SessionRecord], spoken: String? = nil) -> ProjectStatus {
        ProjectStatus(id: name, name: name, spokenName: spoken, color: nil, avatarPath: nil, configured: true,
                      state: sessions.map(\.state).max() ?? .idle, waitReason: nil, tool: nil,
                      justFinished: false, sessions: sessions, openURL: URL(string: "https://claude.ai/code")!)
    }

    func s(_ id: String, _ state: SessionState, _ event: String, at: TimeInterval, reason: WaitReason? = nil) -> SessionRecord {
        SessionRecord(sessionId: id, cwd: "/x", state: state, waitReason: reason, lastEvent: event,
                      updatedAt: t0.addingTimeInterval(at), startedAt: t0)
    }

    func testFirstLookIsSilent() {
        var t = TransitionTracker()
        let out = t.update(projects: [project("Garden", [s("a", .waiting, "PreToolUse", at: 0, reason: .question)])])
        XCTAssertEqual(out, [])
    }

    func testQuestionThenFinish() {
        var t = TransitionTracker()
        _ = t.update(projects: [project("Garden", [s("a", .working, "PreToolUse", at: 0)], spoken: "Мой проект")])
        let asked = t.update(projects: [project("Garden", [s("a", .waiting, "PreToolUse", at: 1, reason: .question)], spoken: "Мой проект")])
        XCTAssertEqual(asked, [.waiting(project: "Мой проект", reason: .question)])
        XCTAssertEqual(asked.first?.phrase, "Мой проект: есть вопрос, нужен твой ответ.")
        // Still waiting on the next refresh: said once only.
        XCTAssertEqual(t.update(projects: [project("Garden", [s("a", .waiting, "PreToolUse", at: 1, reason: .question)])]), [])
        _ = t.update(projects: [project("Garden", [s("a", .working, "PostToolUse", at: 2)])])
        let done = t.update(projects: [project("Garden", [s("a", .idle, "Stop", at: 3)])])
        XCTAssertEqual(done, [.finished(project: "Garden")])
        XCTAssertEqual(t.update(projects: [project("Garden", [s("a", .idle, "Stop", at: 3)])]), [])
    }

    func testOneQuestionIsSaidOnce() {
        var t = TransitionTracker()
        _ = t.update(projects: [project("p", [s("a", .working, "PreToolUse", at: 0)])])
        XCTAssertEqual(t.update(projects: [project("p", [s("a", .waiting, "PreToolUse", at: 1, reason: .question)])]).count, 1)
        XCTAssertEqual(t.update(projects: [project("p", [s("a", .waiting, "PermissionRequest", at: 1.1, reason: .question)])]), [])
        XCTAssertEqual(t.update(projects: [project("p", [s("a", .waiting, "Notification", at: 6, reason: .question)])]), [])
    }

    func testIdleNotificationIsNotNews() {
        var t = TransitionTracker()
        _ = t.update(projects: [project("p", [s("a", .idle, "Stop", at: 0)])])
        XCTAssertEqual(t.update(projects: [project("p", [s("a", .idle, "Notification", at: 60)])]), [])
        XCTAssertEqual(t.update(projects: [project("p", [s("a", .idle, "RegistryIdle", at: 70)])]), [])
    }

    func testOneLinePerProjectAndWaitingWins() {
        var t = TransitionTracker()
        let start = [s("a", .working, "PreToolUse", at: 0), s("b", .working, "PreToolUse", at: 0), s("c", .working, "PreToolUse", at: 0)]
        _ = t.update(projects: [project("web_shop", start)])
        let out = t.update(projects: [project("web_shop", [
            s("a", .idle, "Stop", at: 5), s("b", .idle, "Stop", at: 5), s("c", .waiting, "PermissionRequest", at: 5, reason: .permission),
        ])])
        XCTAssertEqual(out, [.waiting(project: "web shop", reason: .permission)])
    }

    func testANewSessionThatAlreadyFinishedIsAnnounced() {
        var t = TransitionTracker()
        _ = t.update(projects: [project("p", [])])
        XCTAssertEqual(t.update(projects: [project("p", [s("new", .idle, "Stop", at: 1)])]), [.finished(project: "p")])
    }

    func testSpokenNameDefaultsToReadableName() {
        XCTAssertEqual(project("web_shop", []).spokenName, "web shop")
        XCTAssertEqual(project("my-tool", []).spokenName, "my tool")
    }
}

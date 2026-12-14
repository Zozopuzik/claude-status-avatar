import Foundation
import StatusCore
import XCTest

final class OverlayProcessTests: XCTestCase {
    /// A process named like the app, from a file of its own in a temp folder.
    private func spawn(named name: String) throws -> (Process, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("csa-proc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let exe = dir.appendingPathComponent(name)
        try FileManager.default.copyItem(atPath: "/bin/sleep", toPath: exe.path)
        let p = Process()
        p.executableURL = exe
        p.arguments = ["30"]
        try p.run()
        addTeardownBlock {
            p.terminate()
            p.waitUntilExit()
            try? FileManager.default.removeItem(at: dir)
        }
        return (p, exe)
    }

    func testFindsTheApp() throws {
        let (p, _) = try spawn(named: "ClaudeStatusAvatar")
        XCTAssertTrue(OverlayProcess.isOverlay(p.processIdentifier))
    }

    /// build-app.sh replaces dist/ClaudeStatusAvatar.app while the old app
    /// keeps running: its file is gone, and it still is the overlay.
    func testFindsTheAppAfterItsFileIsReplaced() throws {
        let (p, exe) = try spawn(named: "ClaudeStatusAvatar")
        try FileManager.default.removeItem(at: exe)
        XCTAssertTrue(OverlayProcess.isOverlay(p.processIdentifier))
    }

    func testOtherProcessesAreNotTheApp() throws {
        let (p, exe) = try spawn(named: "sleepy")
        XCTAssertFalse(OverlayProcess.isOverlay(p.processIdentifier))
        try FileManager.default.removeItem(at: exe)
        XCTAssertFalse(OverlayProcess.isOverlay(p.processIdentifier))
        XCTAssertFalse(OverlayProcess.isOverlay(0))
        XCTAssertFalse(OverlayProcess.isOverlay(-1))
    }
}

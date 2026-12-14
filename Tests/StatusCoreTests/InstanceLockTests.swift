import XCTest
@testable import StatusCore

final class InstanceLockTests: XCTestCase {
    private func tempFile() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("csa-lock-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir.appendingPathComponent("overlay.lock")
    }

    func testSecondOverlayOnTheSameFolderIsTurnedAway() throws {
        let url = try tempFile()
        guard case .acquired(let first) = InstanceLock.acquire(url, pid: 4242) else { return XCTFail("first one must get it") }
        guard case .held(let by) = InstanceLock.acquire(url, pid: 5353) else { return XCTFail("second one must be turned away") }
        XCTAssertEqual(by, 4242)
        withExtendedLifetime(first) {}
    }

    func testTheLockGoesWithItsHolder() throws {
        let url = try tempFile()
        var first: InstanceLock?
        if case .acquired(let l) = InstanceLock.acquire(url, pid: 1) { first = l }
        XCTAssertNotNil(first)
        first = nil
        guard case .acquired = InstanceLock.acquire(url, pid: 2) else { return XCTFail("a released lock must be free") }
    }

    func testWaitsForAnOverlayThatIsQuitting() throws {
        let url = try tempFile()
        final class Box: @unchecked Sendable { var lock: InstanceLock? }
        let box = Box()
        if case .acquired(let l) = InstanceLock.acquire(url, pid: 1) { box.lock = l }
        XCTAssertNotNil(box.lock)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { box.lock = nil }
        let started = Date()
        guard case .acquired = InstanceLock.acquire(url, pid: 2, wait: 3) else { return XCTFail("must get it once the first lets go") }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2.5)
    }

    func testAnotherFolderIsAnotherOverlay() throws {
        let a = try tempFile(), b = try tempFile()
        guard case .acquired(let la) = InstanceLock.acquire(a) else { return XCTFail() }
        guard case .acquired(let lb) = InstanceLock.acquire(b) else { return XCTFail("a test copy with its own folder still runs") }
        withExtendedLifetime((la, lb)) {}
    }
}

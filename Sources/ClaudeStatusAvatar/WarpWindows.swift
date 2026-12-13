import AppKit
import ApplicationServices
import Foundation
import SQLite3

/// Warp's windows through the Accessibility API: their titles, moving them,
/// closing them. Needs the app to be trusted for Accessibility (System
/// Settings > Privacy & Security > Accessibility). Accessibility only lists
/// the windows on the current desktop, so a window elsewhere is first brought
/// forward through Warp's Window menu, which lists all of them.
@MainActor
enum WarpWindows {
    static let bundleID = "dev.warp.Warp-Stable"
    /// Where windows that are to be closed are moved first: a new Warp window
    /// does not open there, so this tells them apart from the new ones.
    static let mark = CGPoint(x: 3, y: 97)

    static var app: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
    }

    static var appURL: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
    }

    static var trusted: Bool { AXIsProcessTrusted() }

    /// Shows the system dialog that leads to the Accessibility setting.
    static func askForTrust() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    static func windows() -> [AXUIElement] {
        guard let pid = app?.processIdentifier else { return [] }
        let element = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXWindowsAttribute as CFString, &value) == .success,
              let list = value as? [AXUIElement] else { return [] }
        return list
    }

    static func title(_ w: AXUIElement) -> String {
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &value)
        return value as? String ?? ""
    }

    static func position(_ w: AXUIElement) -> CGPoint? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &value) == .success,
              let v = value, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero
        return AXValueGetValue(v as! AXValue, .cgPoint, &p) ? p : nil
    }

    static func titles() -> [String] { windows().map(title) }

    /// Moves the windows whose title passes `which` (and that are not there
    /// yet) to the mark; returns how many.
    @discardableResult
    static func moveToMark(_ which: (String) -> Bool) -> Int {
        var p = mark
        guard let value = AXValueCreate(.cgPoint, &p) else { return 0 }
        var n = 0
        for w in windows() where which(title(w)) && !atMark(w) {
            if AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, value) == .success { n += 1 }
        }
        return n
    }

    static func press(_ element: AXUIElement) {
        AXUIElementPerformAction(element, kAXPressAction as CFString)
    }

    static func close(_ w: AXUIElement) -> Bool {
        var button: CFTypeRef?
        guard AXUIElementCopyAttributeValue(w, kAXCloseButtonAttribute as CFString, &button) == .success,
              let b = button else { return false }
        return AXUIElementPerformAction(b as! AXUIElement, kAXPressAction as CFString) == .success
    }

    private static func children(_ e: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &value) == .success else { return [] }
        return value as? [AXUIElement] ?? []
    }

    /// The entries of Warp's Window menu, which name every window it has, on
    /// any desktop.
    static func windowMenuItems() -> [AXUIElement] {
        guard let pid = app?.processIdentifier else { return [] }
        var bar: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXMenuBarAttribute as CFString, &bar) == .success,
              let barElement = bar else { return [] }
        guard let item = children(barElement as! AXUIElement).first(where: { title($0) == "Window" }),
              let menu = children(item).first else { return [] }
        return children(menu)
    }

    /// Brings Warp forward, so its windows' desktop is the current one.
    /// Through LaunchServices, like `open -a Warp`: since macOS 14
    /// `NSRunningApplication.activate()` is ignored unless the caller is the
    /// active app.
    static func activate() async {
        if let url = appURL {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
        }
        try? await Task.sleep(for: .milliseconds(900))
    }

    /// Closes Warp's windows titled `title`, which are known to be empty: each
    /// is brought forward through the Window menu and closed while other Warp
    /// windows remain, or moved to the mark when it is the last one (then
    /// `closeMarked` closes it once the new session windows are open).
    /// Returns how many were closed and how many marked.
    static func clear(title: String, otherWindows: Bool) async -> (closed: Int, marked: Int) {
        var closed = 0
        var marked = 0
        for _ in 0..<10 {
            if let w = windows().first(where: { self.title($0) == title && !atMark($0) }) {
                if otherWindows, close(w) {
                    closed += 1
                    try? await Task.sleep(for: .milliseconds(400))
                } else {
                    marked += moveToMark { $0 == title }
                }
                continue
            }
            // Not on this desktop: the Window menu brings it here, if it is anywhere.
            let entries = windowMenuItems().filter { self.title($0) == title }
            let unmarkedElsewhere = entries.count > windows().filter { self.title($0) == title && atMark($0) }.count
            guard unmarkedElsewhere, let entry = entries.last else { break }
            press(entry)
            try? await Task.sleep(for: .milliseconds(900))
            if !windows().contains(where: { self.title($0) == title && !atMark($0) }) { break }
        }
        return (closed, marked)
    }

    static func atMark(_ w: AXUIElement) -> Bool {
        guard let p = position(w) else { return false }
        return abs(p.x - mark.x) < 0.5 && abs(p.y - mark.y) < 0.5
    }

    /// Closes the windows standing at the mark; returns how many closed. Stops
    /// if a window stays (Warp asked something): that is for the person.
    static func closeMarked() -> Int {
        var closed = 0
        for _ in 0..<20 {
            let marked = windows().filter(atMark)
            guard let w = marked.first else { break }
            guard close(w) else { break }
            usleep(400_000)
            if windows().filter(atMark).count >= marked.count { break }
            closed += 1
        }
        return closed
    }

    /// Waits until Warp has windows and their number holds for a second, or
    /// `timeout` runs out. Without Accessibility it just waits a little.
    static func settle(timeout: TimeInterval = 20) async {
        guard trusted else {
            try? await Task.sleep(for: .seconds(3))
            return
        }
        let deadline = Date().addingTimeInterval(timeout)
        var last = -1
        var steady = 0
        while Date() < deadline {
            let n = windows().count
            if n > 0 && n == last { steady += 1 } else { steady = 0 }
            if steady >= 2 { return }
            last = n
            try? await Task.sleep(for: .milliseconds(500))
        }
    }
}

/// Warp's saved session (windows and tabs), read from a copy of its SQLite
/// database. The format is Warp's own and undocumented: anything unexpected
/// reads as "unknown", and unknown means no window is closed.
enum WarpSessionDB {
    static var file: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Group Containers/2BBY89MBSN.dev.warp/Library/Application Support/dev.warp.Warp-Stable/warp.sqlite")
    }

    /// A single integer from `sql`, `?` bound to `argument`; nil when the
    /// database cannot be read.
    static func integer(_ sql: String, argument: String? = nil) -> Int? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: file.path) else { return nil }
        let dir = fm.temporaryDirectory.appendingPathComponent("csa-warp-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: dir) }
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            // With the WAL beside it, the copy has what Warp wrote last.
            for suffix in ["", "-wal", "-shm"] {
                let src = URL(fileURLWithPath: file.path + suffix)
                if fm.fileExists(atPath: src.path) {
                    try fm.copyItem(at: src, to: dir.appendingPathComponent("w.sqlite" + suffix))
                }
            }
        } catch {
            return nil
        }
        var db: OpaquePointer?
        guard sqlite3_open_v2(dir.appendingPathComponent("w.sqlite").path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        if let argument {
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            sqlite3_bind_text(stmt, 1, argument, -1, transient)
        }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    static func savedWindowCount() -> Int? {
        integer("select count(*) from windows")
    }

    /// Every window that has a tab with this title has only that tab.
    static func singleTabWindows(title: String) -> Bool {
        integer("""
            select count(*) from tabs t where t.custom_title = ?1
            and (select count(*) from tabs u where u.window_id = t.window_id) > 1
            """, argument: title) == 0
    }
}

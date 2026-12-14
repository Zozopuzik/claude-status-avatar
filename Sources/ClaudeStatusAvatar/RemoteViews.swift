import AppKit
import StatusCore
import SwiftUI

// "Подключить к Claude" in the overlay: a round button next to the chat and
// voice buttons (its dot says whether the folders are on the line), and the
// same items in every tile's menu and the Director's.

struct RemoteButton: View {
    @ObservedObject var remote: RemoteConnector
    let glassSpace: Namespace.ID

    var body: some View {
        Menu {
            RemoteMenuItems(remote: remote)
        } label: {
            Image(systemName: "antenna.radiowaves.left.and.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 36, height: 36)
                .contentShape(Circle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .frame(width: 36, height: 36)
        .modifier(GlassCircle(id: "remote", space: glassSpace))
        // Drawn over the menu's label, which AppKit renders as a template.
        .overlay(alignment: .bottomTrailing) {
            Circle()
                .fill(dot)
                .frame(width: 9, height: 9)
                .overlay(Circle().stroke(.white.opacity(0.8), lineWidth: 1))
                .offset(x: -3, y: -3)
                .allowsHitTesting(false)
        }
        .help("Remote Control: \(remote.summary)")
        .accessibilityLabel("Remote Control: \(remote.summary)")
    }

    /// Green: every folder on the line. Orange: connecting, or one is down.
    /// Grey: switched off, or no folder picked yet.
    private var dot: Color {
        let up = remote.rows.filter { $0.state.isUp }.count
        if remote.rows.isEmpty { return .gray.opacity(0.6) }
        if remote.connected { return up == remote.rows.count && up > 0 ? .green : .orange }
        return .gray.opacity(0.6)
    }
}

/// The folders, what runs in each, the switch and the login item.
struct RemoteMenuItems: View {
    @ObservedObject var remote: RemoteConnector

    var body: some View {
        Text("Remote Control: \(remote.summary)")
        ForEach(remote.rows) { r in
            Text("\(Copy.tilde(r.folder)) · \(RemoteConnection.describe(r.state))")
        }
        Divider()
        RemoteToggle(remote: remote)
        Toggle("Запускать при входе в систему", isOn: Binding(get: { remote.loginEnabled },
                                                              set: { remote.setLoginEnabled($0) }))
        Divider()
        if !remote.needsFolders {
            Button("Добавить папку…") { remote.pickFolders(connect: false) }
        }
        Button("Папки: config.json") { NSWorkspace.shared.open(remote.paths.configFile) }
        Button("Лог remote-control") {
            let fm = FileManager.default
            if !fm.fileExists(atPath: remote.logFile.path) { fm.createFile(atPath: remote.logFile.path, contents: nil) }
            NSWorkspace.shared.open(remote.logFile)
        }
    }
}

/// "Подключить к Claude" / "Отключить от Claude"; with no folders yet,
/// "Подключить к Claude…" opens the folder dialog.
struct RemoteToggle: View {
    @ObservedObject var remote: RemoteConnector

    var body: some View {
        Button(remote.needsFolders ? "Подключить к Claude…" : (remote.connected ? "Отключить от Claude" : "Подключить к Claude")) {
            remote.toggle()
        }
    }
}

/// For the tiles' and the Director's menus: the switch, and the rest in a submenu.
struct RemoteTileItems: View {
    @ObservedObject var remote: RemoteConnector

    var body: some View {
        RemoteToggle(remote: remote)
        Menu("Remote Control: \(remote.summary)") {
            RemoteMenuItems(remote: remote)
        }
    }
}

import Darwin
import Foundation
import StatusCore

/// `ClaudeStatusAvatar remote …`: "Подключить к Claude" without the menu.
/// Like `dispatch`, it never talks to the app: it leaves a request file the
/// app takes within a few seconds, and reads `remote-control.json`, which
/// only the app writes. Usage: `RemoteCLI.usage`.
@MainActor
enum RemoteRunner {
    static func run(_ args: [String]) -> Int32 {
        let paths = Paths.default
        do {
            switch try RemoteCLI.parse(args) {
            case .help:
                print(RemoteCLI.usage)
                return 0
            case .status(let json):
                return status(paths: paths, json: json)
            case .connect:
                return request(true, paths: paths)
            case .disconnect:
                return request(false, paths: paths)
            case .login(let value):
                if let value {
                    try LoginItem.setEnabled(value)
                    ConfigFile.appendLine(paths: paths, "remote-control.log", "command line: login item \(value ? "on" : "off")")
                }
                print("Запуск при входе в систему: \(LoginItem.isEnabled ? "включён" : "выключен")"
                      + (LoginItem.isEnabled ? " (\(LoginItem.file.path))" : ""))
                return 0
            }
        } catch let e as DispatchError {
            DispatchRunner.err("remote: \(e.message)")
            if e.code == 2 { DispatchRunner.err("Справка: ClaudeStatusAvatar remote --help") }
            return e.code
        } catch {
            DispatchRunner.err("remote: \(error.localizedDescription)")
            return 1
        }
    }

    /// The overlay that keeps the folders, if it runs.
    static func overlayRunning(_ state: RemoteStateFile?) -> Bool {
        guard let pid = state?.pid else { return false }
        return DispatchRunner.isOverlay(pid)
    }

    static func request(_ on: Bool, paths: Paths) -> Int32 {
        do {
            try DispatchFiles.writeAtomically(RemoteRequest(connected: on), to: RemoteStateFile.requestURL(paths))
        } catch {
            DispatchRunner.err("remote: не записался запрос: \(error.localizedDescription)")
            return 1
        }
        guard overlayRunning(RemoteStateFile.load(paths)) else {
            print("Оверлей не запущен: \(on ? "подключит" : "отключит") при запуске. Запуск: open \"\(DispatchRunner.appPath)\"")
            return 0
        }
        // The app takes the request on its next pass (every 3 s), then
        // starts or stops; wait until it says it is done, or 25 s.
        let deadline = Date().addingTimeInterval(25)
        var taken = false
        while Date() < deadline {
            let state = RemoteStateFile.load(paths)
            if !FileManager.default.fileExists(atPath: RemoteStateFile.requestURL(paths).path), state?.connected == on {
                taken = true
                let settled = on ? (state?.lines ?? []).allSatisfy(\.up) : (state?.instances ?? []).isEmpty
                if settled { break }
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
        if !taken {
            DispatchRunner.err("remote: оверлей не ответил за 25 с; запрос лежит в \(RemoteStateFile.requestURL(paths).path)")
            return 3
        }
        return status(paths: paths, json: false)
    }

    static func status(paths: Paths, json: Bool) -> Int32 {
        let state = RemoteStateFile.load(paths)
        let running = overlayRunning(state)
        let config = AppConfig.load(from: paths.configFile) ?? AppConfig(projects: [])
        let folders = RemoteConnection.folders(config)
        let live = ProcessScanner.remoteControlProcesses()
        let lines = folders.map { f -> RemoteStateFile.Line in
            if running, let line = state?.lines?.first(where: { RemoteConnection.key($0.folder) == RemoteConnection.key(f) }) {
                return line
            }
            if let pid = live.first(where: { RemoteConnection.key($0.value) == RemoteConnection.key(f) })?.key {
                return .init(folder: f, status: "на связи (pid \(pid))", up: true)
            }
            return .init(folder: f, status: DispatchCLI.isDirectory(f) ? "не запущен" : "папки нет на диске", up: false)
        }
        if json {
            struct Out: Encodable {
                var overlayRunning: Bool
                var connected: Bool
                var loginItem: Bool
                var command: String
                var folders: [RemoteStateFile.Line]
            }
            let out = Out(overlayRunning: running, connected: state?.connected ?? false, loginItem: LoginItem.isEnabled,
                          command: RemoteConnection.command, folders: lines)
            if let data = try? DispatchFiles.encoder.encode(out) { print(String(decoding: data, as: UTF8.self)) }
            return 0
        }
        let up = lines.filter(\.up).count
        print(running ? "Оверлей работает." : "Оверлей не запущен: ниже то, что работает сейчас.")
        print("Подключение: \(state?.connected == true ? "включено" : "выключено"), на связи \(up) из \(lines.count).")
        print("Запуск при входе в систему: \(LoginItem.isEnabled ? "включён" : "выключен").")
        if lines.isEmpty {
            print("Папки не выбраны: нажми «Подключить к Claude…» в оверлее или впиши их в \"remoteControlFolders\" в \(paths.configFile.path).")
        }
        for l in lines { print("  \(Copy.tilde(l.folder))  \(l.status)") }
        return 0
    }
}

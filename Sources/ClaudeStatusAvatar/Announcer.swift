import AVFoundation
import Foundation
import StatusCore

/// Reads announcements aloud with the system voice. Muting is remembered
/// between launches and also silences whatever is being said right now.
@MainActor
final class Announcer: ObservableObject {
    @Published var muted: Bool {
        didSet {
            UserDefaults.standard.set(muted, forKey: Self.mutedKey)
            if muted { synth.stopSpeaking(at: .immediate) }
        }
    }

    private static let mutedKey = "speechMuted"
    private let synth = AVSpeechSynthesizer()
    /// The same phrase is not repeated within this window (several sessions of
    /// one project finishing together).
    private var recent: [String: Date] = [:]
    private let repeatWindow: TimeInterval = 6

    /// One line per announcement (spoken or muted), so it can be checked
    /// without listening. Capped at ~64 KB.
    private let logURL: URL?

    init(logURL: URL? = nil) {
        muted = UserDefaults.standard.bool(forKey: Self.mutedKey)
        self.logURL = logURL
    }

    func announce(_ items: [Announcement], config: AppConfig) {
        for item in items { log(item.phrase) }
        guard !muted else { return }
        let now = Date()
        recent = recent.filter { now.timeIntervalSince($0.value) < repeatWindow }
        for item in items {
            let text = item.phrase
            guard recent[text] == nil else { continue }
            recent[text] = now
            speak(text, config: config)
        }
    }

    private func log(_ phrase: String) {
        guard let logURL else { return }
        let line = "\(ISO8601DateFormatter().string(from: Date()))\t\(muted ? "muted" : "spoken")\t\(phrase)\n"
        let fm = FileManager.default
        if let size = (try? fm.attributesOfItem(atPath: logURL.path))?[.size] as? Int, size > 64 * 1024 {
            try? fm.removeItem(at: logURL)
        }
        if !fm.fileExists(atPath: logURL.path) { fm.createFile(atPath: logURL.path, contents: nil) }
        guard let h = try? FileHandle(forWritingTo: logURL) else { return }
        h.seekToEndOfFile()
        h.write(Data(line.utf8))
        try? h.close()
    }

    func speak(_ text: String, config: AppConfig) {
        let u = AVSpeechUtterance(string: text)
        u.voice = Self.voice(identifier: config.speechVoice, language: config.speechLanguage)
        u.rate = AVSpeechUtteranceDefaultSpeechRate
        u.postUtteranceDelay = 0.15
        synth.speak(u)
    }

    /// The configured voice, else the best-quality installed voice for the
    /// language (an Enhanced or Premium download beats the compact default).
    nonisolated static func voice(identifier: String?, language: String) -> AVSpeechSynthesisVoice? {
        if let identifier, let v = AVSpeechSynthesisVoice(identifier: identifier) { return v }
        let candidates = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == language }
        return candidates.max { $0.quality.rawValue < $1.quality.rawValue }
            ?? AVSpeechSynthesisVoice(language: language)
    }

    private static var checkSynth: AVSpeechSynthesizer?

    /// Renders a phrase without playing it and reports how many audio frames
    /// came out: a silent check that the voice works on this Mac.
    static func renderCheck(_ text: String, language: String, completion: @escaping (Int) -> Void) {
        let synth = AVSpeechSynthesizer()
        checkSynth = synth
        let u = AVSpeechUtterance(string: text)
        u.voice = voice(identifier: nil, language: language)
        var frames = 0
        var done = false
        synth.write(u) { buffer in
            guard !done else { return }
            if let pcm = buffer as? AVAudioPCMBuffer, pcm.frameLength > 0 {
                frames += Int(pcm.frameLength)
            } else {
                done = true
                completion(frames)
            }
        }
    }
}

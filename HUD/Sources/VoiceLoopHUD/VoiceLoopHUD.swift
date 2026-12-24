import AppKit
import Observation
import ServiceManagement
import SwiftUI
import VoiceLoopLink

// Reads ~/.voice-loop/state.json and sessions.json (written by voice_loop.py), writes
// ~/.voice-loop/control (send | cancel | skip | repeat | text\n…), config.json and the
// enabled flag. The script works without this app.

private let stateDir = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".voice-loop")
private let stateURL = stateDir.appendingPathComponent("state.json")
private let sessionsURL = stateDir.appendingPathComponent("sessions.json")
private let controlURL = stateDir.appendingPathComponent("control")
private let flagURL = stateDir.appendingPathComponent("enabled")
private let mutedURL = stateDir.appendingPathComponent("muted")
private let configURL = stateDir.appendingPathComponent("config.json")
private let logURL = stateDir.appendingPathComponent("log.txt")
private let voicesDir = stateDir.appendingPathComponent("voices")
/// `voice_loop.py install` writes "<python>\n<script>" here so the HUD can call the script.
private let scriptLocation: (python: String, script: String)? = {
    guard let text = try? String(contentsOf: stateDir.appendingPathComponent("script_path"), encoding: .utf8)
    else { return nil }
    let lines = text.split(separator: "\n").map(String.init)
    return lines.count >= 2 ? (lines[0], lines[1]) : nil
}()

struct VoiceState: Decodable, Equatable {
    var state: String
    var project: String?
    var summary: String?
    var text: String?
    var level: Double?
    var left: Double?
    var delivery: String?  // queued | resumed | clipboard (message to a recent chat)
    var code: String?      // error code from the script: no_mic | failed
    var session_id: String?
    var cancellable: Bool?
    var details: String?   // the agent's full answer (cleaned) — «More» on the iPhone
    var t: Double
}

struct AgentSession: Decodable, Equatable, Identifiable {
    var id: String = ""
    var project: String
    var title: String
    var status: String  // working | waiting | finished | idle
    var since: Double
    var updated: Double
    var transcript: String?
    var agent: String?
    var ended: Double?
    var activity: String?
    var activity_target: String?
    var activity_t: Double?
    var note: String?
    /// What the agent waits for mid-turn (a permission prompt, a question) while status == "attention".
    var attention: String?

    enum CodingKeys: String, CodingKey {
        case project, title, status, since, updated, transcript, agent, ended, activity, activity_target, activity_t, note,
             attention
    }
}

/// A voice the script can use: macOS `say` voice or a downloaded Piper model.
struct Voice: Hashable, Identifiable {
    var engine: String  // say | piper
    var name: String
    var id: String { "\(engine):\(name)" }
    var label: String {
        engine == "piper"
            ? "Piper · \(name.replacingOccurrences(of: "ru_RU-", with: "").replacingOccurrences(of: "-medium", with: ""))"
            : name
    }
}

@MainActor @Observable
final class Model {
    var current: VoiceState?
    /// Observed clock: `active` depends on the time, and SwiftUI only re-renders on stored
    /// properties — without this a «Session released» card stayed until the mouse moved over it.
    private var now = Date()
    var sessions: [AgentSession] = []  // working / waiting / finished
    var recent: [AgentSession] = []    // idle chats, newest first
    var enabled = FileManager.default.fileExists(atPath: flagURL.path)
    var muted = FileManager.default.fileExists(atPath: mutedURL.path)
    var showHUD = UserDefaults.standard.object(forKey: "showHUD") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showHUD, forKey: "showHUD") }
    }
    /// The phone becomes the display: hide the Mac panel while an iPhone is connected.
    var hideWhenPhone = UserDefaults.standard.object(forKey: "hideWhenPhone") as? Bool ?? true {
        didSet { UserDefaults.standard.set(hideWhenPhone, forKey: "hideWhenPhone") }
    }
    var pairingCode = ""
    var phones = 0
    var onNewPairingCode: (() -> Void)?
    var expanded = false {
        didSet {
            guard expanded != oldValue else { return }
            if expanded { expandedAt = Date() } else { markFinishedSeen() }
        }
    }
    private var expandedAt = Date.distantPast
    /// «готово» rows the user has looked at (hovered the panel ≥ 1 s): session id → its `ended`.
    private var seenFinished = UserDefaults.standard.dictionary(forKey: "seenFinished") as? [String: Double] ?? [:]

    /// Hovering the panel is enough to have seen a finished task: once the mouse leaves,
    /// it moves to «Недавние» (no need to open the chat any more).
    private func markFinishedSeen() {
        guard Date().timeIntervalSince(expandedAt) >= 1 else { return }  // just passing by
        let done = sessions.filter { $0.status == "finished" }
        guard !done.isEmpty else { return }
        for d in done { seenFinished[d.id] = d.ended ?? Date().timeIntervalSince1970 }
        let cutoff = Date().timeIntervalSince1970 - 86400
        seenFinished = seenFinished.filter { $0.value > cutoff }
        UserDefaults.standard.set(seenFinished, forKey: "seenFinished")
        sessionsCheckedAt = .distantPast  // re-sort on the next tick
    }
    /// The visible card inside the (larger, transparent) panel, in SwiftUI window coordinates.
    var cardFrame: CGRect = .zero
    /// «Закрыть» on a finished step: hidden until the next state change.
    var dismissedAt: Double?
    /// «Ещё» in «Недавние»: 5 → 10 rows (reset when the panel folds).
    var showMoreRecent = false
    var config: [String: Any] = [:]
    var voices: [Voice] = []
    /// English `say` voices for all-English summaries (novelty voices left out).
    var englishVoices: [String] = []
    var knownProjects: [String] = []

    var launchAtLogin: Bool = SMAppService.mainApp.status == .enabled {
        didSet {
            guard launchAtLogin != (SMAppService.mainApp.status == .enabled) else { return }
            if launchAtLogin { try? SMAppService.mainApp.register() } else { try? SMAppService.mainApp.unregister() }
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }

    init() {
        loadConfig()
        voices = Self.installedVoices()
        englishVoices = Self.installedEnglishVoices()
        if UserDefaults.standard.object(forKey: "launchAtLoginInitialized") == nil {
            UserDefaults.standard.set(true, forKey: "launchAtLoginInitialized")
            launchAtLogin = true
        }
    }

    // MARK: state

    /// Active conversation state, or nil when idle (finished states linger briefly).
    var active: VoiceState? { activeState(at: now) }

    private func activeState(at date: Date) -> VoiceState? {
        guard let s = current, s.t != dismissedAt else { return nil }
        let age = date.timeIntervalSince1970 - s.t
        switch s.state {
        case "speaking", "listening", "transcribing", "confirming", "reading", "phone":
            return age < 660 ? s : nil  // hook dies at 180 s
        case "sent":
            let linger: Double = s.delivery == "clipboard" ? 12 : (s.cancellable == true ? 10 : 4)
            return age < linger ? s : nil
        case "released": return age < 1.5 ? s : nil
        case "error": return age < 8 ? s : nil
        default: return nil
        }
    }

    /// Nothing in progress and not hovered: shrink to a square with just the app icon.
    var isSquare: Bool { active == nil && sessions.isEmpty && !expanded }

    var visible: Bool {
        showHUD && !(hideWhenPhone && phones > 0) && (enabled || active != nil)
    }

    private var stateStamp: Date?
    private var sessionsStamp: Date?
    private var sessionsCheckedAt = Date.distantPast

    private static func mtime(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    /// Cheap when nothing changed: files are re-read only if their mtime moved
    /// (sessions also every 5 s, because liveness depends on transcript age).
    func poll() {
        pollDownload()
        // Bump the clock only when a card should appear/disappear (no re-render every tick).
        if (activeState(at: Date()) == nil) != (active == nil) { now = Date() }
        enabled = FileManager.default.fileExists(atPath: flagURL.path)
        muted = FileManager.default.fileExists(atPath: mutedURL.path)
        let st = Self.mtime(stateURL)
        if st != stateStamp {
            stateStamp = st
            if let data = try? Data(contentsOf: stateURL),
               let s = try? JSONDecoder().decode(VoiceState.self, from: data), s != current {
                current = s
            }
        }
        let ss = Self.mtime(sessionsURL)
        if ss != sessionsStamp || Date().timeIntervalSince(sessionsCheckedAt) > 5 {
            sessionsStamp = ss
            sessionsCheckedAt = Date()
            let all = Self.loadSessions(seen: seenFinished)
            let live = all.filter { $0.status != "idle" }.sorted { $0.since < $1.since }
            let idle = Array(all.filter { $0.status == "idle" }
                .sorted { ($0.ended ?? $0.updated) > ($1.ended ?? $1.updated) }.prefix(10))
            celebrateFinished(all)
            if live != sessions { sessions = live }
            if idle != recent { recent = idle }
            for p in all.map(\.project) where !knownProjects.contains(p) { knownProjects.append(p) }
        }
    }

    /// All known sessions. One "in progress" whose transcript hasn't changed for 20 min was most
    /// likely interrupted (no Stop hook fires then), so it is shown as idle.
    private static func loadSessions(seen: [String: Double]) -> [AgentSession] {
        guard let data = try? Data(contentsOf: sessionsURL),
              let dict = try? JSONDecoder().decode([String: AgentSession].self, from: data) else { return [] }
        let now = Date().timeIntervalSince1970
        let focusedAt = dict.values.contains { $0.status == "finished" } ? claudeAppFocus() : [:]
        return dict.compactMap { id, s -> AgentSession? in
            var s = s
            s.id = id
            var lastSeen = s.updated
            if let path = s.transcript,
               let m = try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date {
                lastSeen = max(lastSeen, m.timeIntervalSince1970)
            }
            // «готово» (finished while muted) is news only until seen: after 10 min, or once the
            // chat was focused in the Claude app after it ended, or the panel was hovered,
            // it moves to «Недавние».
            if s.status == "finished", let ended = s.ended,
               now - ended > 10 * 60 || (focusedAt[id] ?? 0) > ended || (seen[id] ?? 0) >= ended {
                s.status = "idle"
            }
            if s.status == "working",
               FileManager.default.fileExists(atPath: stateDir.appendingPathComponent("cancel/\(id)").path) {
                s.status = "stopping"  // «Отменить» pressed; Claude is winding down
            }
            if s.status == "working" || s.status == "waiting" || s.status == "stopping",
               now - lastSeen > 20 * 60 {
                s.status = "idle"
                s.ended = s.ended ?? lastSeen
            }
            return s
        }
    }

    // MARK: commands

    func send(_ command: String) {
        try? command.write(to: controlURL, atomically: true, encoding: .utf8)
    }

    /// Dictate a message for a chat that isn't waiting for an answer.
    private var dictation: Process?

    // MARK: interface language (empty = follow the system)

    static let appLanguages: [String] = Bundle.main.localizations.filter { $0 != "Base" }
        .sorted { languageName($0) < languageName($1) }

    static func languageName(_ code: String) -> String {
        let name = Locale(identifier: code).localizedString(forIdentifier: code) ?? code
        return name.prefix(1).uppercased() + name.dropFirst()
    }

    var appLanguage: String {
        (UserDefaults.standard.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "")?["AppleLanguages"]
            as? [String])?.first ?? ""
    }

    /// Stores the per-app language and relaunches (AppKit reads it only at startup).
    func setAppLanguage(_ code: String) {
        guard code != appLanguage else { return }
        if code.isEmpty {
            UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        } else {
            UserDefaults.standard.set([code], forKey: "AppleLanguages")
        }
        UserDefaults.standard.synchronize()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 1; /usr/bin/open \"\(Bundle.main.bundlePath)\""]
        try? p.run()
        NSApp.terminate(nil)
    }

    /// Bring this chat to the front (Claude app deep link / Codex app).
    func open(_ session: AgentSession) {
        guard let loc = scriptLocation else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: loc.python)
        p.arguments = [loc.script, "open", session.id]
        try? p.run()
    }

    /// «Открыть чат» during a conversation: release the hook silently and jump to the chat.
    func openActive() {
        guard let sid = active?.session_id else { return }
        send("cancel")
        let entry = (sessions + recent).first { $0.id == sid }
        if let entry { open(entry) } else { openByID(sid) }
    }

    private func openByID(_ id: String) {
        guard let loc = scriptLocation else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: loc.python)
        p.arguments = [loc.script, "open", id]
        try? p.run()
    }

    func dictate(to session: AgentSession, recording: String? = nil) {
        guard active == nil, dictation?.isRunning != true, let loc = scriptLocation else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: loc.python)
        p.arguments = [loc.script, "dictate", session.id] + (recording.map { [$0] } ?? [])
        try? p.run()
        dictation = p
    }

    /// «Отменить» after sending: Claude's PreToolUse hook then denies every action and it stops.
    func cancelSent(_ sessionID: String) {
        let dir = stateDir.appendingPathComponent("cancel")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: dir.appendingPathComponent(sessionID).path, contents: nil)
    }

    func reply(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { send("text\n\(t)") }
    }

    // MARK: confetti

    /// Confetti under the card when a task finishes.
    var confetti = UserDefaults.standard.object(forKey: "confetti") as? Bool ?? true {
        didSet { UserDefaults.standard.set(confetti, forKey: "confetti") }
    }
    var celebrations = 0
    /// Bumped when a chat starts waiting for the user mid-turn (sparks instead of confetti).
    var alerts = 0
    var needsAttention: Bool { sessions.contains { $0.status == "attention" } }
    private var lastStatus: [String: String] = [:]

    /// working → waiting / finished / idle = the agent just finished its turn. Not after «Cancel»
    /// (stopping) and not for a chat that merely went stale (its «ended» is old).
    private func celebrateFinished(_ all: [AgentSession]) {
        let now = Date().timeIntervalSince1970
        let done = all.contains { s in
            ["working", "attention"].contains(lastStatus[s.id] ?? "") && ["waiting", "finished", "idle"].contains(s.status)
                && now - (s.ended ?? now) < 60
        }
        if done { celebrations += 1 }
        if all.contains(where: { $0.status == "attention" && lastStatus[$0.id] != "attention" && lastStatus[$0.id] != nil }) {
            alerts += 1
        }
        lastStatus = Dictionary(all.map { ($0.id, $0.status) }, uniquingKeysWith: { a, _ in a })
    }

    // MARK: auto-mute during calls

    var autoMuteCalls = UserDefaults.standard.object(forKey: "autoMuteCalls") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(autoMuteCalls, forKey: "autoMuteCalls")
            if !autoMuteCalls, autoMuted { setMuted(false) }
        }
    }
    /// The call that muted us (shown in the mute button's tooltip).
    var mutedByCall: String?
    private let callWatcher = CallWatcher()
    private let autoMutedURL = stateDir.appendingPathComponent("automuted")
    private var autoMuted: Bool { FileManager.default.fileExists(atPath: autoMutedURL.path) }
    private var unmutedDuringCall = false
    private var callGoneSince: Date?

    /// Called every tick. Mutes while a call app holds the mic; unmutes 5 s after it lets go —
    /// unless the user changed mute by hand meanwhile (then their choice wins).
    func watchCalls() {
        guard autoMuteCalls else { return }
        let call = callWatcher.check(extra: config["mute_apps"] as? [String] ?? [],
                                     ignored: config["mute_ignore"] as? [String] ?? [])
        if let call {
            callGoneSince = nil
            if !muted && !unmutedDuringCall {
                setMuted(true, auto: true)
                mutedByCall = call
            }
        } else if autoMuted || unmutedDuringCall {
            if callGoneSince == nil { callGoneSince = Date() }
            if Date().timeIntervalSince(callGoneSince!) > 5 {
                if autoMuted { setMuted(false, auto: true) }
                unmutedDuringCall = false
                callGoneSince = nil
            }
        }
    }

    func setMuted(_ on: Bool, auto: Bool = false) {
        if auto {
            if on { FileManager.default.createFile(atPath: autoMutedURL.path, contents: nil) }
            else { try? FileManager.default.removeItem(at: autoMutedURL); mutedByCall = nil }
        } else if autoMuted || mutedByCall != nil {
            // A manual change during a call: keep it until the call ends.
            if !on { unmutedDuringCall = true }
            try? FileManager.default.removeItem(at: autoMutedURL)
            mutedByCall = nil
        }
        if on {
            FileManager.default.createFile(atPath: mutedURL.path, contents: nil)
            if active != nil { send("cancel") }  // stop talking right now
        } else {
            try? FileManager.default.removeItem(at: mutedURL)
        }
        muted = on
    }

    func setEnabled(_ on: Bool) {
        if on {
            try? FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: flagURL.path, contents: nil)
        } else {
            try? FileManager.default.removeItem(at: flagURL)
        }
        enabled = on
    }

    // MARK: config (~/.voice-loop/config.json overrides the script's DEFAULTS)

    func loadConfig() {
        if let data = try? Data(contentsOf: configURL),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            config = obj
        }
        for p in (config["projects"] as? [String]) ?? [] where !knownProjects.contains(p) {
            knownProjects.append(p)
        }
    }

    func set(_ key: String, _ value: Any) {
        config[key] = value
        if let data = try? JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: configURL, options: .atomic)
        }
    }

    func double(_ key: String, _ fallback: Double) -> Double { config[key] as? Double ?? fallback }

    var voice: Voice {
        let engine = config["tts"] as? String ?? "say"
        return engine == "piper"
            ? Voice(engine: "piper", name: config["piper_voice"] as? String ?? "ru_RU-irina-medium")
            : Voice(engine: "say", name: config["voice"] as? String ?? "Milena")
    }

    /// "auto" = a voice per language; otherwise the one voice that reads everything.
    var voiceChoice: String {
        (config["voice_mode"] as? String) == "fixed" ? (config["fixed_voice"] as? String ?? "auto") : "auto"
    }

    func setVoiceChoice(_ choice: String) {
        if choice == "auto" {
            set("voice_mode", "auto")
        } else {
            set("voice_mode", "fixed")
            set("fixed_voice", choice)
            preview(choice)
        }
    }

    private func preview(_ name: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        p.arguments = ["-v", name, englishVoices.contains(name) ? "Hi! This is how I'll read the answers."
                                                                 : "Привет! Так я буду читать ответы."]
        try? p.run()
    }

    /// "" = automatic (best installed English voice, Samantha by default).
    var englishVoice: String { (config["voices"] as? [String: String])?["en"] ?? "" }

    func setEnglishVoice(_ name: String) {
        var map = config["voices"] as? [String: String] ?? [:]
        map["en"] = name.isEmpty ? nil : name
        set("voices", map)
        if !name.isEmpty { preview(name) }
    }

    private static let novelty: Set<String> = ["Albert", "Bad News", "Bahh", "Bells", "Boing", "Bubbles", "Cellos",
        "Good News", "Jester", "Organ", "Superstar", "Trinoids", "Whisper", "Wobble", "Zarvox", "Junior", "Ralph",
        "Fred", "Kathy", "Eddy", "Flo", "Grandma", "Grandpa", "Reed", "Rocko", "Sandy", "Shelley"]

    private static func installedEnglishVoices() -> [String] {
        let p = Process()
        let pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        p.arguments = ["-v", "?"]
        p.standardOutput = pipe
        guard (try? p.run()) != nil else { return [] }
        p.waitUntilExit()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        var names: [String] = []
        for line in out.split(separator: "\n") {
            guard let r = line.range(of: #"\s+en_[A-Z]{2}\s+#"#, options: .regularExpression) else { continue }
            let name = String(line[..<r.lowerBound])
            let base = name.components(separatedBy: " (").first ?? name
            if !novelty.contains(base) { names.append(name) }
        }
        return names
    }

    func setVoice(_ v: Voice) {
        set("tts", v.engine)
        set(v.engine == "piper" ? "piper_voice" : "voice", v.name)
    }

    func previewVoice() {
        guard let loc = scriptLocation else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: loc.python)
        p.arguments = [loc.script, "say", "Привет! Так я буду рассказывать, что сделал кодекс или клод."]
        try? p.run()
    }

    var projects: [String] { config["projects"] as? [String] ?? [] }

    func toggleProject(_ name: String) {
        var list = projects
        if let i = list.firstIndex(of: name) { list.remove(at: i) } else { list.append(name) }
        set("projects", list)
    }

    /// Claude Code session id → when its chat was last focused in the Claude app (seconds).
    private static func claudeAppFocus() -> [String: Double] {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Claude/claude-code-sessions")
        var out: [String: Double] = [:]
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return out }
        for case let url as URL in e where url.lastPathComponent.hasPrefix("local_") && url.pathExtension == "json" {
            guard let d = try? Data(contentsOf: url),
                  let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let cli = o["cliSessionId"] as? String, let f = o["lastFocusedAt"] as? Double else { continue }
            out[cli] = f / 1000
        }
        return out
    }

    // MARK: speech models catalog (mirrors MODELS in voice_loop.py)

    struct SpeechModel { let id, file: String; let mb: Int; let note: String }
    static let catalog: [SpeechModel] = [
        .init(id: "turbo", file: "ggml-large-v3-turbo-q8_0.bin", mb: 874,
              note: String(localized: "best for mixed Russian/English")),
        .init(id: "turbo-q5", file: "ggml-large-v3-turbo-q5_0.bin", mb: 574,
              note: String(localized: "almost the same quality, 1/3 smaller")),
        .init(id: "small", file: "ggml-small-q5_1.bin", mb: 190,
              note: String(localized: "faster, mistakes with English terms")),
        .init(id: "base", file: "ggml-base.bin", mb: 148, note: String(localized: "fast, weak for Russian")),
        .init(id: "tiny", file: "ggml-tiny.bin", mb: 78, note: String(localized: "fastest, weakest")),
    ]

    /// Model being downloaded and its progress 0…1 (from ~/.voice-loop/download.json).
    var downloading: (id: String, progress: Double)?
    private var downloadProcess: Process?

    func isDownloaded(_ m: SpeechModel) -> Bool {
        Self.whisperModels().contains { URL(fileURLWithPath: $0.path).lastPathComponent == m.file }
    }

    func downloadModel(_ m: SpeechModel) {
        guard downloadProcess?.isRunning != true, let loc = scriptLocation else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: loc.python)
        p.arguments = [loc.script, "download-model", m.id]
        try? p.run()
        downloadProcess = p
        downloading = (m.id, 0)
    }

    fileprivate func pollDownload() {
        let url = stateDir.appendingPathComponent("download.json")
        guard let d = try? Data(contentsOf: url),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let id = o["id"] as? String, let done = o["done"] as? Double, let total = o["total"] as? Double
        else {
            if downloading != nil && downloadProcess?.isRunning != true { downloading = nil }
            return
        }
        let p = total > 0 ? min(1, done / total) : 0
        if downloading?.id != id || abs((downloading?.progress ?? 0) - p) > 0.004 { downloading = (id, p) }
    }

    /// Downloaded whisper models; tag "" = automatic (large-v3-turbo when present).
    static func whisperModels() -> [(path: String, label: String)] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var urls: [URL] = []
        let own = home.appendingPathComponent(".voice-loop/models")
        urls += ((try? FileManager.default.contentsOfDirectory(at: own, includingPropertiesForKeys: nil)) ?? [])
        let hf = home.appendingPathComponent(".cache/huggingface/hub/models--ggerganov--whisper.cpp/snapshots")
        for snap in (try? FileManager.default.contentsOfDirectory(at: hf, includingPropertiesForKeys: nil)) ?? [] {
            urls += (try? FileManager.default.contentsOfDirectory(at: snap, includingPropertiesForKeys: nil)) ?? []
        }
        var out: [(String, String)] = [("", String(localized: "Automatic (best available)"))]
        for u in urls where u.lastPathComponent.hasPrefix("ggml-") && u.pathExtension == "bin" {
            let size = (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size > 50_000_000 else { continue }  // still downloading
            let name = u.deletingPathExtension().lastPathComponent
                .replacingOccurrences(of: "ggml-", with: "")
            out.append((u.path, "\(name) · \(size / 1_000_000) MB"))
        }
        return out
    }

    private static func installedVoices() -> [Voice] {
        var result: [Voice] = []
        let p = Process()
        let pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        p.arguments = ["-v", "?"]
        p.standardOutput = pipe
        if (try? p.run()) != nil {
            p.waitUntilExit()
            let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            for line in out.split(separator: "\n") where line.contains("ru_RU") {
                // "Milena (Enhanced)   ru_RU    # …" → name before the locale column
                if let r = line.range(of: #"\s{2,}ru_RU"#, options: .regularExpression) {
                    result.append(Voice(engine: "say", name: String(line[..<r.lowerBound])))
                }
            }
        }
        let piper = (try? FileManager.default.contentsOfDirectory(atPath: voicesDir.path)) ?? []
        for f in piper.sorted() where f.hasSuffix(".onnx") {
            result.append(Voice(engine: "piper", name: String(f.dropLast(5))))
        }
        return result
    }
}

// MARK: - Views

struct HUDRoot: View {
    @Bindable var model: Model

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let s = model.active {
                // New identity per conversation step: the reply field never carries text over
                // into another state or another session.
                ConversationView(model: model, s: s)
                    .id("\(s.project ?? "")|\(s.state)")
            } else if model.isSquare {
                IdleBadge(muted: model.muted)
            }
            if !model.sessions.isEmpty {
                if model.active != nil { Divider().opacity(0.4) }
                SessionList(sessions: model.sessions, detailed: model.expanded || model.active != nil,
                            wide: model.active != nil,
                            open: { model.open($0) }) {
                    s in s.status == "finished" && model.active == nil ? { model.dictate(to: s) } : nil
                }
            }
            if model.expanded && model.active == nil {
                VStack(alignment: .leading, spacing: 0) {
                if !model.sessions.isEmpty { Divider().opacity(0.4) }
                // The only header: «Recent» with the two controls that matter (mute, settings).
                HStack(spacing: 10) {
                    Text(model.recent.isEmpty ? "" : String(localized: "Recent"))
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                    Spacer(minLength: 0)
                    MuteButton(model: model)
                    SettingsMenu(model: model)
                }
                .padding(.horizontal, 12)
                .padding(.top, 7)
                .padding(.bottom, model.recent.isEmpty ? 7 : 0)
                SessionList(sessions: Array(model.recent.prefix(model.showMoreRecent ? 10 : 5)),
                            detailed: true, wide: false, open: { model.open($0) }) { s in
                    model.active == nil ? { model.dictate(to: s) } : nil
                }
                if model.recent.count > 5 && !model.showMoreRecent {
                    Button {
                        model.showMoreRecent = true
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "ellipsis").frame(width: 10)
                            Text(String(localized: "More \(model.recent.count - 5)"))
                        }
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .overlay(alignment: .topTrailing) {
            // No header any more: show «muted» as a small corner mark on the collapsed list.
            if model.muted && !model.expanded && model.active == nil && !model.isSquare {
                Image(systemName: "speaker.slash.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(.orange)
                    .padding(6)
            }
        }
        // Narrow pill; hover only unfolds it downward. Full width only while talking/dictating.
        .frame(width: model.active != nil ? 380 : (model.isSquare ? IdleBadge.side : 190), alignment: .leading)
        .modifier(CardBackground(tint: model.needsAttention ? .yellow : nil))
        .background(GeometryReader { g in
            Color.clear
                .onAppear { model.cardFrame = g.frame(in: .global) }
                .onChange(of: g.frame(in: .global)) { _, f in model.cardFrame = f }
        })
        .animation(.spring(response: 0.32, dampingFraction: 0.88), value: model.expanded)
        .animation(.spring(response: 0.32, dampingFraction: 0.88), value: model.isSquare)
        .animation(.spring(response: 0.32, dampingFraction: 0.88), value: model.showMoreRecent)
        .animation(.spring(response: 0.32, dampingFraction: 0.88), value: model.active?.state)
        .padding(.top, 4)
        // The window never resizes (that caused the jitter): the card sits at the top of a fixed,
        // transparent canvas and grows downward inside it.
        .frame(width: HUDPanel.canvas.width, height: HUDPanel.canvas.height, alignment: .top)
        .overlay {
            if model.confetti {
                ConfettiBurst(trigger: model.celebrations, card: model.cardFrame)
                ConfettiBurst(trigger: model.alerts, card: model.cardFrame, style: .sparks)
            }
        }
    }
}

/// Liquid Glass on macOS 26+, the frosted material before that.
struct CardBackground: ViewModifier {
    /// A soft colour wash (yellow while a chat needs the user).
    var tint: Color?
    private let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)

    func body(content: Content) -> some View {
        Group {
            if #available(macOS 26, *) {
                content
                    .clipShape(shape)
                    .glassEffect(tint.map { .regular.tint($0.opacity(0.25)) } ?? .regular, in: shape)
            } else {
                content
                    .background(shape.fill((tint ?? .clear).opacity(0.16)))
                    .background(.regularMaterial, in: shape)
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(tint.map { $0.opacity(0.45) } ?? .white.opacity(0.08)))
            }
        }
        .animation(.easeInOut(duration: 0.4), value: tint)
    }
}

/// The status of a chat in the list: ⏳ pulsing while it works, ⚠️ when it needs you, ✅ when done.
struct StatusMark: View {
    let status: String
    @State private var dim = false

    var body: some View {
        Group {
            switch status {
            case "working", "waiting": Text("⏳")
            case "attention": Text("⚠️")
            case "finished": Text("✅")
            case "stopping": Text("⏹️")
            default: Image(systemName: "circle.fill").font(.system(size: 6)).foregroundStyle(.green.opacity(0.7))
            }
        }
        .font(.system(size: 10))
        .frame(width: 14)
        .opacity(dim ? 0.35 : 1)
        .onAppear { pulse() }
        .onChange(of: status) { _, _ in pulse() }
    }

    private func pulse() {
        let pulsing = ["working", "waiting", "attention"].contains(status)
        dim = false
        guard pulsing else { return }
        withAnimation(.easeInOut(duration: status == "attention" ? 0.5 : 0.9).repeatForever(autoreverses: true)) {
            dim = true
        }
    }
}

struct IdleBadge: View {
    static let side: CGFloat = 40
    let muted: Bool

    var body: some View {
        Group {
            if muted {
                Image(systemName: "speaker.slash.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.orange)
            } else {
                LogoView()  // edge to edge, no inset
            }
        }
        .frame(width: Self.side, height: Self.side)
        .help(muted ? String(localized: "Muted") : "hey2agent")
    }
}

struct MuteButton: View {
    @Bindable var model: Model

    var body: some View {
        Button { model.setMuted(!model.muted) } label: {
            Image(systemName: model.muted ? "speaker.slash.fill" : "speaker.wave.2")
                .foregroundStyle(model.muted ? .orange : .secondary)
        }
        .buttonStyle(.borderless)
        .help(model.mutedByCall.map { callName in String(localized: "Muted during the \(callName) call — unmutes when it ends") }
              ?? (model.muted ? String(localized: "Unmute") : String(localized: "Mute (meeting): don’t speak or listen")))
    }
}

extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

struct ConversationView: View {
    @Bindable var model: Model
    let s: VoiceState
    @State private var typed = ""
    @State private var editMode = false
    @State private var cancelled = false
    @FocusState private var editing: Bool

    // One fixed layout for every step of a conversation: same height, buttons never move
    // (switching from «speaking» to «listening» used to shrink the card → misclicks).
    static let textHeight: CGFloat = 84

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header

            if !(compact && (bodyText ?? "").isEmpty) {  // «Session released»: just the header
                Group {
                    if s.state == "confirming" && editMode {
                        TextField(String(localized: "Edit and press ↩"), text: $typed, axis: .vertical)
                            .textFieldStyle(.roundedBorder)
                            .lineLimit(1...5)
                            .focused($editing)
                            .onSubmit { model.reply(typed) }
                    } else if showsAnswer {
                        // Speaking and listening look the same: the answer stays on screen (scroll
                        // for the whole of it), so you can keep reading after you've replied.
                        ScrollView(.vertical) {
                            Text(answerText)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                        .scrollIndicators(.automatic)
                    } else {
                        Text(bodyText ?? "")
                            .lineLimit(5)
                            .textSelection(.enabled)
                    }
                }
                .font(.system(size: 12))
                .frame(maxWidth: .infinity, minHeight: compact ? 0 : Self.textHeight,
                       maxHeight: compact ? nil : Self.textHeight, alignment: .topLeading)
                .fixedSize(horizontal: false, vertical: compact)
            }

            if !compact {
                HStack(spacing: 8) {
                    if s.state == "listening" {
                        LevelBar(level: s.level ?? 0).frame(width: 48)
                    }
                    TextField(fieldPrompt, text: $typed)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                        .onSubmit {
                            model.reply(typed)
                            typed = ""
                        }
                        .help(s.state == "listening" ? String(localized: "Speak — a 2-second pause sends it. “Ok” or “thanks” closes, “repeat” replays the summary, “read it all” reads the whole answer.") : "")
                }
                .opacity(replyField ? 1 : 0)
                .disabled(!replyField)
            }

            if !compact || canUndo { buttonRow }
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 10)
    }

    /// Finished step (sent / released / error): nothing left to do but read it, so the card
    /// shrinks to its content instead of keeping the tall fixed conversation layout.
    private var compact: Bool { ["released", "error"].contains(s.state) || (s.state == "sent" && !canUndo) }
    private var canUndo: Bool {
        s.state == "sent" && s.cancellable == true && s.delivery != "clipboard" && s.session_id != nil && !cancelled
    }

    private var showsAnswer: Bool { ["speaking", "listening", "reading"].contains(s.state) }

    /// The whole answer when we have it (it starts with the summary), else just the summary.
    private var answerText: String {
        let full = s.details ?? ""
        return full.isEmpty ? (s.summary ?? "") : full
    }

    private var fieldPrompt: String {
        guard s.state == "listening" else { return String(localized: "Type a reply and press ↩") }
        if let said = s.text, !said.isEmpty { return "… \(said)" }  // dictated so far («Add more»)
        return String(localized: "A 2 s pause sends it, “ok” closes")
    }

    private var replyField: Bool { ["speaking", "listening", "reading"].contains(s.state) }

    @ViewBuilder private var header: some View {
        HStack(spacing: 8) {
            icon.font(.system(size: 15, weight: .semibold)).frame(width: 20)
            Text(title).font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
                .fixedSize()
            if let project = s.project {
                Text(project).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                    .onTapGesture { if s.session_id != nil { model.openActive() } }
                    .help(s.session_id != nil ? String(localized: "Open this chat") : "")
            }
            Spacer(minLength: 12)
            if s.state == "listening", let left = s.left {
                Text(String(localized: "\(Int(left.rounded(.up))) s"))
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if s.session_id != nil && ["speaking", "listening", "reading"].contains(s.state) {
                Button { model.openActive() } label: { Image(systemName: "arrow.up.forward.app") }
                    .buttonStyle(.borderless)
                    .help(String(localized: "Open this chat and reply there"))
            }
            if ["sent", "released", "error"].contains(s.state) {
                Button { model.dismissedAt = s.t } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help(String(localized: "Close"))
            }
        }
        .frame(height: 20)
    }

    /// [Cancel] [secondary …]  Spacer  [Primary] — natural widths; «Cancel» is always first on the
    /// left and the primary button always at the right edge, so neither moves between steps.
    @ViewBuilder private var buttonRow: some View {
        HStack(spacing: 8) {
            cancelSlot
            switch s.state {
            case "speaking":
                Button { model.send("quiet") } label: {
                    Label(String(localized: "Stop voice"), systemImage: "speaker.slash")
                }
                .help(String(localized: "Stop reading aloud — read it yourself"))
            case "listening":
                Button(String(localized: "Repeat")) { model.send("repeat") }
                    .help(String(localized: "Read the summary again"))
                if !(s.details ?? "").isEmpty {
                    Button(String(localized: "Read it all")) { model.send("full") }
                        .help(String(localized: "Read the whole answer aloud"))
                }
            case "confirming" where !editMode:
                HStack(spacing: 8) {
                    Button(String(localized: "Edit")) {
                        typed = s.text ?? ""
                        editMode = true
                        editing = true
                        model.send("hold")  // stop the countdown while editing
                    }
                    Button(String(localized: "Add more")) { model.send("append") }
                        .help(String(localized: "Keep the text and dictate more"))
                    Button(String(localized: "Say again")) { model.send("again") }
                }
            default:
                EmptyView()
            }
            Spacer(minLength: 0)
            primarySlot
        }
        .controlSize(.small)
        .frame(height: 22)
    }

    @ViewBuilder private var cancelSlot: some View {
        switch s.state {
        case "speaking", "listening", "confirming", "reading":
            Button(String(localized: "Cancel")) { model.send("cancel") }
        case "sent" where s.cancellable == true && s.delivery != "clipboard" && !cancelled:
            // Same «Cancel» in the same spot as a moment ago: the message looked sent already.
            if let sid = s.session_id {
                Button(String(localized: "Cancel")) {
                    model.cancelSent(sid)
                    cancelled = true
                }
                .help(String(localized: "Claude will stop: all its next actions will be blocked"))
            }
        default:
            EmptyView()
        }
    }

    @ViewBuilder private var primarySlot: some View {
        switch s.state {
        case "speaking":
            Button(String(localized: "Skip")) { model.send("skip") }.keyboardShortcut(.defaultAction)
        case "reading":
            Button { model.send("listen") } label: {
                Label(String(localized: "Reply by voice"), systemImage: "mic.fill")
            }
            .keyboardShortcut(.defaultAction)
        case "listening":
            Button(String(localized: "Send")) { model.send("send") }.keyboardShortcut(.defaultAction)
        case "confirming" where editMode || s.left == nil:
            Button(String(localized: "Send")) {
                editMode ? model.reply(typed) : model.send("send")
            }
            .keyboardShortcut(.defaultAction)
        case "transcribing":
            Button(String(localized: "Send")) {}.disabled(true)
        default:
            EmptyView()
        }
    }

    private var bodyText: String? {
        switch s.state {
        case "speaking", "reading": s.summary
        case _ where s.state == "sent" && s.delivery == "clipboard":
            String(localized: "Copied. Paste into “\(s.project ?? "")” in Claude: ⌘V and ↩\n\n\(s.text ?? "")")
        case "listening" where (s.text ?? "").isEmpty: String(localized: "Speak — a 2-second pause sends it. “Ok” or “thanks” closes, “repeat” replays the summary, “read it all” reads the whole answer.")
        case "listening", "transcribing", "sent": s.text
        case "confirming": editMode ? nil : s.text
        case "error": errorText(code: s.code, detail: s.text)
        default: nil
        }
    }

    private var title: String {
        switch s.state {
        case "speaking": String(localized: "Speaking")
        case "reading": String(localized: "Summary")
        case "phone": String(localized: "Speak into the iPhone…")
        case "listening": String(localized: "Listening")
        case "transcribing": String(localized: "Transcribing…")
        // Shown as sent right away (it really goes out after the undo window); only «Cancel»
        // and the fix-it buttons tell it can still be taken back.
        case "confirming": editMode ? String(localized: "Edit the text")
            : s.left == nil ? String(localized: "Sending when you press ↩") : String(localized: "Sent")
        case "sent" where cancelled: String(localized: "Cancelled, Claude will stop")
        case "sent": s.delivery == "clipboard" ? String(localized: "In the clipboard") : s.delivery == "queued" ? String(localized: "Added to Codex") : String(localized: "Sent")
        case "released": String(localized: "Session released")
        case "error": String(localized: "Didn’t work")
        default: ""
        }
    }

    @ViewBuilder private var icon: some View {
        switch s.state {
        case "speaking": Image(systemName: "speaker.wave.2.fill").foregroundStyle(.blue)
        case "reading": Image(systemName: "text.bubble").foregroundStyle(.blue)
        case "phone": Image(systemName: "iphone.radiowaves.left.and.right").foregroundStyle(.red)
        case "listening": Image(systemName: "mic.fill").foregroundStyle(.red)
        case "transcribing": ProgressView().controlSize(.small)
        case "confirming" where !editMode && s.left != nil: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case "confirming": Image(systemName: "paperplane").foregroundStyle(.blue)
        case "error": Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case "sent": Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        default: Image(systemName: "moon.zzz").foregroundStyle(.secondary)
        }
    }
}

struct SessionList: View {
    let sessions: [AgentSession]
    let detailed: Bool
    /// Wide panel: project/status label too; narrow: time only.
    var wide = true
    /// Click on a row: open the chat.
    var open: (AgentSession) -> Void = { _ in }
    /// Mic button on a row (dictate to this chat), or nil if dictation isn't possible now.
    var action: (AgentSession) -> (() -> Void)? = { _ in nil }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            VStack(alignment: .leading, spacing: 2) {
                ForEach(sessions) { s in
                    SessionRow(open: { open(s) }, dictate: action(s)) {
                        row(s, now: context.date)
                    }
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 6)
        }
    }

    @ViewBuilder private func row(_ s: AgentSession, now: Date) -> some View {
                    HStack(spacing: 8) {
                        StatusMark(status: s.status)
                        Text(s.title)
                            .font(.system(size: 12))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 6)
                        if !detailed && ["working", "waiting", "attention"].contains(s.status) {
                            // Collapsed: still show how long the task has been running.
                            Text(elapsed(since: s.since, now: now))
                                .font(.system(size: 11).monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                        if detailed {
                            if wide {
                                Text(label(s))
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Text(s.status == "idle" || s.status == "finished"
                                 ? (wide ? ago(s.ended ?? s.updated, now: now) : short(s.ended ?? s.updated, now: now))
                                 : elapsed(since: s.since, now: now))
                                .font(.system(size: 11).monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .help("\(s.project) · \(label(s))")
    }

    private func short(_ t: Double, now: Date) -> String {
        let m = max(0, Int(now.timeIntervalSince1970 - t)) / 60
        if m < 60 { return String(localized: "\(max(m, 1)) min") }
        return m < 24 * 60 ? String(localized: "\(m / 60) h") : String(localized: "\(m / 1440) d")
    }

    private func ago(_ t: Double, now: Date) -> String {
        let m = max(0, Int(now.timeIntervalSince1970 - t)) / 60
        if m < 1 { return String(localized: "just now") }
        if m < 60 { return String(localized: "\(m) min ago") }
        if m < 24 * 60 { return String(localized: "\(m / 60) h ago") }
        return String(localized: "\(m / 1440) d ago")
    }

    private func color(_ status: String) -> Color {
        switch status {
        case "waiting": .blue
        case "finished", "idle": .green
        case "stopping": .gray
        default: .orange
        }
    }

    private func label(_ s: AgentSession) -> String {
        switch s.status {
        case "waiting": String(localized: "waiting for you")
        case "finished": String(localized: "done")
        case "idle": s.project
        case "stopping": String(localized: "stopping…")
        case "attention": "\(s.project) • \(String(localized: "needs you"))"
        case "working": "\(s.project) • \(sessionStatus(note: s.note, kind: s.activity, target: s.activity_target, at: s.activity_t))"
        default: s.project
        }
    }

    private func elapsed(since: Double, now: Date) -> String {
        let sec = max(0, Int(now.timeIntervalSince1970 - since))
        return sec < 60 ? String(localized: "\(sec) s") : String(localized: "\(sec / 60) min")
    }
}

/// A list row that highlights on hover and records a message for its chat on click.
struct SessionRow<Content: View>: View {
    let open: () -> Void
    let dictate: (() -> Void)?
    @ViewBuilder let content: Content
    @State private var hover = false

    var body: some View {
        HStack(spacing: 6) {
            content
            if let dictate, hover {
                Button(action: dictate) {
                    Image(systemName: "mic.fill").font(.system(size: 11))
                }
                .buttonStyle(.borderless)
                .help(String(localized: "Dictate a message to this chat"))
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 6).fill(hover ? Color.primary.opacity(0.07) : .clear))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture(perform: open)
        .help(String(localized: "Open chat"))
    }
}

struct SettingsMenu: View {
    @Bindable var model: Model

    var body: some View {
        Menu {
            Toggle(String(localized: "Voice mode"), isOn: Binding(get: { model.enabled }, set: { model.setEnabled($0) }))
            Toggle(String(localized: "Mute (meeting)"), isOn: Binding(get: { model.muted }, set: { model.setMuted($0) }))
            Toggle(String(localized: "Mute automatically during calls"), isOn: $model.autoMuteCalls)
            Toggle(String(localized: "Confetti when a task finishes"), isOn: $model.confetti)
            Divider()
            // One voice for everything, or a voice per language (Russian / English).
            Picker(String(localized: "Voice"), selection: Binding(
                get: { model.voiceChoice }, set: { model.setVoiceChoice($0) })) {
                Text(String(localized: "Match the language")).tag("auto")
                Divider()
                ForEach(model.voices.filter { $0.engine == "say" }) { Text("\($0.name) · RU").tag($0.name) }
                ForEach(model.englishVoices, id: \.self) { Text("\($0) · EN").tag($0) }
            }
            if model.voiceChoice == "auto" {
                Picker(String(localized: "Russian voice"), selection: Binding(get: { model.voice }, set: { model.setVoice($0) })) {
                    ForEach(model.voices) { Text($0.label).tag($0) }
                }
                Picker(String(localized: "English voice"), selection: Binding(
                    get: { model.englishVoice }, set: { model.setEnglishVoice($0) })) {
                    Text(String(localized: "Automatic")).tag("")
                    ForEach(model.englishVoices, id: \.self) { Text($0).tag($0) }
                }
            }
            Button(String(localized: "Preview voice")) { model.previewVoice() }
            Menu(model.downloading.map {
                String(localized: "Downloading \($0.id)… \(Int($0.progress * 100))%")
            } ?? String(localized: "Download model")) {
                ForEach(Model.catalog, id: \.id) { m in
                    let have = model.isDownloaded(m)
                    Button("\(have ? "✓ " : "")\(m.id) · \(m.mb) MB — \(m.note)") { model.downloadModel(m) }
                        .disabled(have || model.downloading != nil)
                }
            }
            Picker(String(localized: "Recognition model"), selection: Binding(
                get: { model.config["model"] as? String ?? "" }, set: { model.set("model", $0) })) {
                ForEach(Model.whisperModels(), id: \.path) { m in
                    Text(m.label).tag(m.path)
                }
            }
            Picker(String(localized: "Pause before sending"), selection: Binding(
                get: { model.double("silence_sec", 2.0) }, set: { model.set("silence_sec", $0) })) {
                ForEach([1.5, 2.0, 2.5, 3.0], id: \.self) { Text(String(format: String(localized: "%.1f s"), $0)).tag($0) }
            }
            Picker(String(localized: "Time to undo"), selection: Binding(
                get: { model.double("undo_sec", 3.0) }, set: { model.set("undo_sec", $0) })) {
                Text(String(localized: "don’t wait")).tag(0.0)
                ForEach([2.0, 3.0, 5.0], id: \.self) { Text(String(localized: "\(Int($0)) s")).tag($0) }
            }
            Picker(String(localized: "Time to start speaking"), selection: Binding(
                get: { model.double("wait_sec", 5.0) }, set: { model.set("wait_sec", $0) })) {
                ForEach([5.0, 8.0, 10.0, 15.0], id: \.self) { Text(String(localized: "\(Int($0)) s")).tag($0) }
            }
            Menu(String(localized: "Projects")) {
                Button(model.projects.isEmpty ? String(localized: "✓ All projects") : String(localized: "All projects")) { model.set("projects", [String]()) }
                Divider()
                ForEach(model.knownProjects, id: \.self) { p in
                    Button(model.projects.contains(p) ? "✓ \(p)" : p) { model.toggleProject(p) }
                }
            }
            Divider()
            Section("iPhone") {
                Text(String(localized: "Pairing code: \(String(model.pairingCode.prefix(3))) \(String(model.pairingCode.suffix(3)))"))
                Text(model.phones > 0 ? String(localized: "Connected: \(model.phones)") : String(localized: "No phone connected"))
                Button(String(localized: "New code (disconnects the phone)")) { model.onNewPairingCode?() }
                Toggle(String(localized: "Hide when an iPhone is connected"), isOn: $model.hideWhenPhone)
            }
            Divider()
            Picker(String(localized: "Language"), selection: Binding(
                get: { model.appLanguage }, set: { model.setAppLanguage($0) })) {
                Text(String(localized: "System")).tag("")
                Divider()
                ForEach(Model.appLanguages, id: \.self) { code in
                    Text(Model.languageName(code)).tag(code)
                }
            }
            Toggle(String(localized: "Open at login"), isOn: $model.launchAtLogin)
            Toggle(String(localized: "Show panel"), isOn: $model.showHUD)
            Button(String(localized: "Open log")) { NSWorkspace.shared.open(logURL) }
            Button(String(localized: "Quit (turns voice off)")) { NSApp.terminate(nil) }
        } label: {
            Image(systemName: "gearshape")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }
}

/// Script errors arrive as codes so they can be shown in the user's language.
func errorText(code: String?, detail: String?) -> String {
    switch code {
    case "no_mic":
        String(localized: "No microphone access. Allow it for hey2agent: System Settings → Privacy & Security → Microphone.")
    default:
        String(localized: "Something went wrong: \(detail ?? "")")
    }
}

struct LevelBar: View {
    let level: Double

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule().fill(.red.gradient)
                    .frame(width: max(4, geo.size.width * level))
                    .animation(.linear(duration: 0.15), value: level)
            }
        }
        .frame(height: 4)
    }
}

// MARK: - Panel

/// Buttons react to the first click even though the panel never becomes active.
final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Non-activating floating panel: clickable without stealing focus from the editor.
final class HUDPanel: NSPanel {
    static let canvas = CGSize(width: 400, height: 760)
    private let host: FirstMouseHostingView<HUDRoot>
    private let model: Model
    private var hoverSince: Date?
    private var hoverTouched = Date.distantPast

    init(model: Model) {
        self.model = model
        host = FirstMouseHostingView(rootView: HUDRoot(model: model))
        host.sizingOptions = []
        super.init(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless],
                   backing: .buffered, defer: false)
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        isMovableByWindowBackground = true
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false  // the SwiftUI card draws its own edge; a window shadow would box the padding
        hidesOnDeactivate = false
        contentView = host
    }

    override var canBecomeKey: Bool { true }  // for the reply text field

    /// Default: top centre, below browser tab bars; afterwards wherever the user dragged it.
    func placeTopCenter() {
        guard let screen = NSScreen.main else { return }
        let f = screen.visibleFrame
        var origin = NSPoint(x: f.midX - Self.canvas.width / 2, y: f.maxY - Self.canvas.height - 96)
        if let saved = UserDefaults.standard.string(forKey: "panelOrigin") {
            let p = NSPointFromString(saved)
            if NSScreen.screens.contains(where: { $0.frame.contains(NSPoint(x: p.x + Self.canvas.width / 2,
                                                                         y: p.y + Self.canvas.height - 20)) }) {
                origin = p
            }
        }
        setFrame(NSRect(origin: origin, size: Self.canvas), display: true)
        NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: self,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                UserDefaults.standard.set(NSStringFromPoint(self.frame.origin), forKey: "panelOrigin")
            }
        }
    }

    /// Called ~20×/s: the panel takes the mouse only over the card (the rest of the canvas is
    /// see-through and click-through), and hover is decided by geometry, not enter/exit events.
    func trackMouse() {
        let card = model.cardFrame
        let screenCard = NSRect(x: frame.minX + card.minX, y: frame.maxY - card.maxY,
                                width: card.width, height: card.height)
        let inside = screenCard.insetBy(dx: -2, dy: -2).contains(NSEvent.mouseLocation)
        if ignoresMouseEvents == inside { ignoresMouseEvents = !inside }
        if inside {
            hoverSince = nil
            // «The user is looking at the panel»: the script doesn't give up on silence meanwhile.
            if Date().timeIntervalSince(hoverTouched) > 0.3 {
                hoverTouched = Date()
                let url = stateDir.appendingPathComponent("hover")
                if !FileManager.default.createFile(atPath: url.path, contents: nil) {
                    try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
                }
            }
            if !model.expanded { model.expanded = true }
        } else if model.expanded {
            // Short grace period so moving the cursor along the edge doesn't flicker.
            if let since = hoverSince {
                if Date().timeIntervalSince(since) > 0.4 {
                    model.expanded = false
                    model.showMoreRecent = false
                    hoverSince = nil
                }
            } else {
                hoverSince = Date()
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = Model()
    private var panel: HUDPanel?
    private var link: LinkServer?
    private var remoteTouched = Date.distantPast
    private var placed = false

    /// Opening the app again (Spotlight, Finder, `open`) always brings the panel back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        model.showHUD = true
        return false
    }

    /// Quitting the panel turns voice mode off (otherwise the script keeps speaking and listening
    /// with nothing on screen); the next launch restores it.
    func applicationWillTerminate(_ notification: Notification) {
        UserDefaults.standard.set(model.enabled, forKey: "voiceWasOn")
        if model.enabled { model.setEnabled(false) }
        try? FileManager.default.removeItem(at: stateDir.appendingPathComponent("remote"))
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        try? FileManager.default.removeItem(at: stateDir.appendingPathComponent("remote"))  // stale
        if UserDefaults.standard.bool(forKey: "voiceWasOn") {
            model.setEnabled(true)
            UserDefaults.standard.removeObject(forKey: "voiceWasOn")
        }
        panel = HUDPanel(model: model)
        let server = LinkServer(model: model)
        link = server
        model.onNewPairingCode = { [weak server] in server?.newCode() }
        Task { @MainActor [weak self] in
            while true {
                if let p = self?.panel, p.isVisible { p.trackMouse() }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        Task { @MainActor in
            while true {
                tick()
                // Fast while talking (mic level, countdown), relaxed when idle.
                try? await Task.sleep(for: .milliseconds(model.active != nil ? 100 : 350))
            }
        }
    }

    private func tick() {
        model.poll()
        model.watchCalls()
        link?.tick()
        // «I have the phone» mode for the script: Mac stays silent, the iPhone reads and replies.
        let remote = stateDir.appendingPathComponent("remote")
        if model.phones > 0 {
            if Date().timeIntervalSince(remoteTouched) > 4 {
                FileManager.default.createFile(atPath: remote.path, contents: nil)
                remoteTouched = Date()
            }
        } else if remoteTouched != .distantPast {
            try? FileManager.default.removeItem(at: remote)
            remoteTouched = .distantPast
        }
        guard let panel else { return }
        if model.visible {
            if !panel.isVisible {
                if !placed { panel.placeTopCenter(); placed = true }
                panel.orderFrontRegardless()
            }
        } else if panel.isVisible {
            panel.orderOut(nil)
        }
    }
}

@main
struct VoiceLoopHUDApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            MenuContent(model: delegate.model)
        } label: {
            Image(systemName: !delegate.model.enabled ? "waveform.slash"
                  : delegate.model.muted ? "speaker.slash" : "waveform")
        }
    }
}

struct MenuContent: View {
    @Bindable var model: Model

    var body: some View {
        Toggle(String(localized: "Voice mode"), isOn: Binding(get: { model.enabled }, set: { model.setEnabled($0) }))
        Toggle(String(localized: "Mute (meeting)"), isOn: Binding(get: { model.muted }, set: { model.setMuted($0) }))
        Toggle(String(localized: "Show panel"), isOn: $model.showHUD)
        Toggle(String(localized: "Open at login"), isOn: $model.launchAtLogin)
        Divider()
        Button(String(localized: "Quit (turns voice off)")) { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
}

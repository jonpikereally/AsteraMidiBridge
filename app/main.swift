// Astera App Midi Bridge - native macOS app (window + menu bar).
// Listens to MIDI sources and drives AsteraApp's Remote Control HTTP API.
// Uses the same config.json format as astera_midi.py.

import Foundation
import SwiftUI
import CoreMIDI
import Combine
import UniformTypeIdentifiers
import SQLite3

// MARK: - Config

struct Mapping: Identifiable, Equatable {
    var id = UUID()
    var label = ""
    var source: String?
    var channel: Int?
    var note: Int?
    var cc: Int?
    var programChange: Int?
    var action = ""
    var program: [String: String] = [:]
    var target: String?
    var value = "toggle"
    var relative = false
    var step = 1.0
    var percentInput = false     // brightness CC value is a percentage (0–100) instead of 0–127

    var triggerText: String {
        let what: String
        if let n = note { what = "Note \(n)" }
        else if let c = cc { what = "CC \(c)" }
        else if let p = programChange { what = "Program Change \(p)" }
        else { return "Not set – click Learn" }
        let channelLabel = channel.map { " · ch \($0)" } ?? ""
        return "\(source ?? "Any source") · \(what)\(channelLabel)"
    }

    func conflicts(with assignment: MIDIAssignment) -> Bool {
        let number: Int?
        switch assignment.kind {
        case .note: number = note
        case .cc: number = cc
        case .programChange: number = programChange
        }
        guard number == assignment.number else { return false }
        if let channel, let requested = assignment.channel, channel != requested { return false }
        guard let source = source?.lowercased(), let requested = assignment.source?.lowercased() else { return true }
        return source.contains(requested) || requested.contains(source)
    }

    func toJSON() -> [String: Any] {
        var d: [String: Any] = ["label": label, "action": action]
        if let s = source { d["source"] = s }
        if let c = channel { d["channel"] = c }
        if let n = note { d["note"] = n }
        if let c = cc { d["cc"] = c }
        if let p = programChange { d["program_change"] = p }
        if action == "launch" {
            var prog: [String: Any] = [:]
            for (k, v) in program { prog[k] = Int(v).map { $0 as Any } ?? v }
            d["program"] = prog
        }
        if let t = target, action == "brightness" || action == "select_target" {
            d["target"] = Int(t).map { $0 as Any } ?? t
        }
        if action == "power" { d["value"] = value }
        if action == "brightness" {
            if relative { d["mode"] = "relative"; d["step"] = step }
            if percentInput { d["input"] = "percent" }
        }
        return d
    }
}

struct LearnConflict {
    var mappingID: UUID
    var assignment: MIDIAssignment
    var others: [UUID]
    var text: String
}

struct AsteraProgram: Identifiable, Equatable {
    var uuid: String
    var name: String
    var title: String
    var id: String { uuid }
}

struct AsteraTarget: Identifiable, Equatable {
    var id: String
    var title: String
    var isMaster = false
}

enum BrightnessLimit {
    static func bounded(_ level: Double, maximum: Int) -> Double {
        min(Double(maximum), max(0, level))
    }

    static func scaled(_ value: Double, fullScale: Double, maximum: Int) -> Double {
        bounded(value / fullScale * Double(maximum), maximum: maximum)
    }
}

struct Config {
    var host = "127.0.0.1"
    var port = 8080
    var inputs = ["*"]
    var exclude: [String] = []
    var virtualPort: String? = "Astera Bridge"
    var mappings: [Mapping] = []
    var brightnessLimits: [String: Int] = [:]
    var root: [String: Any] = [:]
    var fadeFollow = true
    var dbPath: String?

    static func load(_ url: URL) throws -> Config {
        let data = try Data(contentsOf: url)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "config", code: 1, userInfo: [NSLocalizedDescriptionKey: "config.json is not a JSON object"])
        }
        var c = Config()
        c.root = root
        if let a = root["astera"] as? [String: Any] {
            c.host = a["host"] as? String ?? c.host
            c.port = a["port"] as? Int ?? c.port
        }
        if let i = root["midi_inputs"] as? [String] { c.inputs = i }
        else if let i = root["midi_input"] as? String { c.inputs = [i] }
        c.exclude = root["exclude_inputs"] as? [String] ?? []
        c.virtualPort = root["virtual_port"] as? String
        c.fadeFollow = root["scene_fade_follow_astera"] as? Bool ?? true
        c.dbPath = root["astera_db"] as? String
        var legacyMaximums: [String: Int] = [:]
        for d in root["mappings"] as? [[String: Any]] ?? [] {
            var m = Mapping()
            m.action = d["action"] as? String ?? ""
            m.label = d["label"] as? String ?? m.action
            m.source = d["source"] as? String
            m.channel = d["channel"] as? Int
            m.note = d["note"] as? Int
            m.cc = d["cc"] as? Int
            m.programChange = d["program_change"] as? Int
            if let p = d["program"] as? [String: Any] { m.program = p.mapValues { "\($0)" } }
            if let t = d["target"] { m.target = "\(t)" }
            m.value = d["value"] as? String ?? "toggle"
            if m.action == "brightness", let target = m.target,
               let range = d["range"] as? [Double], range.count == 2, range[1].isFinite {
                let maximum = Int(BrightnessLimit.bounded(range[1], maximum: 100).rounded(.down))
                legacyMaximums[target] = min(legacyMaximums[target] ?? 100, maximum)
            }
            m.relative = (d["mode"] as? String) == "relative"
            m.step = d["step"] as? Double ?? 1
            m.percentInput = (d["input"] as? String) == "percent"
            c.mappings.append(m)
        }
        c.brightnessLimits = legacyMaximums
        for (target, maximum) in root["brightness_limits"] as? [String: Double] ?? [:] where maximum.isFinite {
            c.brightnessLimits[target] = Int(BrightnessLimit.bounded(maximum, maximum: 100).rounded(.down))
        }
        if !c.brightnessLimits.isEmpty { c.root["brightness_limits"] = c.brightnessLimits }
        return c
    }
}

// MARK: - MIDI clip files (dragged into Ableton from the MIDI Dictionary)

enum MidiClip {
    static func vlq(_ value: Int) -> [UInt8] {
        var v = value
        var out = [UInt8(v & 0x7F)]
        v >>= 7
        while v > 0 { out.insert(UInt8(v & 0x7F) | 0x80, at: 0); v >>= 7 }
        return out
    }

    /// A one-track Standard MIDI File. `events` are (beat, raw MIDI bytes).
    static func file(name: String, events: [(Double, [UInt8])], lengthBeats: Double) -> Data {
        let tpq = 480
        var track: [UInt8] = []
        let nameBytes = Array(name.utf8.prefix(100))
        track += [0x00, 0xFF, 0x03, UInt8(nameBytes.count)] + nameBytes
        let ordered = events.enumerated().sorted { ($0.element.0, $0.offset) < ($1.element.0, $1.offset) }
        var now = 0
        for (_, ev) in ordered {
            let tick = max(now, Int((ev.0 * Double(tpq)).rounded()))
            track += vlq(tick - now) + ev.1
            now = tick
        }
        let end = max(now, Int((lengthBeats * Double(tpq)).rounded()))
        track += vlq(end - now) + [0xFF, 0x2F, 0x00]
        var d = Data("MThd".utf8)
        d.append(contentsOf: [0, 0, 0, 6, 0, 0, 0, 1, UInt8(tpq >> 8), UInt8(tpq & 0xFF)])
        d.append(Data("MTrk".utf8))
        let n = track.count
        d.append(contentsOf: [UInt8((n >> 24) & 0xFF), UInt8((n >> 16) & 0xFF), UInt8((n >> 8) & 0xFF), UInt8(n & 0xFF)])
        d.append(contentsOf: track)
        return d
    }

    /// Note name the way Ableton shows it (C3 = 60).
    static func noteName(_ n: Int) -> String {
        ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"][n % 12] + "\(n / 12 - 2)"
    }
}

enum BrightnessClipKind { case set, fadeOut, fadeIn, hits }

// MARK: - Activity log

/// Kept apart from Bridge so that a new log line only redraws the Activity box.
final class LogStore: ObservableObject {
    @Published var lines: [String] = []
    private var pending: [String] = []
    private var scheduled = false
    private let formatter: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()

    /// Call on the main thread. Lines are shown in batches, at most four times a second.
    func add(_ s: String) {
        pending.append("\(formatter.string(from: Date()))  \(s)")
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            self.scheduled = false
            var all = self.lines + self.pending
            self.pending = []
            if all.count > 200 { all.removeFirst(all.count - 200) }
            self.lines = all
        }
    }

    func clear() { pending = []; lines = [] }
}

// MARK: - Target brightness readout

/// Current brightness of each AsteraApp target, kept apart from Bridge so updates
/// only redraw the readouts. Changes are shown at most four times a second.
final class LevelStore: ObservableObject {
    @Published var levels: [String: Int] = [:]
    private var pending: [String: Int] = [:]
    private var scheduled = false

    /// Call on the main thread.
    func set(_ values: [String: Int]) {
        pending.merge(values) { _, new in new }
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            self.scheduled = false
            var next = self.levels
            next.merge(self.pending) { _, new in new }
            self.pending = [:]
            if next != self.levels { self.levels = next }
        }
    }
}

// MARK: - Bridge

final class Bridge: ObservableObject {
    @Published var enabled = true { didSet {
        let v = enabled
        work.async {
            guard self.wEnabled != v else { return }
            self.wEnabled = v
            if v { self.k2.resume() } else { self.k2.suspend() }
        }
    } }
    @Published var monitor = false { didSet { let v = monitor; work.async { self.wMonitor = v } } }
    @Published var monitorFilter = "MPK" { didSet { let v = monitorFilter.lowercased(); work.async { self.wFilter = v } } }
    @Published var asteraOnline = false
    @Published var asteraInfo = "Checking AsteraApp…"
    @Published var sources: [String] = []
    @Published private(set) var availableMIDISources: [String] = []
    @Published private(set) var connectionSetup = ConnectionSetup()
    @Published var mappings: [Mapping] = []
    @Published var programs: [AsteraProgram] = []
    @Published var targets: [AsteraTarget] = []
    @Published private var brightnessLimits: [String: Int] = [:]
    @Published var learningID: UUID? {
        didSet {
            let id = learningID
            work.async {
                let now = Date().timeIntervalSince1970
                // controls that were already sending right before Learn (e.g. DJ decks) are ignored
                self.wNoisy = Set(self.lastSeen.filter { now - $0.value < 2 }.keys)
                self.wLearning = id
            }
        }
    }
    @Published var conflict: LearnConflict?

    // Xone:K2 mode (the logic is in k2.swift)
    @Published var k2Settings = K2Settings() {
        didSet {
            guard !loadingConfig, k2Settings != oldValue else { return }
            config.root["k2"] = k2Settings.json
            writeConfig()
            updateK2Layout()
        }
    }
    @Published private(set) var k2Layout = K2Layout()
    @Published private(set) var k2Connected = false
    @Published private(set) var k2Error: K2Error?
    private let k2 = K2Controller()                // work queue only
    private var k2Watch: AnyCancellable?
    private var k2SceneWatch: AnyCancellable?
    private var k2Source = MIDIEndpointRef()       // main thread
    private var k2Lamps = MIDIEndpointRef()        // main thread
    private var outPort = MIDIPortRef()
    private var wK2Lamps = MIDIEndpointRef()
    private var wK2Channel: UInt8 = 14             // MIDI channel 15, the K2's default; follows the K2
    private var wK2Sending = false
    private var levelSetAt: [String: Double] = [:]
    private var launchInFlight = false
    private var nextLaunch: [String: String]?
    @Published var selectedMappingID: UUID?

    /// Fade scene changes using each effect's own Crossfade setting from AsteraApp.
    @Published var fadeFollow = true {
        didSet {
            let v = fadeFollow
            work.async { self.wFadeOn = v }
            if !loadingConfig && v != oldValue { config.root["scene_fade_follow_astera"] = v; writeConfig() }
        }
    }
    @Published var crossfades: [String: Double] = [:]   // seconds per program uuid, read from AsteraApp's database
    @Published var dbConnected = false
    private var dbReadingFrom: String?   // main thread: the database last reported in the log
    private var dbRunningUUID: String?
    private let dbQueue = DispatchQueue(label: "bridge.db")
    private var dbPath: String?
    private var dbMTime: Date?
    private var dbServerUUIDs: Set<String> = []   // program uuids the remote API serves (dbQueue only)
    private var dbWarned = false
    private var dbTimer: DispatchSourceTimer?
    private var loadingConfig = false
    @Published var nowPlaying: AsteraProgram?      // last scene launched through the bridge
    @Published var tiles: [String: NSImage] = [:]  // AsteraApp's own tile artwork, by program uuid
    @Published var tileColors: [String: Color] = [:]
    private var lastSaved: [Mapping] = []
    let logStore = LogStore()
    let levelStore = LevelStore()
    private var levelTimer: Timer?
    private var pendingTiles: [String: NSImage] = [:]
    private var pendingTileColors: [String: Color] = [:]
    private var tileFlushScheduled = false

    let configURL: URL
    private var config = Config()
    private let work = DispatchQueue(label: "bridge.work")
    private struct AsteraEndpoint: Equatable {
        let host: String
        let port: Int
        private let revision = UUID()
    }
    private let endpointLock = NSLock()
    private var asteraEndpoint = AsteraEndpoint(host: "127.0.0.1", port: 8080)

    // work-queue state
    private var wEnabled = true
    private var wMonitor = false
    private var wFilter = "mpk"
    private var wMappings: [Mapping] = []
    private var wBrightnessLimits: [String: Int] = [:]
    private var wLearning: UUID?
    private var wFadeOn = true
    private var wCrossfade: [String: Double] = [:]
    private var wMasterID: String?
    private var fadeGen = 0
    private var fadeTarget: Double?     // brightness to return to; non-nil while a fade is running
    private var fadeCurrent = 0.0
    private var wNoisy = Set<String>()
    private var lastSeen: [String: Double] = [:]
    private var levels: [String: Double] = [:]
    private var ccLast: [String: UInt8] = [:]
    private var powerOn = true
    private var pendingBrightness: [String: Int] = [:]
    private var brightnessLimitChecks: [String: UUID] = [:]
    private var flushTimer: DispatchSourceTimer?

    // MIDI
    private var client = MIDIClientRef()
    private var inPort = MIDIPortRef()
    private var virtDest = MIDIEndpointRef()
    private var virtualTag: Int?
    private var activeVirtualPort: String?
    private var connected: [MIDIEndpointRef: Int] = [:]
    private var nextTag = 0
    private var tagNames: [Int: String] = [:]
    private let tagLock = NSLock()
    private var statusTimer: Timer?

    init() {
        let fm = FileManager.default
        if let override = ProcessInfo.processInfo.environment["ASTERA_BRIDGE_CONFIG"] {
            configURL = URL(fileURLWithPath: override)
        } else {
            let dir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("AsteraMidiBridge")
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            configURL = dir.appendingPathComponent("config.json")
            if !fm.fileExists(atPath: configURL.path),
               let bundled = Bundle.main.url(forResource: "config", withExtension: "json") {
                try? fm.copyItem(at: bundled, to: configURL)
            }
        }
        setUpK2()
        loadConfig()
        startMIDI()
        startFlushTimer()
        startDBTimer()
        checkStatus()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.checkStatus() }
        levelTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.pollTargetLevels() }
if let t = ProcessInfo.processInfo.environment["ASTERA_BRIDGE_TEST_ADD_TARGET"] {  // test hook: add, then later remove
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                self.addLog("TEST can add: " + self.targetsToAdd.map { $0.id }.joined(separator: ","))
                self.addTargetControls(t)
                self.addLog("TEST can add after: " + self.targetsToAdd.map { $0.id }.joined(separator: ","))
                if ProcessInfo.processInfo.environment["ASTERA_BRIDGE_TEST_REMOVE"] != nil { self.removeTargetControls(t) }
            }
        }
        if ProcessInfo.processInfo.environment["ASTERA_BRIDGE_MONITOR_ALL"] != nil {  // diagnostic: log every incoming MIDI message
            DispatchQueue.main.async { self.monitorFilter = ""; self.monitor = true }
        }
                if ProcessInfo.processInfo.environment["ASTERA_BRIDGE_TEST_AUTOUPDATE"] != nil {  // test hook
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.checkForUpdates() }
        }
        if let out = ProcessInfo.processInfo.environment["ASTERA_BRIDGE_TEST_CLIPS"] {  // test hook: write every clip kind
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                var urls: [URL?] = []
                for m in self.dictionaryMappings {
                    if m.action == "brightness" {
                        urls += [self.brightnessClip(m, kind: .set, level: 60, bars: 2), self.brightnessClip(m, kind: .fadeOut, level: 80, bars: 2),
                                 self.brightnessClip(m, kind: .fadeIn, level: 100, bars: 1), self.brightnessClip(m, kind: .hits, level: 100, bars: 2)]
                    } else { urls.append(self.triggerClip(m)) }
                    if m.action == "launch", m.note == 38, let long = self.triggerClip(m, beats: 32) {
                        let keep = long.deletingLastPathComponent().appendingPathComponent("LONG-8-bars.mid")
                        try? FileManager.default.removeItem(at: keep)
                        try? FileManager.default.copyItem(at: long, to: keep)
                        urls.append(keep)
                    }
                }
                for u in urls.compactMap({ $0 }) {
                    try? FileManager.default.copyItem(at: u, to: URL(fileURLWithPath: out).appendingPathComponent(u.lastPathComponent))
                }
                self.addLog("TEST wrote \(urls.compactMap { $0 }.count) clips")
            }
        }
        if let io = ProcessInfo.processInfo.environment["ASTERA_BRIDGE_TEST_IMPORT_EXPORT"] {  // test hook: "in.json:out.json"
            let parts = io.split(separator: ":").map(String.init)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                self.importSettings(from: URL(fileURLWithPath: parts[0]))
                self.exportSettings(to: URL(fileURLWithPath: parts[1]))
            }
        }
        if ProcessInfo.processInfo.environment["ASTERA_BRIDGE_AUTOLEARN"] != nil {  // test hook
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { self.addMapping("launch") }
        }
    }

    // MARK: logging

    func addLog(_ s: String) {
        print(s)
        fflush(stdout)
        DispatchQueue.main.async { self.logStore.add(s) }
    }

    // MARK: config

    func loadConfig() {
        do {
            let c = try Config.load(configURL)
            config = c
            brightnessLimits = c.brightnessLimits
            connectionSetup = ConnectionSetup(config: c)
            mappings = c.mappings
            lastSaved = c.mappings
            loadingConfig = true
            fadeFollow = c.fadeFollow
            k2Settings = K2Settings(json: c.root["k2"] as? [String: Any])
            let changedEndpoint = configureRouting(c)
            loadingConfig = false
            if changedEndpoint {
                asteraOnline = false
                asteraInfo = "Checking AsteraApp…"
                targets = []
                programs = []
                levelStore.set([:])
            }
            updateK2Layout()
            addLog("Loaded \(c.mappings.count) mappings")
        } catch {
            addLog("Config error: \(error.localizedDescription)")
        }
    }

    func applyConnectionSetup(_ draft: ConnectionSetup) throws {
        var root = config.root
        if mappings != lastSaved { root["mappings"] = mappings.map { $0.toJSON() } }
        let updated = try draft.replacing(connectionSetup, in: root)
        let data = try JSONSerialization.data(withJSONObject: updated, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: configURL, options: .atomic)
        reloadConfig()
    }

    /// Fire a mapping's action from the app, exactly as if its MIDI had arrived.
    func sendNow(_ m: Mapping) {
        work.async { self.fire(m, "App") }
    }

    /// Set a target's brightness from the app using the same scale as MIDI.
    func sendBrightnessNow(_ m: Mapping, percent: Double) {
        guard let tid = m.target else { return }
        work.async {
            let level = BrightnessLimit.scaled(percent, fullScale: 100, maximum: self.wBrightnessLimits[tid] ?? 100)
            self.queueBrightness(level, for: tid)
        }
    }

    var brightnessLimitTargets: [AsteraTarget] {
        let discovered = Set(targets.map(\.id))
        let mapped = mappings.compactMap { $0.action == "brightness" ? $0.target : nil }
        let offline = Set(mapped).union(brightnessLimits.keys).subtracting(discovered)
        return (targets + offline.map { AsteraTarget(id: $0, title: targetName($0)) }).sorted {
            if $0.isMaster != $1.isMaster { return $0.isMaster }
            return $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
    }

    func brightnessLimit(for target: String) -> Double {
        Double(brightnessLimits[target] ?? 100)
    }

    func setBrightnessLimit(_ percent: Double, for target: String) {
        guard percent.isFinite else { return }
        let maximum = Int(BrightnessLimit.bounded(percent, maximum: 100).rounded())
        guard brightnessLimits[target] ?? 100 != maximum else { return }
        brightnessLimits[target] = maximum
        config.root["brightness_limits"] = brightnessLimits
        work.async { self.applyBrightnessLimit(maximum, for: target) }
        writeConfig()
    }

    private func applyBrightnessLimit(_ maximum: Int, for target: String) {
        wBrightnessLimits[target] = maximum
        brightnessLimitChecks[target] = nil
        if let pending = pendingBrightness[target] {
            pendingBrightness[target] = min(pending, maximum)
            if let level = levels[target] { levels[target] = boundedBrightness(level, for: target) }
            return
        }
        if target == wMasterID, let fadeTarget {
            self.fadeTarget = boundedBrightness(fadeTarget, for: target)
            return
        }

        // Wait for the slider to settle and read AsteraApp’s current level before changing it.
        let revision = UUID()
        brightnessLimitChecks[target] = revision
        work.asyncAfter(deadline: .now() + .milliseconds(180)) {
            guard self.brightnessLimitChecks[target] == revision else { return }
            let endpoint = self.currentAsteraEndpoint()
            self.get("/api/targets", quiet: true, at: endpoint) { data in
                let targets = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [[String: Any]] }
                let level = targets?.first { "\($0["Id"] ?? "")" == target }?["Brightness"] as? Double
                self.work.async {
                    guard self.brightnessLimitChecks[target] == revision else { return }
                    self.brightnessLimitChecks[target] = nil
                    guard self.currentAsteraEndpoint() == endpoint, let level, level > Double(maximum) else { return }
                    self.queueBrightness(Double(maximum), for: target)
                }
            }
        }
    }

    /// Queues a level in AsteraApp's units. A master knob move during a fade changes its final level.
    private func queueBrightness(_ level: Double, for target: String) {
        brightnessLimitChecks[target] = nil
        if !wK2Sending { k2.levelChangedElsewhere(target) }
        levels[target] = level
        levelSetAt[target] = ProcessInfo.processInfo.systemUptime
        if fadeTarget != nil && target == wMasterID {
            fadeTarget = level
            pendingBrightness[target] = nil
        } else {
            pendingBrightness[target] = Int(level.rounded())
        }
    }

    private func boundedBrightness(_ level: Double, for target: String) -> Double {
        BrightnessLimit.bounded(level, maximum: wBrightnessLimits[target] ?? 100)
    }

    func reloadConfig() {
        learningID = nil
        loadConfig()
        configureVirtualMIDIPort()
        rescan()
        checkStatus()
        fetchLevels()
    }

    // MARK: mapping editor

    func targetName(_ id: String?) -> String {
        guard let id = id else { return "?" }
        return targets.first { $0.id == id }?.title ?? "Target \(id)"
    }

    func actionText(_ m: Mapping) -> String {
        switch m.action {
        case "launch":
            if let u = m.program["uuid"], let p = programs.first(where: { $0.uuid == u }) { return p.title }
            return m.program["name"] ?? "Scene"
        case "brightness": return "\(targetName(m.target)) brightness"
        case "select_target": return "Select \(targetName(m.target))"
        case "power": return "Power \(m.value)"
        default: return m.action
        }
    }

    /// Called whenever the mapping list changes in the UI: relabel, apply, write config.json.
    func save() {
        guard mappings != lastSaved else { return }
        for i in mappings.indices {
            mappings[i].label = "\(mappings[i].triggerText) → \(actionText(mappings[i]))"
        }
        lastSaved = mappings
        let ms = mappings
        work.async { self.wMappings = ms }
        writeConfig()
    }

    private func writeConfig() {
        guard let data = currentConfigData() else { return }
        do {
            try data.write(to: configURL, options: .atomic)
            config.root["mappings"] = mappings.map { $0.toJSON() }
        } catch {
            addLog("Could not save config: \(error.localizedDescription)")
        }
    }

    // MARK: targets in Control & Clips

    func refreshTargets() { fetchLevels() }

    /// AsteraApp targets that don't yet have both a select and a brightness control on the virtual port.
    var targetsToAdd: [AsteraTarget] {
        let mine = dictionaryMappings
        return targets.filter { t in
            !(mine.contains { $0.action == "select_target" && $0.target == t.id } &&
              mine.contains { $0.action == "brightness" && $0.target == t.id && $0.cc != nil })
        }
    }

    /// Adds a "select" note and a brightness CC for an AsteraApp target, on the virtual port,
    /// using the first MIDI numbers that nothing on that port uses yet.
    func addTargetControls(_ targetID: String) {
        let port = virtualPortName
        guard !port.isEmpty else { addLog("No virtual MIDI port is set up"); return }
        let mine = dictionaryMappings
        let usedNotes = Set(mine.compactMap { $0.note })
        let usedCCs = Set(mine.compactMap { $0.cc })
        var added: [String] = []
        if !mine.contains(where: { $0.action == "select_target" && $0.target == targetID }) {
            if let n = (25...35).first(where: { !usedNotes.contains($0) }) ?? (60...127).first(where: { !usedNotes.contains($0) }) {
                var m = Mapping()
                m.action = "select_target"; m.source = port; m.note = n; m.target = targetID
                mappings.append(m)
                added.append("select on note \(n) (\(MidiClip.noteName(n)))")
            }
        }
        if !mine.contains(where: { $0.action == "brightness" && $0.target == targetID && $0.cc != nil }) {
            if let c = (22...31).first(where: { !usedCCs.contains($0) }) ?? (102...119).first(where: { !usedCCs.contains($0) }) {
                var m = Mapping()
                m.action = "brightness"; m.source = port; m.cc = c; m.target = targetID
                m.percentInput = true
                mappings.append(m)
                added.append("brightness on CC \(c)")
            }
        }
        if added.isEmpty { addLog("\(targetName(targetID)) already has controls"); return }
        save()
        addLog("Added \(targetName(targetID)): " + added.joined(separator: ", "))
    }

    /// Removes the select and brightness controls for a target from the virtual port.
    func removeTargetControls(_ targetID: String) {
        let port = virtualPortName.lowercased()
        mappings.removeAll { m in
            (m.action == "select_target" || m.action == "brightness") && m.target == targetID &&
            (m.source.map { port.contains($0.lowercased()) } ?? false)
        }
        save()
        addLog("Removed controls for \(targetName(targetID))")
    }

    func addMapping(_ action: String) {
        var m = Mapping()
        m.action = action
        if action == "launch", let p = programs.first { m.program = ["uuid": p.uuid] }
        if action == "brightness" { m.target = targets.first?.id ?? "1" }
        mappings.append(m)
        learningID = m.id
    }

    func removeMapping(_ id: UUID) {
        if learningID == id { learningID = nil }
        DispatchQueue.main.async { self.mappings.removeAll { $0.id == id } }
    }

    private func finishLearn(_ id: UUID, source: String, kind: Int, number: Int) {
        guard learningID == id, let kind = MIDIAssignment.Kind(rawValue: kind) else { return }
        assignMIDI(MIDIAssignment(source: source, channel: nil, kind: kind, number: number), to: id)
        if conflict != nil, let auto = ProcessInfo.processInfo.environment["ASTERA_BRIDGE_AUTOLEARN"],
           auto == "reassign" || auto == "both" {
            resolveConflict(reassign: auto == "reassign")
        }
    }

    func assignMIDI(_ assignment: MIDIAssignment, to id: UUID) {
        guard mappings.contains(where: { $0.id == id }) else { return }
        guard (0...127).contains(assignment.number),
              assignment.channel.map({ (1...16).contains($0) }) ?? true else { return }
        learningID = nil
        let others = mappings.filter { $0.id != id && $0.conflicts(with: assignment) }
        if others.isEmpty {
            applyMIDIAssignment(assignment, to: id)
            return
        }
        let what = ["Note", "CC", "Program Change"][assignment.kind.rawValue] + " \(assignment.number)"
        let names = others.map { "• " + actionText($0) }.joined(separator: "\n")
        conflict = LearnConflict(mappingID: id, assignment: assignment, others: others.map(\.id),
                                 text: "\(what) is already assigned to:\n\(names)\n\nReassign it to this mapping only, or keep both so it triggers all of them?")
        NSApp.activate(ignoringOtherApps: true)
    }

    private func applyMIDIAssignment(_ assignment: MIDIAssignment, to id: UUID) {
        guard let i = mappings.firstIndex(where: { $0.id == id }) else { return }
        mappings[i].source = assignment.source
        mappings[i].channel = assignment.channel
        mappings[i].note = assignment.kind == .note ? assignment.number : nil
        mappings[i].cc = assignment.kind == .cc ? assignment.number : nil
        mappings[i].programChange = assignment.kind == .programChange ? assignment.number : nil
        addLog("Assigned MIDI: \(mappings[i].triggerText)")
        save()
    }

    /// reassign = true: the other mappings lose this trigger. false: all mappings keep it.
    func resolveConflict(reassign: Bool) {
        guard let c = conflict else { return }
        conflict = nil
        guard mappings.contains(where: { $0.id == c.mappingID }) else { return }
        if reassign {
            for i in mappings.indices where c.others.contains(mappings[i].id) {
                addLog("Unassigned: \(actionText(mappings[i]))")
                mappings[i].note = nil; mappings[i].cc = nil; mappings[i].programChange = nil
            }
        }
        applyMIDIAssignment(c.assignment, to: c.mappingID)
    }

    // MARK: now playing + tile artwork

    private func fetchTile(_ uuid: String) {
        get("/api/program_tile", [("uuid", uuid), ("size", "128")], quiet: true) { data in
            guard let data = data, let img = NSImage(data: data) else { return }
            var color: Color?
            if let rep = NSBitmapImageRep(data: data),
               let c = rep.colorAt(x: rep.pixelsWide / 2, y: rep.pixelsHigh / 8)?.usingColorSpace(.sRGB),
               c.alphaComponent > 0.5 {
                color = Color(nsColor: c)
            }
            DispatchQueue.main.async {
                self.pendingTiles[uuid] = img
                if let color = color { self.pendingTileColors[uuid] = color }
                guard !self.tileFlushScheduled else { return }
                self.tileFlushScheduled = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    self.tileFlushScheduled = false
                    self.tiles.merge(self.pendingTiles) { _, new in new }
                    self.tileColors.merge(self.pendingTileColors) { _, new in new }
                    self.pendingTiles = [:]; self.pendingTileColors = [:]
                }
            }
        }
    }

    private func noteLaunched(_ spec: [String: String]) {
        var prog: AsteraProgram?
        if let u = spec["uuid"] { prog = programs.first { $0.uuid == u } }
        else if let n = spec["name"] { prog = programs.first { $0.name == n } }
        if prog == nil {
            let label = spec["name"] ?? spec["uuid"].map { _ in "Unknown scene" }
                ?? "Page \(spec["page"] ?? "?"), tile \(spec["tile"] ?? "?")"
            prog = AsteraProgram(uuid: spec["uuid"] ?? "", name: label, title: label)
        }
        nowPlaying = prog
        addLog("Now playing: \(prog?.name ?? "?")")
    }

    var menuBarIcon: NSImage { Bridge.asteraStyleIcon(dimmed: !enabled) }

    /// Two-peak mark in purple and orange, drawn in the style of the Astera logo.
    static func asteraStyleIcon(size: CGFloat = 18, dimmed: Bool = false) -> NSImage {
        let img = NSImage(size: NSSize(width: size, height: size), flipped: false) { _ in
            let k = size / 18
            func shape(_ pts: [(CGFloat, CGFloat)], _ color: NSColor) {
                let path = NSBezierPath()
                path.move(to: NSPoint(x: pts[0].0 * k, y: pts[0].1 * k))
                for p in pts.dropFirst() { path.line(to: NSPoint(x: p.0 * k, y: p.1 * k)) }
                path.close()
                path.lineJoinStyle = .round
                path.lineWidth = 1.6 * k
                color.setFill(); color.setStroke()
                path.fill(); path.stroke()
            }
            let alpha: CGFloat = dimmed ? 0.35 : 1
            shape([(2, 3), (8.2, 15), (10.8, 15), (9.6, 9.5), (6.6, 3)],
                  NSColor(srgbRed: 0.44, green: 0.22, blue: 0.72, alpha: alpha))
            shape([(7.2, 3), (16, 3), (11.6, 10.4)],
                  NSColor(srgbRed: 0.96, green: 0.62, blue: 0.13, alpha: alpha))
            return true
        }
        img.isTemplate = false
        return img
    }

    // MARK: updates from GitHub

    static let updateInfoURL = "https://raw.githubusercontent.com/jonpikereally/AsteraMidiBridge/main/version.json"
    static let trustedPrefixes = ["https://raw.githubusercontent.com/jonpikereally/AsteraMidiBridge/",
                                  "https://github.com/jonpikereally/AsteraMidiBridge/"]

    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    static func isNewer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }
        let y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }

    private func info(_ title: String, _ text: String) {
        addLog("\(title): \(text)")
        if ProcessInfo.processInfo.environment["ASTERA_BRIDGE_TEST_AUTOUPDATE"] != nil { return }
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }

    func checkForUpdates() {
        let env = ProcessInfo.processInfo.environment
        let override = env["ASTERA_BRIDGE_UPDATE_URL"]          // test hook
        let auto = env["ASTERA_BRIDGE_TEST_AUTOUPDATE"] != nil  // test hook
        guard let url = URL(string: override ?? Bridge.updateInfoURL) else { return }
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = 10
        addLog("Checking for updates…")
        URLSession.shared.dataTask(with: req) { data, resp, err in
            DispatchQueue.main.async {
                guard let data = data, (resp as? HTTPURLResponse)?.statusCode == 200,
                      let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let latest = j["version"] as? String, let zip = j["zip"] as? String,
                      let zipURL = URL(string: zip) else {
                    self.info("Couldn't check for updates", err?.localizedDescription ?? "No update information was found on GitHub.")
                    return
                }
                let current = self.currentVersion
                guard Bridge.isNewer(latest, than: current) else {
                    self.info("You're up to date", "Version \(current) is the latest version.")
                    return
                }
                guard override != nil || Bridge.trustedPrefixes.contains(where: { zip.hasPrefix($0) }) else {
                    self.info("Update blocked", "The download link doesn't point to the AsteraMidiBridge GitHub repo.")
                    return
                }
                if auto { self.installUpdate(zipURL); return }
                let a = NSAlert()
                a.messageText = "Version \(latest) is available"
                a.informativeText = "You have version \(current).\n\n\(j["notes"] as? String ?? "")\n\nThe app will download the update, replace itself and reopen. Your settings are kept."
                a.addButton(withTitle: "Update Now")
                a.addButton(withTitle: "Later")
                NSApp.activate(ignoringOtherApps: true)
                if a.runModal() == .alertFirstButtonReturn { self.installUpdate(zipURL) }
            }
        }.resume()
    }

    private func installUpdate(_ zip: URL) {
        let dest = Bundle.main.bundlePath
        guard dest.hasSuffix(".app") else { info("Can't update", "The app isn't running from an app bundle."); return }
        addLog("Downloading update…")
        URLSession.shared.downloadTask(with: zip) { tmp, resp, err in
            func fail(_ why: String) { DispatchQueue.main.async { self.info("Update failed", why) } }
            guard let tmp = tmp, (resp as? HTTPURLResponse)?.statusCode == 200 else {
                fail(err?.localizedDescription ?? "The download failed."); return
            }
            let fm = FileManager.default
            let dir = fm.temporaryDirectory.appendingPathComponent("AsteraMidiBridgeUpdate-\(UUID().uuidString)")
            let zipPath = dir.appendingPathComponent("update.zip")
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                try fm.moveItem(at: tmp, to: zipPath)
                let unzip = Process()
                unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                unzip.arguments = ["-x", "-k", zipPath.path, dir.path]
                try unzip.run(); unzip.waitUntilExit()
                guard unzip.terminationStatus == 0 else { fail("The download couldn't be unpacked."); return }
                guard let appName = try fm.contentsOfDirectory(atPath: dir.path).first(where: { $0.hasSuffix(".app") }) else {
                    fail("The download doesn't contain the app."); return
                }
                let newApp = dir.appendingPathComponent(appName)
                let plist = NSDictionary(contentsOf: newApp.appendingPathComponent("Contents/Info.plist"))
                guard plist?["CFBundleIdentifier"] as? String == Bundle.main.bundleIdentifier,
                      let exe = plist?["CFBundleExecutable"] as? String,
                      fm.isExecutableFile(atPath: newApp.appendingPathComponent("Contents/MacOS/\(exe)").path) else {
                    fail("The download isn't a valid copy of this app."); return
                }
                // Swap the bundle after this app quits, then reopen it. The old copy is restored if the swap fails.
                let script = """
                while kill -0 "$PID" 2>/dev/null; do sleep 0.2; done
                rm -rf "$DEST.old"
                if mv "$DEST" "$DEST.old" && /usr/bin/ditto "$NEW" "$DEST"; then rm -rf "$DEST.old"; else rm -rf "$DEST"; mv "$DEST.old" "$DEST"; fi
                /usr/bin/open "$DEST"
                rm -rf "$WORK"
                """
                let sh = Process()
                sh.executableURL = URL(fileURLWithPath: "/bin/sh")
                sh.arguments = ["-c", script]
                sh.environment = ["PID": "\(ProcessInfo.processInfo.processIdentifier)", "DEST": dest,
                                  "NEW": newApp.path, "WORK": dir.path, "PATH": "/usr/bin:/bin"]
                try sh.run()
                DispatchQueue.main.async {
                    self.addLog("Installing update and restarting…")
                    NSApp.terminate(nil)
                }
            } catch {
                fail(error.localizedDescription)
            }
        }.resume()
    }

    // MARK: MIDI dictionary (clips for Ableton)

    var virtualPortName: String { config.virtualPort ?? "" }

    /// Mappings another app can trigger by sending MIDI to the virtual port.
    var dictionaryMappings: [Mapping] {
        let port = virtualPortName.lowercased()
        return mappings.filter { m in
            guard m.note != nil || m.cc != nil || m.programChange != nil else { return false }
            guard let s = m.source?.lowercased() else { return true }
            return !port.isEmpty && port.contains(s)
        }
    }

    func midiText(_ m: Mapping) -> String {
        let ch = m.channel.map { " · ch \($0)" } ?? ""
        if let n = m.note { return "Note \(n) (\(MidiClip.noteName(n)))\(ch)" }
        if let c = m.cc { return "CC \(c)\(ch)" }
        if let p = m.programChange { return "Program Change \(p)\(ch)" }
        return ""
    }

    func clipTitle(_ m: Mapping) -> String {
        if m.action == "launch", let u = m.program["uuid"], let p = programs.first(where: { $0.uuid == u }) { return p.name }
        return actionText(m)
    }

    private func writeClip(_ name: String, _ events: [(Double, [UInt8])], _ length: Double) -> URL? {
        let fm = FileManager.default
        let dir = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("AsteraMidiBridge/Clips")
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let safe = name.map { $0.isLetter || $0.isNumber || " -%".contains($0) ? $0 : "-" }
        let url = dir.appendingPathComponent(String(safe) + ".mid")
        // A DAW sizes an imported clip by its notes. Clips that carry only CCs or a program change
        // would come in as a sliver, so give them a silent marker note (note 0, which nothing maps to)
        // that spans the clip.
        var events = events
        if !events.contains(where: { ($0.1.first ?? 0) & 0xF0 == 0x90 }) {
            let ch = (events.first?.1.first ?? 0) & 0x0F
            events.insert((0, [0x90 | ch, 0, 1]), at: 0)
            events.append((length, [0x80 | ch, 0, 0]))
        }
        do { try MidiClip.file(name: name, events: events, lengthBeats: length).write(to: url); return url }
        catch { addLog("Could not write clip: \(error.localizedDescription)"); return nil }
    }

    /// A clip that fires a scene, target select or power mapping. The mapping triggers at the
    /// start; `beats` only sets how long the clip (and its note) is in the timeline.
    func triggerClip(_ m: Mapping, beats: Double = 1) -> URL? {
        let ch = UInt8(max(0, min(15, (m.channel ?? 1) - 1)))
        var ev: [(Double, [UInt8])] = []
        if let n = m.note {
            ev = [(0, [0x90 | ch, UInt8(n), 100]), (beats, [0x80 | ch, UInt8(n), 0])]
        } else if let c = m.cc {
            ev = [(0, [0xB0 | ch, UInt8(c), 127]), (min(0.5, beats / 2), [0xB0 | ch, UInt8(c), 0])]
        } else if let p = m.programChange {
            ev = [(0, [0xC0 | ch, UInt8(p)])]
        } else { return nil }
        return writeClip(clipTitle(m), ev, beats)
    }

    /// A brightness clip for a CC mapping: a level, a fade, or on-beat hits. `level` is in percent.
    func brightnessClip(_ m: Mapping, kind: BrightnessClipKind, level: Double, bars: Int) -> URL? {
        guard let c = m.cc else { return nil }
        let ch = UInt8(max(0, min(15, (m.channel ?? 1) - 1)))
        let target = targetName(m.target)
        let length = Double(bars * 4)
        var ev: [(Double, [UInt8])] = []
        var last = -1
        func add(_ beat: Double, _ pct: Double) {
            let v = m.percentInput ? max(0, min(100, Int(pct.rounded())))
                                   : max(0, min(127, Int((pct * 127 / 100).rounded())))
            if v != last { last = v; ev.append((beat, [0xB0 | ch, UInt8(c), UInt8(v)])) }
        }
        let pct = Int(level)
        switch kind {
        case .set:
            add(0, level)
            return writeClip("\(target) \(pct)%", ev, 1)
        case .fadeOut, .fadeIn:
            let steps = Int(length / 0.125)
            for i in 0...steps {
                let x = Double(i) / Double(steps)
                add(length * x, kind == .fadeOut ? level * (1 - x) : level * x)
            }
            let word = kind == .fadeOut ? "fade out from" : "fade in to"
            return writeClip("\(target) \(word) \(pct)% - \(bars) bar\(bars == 1 ? "" : "s")", ev, length)
        case .hits:
            for beat in 0..<Int(length) {
                add(Double(beat), level)
                add(Double(beat) + 0.5, level * 0.25)
            }
            return writeClip("\(target) beat hits \(pct)% - \(bars) bar\(bars == 1 ? "" : "s")", ev, length)
        }
    }

    func copyClip(_ url: URL?) {
        guard let url = url else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([url as NSURL])
        addLog("Copied clip: \(url.deletingPathExtension().lastPathComponent)")
    }

    // MARK: save / load settings files

    private func currentConfigData() -> Data? {
        var root = config.root
        root["mappings"] = mappings.map { $0.toJSON() }
        return try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
    }

    func saveSettingsToFile() {
        let panel = NSSavePanel()
        panel.title = "Save Settings"
        panel.nameFieldStringValue = "Astera App Midi Bridge Settings.json"
        panel.allowedContentTypes = [.json]
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        exportSettings(to: url)
    }

    func exportSettings(to url: URL) {
        guard let data = currentConfigData() else { return }
        do { try data.write(to: url); addLog("Saved settings to \(url.path)") }
        catch { addLog("Could not save settings: \(error.localizedDescription)") }
    }

    func loadSettingsFromFile() {
        let panel = NSOpenPanel()
        panel.title = "Load Settings"
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importSettings(from: url)
    }

    /// Replaces the current settings with the file's. The previous settings are kept as config.backup.json.
    func importSettings(from url: URL) {
        do {
            let c = try Config.load(url)
            guard c.root["mappings"] is [[String: Any]] else {
                throw NSError(domain: "config", code: 2, userInfo: [NSLocalizedDescriptionKey: "this file has no mappings – it doesn't look like a settings file"])
            }
            let data = try Data(contentsOf: url)
            let backup = configURL.deletingLastPathComponent().appendingPathComponent("config.backup.json")
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.copyItem(at: configURL, to: backup)
            try data.write(to: configURL)
            learningID = nil
            reloadConfig()
            addLog("Loaded settings from \(url.lastPathComponent) (\(c.mappings.count) mappings)")
        } catch {
            addLog("Could not load settings: \(error.localizedDescription)")
        }
    }

    func openConfig() {
        NSWorkspace.shared.open(configURL)
    }

    // MARK: Astera HTTP

    private func currentAsteraEndpoint() -> AsteraEndpoint {
        endpointLock.lock()
        defer { endpointLock.unlock() }
        return asteraEndpoint
    }

    private func configureRouting(_ config: Config) -> Bool {
        work.sync {
            let previous = currentAsteraEndpoint()
            let endpointChanged = previous.host != config.host || previous.port != config.port
            if endpointChanged {
                if let master = wMasterID, let target = fadeTarget {
                    let level = Int(boundedBrightness(target, for: master).rounded())
                    get("/api/set_brightness", [("id", master), ("brightness", "\(level)")], quiet: true)
                }
                fadeGen += 1
                fadeTarget = nil
                pendingBrightness.removeAll()
                endpointLock.lock()
                asteraEndpoint = AsteraEndpoint(host: config.host, port: config.port)
                endpointLock.unlock()
                levels.removeAll()
                levelSetAt.removeAll()
                launchInFlight = false
                nextLaunch = nil
                wMasterID = nil
            }
            wMappings = config.mappings
            wBrightnessLimits = config.brightnessLimits
            brightnessLimitChecks.removeAll()
            return endpointChanged
        }
    }

    private func get(_ path: String, _ params: [(String, String)] = [], quiet: Bool = false,
                     at endpoint: AsteraEndpoint? = nil,
                     completion: ((Data?) -> Void)? = nil) {
        let current = currentAsteraEndpoint()
        let destination = endpoint ?? current
        guard destination == current else { return }
        var comps = URLComponents()
        comps.scheme = "http"; comps.host = destination.host; comps.port = destination.port; comps.path = path
        if !params.isEmpty { comps.queryItems = params.map { URLQueryItem(name: $0.0, value: $0.1) } }
        guard let url = comps.url else { return }
        var req = URLRequest(url: url); req.timeoutInterval = 2
        URLSession.shared.dataTask(with: req) { data, resp, err in
            if !quiet {
                let q = params.map { "\($0.0)=\($0.1)" }.joined(separator: "&")
                if let err = err { self.addLog("  !! \(path)?\(q) failed: \(err.localizedDescription)") }
                else { self.addLog("  -> \(path)?\(q)") }
            }
            if destination == self.currentAsteraEndpoint() { completion?(err == nil ? data : nil) }
        }.resume()
    }

    func checkStatus() {
        let endpoint = currentAsteraEndpoint()
        get("/api/status", quiet: true, at: endpoint) { data in
            var info = "AsteraApp not reachable – turn on Remote Control"
            var online = false
            if let data = data, let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                online = true
                let b = j["Bridge"] as? [String: Any]
                let name = b?["Name"] as? String ?? "no bridge"
                let batt = (b?["Battery"] as? Int).map { " (\($0)%)" } ?? ""
                info = "AsteraApp connected · \(name)\(batt)"
            }
            DispatchQueue.main.async {
                guard self.currentAsteraEndpoint() == endpoint else { return }
                let cameOnline = online && !self.asteraOnline
                if self.asteraOnline != online { self.asteraOnline = online }
                if self.asteraInfo != info { self.asteraInfo = info }
                if cameOnline { self.fetchLevels() }
            }
        }
    }

    /// Reads each target's brightness from AsteraApp (also picks up changes made in AsteraApp itself).
    private func pollTargetLevels() {
        let endpoint = currentAsteraEndpoint()
        get("/api/targets", quiet: true, at: endpoint) { data in
            guard let data = data, let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
            var v: [String: Int] = [:]
            for t in arr { if let id = t["Id"], let b = t["Brightness"] as? Double { v["\(id)"] = Int(b.rounded()) } }
            DispatchQueue.main.async {
                guard self.currentAsteraEndpoint() == endpoint else { return }
                self.levelStore.set(v)
            }
        }
    }

    private func fetchLevels() {
        let endpoint = currentAsteraEndpoint()
        get("/api/targets", quiet: true, at: endpoint) { data in
            guard let data = data, let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
            let master = arr.first { ($0["Name"] as? String) == "target_all_lights" }.flatMap { $0["Id"] }.map { "\($0)" }
            self.work.async {
                guard self.currentAsteraEndpoint() == endpoint else { return }
                for t in arr {
                    if let id = t["Id"], let b = t["Brightness"] as? Double { self.levels["\(id)"] = b }
                }
                self.wMasterID = master ?? self.wMasterID
            }
            let ts: [AsteraTarget] = arr.compactMap { t in
                guard let id = t["Id"] else { return nil }
                let name = t["NameLocalized"] as? String ?? "Target \(id)"
                let master = (t["Name"] as? String) == "target_all_lights"
                return AsteraTarget(id: "\(id)", title: master ? "\(name) (master)" : name, isMaster: master)
            }
            var v: [String: Int] = [:]
            for t in arr { if let id = t["Id"], let b = t["Brightness"] as? Double { v["\(id)"] = Int(b.rounded()) } }
            DispatchQueue.main.async {
                guard self.currentAsteraEndpoint() == endpoint else { return }
                if self.targets != ts { self.targets = ts }
                self.levelStore.set(v)
            }
        }
        get("/api/programs", quiet: true, at: endpoint) { data in
            guard let data = data, let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
            let ps: [AsteraProgram] = arr.compactMap { p in
                guard let uuid = p["UniqueId"] as? String else { return nil }
                let pos = p["Position"] as? Int ?? 0
                let name = (p["NameLocalized"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "(unnamed, slot \((pos & 0xFFFF) + 1))"
                return AsteraProgram(uuid: uuid, name: name, title: "Page \((pos >> 16) + 1) · \(name)")
            }
            DispatchQueue.main.async {
                guard self.currentAsteraEndpoint() == endpoint else { return }
                self.programs = ps
                self.applyRunning(force: false)
                let ids = Set(ps.map { $0.uuid })
                self.dbQueue.async {
                    guard ids != self.dbServerUUIDs else { return }
                    self.dbServerUUIDs = ids
                    if self.config.dbPath == nil { self.dbPath = nil; self.dbMTime = nil }   // re-pick the matching app's data
                }
                for p in ps where self.tiles[p.uuid] == nil && self.pendingTiles[p.uuid] == nil { self.fetchTile(p.uuid) }
            }
        }
    }

    // MARK: MIDI setup

    private func startMIDI() {
        MIDIClientCreateWithBlock("AsteraMidiBridge" as CFString, &client) { [weak self] note in
            if note.pointee.messageID == .msgSetupChanged {
                DispatchQueue.main.async { self?.rescan() }
            }
        }
        MIDIInputPortCreateWithProtocol(client, "in" as CFString, ._1_0, &inPort) { [weak self] list, refCon in
            self?.receive(list, tag: Int(bitPattern: refCon))
        }
        MIDIOutputPortCreate(client, "out" as CFString, &outPort)
        configureVirtualMIDIPort()
        rescan()
    }

    private func configureVirtualMIDIPort() {
        guard config.virtualPort != activeVirtualPort else { return }
        if let tag = virtualTag {
            tagLock.lock()
            tagNames.removeValue(forKey: tag)
            tagLock.unlock()
            virtualTag = nil
        }
        if virtDest != 0 {
            MIDIEndpointDispose(virtDest)
            virtDest = 0
        }
        activeVirtualPort = nil
        guard let name = config.virtualPort else { return }
        nextTag += 1
        let tag = nextTag
        tagLock.lock()
        tagNames[tag] = name
        tagLock.unlock()
        let status = MIDIDestinationCreateWithProtocol(client, name as CFString, ._1_0, &virtDest) { [weak self] list, _ in
            self?.receive(list, tag: tag)
        }
        guard status == noErr else {
            tagLock.lock()
            tagNames.removeValue(forKey: tag)
            tagLock.unlock()
            addLog("Could not create virtual MIDI port '\(name)' (\(status))")
            return
        }
        virtualTag = tag
        activeVirtualPort = name
        addLog("Virtual MIDI port '\(name)' created")
    }

    private func displayName(_ ep: MIDIEndpointRef) -> String {
        var cf: Unmanaged<CFString>?
        MIDIObjectGetStringProperty(ep, kMIDIPropertyDisplayName, &cf)
        return (cf?.takeRetainedValue() as String?) ?? "Unknown"
    }

    private func wanted(_ name: String) -> Bool {
        let low = name.lowercased()
        if config.exclude.contains(where: { low.contains($0.lowercased()) }) { return false }
        return config.inputs.contains { $0 == "*" || low.contains($0.lowercased()) }
    }

    func rescan() {
        var names: [String] = []
        var available = Set<String>()
        var seen = Set<MIDIEndpointRef>()
        for i in 0..<MIDIGetNumberOfSources() {
            let src = MIDIGetSource(i)
            let name = displayName(src)
            available.insert(name)
            seen.insert(src)
            if !wanted(name) {
                if connected[src] != nil { MIDIPortDisconnectSource(inPort, src); connected[src] = nil }
                continue
            }
            if connected[src] == nil {
                nextTag += 1
                tagLock.lock(); tagNames[nextTag] = name; tagLock.unlock()
                MIDIPortConnectSource(inPort, src, UnsafeMutableRawPointer(bitPattern: nextTag))
                connected[src] = nextTag
                addLog("+ listening to: \(name)")
            }
            names.append(name)
        }
        for (src, tag) in Array(connected) where !seen.contains(src) {
            connected[src] = nil
            tagLock.lock(); let n = tagNames[tag] ?? "?"; tagLock.unlock()
            addLog("- disconnected: \(n)")
        }
        if let v = activeVirtualPort { names.append("\(v) (virtual – other apps send here)") }
        findK2()
        sources = names
        availableMIDISources = available.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    // MARK: Xone:K2

    private static func isK2(_ name: String) -> Bool { name.lowercased().contains("xone:k2") }

    private func setUpK2() {
        k2.level = { [weak self] target in
            guard let self, let level = self.levels[target] else { return nil }
            let maximum = Double(self.wBrightnessLimits[target] ?? 100)
            return maximum > 0 ? min(100, level / maximum * 100) : 0
        }
        k2.setLevel = { [weak self] target, percent in
            guard let self else { return }
            self.wK2Sending = true
            self.queueBrightness(BrightnessLimit.scaled(percent, fullScale: 100, maximum: self.wBrightnessLimits[target] ?? 100),
                                 for: target)
            self.wK2Sending = false
        }
        k2.launch = { [weak self] uuid, cut in self?.launchWithFade(["uuid": uuid], cut: cut) }
        k2.light = { [weak self] note, on in self?.lightK2(note, on) }
        k2.report = { [weak self] error in
            DispatchQueue.main.async {
                guard let self, self.k2Error != error else { return }
                self.k2Error = error
                if let error { self.addLog("Xone:K2: \(error.message) Error code: \(error.rawValue)") }
            }
        }
        k2Watch = Publishers.MergeMany($programs.map { _ in () }.eraseToAnyPublisher(),
                                       $targets.map { _ in () }.eraseToAnyPublisher(),
                                       $mappings.map { _ in () }.eraseToAnyPublisher())
            .debounce(for: .milliseconds(50), scheduler: DispatchQueue.main)
            .sink { [weak self] in self?.updateK2Layout() }
        k2SceneWatch = $nowPlaying.compactMap { $0?.uuid }.removeDuplicates().sink { [weak self] uuid in
            self?.work.async { self?.k2.sceneStarted(uuid) }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            // Don't quit with the lights blacked out: give the real levels a moment to go out.
            let sent: Bool = self.work.sync {
                self.k2.suspend()
                return self.flushBrightness()
            }
            if sent { Thread.sleep(forTimeInterval: 0.3) }
        }
    }

    /// Fills in the automatic choices and hands the result to the K2. Main thread.
    private func updateK2Layout() {
        let layout = K2Layout(settings: k2Settings,
                              programs: programs.map { ($0.uuid, $0.name) },
                              mapped: mappings.compactMap { $0.action == "launch" ? $0.program["uuid"] : nil },
                              targets: targets.map(\.id),
                              master: targets.first(where: \.isMaster)?.id,
                              hasK2Mappings: mappings.contains { $0.source.map(Self.isK2) ?? false })
        if k2Layout != layout { k2Layout = layout }
        work.async { self.k2.apply(layout) }
    }

    /// Called after every MIDI setup change. Main thread.
    private func findK2() {
        let source = connected.keys.first { Self.isK2(displayName($0)) } ?? 0
        var lamps = MIDIEndpointRef()
        if source != 0 {
            let outputs = (0..<MIDIGetNumberOfDestinations()).map { MIDIGetDestination($0) }.filter { Self.isK2(displayName($0)) }
            let name = displayName(source)
            lamps = outputs.first { displayName($0) == name } ?? outputs.first ?? 0
        }
        guard source != k2Source || lamps != k2Lamps else { return }
        k2Source = source
        k2Lamps = lamps
        k2Connected = source != 0
        work.async {
            self.wK2Lamps = lamps
            guard source != 0 else { self.k2.disconnect(); return }
            self.k2.connect()
            self.k2.report(lamps == 0 ? .lightsOutput : nil)
        }
    }

    private func handleK2(channel: UInt8, isNote: Bool, number: Int, value: Int, noteOn: Bool) {
        if channel != wK2Channel { wK2Channel = channel; k2.connect() }   // the lamps listen on the K2's own channel
        if isNote { k2.note(number, pressed: noteOn) } else { k2.cc(number, value: value) }
    }

    private func lightK2(_ note: Int, _ on: Bool) {
        guard wK2Lamps != 0 else { return }
        let bytes: [UInt8] = [(on ? 0x90 : 0x80) | wK2Channel, UInt8(note & 0x7F), on ? 127 : 0]
        var list = MIDIPacketList()
        let packet = MIDIPacketListInit(&list)
        _ = MIDIPacketListAdd(&list, MemoryLayout<MIDIPacketList>.size, packet, 0, bytes.count, bytes)
        MIDISend(outPort, wK2Lamps, &list)
    }

    // MARK: MIDI receive (CoreMIDI thread)

    private func receive(_ list: UnsafePointer<MIDIEventList>, tag: Int) {
        var msgs: [(UInt8, UInt8, UInt8, UInt8)] = []
        let wordsOffset = MemoryLayout<MIDIEventPacket>.offset(of: \MIDIEventPacket.words)!
        for p in list.unsafeSequence() {
            let n = Int(p.pointee.wordCount)
            let raw = UnsafeRawPointer(p).advanced(by: wordsOffset)
            var i = 0
            while i < n {
                let w = raw.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self)
                let mt = w >> 28
                if mt == 2 {
                    msgs.append((UInt8((w >> 16) & 0xF0), UInt8((w >> 16) & 0x0F), UInt8((w >> 8) & 0x7F), UInt8(w & 0x7F)))
                }
                i += (mt == 3 || mt == 4) ? 2 : (mt == 5 ? 4 : 1)
            }
        }
        if msgs.isEmpty { return }
        work.async { for m in msgs { self.handle(tag: tag, status: m.0, channel: m.1, d1: m.2, d2: m.3) } }
    }

    // MARK: mapping logic (work queue)

    private func handle(tag: Int, status: UInt8, channel: UInt8, d1: UInt8, d2: UInt8) {
        tagLock.lock(); let source = tagNames[tag]; tagLock.unlock()
        guard let source else { return }
        let isNote = status == 0x90 || status == 0x80
        let isCC = status == 0xB0
        let isPC = status == 0xC0
        guard isNote || isCC || isPC else { return }

        if wMonitor && (wFilter.isEmpty || source.lowercased().contains(wFilter)) {
            let ch = Int(channel) + 1
            if isNote { addLog("[\(source)] \(status == 0x90 && d2 > 0 ? "note_on " : "note_off") channel=\(ch) note=\(d1) velocity=\(d2)") }
            else if isCC { addLog("[\(source)] cc channel=\(ch) cc=\(d1) value=\(d2)") }
            else { addLog("[\(source)] program_change channel=\(ch) program=\(d1)") }
        }

        if Self.isK2(source), k2.layout.enabled, isNote ? k2.owns(note: Int(d1)) : (isCC && k2.owns(cc: Int(d1))) {
            if wLearning != nil {
                addLog("That control is used by Xone:K2 mode. Pick another, or turn K2 mode off to map it yourself.")
                return
            }
            if wEnabled { handleK2(channel: channel, isNote: isNote, number: Int(d1), value: Int(d2), noteOn: status == 0x90 && d2 > 0) }
            return
        }

        let key = "\(tag)-\(isNote ? 0x90 : status)-\(d1)"
        if let lid = wLearning {
            let usable = (status == 0x90 && d2 > 0) || isCC || isPC
            if usable && !wNoisy.contains(key) {
                wLearning = nil
                let kind = isNote ? 0 : (isCC ? 1 : 2)
                let num = Int(d1)
                DispatchQueue.main.async { self.finishLearn(lid, source: source, kind: kind, number: num) }
            }
            return
        }
        lastSeen[key] = Date().timeIntervalSince1970
        guard wEnabled else { return }

        for m in wMappings {
            if let s = m.source, !source.lowercased().contains(s.lowercased()) { continue }
            if let c = m.channel, Int(channel) != c - 1 { continue }
            let hit: Bool
            if let n = m.note { hit = isNote && Int(d1) == n }
            else if let c = m.cc { hit = isCC && Int(d1) == c }
            else if let p = m.programChange { hit = isPC && Int(d1) == p }
            else { hit = false }
            if !hit { continue }

            if m.action == "brightness" {
                guard let tid = m.target else { continue }
                let maximum = wBrightnessLimits[tid] ?? 100
                let level: Double
                if m.relative && isCC {
                    let delta = (d2 == 0 || d2 == 64) ? 0 : (d2 < 64 ? Int(d2) : Int(d2) - 128)
                    guard delta != 0 else { continue }
                    let current = BrightnessLimit.bounded(levels[tid] ?? Double(maximum) / 2, maximum: maximum)
                    level = BrightnessLimit.bounded(current + Double(delta) * m.step * Double(maximum) / 100,
                                                    maximum: maximum)
                } else {
                    // 0–127 sweeps the whole range; a percent input reads the value as 0–100%
                    let full = m.percentInput ? 100.0 : 127.0
                    level = BrightnessLimit.scaled(Double(d2), fullScale: full, maximum: maximum)
                }
                queueBrightness(level, for: tid)
            } else if status == 0x90 && d2 > 0 {
                fire(m, source)
            } else if isPC {
                fire(m, source)
            } else if isCC {
                let key = "\(tag)-\(channel)-\(d1)"
                let was = ccLast[key] ?? 0
                ccLast[key] = d2
                if was < 64 && d2 >= 64 { fire(m, source) }
            }
        }
    }

    private func fire(_ m: Mapping, _ source: String) {
        addLog("[\(source)] => \(m.label)")
        switch m.action {
        case "launch":
            if let uuid = m.program["uuid"] { k2.launchedElsewhere(uuid) }
            launchWithFade(m.program)
        case "select_target":
            if let target = m.target { selectOnly(target) }
        case "power":
            powerOn = m.value == "toggle" ? !powerOn : (m.value == "on")
            get("/api/set_power", [("value", powerOn ? "1" : "0")])
        default:
            break
        }
    }

    /// AsteraApp's select_target toggles a target and adds it to the selection, so a plain call
    /// can leave several targets selected. Make it exclusive: read the selection, switch the
    /// others off, then switch this one on. (Selecting any target clears "All Lights" by itself.)
    private func selectOnly(_ target: String) {
        let endpoint = currentAsteraEndpoint()
        get("/api/targets", quiet: true, at: endpoint) { data in
            guard let data = data, let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                self.get("/api/select_target", [("id", target)], at: endpoint); return
            }
            func isAll(_ t: [String: Any]) -> Bool { (t["Name"] as? String) == "target_all_lights" }
            let wantAll = arr.contains { "\($0["Id"] ?? "")" == target && isAll($0) }
            var calls: [String] = []
            var already = false
            for t in arr where (t["IsSelected"] as? Bool) == true {
                let id = "\(t["Id"] ?? "")"
                if id == target { already = true }
                else if !isAll(t) && !wantAll { calls.append(id) }   // toggle the others off
            }
            if !already { calls.append(target) }
            func step(_ i: Int) {
                guard i < calls.count else { return }
                self.get("/api/select_target", [("id", calls[i])], at: endpoint) { _ in step(i + 1) }
            }
            step(0)
        }
    }

    private func launchNow(_ spec: [String: String]) {
        sendLaunch(spec)
        DispatchQueue.main.async { self.noteLaunched(spec) }
    }

    /// One launch at a time, so two quick ones can't reach AsteraApp in the wrong order and leave
    /// the first scene running. If several arrive while one is being answered, only the last is sent.
    private func sendLaunch(_ spec: [String: String]) {
        if launchInFlight { nextLaunch = spec; return }
        launchInFlight = true
        get("/api/launch", spec.map { ($0.key, $0.value) }) { _ in
            self.work.async {
                self.launchInFlight = false
                if let next = self.nextLaunch { self.nextLaunch = nil; self.sendLaunch(next) }
            }
        }
    }

    /// AsteraApp's remote API can only cut to a scene, so the fade is done here:
    /// dim the master brightness to 0, switch scene, then bring it back up.
    private func launchWithFade(_ spec: [String: String], cut: Bool = false) {
        let dur = wFadeOn && !cut ? min(5, spec["uuid"].flatMap { wCrossfade[$0] } ?? 0) : 0
        guard dur >= 0.1, let master = wMasterID else {
            if fadeTarget == nil { launchNow(spec); return }
            // an instant-cut effect arrived mid-fade: cut now and snap brightness back
            fadeGen += 1
            let target = fadeTarget!
            fadeTarget = nil
            launchNow(spec)
            if let master = wMasterID {
                let level = boundedBrightness(target, for: master)
                levels[master] = level
                get("/api/set_brightness", [("id", master), ("brightness", "\(Int(level.rounded()))")], quiet: true)
            }
            return
        }
        brightnessLimitChecks[master] = nil
        fadeGen += 1
        let gen = fadeGen
        if fadeTarget != nil {              // already mid-fade: continue from where it is
            runFade(spec, master: master, gen: gen, duration: dur)
            return
        }
        fadeTarget = boundedBrightness(levels[master] ?? 100, for: master)
        fadeCurrent = fadeTarget!
        // ask AsteraApp for the real current level (it may have been changed in the app)
        get("/api/targets", quiet: true) { data in
            var level: Double?
            if let data = data, let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                level = arr.first { "\($0["Id"] ?? "")" == master }?["Brightness"] as? Double
            }
            self.work.async {
                guard gen == self.fadeGen else { return }
                // A level set here moments ago may not have reached AsteraApp yet, so its answer would be old.
                let justSet = ProcessInfo.processInfo.systemUptime - (self.levelSetAt[master] ?? -10) < 1
                if let level = level, !justSet {
                    let bounded = self.boundedBrightness(level, for: master)
                    self.fadeTarget = bounded
                    self.fadeCurrent = bounded
                }
                self.runFade(spec, master: master, gen: gen, duration: dur)
            }
        }
    }

    /// Time-based ramp: quick ease down, switch scene at black, slower ease up.
    /// Values follow a squared curve so steps are finest at the dark end, where jumps show most,
    /// and are paced at ~12 per second so AsteraApp's Bluetooth relay can deliver them evenly.
    private func runFade(_ spec: [String: String], master: String, gen: Int, duration: Double) {
        let down = max(0.15, duration * 0.4)
        let up = max(0.25, duration * 0.6)
        let from = fadeCurrent
        let start = DispatchTime.now().uptimeNanoseconds
        var launched = false
        var lastSent = -1
        func send(_ v: Double) {
            fadeCurrent = boundedBrightness(v, for: master)
            let iv = Int(fadeCurrent.rounded())
            guard iv != lastSent else { return }
            lastSent = iv
            get("/api/set_brightness", [("id", master), ("brightness", "\(iv)")], quiet: true)
        }
        func tick() {
            guard gen == self.fadeGen else { return }
            let t = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
            if t < down {
                let x = 1 - t / down
                send(from * x * x)
            } else {
                if !launched { launched = true; send(0); self.launchNow(spec) }
                guard let target = self.fadeTarget else { return }
                let x = min(1, (t - down) / up)
                send(target * x * x)
                if x >= 1 { self.levels[master] = self.fadeCurrent; self.fadeTarget = nil; return }
            }
            self.work.asyncAfter(deadline: .now() + 0.08) { tick() }
        }
        tick()
    }

    // MARK: AsteraApp database (read-only): per-effect crossfade + what is running

    /// AsteraApp (com.asteraled.app) keeps its data in "astera-led"; AsteraNext (com.asteraled.next)
    /// in "astera-led.db3", with the same tables. Both can be installed, and only one serves the
    /// remote API at a time, so use the file whose programs match what the API lists.
    private func findDB() -> String? {
        if let p = config.dbPath { return p }
        let fm = FileManager.default
        let base = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Containers")
        guard let dirs = try? fm.contentsOfDirectory(atPath: base.path) else { return nil }
        var found: [String] = []
        for name in ["astera-led.db3", "astera-led"] {        // AsteraNext first: it wins ties
            for d in dirs {
                let p = base.appendingPathComponent(d).appendingPathComponent("Data/Library/\(name)").path
                if fm.fileExists(atPath: p) { found.append(p) }
            }
        }
        if found.count < 2 { return found.first }
        if dbServerUUIDs.isEmpty { return nil }                // wait until the remote API has listed its programs
        var best: String?
        var bestHits = -1
        for p in found {
            let hits = dbProgramUUIDs(p).intersection(dbServerUUIDs).count
            if hits > bestHits { best = p; bestHits = hits }
        }
        return best
    }

    private func dbProgramUUIDs(_ path: String) -> Set<String> {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { sqlite3_close(db); return [] }
        defer { sqlite3_close(db) }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "select unique_id from programs", -1, &st, nil) == SQLITE_OK, let stmt = st else { return [] }
        defer { sqlite3_finalize(stmt) }
        var ids: Set<String> = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 0) { ids.insert(String(cString: c)) }
        }
        return ids
    }

    private static func dbAppName(_ path: String) -> String { path.hasSuffix(".db3") ? "AsteraNext" : "AsteraApp" }

    private func startDBTimer() {
        let t = DispatchSource.makeTimerSource(queue: dbQueue)
        t.schedule(deadline: .now() + 0.5, repeating: 1.0)
        t.setEventHandler { [weak self] in self?.pollDB() }
        t.resume()
        dbTimer = t
    }

    private func dbFailed(_ why: String) {
        if !dbWarned { dbWarned = true; addLog("Can't read AsteraApp's data (\(why)) – scene changes will cut instantly") }
        DispatchQueue.main.async { self.dbConnected = false }
    }

    private func pollDB() {
        if dbPath == nil { dbPath = findDB() }
        guard let path = dbPath else {
            if config.dbPath == nil && dbServerUUIDs.isEmpty { return }   // still waiting for the program list
            dbFailed("not found, or access not allowed"); return
        }
        guard let m = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date else {
            dbFailed("access not allowed"); return
        }
        if m == dbMTime { return }
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db); dbFailed("could not open"); return
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 300)

        func rows(_ sql: String, _ each: (OpaquePointer) -> Void) -> Bool {
            var st: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK, let stmt = st else { return false }
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW { each(stmt) }
            return true
        }
        var fades: [String: Double] = [:]
        let ok = rows("select unique_id, crossfade_time from programs") { st in
            guard let c = sqlite3_column_text(st, 0) else { return }
            fades[String(cString: c)] = Double(sqlite3_column_int(st, 1)) / 100.0   // stored in 1/100 s
        }
        guard ok else { dbFailed("unexpected format"); return }   // retried next second (mtime not stored)
        var running: String?
        _ = rows("select unique_id from last_programs order by rowid desc limit 1") { st in
            if let c = sqlite3_column_text(st, 0) { running = String(cString: c) }
        }
        dbMTime = m
        work.async { self.wCrossfade = fades }
        DispatchQueue.main.async {
            if self.dbReadingFrom != path {
                self.dbReadingFrom = path
                self.addLog("Reading effect settings from \(Bridge.dbAppName(path)) (\(fades.count) effects)")
            }
            self.dbConnected = true
            if self.crossfades != fades { self.crossfades = fades }
            if running != self.dbRunningUUID {
                self.dbRunningUUID = running
                self.applyRunning(force: true)
            }
        }
    }

    /// Show the effect AsteraApp says is running (covers scenes started inside AsteraApp too).
    private func applyRunning(force: Bool) {
        guard force || nowPlaying == nil, let u = dbRunningUUID, let p = programs.first(where: { $0.uuid == u }) else { return }
        if nowPlaying?.uuid != p.uuid { nowPlaying = p }
    }

    /// Sends the waiting levels. Returns false if there were none. Work queue only.
    private func flushBrightness() -> Bool {
        guard !pendingBrightness.isEmpty else { return false }
        let pending = pendingBrightness
        pendingBrightness = [:]
        var sent: [String: Int] = [:]
        for (tid, requested) in pending {
            let level = Int(boundedBrightness(Double(requested), for: tid).rounded())
            sent[tid] = level
            get("/api/set_brightness", [("id", tid), ("brightness", "\(level)")])
        }
        let levels = sent
        DispatchQueue.main.async { self.levelStore.set(levels) }
        return true
    }

    private func startFlushTimer() {
        let t = DispatchSource.makeTimerSource(queue: work)
        t.schedule(deadline: .now(), repeating: .milliseconds(50))
        t.setEventHandler { [weak self] in _ = self?.flushBrightness() }
        t.resume()
        flushTimer = t
    }
}

// MARK: - UI

struct ConfigureView: View {
    @ObservedObject var b: Bridge
    @Environment(\.openWindow) private var openWindow
    @State private var selectedTab = Tab.mappings

    private enum Tab {
        case mappings, connections, activity
    }

    private var conflictShown: Binding<Bool> {
        Binding(get: { b.conflict != nil }, set: { if !$0 { b.conflict = nil } })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            brightnessLimits
            TabView(selection: $selectedTab) {
                mappings.tabItem { Text("MIDI Mappings") }.tag(Tab.mappings)
                ScrollView { ConnectionSetupView(b: b).padding() }
                    .tabItem { Text("Connections") }.tag(Tab.connections)
                activity.tabItem { Text("Activity") }.tag(Tab.activity)
            }
            HStack {
                Button("Save Settings…") { b.saveSettingsToFile() }
                Button("Load Settings…") { b.loadSettingsFromFile() }
                Button("Edit Config…") { b.openConfig() }
                Button("Reload Config") { b.reloadConfig() }
                Spacer()
                Text("v\(b.currentVersion)").font(.caption).foregroundColor(.secondary)
                Button("Xone:K2…") { openWindow(id: "k2") }
                Button("Open Control") { openWindow(id: "control") }
            }
        }
        .padding()
        .frame(minWidth: 960, minHeight: 620)
        .onChange(of: b.mappings) { mappings in
            b.save()
            if let selected = b.selectedMappingID, !mappings.contains(where: { $0.id == selected }) {
                closeMIDIAssignment()
            }
        }
        .onReceive(b.$selectedMappingID) { id in
            if id != nil { selectedTab = .mappings }
        }
        .onChange(of: selectedTab) { tab in
            if tab != .mappings { closeMIDIAssignment() }
        }
        .onDisappear {
            b.learningID = nil
            b.selectedMappingID = nil
        }
        .alert("Already assigned", isPresented: conflictShown) {
            Button("Reassign") { b.resolveConflict(reassign: true) }
            Button("Keep Both") { b.resolveConflict(reassign: false) }
            Button("Cancel", role: .cancel) { b.conflict = nil }
        } message: {
            Text(b.conflict?.text ?? "")
        }
    }

    private var brightnessLimits: some View {
        let targets = b.brightnessLimitTargets
        return GroupBox {
            if targets.isEmpty {
                Text("Connect to AsteraApp to see its brightness targets.")
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(4)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(targets) { target in
                            let limit = Binding(
                                get: { b.brightnessLimit(for: target.id) },
                                set: { b.setBrightnessLimit($0, for: target.id) }
                            )
                            HStack(spacing: 12) {
                                Text(target.title)
                                    .lineLimit(1)
                                    .help(target.title)
                                    .frame(width: 200, alignment: .leading)
                                Slider(value: limit, in: 0...100, step: 1) {
                                    Text("Maximum brightness for \(target.title)")
                                }
                                .labelsHidden()
                                .help("If the target is brighter than this limit, AsteraApp lowers it to match.")
                                Text("\(Int(limit.wrappedValue.rounded()))%")
                                    .monospacedDigit()
                                    .frame(width: 44, alignment: .trailing)
                            }
                            .padding(.horizontal, 4)
                            .frame(height: 28)
                        }
                    }
                }
                .frame(height: CGFloat(min(targets.count, 4) * 28))
            }
        } label: {
            HStack {
                Text("Maximum Brightness")
                Spacer()
                Button { b.refreshTargets() } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Refresh AsteraApp targets")
                .help("Read the target list from AsteraApp")
            }
        }
    }

    private var mappings: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button("+ Scene mapping") { b.addMapping("launch") }
                Button("+ Brightness mapping") { b.addMapping("brightness") }
                Spacer()
                Text("Click Learn, then press a pad or turn a knob.")
                    .font(.caption).foregroundColor(.secondary)
            }
            AddTargetBar(b: b)
            if let selected = b.mappings.first(where: { $0.id == b.selectedMappingID }) {
                midiAssignment(for: selected)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach($b.mappings) { $m in
                            let isSelected = m.id == b.selectedMappingID
                            MappingRow(m: $m, b: b)
                                .padding(.vertical, 3)
                                .background(isSelected ? Color.accentColor.opacity(0.14) : .clear,
                                            in: RoundedRectangle(cornerRadius: 6))
                                .id(m.id)
                        }
                    }.padding(4)
                }
                .onReceive(b.$selectedMappingID) { id in
                    if let id { DispatchQueue.main.async { proxy.scrollTo(id, anchor: .center) } }
                }
            }
            Divider()
            Toggle("Follow AsteraApp’s scene crossfade settings", isOn: $b.fadeFollow)
            if !b.dbConnected {
                Text("AsteraApp’s crossfade settings are currently unavailable.")
                    .font(.caption).foregroundColor(.secondary)
            }
        }.padding()
    }

    private func midiAssignment(for mapping: Mapping) -> some View {
        let learning = b.learningID == mapping.id
        let sources = b.availableMIDISources + (b.virtualPortName.isEmpty ? [] : [b.virtualPortName])
        return GroupBox {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(b.clipTitle(mapping)).font(.headline)
                    Text(mapping.triggerText).foregroundColor(.secondary)
                    Button(learning ? "Cancel Learn" : "Learn MIDI") {
                        b.learningID = learning ? nil : mapping.id
                    }
                    if learning {
                        Text("Move the controller or play the MIDI message.")
                            .font(.caption).foregroundColor(.secondary)
                    }
                }
                Spacer()
                MIDIAssignmentEditor(mapping: mapping, sources: sources) {
                    b.assignMIDI($0, to: mapping.id)
                }
                .id([mapping.id.uuidString, mapping.triggerText])
                Button("Done") { closeMIDIAssignment() }
            }.padding(4)
        }
    }

    private func closeMIDIAssignment() {
        if let selected = b.selectedMappingID, b.learningID == selected { b.learningID = nil }
        b.selectedMappingID = nil
    }

    private var activity: some View {
        VStack(alignment: .leading, spacing: 12) {
            GroupBox("Connected MIDI sources") {
                VStack(alignment: .leading, spacing: 4) {
                    if b.sources.isEmpty { Text("No MIDI sources").foregroundColor(.secondary) }
                    ForEach(b.sources, id: \.self) { source in Label(source, systemImage: "pianokeys") }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
            }
            HStack {
                Toggle("Monitor MIDI sources containing:", isOn: $b.monitor)
                TextField("Any source", text: $b.monitorFilter).frame(width: 150)
                Spacer()
                Button("Clear Log") { b.logStore.clear() }
            }
            ActivityLogView(store: b.logStore)
        }.padding()
    }
}

struct ActivityLogView: View {
    @ObservedObject var store: LogStore

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                Text(store.lines.joined(separator: "\n"))
                    .font(.system(size: 11, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                Color.clear.frame(height: 1).id("end")
            }
            .onChange(of: store.lines.count) { _ in proxy.scrollTo("end") }
        }
    }
}

struct MappingRow: View {
    @Binding var m: Mapping
    @ObservedObject var b: Bridge

    private var actionBinding: Binding<String> {
        Binding(get: { m.action }, set: { new in
            m.action = new
            if new == "launch", m.program.isEmpty, let p = b.programs.first { m.program = ["uuid": p.uuid] }
            if (new == "brightness" || new == "select_target"), m.target == nil { m.target = b.targets.first?.id ?? "1" }
        })
    }
    private var programBinding: Binding<String> {
        Binding(get: { m.program["uuid"] ?? "custom" }, set: { if $0 != "custom" { m.program = ["uuid": $0] } })
    }
    private var targetBinding: Binding<String> {
        Binding(get: { m.target ?? "" }, set: { m.target = $0 })
    }

    var body: some View {
        let learning = b.learningID == m.id
        HStack(spacing: 8) {
            Text(m.triggerText).font(.callout).lineLimit(1).truncationMode(.middle)
                .frame(width: 230, alignment: .leading)
                .foregroundColor(m.note == nil && m.cc == nil && m.programChange == nil ? .secondary : .primary)
            Button(learning ? "Waiting… (cancel)" : "Learn") { b.learningID = learning ? nil : m.id }
                .frame(width: 130)
                .tint(learning ? .orange : nil)
            Picker("", selection: actionBinding) {
                Text("Scene").tag("launch")
                Text("Brightness").tag("brightness")
                Text("Power on/off").tag("power")
                Text("Select target").tag("select_target")
            }.labelsHidden().frame(width: 125)
            if m.action == "launch" {
                if let u = m.program["uuid"], let img = b.tiles[u] {
                    Image(nsImage: img).resizable().frame(width: 20, height: 20)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                Picker("", selection: programBinding) {
                    if m.program["uuid"] == nil { Text(m.program["name"] ?? "Custom (from config file)").tag("custom") }
                    else if !b.programs.contains(where: { $0.uuid == m.program["uuid"] }) { Text("Unknown scene").tag(m.program["uuid"]!) }
                    ForEach(b.programs) { p in Text(p.title).tag(p.uuid) }
                }.labelsHidden()
                if let u = m.program["uuid"], let f = b.crossfades[u] {
                    Text(f >= 0.1 ? String(format: "fade %.1fs", f) : "cut")
                        .font(.caption).foregroundColor(.secondary).frame(width: 58, alignment: .leading)
                }
            } else if m.action == "brightness" || m.action == "select_target" {
                Picker("", selection: targetBinding) {
                    if !b.targets.contains(where: { $0.id == m.target }) { Text(b.targetName(m.target)).tag(m.target ?? "") }
                    ForEach(b.targets) { t in Text(t.title).tag(t.id) }
                }.labelsHidden()
                if m.action == "brightness" {
                    Toggle("Relative knob", isOn: $m.relative).toggleStyle(.checkbox)
                        .help("Turn on if the knob is an endless encoder set to Rel mode")
                    if !m.relative {
                        Toggle("0–100", isOn: $m.percentInput).toggleStyle(.checkbox)
                            .help("Use 0–100 for percentage CC values. Turn off to use the full 0–127 MIDI range.")
                    }
                }
            } else {
                Spacer()
            }
            Button { b.removeMapping(m.id) } label: { Image(systemName: "trash") }.buttonStyle(.borderless)
        }
    }
}

/// A draggable clip: drag it into Ableton's timeline, or click Copy to put the file on the clipboard.
struct ClipChip: View {
    let title: String
    @ObservedObject var b: Bridge
    let make: () -> URL?
    @State private var copied = false

    var body: some View {
        HStack(spacing: 4) {
            Label(title, systemImage: "hand.draw")
                .font(.callout)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(0.2)))
                .onDrag {
                    if let u = make() { return NSItemProvider(object: u as NSURL) }
                    return NSItemProvider()
                }
                .help("Drag into Ableton's timeline, onto the lights track")
            Button(copied ? "Copied" : "Copy") {
                b.copyClip(make())
                copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
            }
            .controlSize(.small)
            .help("Put this clip file on the clipboard")
        }
    }
}

struct ControlMIDIMenu: ViewModifier {
    @Environment(\.openWindow) private var openWindow
    let mapping: Mapping
    let bridge: Bridge
    let send: () -> Void

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .contextMenu {
                Button("Send Now", action: send)
                Button("Assign MIDI…") {
                    bridge.selectedMappingID = mapping.id
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                }
            }
    }
}

struct TriggerClipRow: View {
    let m: Mapping
    @ObservedObject var b: Bridge
    var beats: Double = 1
    let showsClip: Bool

    var body: some View {
        HStack(spacing: 10) {
            if let u = m.program["uuid"], let img = b.tiles[u] {
                Image(nsImage: img).resizable().frame(width: 28, height: 28).clipShape(RoundedRectangle(cornerRadius: 5))
            } else {
                Image(systemName: m.action == "launch" ? "sparkles" : "scope").frame(width: 28, height: 28)
            }
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(b.clipTitle(m))
                    if m.action == "select_target", let t = m.target { LevelBadge(store: b.levelStore, target: t) }
                }
                Text(b.midiText(m).isEmpty ? "No MIDI assigned" : b.midiText(m))
                    .font(.caption).foregroundColor(.secondary)
            }
            Spacer()
            Button("Send") { b.sendNow(m) }
                .help("Do this on the lights now")
            if showsClip {
                ClipChip(title: "Clip", b: b) { b.triggerClip(m, beats: beats) }
            }
        }
        .modifier(ControlMIDIMenu(mapping: m, bridge: b) { b.sendNow(m) })
    }
}

struct BrightnessClipRow: View {
    let m: Mapping
    @ObservedObject var b: Bridge
    let live: Bool
    let showsClips: Bool
    @State private var level = 100.0
    @State private var bars = 2

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "sun.max").frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(b.targetName(m.target)) brightness")
                    Text(b.midiText(m).isEmpty ? "No MIDI assigned" : b.midiText(m))
                        .font(.caption).foregroundColor(.secondary)
                }
                Spacer()
                Text("Level")
                Slider(value: $level, in: 0...100, step: 5).frame(width: 130)
                    .onChange(of: level) { v in if live { b.sendBrightnessNow(m, percent: v) } }
                Text("\(Int(level))%").monospacedDigit().frame(width: 42, alignment: .trailing)
                Button("Send") { b.sendBrightnessNow(m, percent: level) }
                    .help("Send this brightness level to the lights")
                if showsClips {
                    Picker("Length", selection: $bars) {
                        Text("1 bar").tag(1); Text("2 bars").tag(2); Text("4 bars").tag(4); Text("8 bars").tag(8)
                    }.frame(width: 150)
                }
            }
            if showsClips {
                HStack(spacing: 14) {
                    ClipChip(title: "Set \(Int(level))%", b: b) { b.brightnessClip(m, kind: .set, level: level, bars: bars) }
                    ClipChip(title: "Fade out", b: b) { b.brightnessClip(m, kind: .fadeOut, level: level, bars: bars) }
                    ClipChip(title: "Fade in", b: b) { b.brightnessClip(m, kind: .fadeIn, level: level, bars: bars) }
                    ClipChip(title: "Beat hits", b: b) { b.brightnessClip(m, kind: .hits, level: level, bars: bars) }
                }.padding(.leading, 38)
            }
        }
        .modifier(ControlMIDIMenu(mapping: m, bridge: b) { b.sendBrightnessNow(m, percent: level) })
    }
}

struct SceneTile: View {
    let mapping: Mapping
    @ObservedObject var bridge: Bridge
    let beats: Double
    let showsClip: Bool

    var body: some View {
        let title = bridge.clipTitle(mapping)
        let uuid = mapping.program["uuid"]
        let isPlaying = uuid.map { bridge.nowPlaying?.uuid == $0 } ?? false
        let color = uuid.flatMap { bridge.tileColors[$0] } ?? .accentColor
        let shape = RoundedRectangle(cornerRadius: 10)

        VStack(spacing: 6) {
            Button { bridge.sendNow(mapping) } label: {
                ZStack(alignment: .bottomLeading) {
                    shape.fill(color.opacity(0.5))
                    if let uuid, let artwork = bridge.tiles[uuid] {
                        Image(nsImage: artwork)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 128, height: 128)
                            .clipped()
                    } else {
                        Image(systemName: "sparkles")
                            .font(.title)
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    Text(title)
                        .font(.callout.weight(.semibold))
                        .foregroundColor(.white)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(Color.black.opacity(0.76))
                }
                .frame(width: 128, height: 128)
                .clipShape(shape)
                .overlay(shape.strokeBorder(isPlaying ? Color.accentColor : .clear, lineWidth: 3))
                .contentShape(shape)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Launch \(title)")
            .help("Launch \(title)")
            .modifier(ControlMIDIMenu(mapping: mapping, bridge: bridge) { bridge.sendNow(mapping) })
            if showsClip {
                ClipChip(title: "Clip", b: bridge) { bridge.triggerClip(mapping, beats: beats) }
            }
        }.frame(width: 128)
    }
}

/// Gives a SwiftUI view access to the NSWindow it lives in.
struct WindowAccessor: NSViewRepresentable {
    let onWindow: (NSWindow) -> Void
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async { if let w = v.window { onWindow(w) } }
        return v
    }
    func updateNSView(_ v: NSView, context: Context) {
        DispatchQueue.main.async { if let w = v.window { onWindow(w) } }
    }
}

/// One window for both jobs: control the lights from the app, and grab MIDI clips for Ableton.
/// Small "49%" readout for one target.
struct LevelBadge: View {
    @ObservedObject var store: LevelStore
    let target: String

    var body: some View {
        if let v = store.levels[target] {
            Text("\(v)%")
                .font(.callout.monospacedDigit())
                .padding(.horizontal, 6).padding(.vertical, 1)
                .background(Capsule().fill(Color.secondary.opacity(0.18)))
                .help("Current brightness in AsteraApp")
        } else {
            Text("–").foregroundColor(.secondary).help("Brightness not known yet")
        }
    }
}

/// Every AsteraApp target with its current brightness.
struct TargetLevelsRow: View {
    @ObservedObject var store: LevelStore
    let targets: [AsteraTarget]

    var body: some View {
        HStack(spacing: 14) {
            ForEach(targets) { t in
                HStack(spacing: 4) {
                    Text(t.title)
                    LevelBadge(store: store, target: t.id)
                }
            }
            Spacer()
        }
    }
}

struct AddTargetBar: View {
    @ObservedObject var b: Bridge
    @State private var choice = ""

    var body: some View {
        let options = b.targetsToAdd
        let removable = Set(b.dictionaryMappings.compactMap { mapping -> String? in
            guard mapping.source != nil, ["select_target", "brightness"].contains(mapping.action) else { return nil }
            return mapping.target
        }).sorted()
        HStack {
            Text("Add a target")
            Picker("", selection: $choice) {
                if options.isEmpty { Text("All AsteraApp targets are added").tag("") }
                ForEach(options) { t in Text(t.title).tag(t.id) }
            }.labelsHidden().frame(width: 240)
            Button("Add") { b.addTargetControls(choice); choice = "" }
                .disabled(b.virtualPortName.isEmpty || !options.contains { $0.id == choice })
            Button { b.refreshTargets() } label: { Image(systemName: "arrow.clockwise") }
                .help("Read the target list from AsteraApp again")
            if !removable.isEmpty {
                Menu("Remove Target Controls") {
                    ForEach(removable, id: \.self) { target in
                        Button(b.targetName(target)) { b.removeTargetControls(target) }
                    }
                }.fixedSize()
            }
            Spacer()
        }
        .help("Create the target in AsteraApp first. This adds a select note and a brightness control for it here.")
        .onAppear { if choice.isEmpty { choice = options.first?.id ?? "" } }
        .onChange(of: options.map { $0.id }) { ids in if !ids.contains(choice) { choice = ids.first ?? "" } }
    }
}

struct ControlView: View {
    @ObservedObject var b: Bridge
    @Environment(\.openWindow) private var openWindow
    @AppStorage("dictionaryOnTop") private var onTop = false
    @AppStorage("sceneClipBeats") private var sceneBeats = 4.0
    @AppStorage("slidersLive") private var slidersLive = true
    @AppStorage("showMIDIClips") private var showMIDIClips = true
    @AppStorage("showSceneGrid") private var showSceneGrid = false
    @AppStorage("controlSectionOrder") private var sectionOrder = ""

    private var nowPlayingBanner: some View {
        let p = b.nowPlaying
        let color = p.flatMap { b.tileColors[$0.uuid] } ?? Color.gray
        return HStack(spacing: 12) {
            if let p = p, let img = b.tiles[p.uuid] {
                Image(nsImage: img).resizable().frame(width: 52, height: 52)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            } else {
                RoundedRectangle(cornerRadius: 10).fill(color.opacity(0.4)).frame(width: 52, height: 52)
                    .overlay(Image(systemName: "sparkles").foregroundColor(.secondary))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("Now Playing").font(.caption2).foregroundColor(.secondary)
                Text(p?.name ?? "Nothing launched yet").font(.title2).bold()
                Text(b.dbConnected ? "Last effect AsteraApp recorded as started" : "Last scene launched through this bridge")
                    .font(.caption).foregroundColor(.secondary)
            }
            Spacer()
            ControlSectionDragHandle(section: .nowPlaying, order: $sectionOrder)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12).fill(color.opacity(p == nil ? 0.08 : 0.28)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(color.opacity(p == nil ? 0.2 : 0.9), lineWidth: 1.5))
        .modifier(ControlSectionDropTarget(section: .nowPlaying, order: $sectionOrder))
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(b.asteraInfo, systemImage: b.asteraOnline ? "checkmark.circle" : "exclamationmark.circle")
                .font(.callout)
            HStack {
                Toggle("MIDI bridge enabled", isOn: $b.enabled)
                    .help("Enable incoming MIDI mappings. Send buttons are manual controls.")
                Toggle("Keep on top", isOn: $onTop)
                Spacer()
                Button("Open Configure") { openWindow(id: "main") }
            }
        }
    }

    private func group(_ section: ControlSection, _ items: [Mapping], clipIDs: Set<UUID>) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                if section == .targetsAndPower && !b.targets.isEmpty {
                    TargetLevelsRow(store: b.levelStore, targets: b.targets)
                    if !items.isEmpty { Divider() }
                }
                if section == .scenes {
                    sceneOptions(showClipLength: items.contains { clipIDs.contains($0.id) })
                }
                if section == .brightness {
                    Toggle("Send brightness while moving sliders", isOn: $slidersLive)
                        .help("Turn off to adjust a level before pressing Send")
                }
                if section == .scenes && showSceneGrid {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 128, maximum: 128), spacing: 12)],
                              alignment: .leading, spacing: 12) {
                        ForEach(items) { mapping in
                            SceneTile(mapping: mapping, bridge: b, beats: sceneBeats,
                                      showsClip: clipIDs.contains(mapping.id))
                        }
                    }
                } else {
                    ForEach(items) { m in
                        let canExportClip = clipIDs.contains(m.id)
                        if section == .brightness {
                            BrightnessClipRow(m: m, b: b, live: slidersLive, showsClips: canExportClip && m.cc != nil)
                        } else {
                            TriggerClipRow(m: m, b: b, beats: section == .scenes ? sceneBeats : 1, showsClip: canExportClip)
                        }
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
        } label: {
            HStack(spacing: 4) {
                ControlSectionDragHandle(section: section, order: $sectionOrder)
                Text(section.title)
            }
        }
        .modifier(ControlSectionDropTarget(section: section, order: $sectionOrder))
    }

    private func sceneOptions(showClipLength: Bool) -> some View {
        HStack(spacing: 12) {
            Picker("Scene layout", selection: $showSceneGrid) {
                Text("List").tag(false)
                Text("Grid").tag(true)
            }.pickerStyle(.segmented).labelsHidden().frame(width: 112)
            Spacer()
            if showClipLength {
                Text("Clip length")
                Picker("Clip length", selection: $sceneBeats) {
                    Text("1 beat").tag(1.0); Text("1 bar").tag(4.0); Text("2 bars").tag(8.0)
                    Text("4 bars").tag(16.0); Text("8 bars").tag(32.0); Text("16 bars").tag(64.0)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 420)
            }
        }
    }

    var body: some View {
        let scenes = b.mappings.filter { $0.action == "launch" && !$0.program.isEmpty }
        let bright = b.mappings.filter { $0.action == "brightness" && $0.target != nil }
        let other = b.mappings.filter { $0.action == "power" || ($0.action == "select_target" && $0.target != nil) }
        let clipMappings = b.virtualPortName.isEmpty ? [] : b.dictionaryMappings
        let clipIDs = showMIDIClips ? Set(clipMappings.map(\.id)) : []
        return VStack(alignment: .leading, spacing: 12) {
            header
            if !clipMappings.isEmpty {
                HStack {
                    Toggle("Show MIDI clips", isOn: $showMIDIClips)
                    if showMIDIClips {
                        Text("Drag clips into a DAW track that sends to “\(b.virtualPortName)”.")
                            .foregroundColor(.secondary)
                    }
                }.font(.callout)
            }
            if scenes.isEmpty && bright.isEmpty && other.isEmpty {
                Text("Add a MIDI mapping in Configure to show its controls here.")
                    .foregroundColor(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(ControlSection.ordered(from: sectionOrder)) { section in
                        switch section {
                        case .nowPlaying:
                            nowPlayingBanner
                        case .scenes:
                            if !scenes.isEmpty { group(section, scenes, clipIDs: clipIDs) }
                        case .brightness:
                            if !bright.isEmpty { group(section, bright, clipIDs: clipIDs) }
                        case .targetsAndPower:
                            if !other.isEmpty || !b.targets.isEmpty { group(section, other, clipIDs: clipIDs) }
                        }
                    }
                }
            }
        }
        .padding()
        .frame(minWidth: 760, minHeight: 560)
        .background(WindowAccessor { w in
            w.level = onTop && b.selectedMappingID == nil ? .floating : .normal
            w.hidesOnDeactivate = false
        })
    }
}

struct VisibilityToggles: View {
    @Binding var showDockIcon: Bool
    @Binding var showMenuBarIcon: Bool

    var body: some View {
        Toggle("Show in Dock", isOn: $showDockIcon)
        Toggle("Show Menu Bar Icon", isOn: $showMenuBarIcon)
    }
}

struct MenuContent: View {
    @ObservedObject var b: Bridge
    @Environment(\.openWindow) private var openWindow
    @Binding var showDockIcon: Bool
    @Binding var showMenuBarIcon: Bool

    var body: some View {
        Text(b.asteraInfo)
        Text("Now playing: \(b.nowPlaying?.name ?? "–")")
        Toggle("MIDI bridge enabled", isOn: $b.enabled)
        Divider()
        Button("Open Configure") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        Button("Open Control") {
            openWindow(id: "control")
            NSApp.activate(ignoringOtherApps: true)
        }
        Button("Open Xone:K2") {
            openWindow(id: "k2")
            NSApp.activate(ignoringOtherApps: true)
        }
        VisibilityToggles(showDockIcon: $showDockIcon, showMenuBarIcon: $showMenuBarIcon)
        Button("Check for Updates…") { b.checkForUpdates() }
        Divider()
        Button("Quit Astera App Midi Bridge") { NSApp.terminate(nil) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    static let showDockIconKey = "showDockIcon"
    static let showMenuBarIconKey = "showMenuBarIcon"

    func applicationDidFinishLaunching(_ notification: Notification) {
        let defaults = UserDefaults.standard
        let showDockIcon = defaults.object(forKey: Self.showDockIconKey) as? Bool ?? true
        let showMenuBarIcon = defaults.object(forKey: Self.showMenuBarIconKey) as? Bool ?? true
        if !showDockIcon && !showMenuBarIcon {
            defaults.set(true, forKey: Self.showDockIconKey)
        }
        NSApp.setActivationPolicy(showDockIcon || !showMenuBarIcon ? .regular : .accessory)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@main
struct AsteraMidiBridgeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var bridge = Bridge()
    @AppStorage(AppDelegate.showDockIconKey) private var showDockIcon = true
    @AppStorage(AppDelegate.showMenuBarIconKey) private var showMenuBarIcon = true

    private var dockVisibility: Binding<Bool> {
        Binding(get: { showDockIcon }, set: { show in
            // Keep a way to reach the app when its Dock icon is hidden.
            if !show { showMenuBarIcon = true }
            if NSApp.setActivationPolicy(show ? .regular : .accessory) { showDockIcon = show }
        })
    }

    private var menuBarVisibility: Binding<Bool> {
        Binding(get: { showMenuBarIcon }, set: { show in
            if !show && !showDockIcon {
                guard NSApp.setActivationPolicy(.regular) else { return }
                showDockIcon = true
            }
            showMenuBarIcon = show
        })
    }

    var body: some Scene {
        Window("Configure", id: "main") {
            ConfigureView(b: bridge)
        }
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { bridge.checkForUpdates() }
            }
            CommandGroup(after: .toolbar) {
                VisibilityToggles(showDockIcon: dockVisibility, showMenuBarIcon: menuBarVisibility)
            }
        }
        Window("Control", id: "control") {
            ControlView(b: bridge)
        }
        Window("Xone:K2", id: "k2") {
            K2View(b: bridge)
        }
        MenuBarExtra(isInserted: menuBarVisibility) {
            MenuContent(b: bridge, showDockIcon: dockVisibility, showMenuBarIcon: menuBarVisibility)
        } label: {
            Image(nsImage: bridge.menuBarIcon)
        }
    }
}

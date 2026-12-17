// Allen & Heath Xone:K2 mode.
//
// Turns a K2 (with its Latching Layers off) into a lighting desk: scenes on A–P with three pages,
// hold-to-use effects, brightness faders with pickup, and button lights that show what is running.
// This file has no CoreMIDI or UI code, so tests/k2_tests.swift can run it on its own.
// The bridge calls everything here on its work queue.

import Foundation

enum K2Color: Int { case off = 0, red, amber, green }

enum K2Error: String, CaseIterable {
    case latchingLayers = "AMB-K2-001"
    case lightsOutput = "AMB-K2-002"
    case noHoldScene = "AMB-K2-003"

    var message: String {
        switch self {
        case .latchingLayers: return "The K2's Latching Layers are on. Turn them off in the K2's setup mode."
        case .lightsOutput: return "The K2's button lights can't be reached."
        case .noHoldScene: return "That hold button has no scene. Choose one in the Xone:K2 window."
        }
    }

    static let listURL = "https://github.com/jonpikereally/AsteraMidiBridge/blob/main/docs/k2-errors.md"
}

/// What the user chose. nil means automatic.
struct K2Settings: Equatable {
    static let pageCount = 3
    static let padCount = 16
    static let faderCount = 4

    var enabled: Bool?
    var pages: [[String]]?       // program uuids, "" for an empty pad
    var faders: [String]?        // AsteraApp target ids, "" for unused
    var strobe: String?          // program uuid, "" for none
    var white: String?

    init() {}

    init(json: [String: Any]?) {
        guard let json else { return }
        enabled = json["enabled"] as? Bool
        pages = (json["pages"] as? [[String]]).map(Self.normalized)
        faders = (json["faders"] as? [String]).map { Self.fit($0, Self.faderCount) }
        strobe = json["strobe"] as? String
        white = json["white"] as? String
    }

    var json: [String: Any] {
        var d: [String: Any] = [:]
        if let enabled { d["enabled"] = enabled }
        if let pages { d["pages"] = pages }
        if let faders { d["faders"] = faders }
        if let strobe { d["strobe"] = strobe }
        if let white { d["white"] = white }
        return d
    }

    static func fit(_ items: [String], _ count: Int) -> [String] {
        Array((items + Array(repeating: "", count: count)).prefix(count))
    }

    static func normalized(_ pages: [[String]]) -> [[String]] {
        Array((pages + Array(repeating: [], count: pageCount)).prefix(pageCount)).map { fit($0, padCount) }
    }
}

/// The settings with every automatic choice filled in, ready for the controller.
struct K2Layout: Equatable {
    var enabled = false
    var pages = K2Settings.normalized([])
    var faders = K2Settings.fit([], K2Settings.faderCount)
    var strobe = ""
    var white = ""
    var master = ""

    init() {}

    /// `programs` are (uuid, name) in AsteraApp's order. `mapped` are uuids already on MIDI mappings, which go first.
    init(settings: K2Settings, programs: [(String, String)], mapped: [String], targets: [String], master: String?,
         hasK2Mappings: Bool) {
        enabled = settings.enabled ?? !hasK2Mappings     // never take over a K2 that was already mapped by hand
        self.master = master ?? ""
        let known = Set(programs.map(\.0))
        var order: [String] = []
        for uuid in mapped.filter({ known.contains($0) }) + programs.map(\.0) where !order.contains(uuid) { order.append(uuid) }
        pages = settings.pages ?? K2Settings.normalized(stride(from: 0, to: order.count, by: K2Settings.padCount).map {
            Array(order[$0..<min($0 + K2Settings.padCount, order.count)])
        })
        let others = targets.filter { $0 != master }
        faders = settings.faders ?? K2Settings.fit((master.map { [$0] } ?? []) + others, K2Settings.faderCount)
        func find(_ word: String) -> String { programs.first { $0.1.lowercased().contains(word) }?.0 ?? "" }
        strobe = settings.strobe ?? find("strobe")
        white = settings.white ?? find("white")
    }
}

final class K2Controller {
    enum Hold: Int, CaseIterable { case strobe, white, full, dim }

    // The K2's note numbers with Latching Layers off.
    static let pads: [Int] = [36, 37, 38, 39, 32, 33, 34, 35, 28, 29, 30, 31, 24, 25, 26, 27]   // A…P
    static let holds: [Int] = [48, 49, 50, 51]       // the buttons under the first row of knobs
    static let encoderPush: [Int] = [52, 53, 54, 55]
    static let layerButton = 12
    static let shiftButton = 15
    static let encoders: [Int] = [0, 1, 2, 3]        // CCs
    static let faders: [Int] = [16, 17, 18, 19]
    static let dimLevel = 20.0
    static let tapSeconds = 0.4

    // Supplied by the bridge. Levels are 0–100 % of the target's Maximum Brightness.
    var level: (String) -> Double? = { _ in nil }
    var setLevel: (String, Double) -> Void = { _, _ in }
    var launch: (_ uuid: String, _ cut: Bool) -> Void = { _, _ in }
    var light: (_ note: Int, _ on: Bool) -> Void = { _, _ in }
    var report: (K2Error?) -> Void = { _ in }
    var now: () -> Double = { ProcessInfo.processInfo.systemUptime }

    private(set) var layout = K2Layout()
    private(set) var page = 0
    private(set) var blackout = false
    private(set) var running = ""                    // the scene on the lights now
    private var normal = ""                          // the scene to return to after strobe or white
    private var ownLaunchAt = -100.0
    private var down: [Hold] = []                    // held buttons, oldest first
    private var blackoutPressedAt: Double?
    private var blackoutWasOn = false
    private var muted = Set<String>()
    private var held: [String: Double] = [:]         // real level of a target while something overrides it
    private var faderLast = [Double?](repeating: nil, count: K2Settings.faderCount)
    private var faderSet = [Double?](repeating: nil, count: K2Settings.faderCount)
    private var lit: [Int: K2Color] = [:]
    private var connected = false

    // MARK: state from the bridge

    func apply(_ next: K2Layout) {
        guard next != layout else { return }
        let wasEnabled = layout.enabled
        if (wasEnabled && !next.enabled) || next.master != layout.master { releaseEverything() }
        layout = next
        for target in muted where !layout.faders.contains(target) { muted.remove(target); refresh(target) }
        faderSet = faderSet.map { _ in nil }
        if wasEnabled && !next.enabled { report(nil); darken() }
        refreshLights()
    }

    func connect() {
        connected = true
        lit = [:]
        faderLast = faderLast.map { _ in nil }
        faderSet = faderSet.map { _ in nil }
        darken()
        refreshLights()
    }

    /// Unplugging mid-press must never leave a strobe running.
    func disconnect() {
        releaseMomentary()
        connected = false
        lit = [:]
        report(nil)
    }

    /// The bridge's on/off switch: let go of everything and go dark.
    func suspend() { releaseEverything(); darken() }
    func resume() { refreshLights() }

    /// AsteraApp, or another controller, started a scene.
    func sceneStarted(_ uuid: String) {
        // Reports lag behind, so ignore them around this controller's own launches.
        guard !down.contains(where: isSceneHold), now() - ownLaunchAt > 1.5 else { return }
        running = uuid
        if uuid != layout.strobe && uuid != layout.white { normal = uuid }
        refreshLights()
    }

    /// Another control on the bridge is launching a scene.
    func launchedElsewhere(_ uuid: String) {
        running = uuid
        normal = uuid
        refreshLights()
    }

    /// Something other than the K2 set this target's brightness: that wins over a blackout, mute or hold.
    func levelChangedElsewhere(_ target: String) {
        guard held[target] != nil else { return }
        held[target] = nil
        muted.remove(target)
        if target == layout.master { blackout = false; down.removeAll { !isSceneHold($0) } }
        refreshLights()
    }

    // MARK: input

    /// True when K2 mode uses this control. Everything else on the K2 stays free for normal mappings.
    func owns(note: Int) -> Bool {
        Self.pads.contains(note) || Self.holds.contains(note) || Self.encoderPush.contains(note)
            || note == Self.layerButton || note == Self.shiftButton || isOtherLayer(note: note)
    }

    func owns(cc: Int) -> Bool { Self.encoders.contains(cc) || Self.faders.contains(cc) || isOtherLayer(cc: cc) }

    /// With Latching Layers on, the amber and green layers send higher numbers than any control here.
    private func isOtherLayer(note: Int) -> Bool { note > 55 || (16...23).contains(note) }
    private func isOtherLayer(cc: Int) -> Bool { cc > 21 }

    func note(_ note: Int, pressed: Bool) {
        if isOtherLayer(note: note) { if pressed { report(.latchingLayers) }; return }
        if let i = Self.pads.firstIndex(of: note) {
            if pressed { pad(i) }
        } else if let i = Self.holds.firstIndex(of: note), let hold = Hold(rawValue: i) {
            pressed ? press(hold) : release(hold)
        } else if let i = Self.encoderPush.firstIndex(of: note) {
            if pressed { toggleMute(layout.faders[i]) }
        } else if note == Self.layerButton {
            if pressed { page = (page + 1) % K2Settings.pageCount }
        } else if note == Self.shiftButton {
            pressed ? blackoutDown() : blackoutUp()
        }
        // The K2 may change its own lamp while a button is down, so send this one again.
        for (key, color) in lit where Self.notes(key).contains(note) { show(key, color) }
        refreshLights()
    }

    func cc(_ cc: Int, value: Int) {
        if isOtherLayer(cc: cc) { report(.latchingLayers); return }
        if let i = Self.faders.firstIndex(of: cc) {
            fader(i, Double(value) * 100 / 127)
        } else if let i = Self.encoders.firstIndex(of: cc) {
            let clicks = value == 0 || value == 64 ? 0 : (value < 64 ? value : value - 128)
            let target = layout.faders[i]
            guard clicks != 0, !target.isEmpty, let current = logical(target) else { return }
            change(target, min(100, max(0, current + Double(clicks) * 2)))
        }
    }

    private func pad(_ i: Int) {
        let uuid = layout.pages[page][i]
        guard !uuid.isEmpty else { return }
        normal = uuid
        if down.contains(where: isSceneHold) { return }  // starts when the strobe or white button is let go
        start(uuid, cut: false)
    }

    private func start(_ uuid: String, cut: Bool) {
        ownLaunchAt = now()
        running = uuid
        launch(uuid, cut)
    }

    // MARK: hold buttons

    private func isSceneHold(_ h: Hold) -> Bool { h == .strobe || h == .white }
    private func scene(for h: Hold) -> String { h == .strobe ? layout.strobe : layout.white }

    private func press(_ h: Hold) {
        guard !down.contains(h) else { return }
        if isSceneHold(h) {
            let uuid = scene(for: h)
            guard !uuid.isEmpty else { report(.noHoldScene); return }
            report(nil)
            if normal.isEmpty { normal = running }
            down.append(h)
            start(uuid, cut: true)
        } else {
            down.append(h)
            refresh(layout.master)
        }
    }

    private func release(_ h: Hold) {
        guard let i = down.firstIndex(of: h) else { return }
        down.remove(at: i)
        if !isSceneHold(h) { refresh(layout.master); return }
        if let other = down.last(where: isSceneHold) { start(scene(for: other), cut: true) }
        else if !normal.isEmpty { start(normal, cut: true) }
    }

    private func blackoutDown() {
        blackoutWasOn = blackout
        blackoutPressedAt = now()
        blackout = true
        refresh(layout.master)
    }

    /// A tap switches blackout on or off. A longer press lasts only as long as the button is held.
    private func blackoutUp() {
        guard let pressedAt = blackoutPressedAt else { return }
        blackoutPressedAt = nil
        if now() - pressedAt < Self.tapSeconds { blackout = !blackoutWasOn } else { blackout = false }
        refresh(layout.master)
    }

    private func releaseMomentary() {
        for h in down.reversed() { release(h) }
        if blackoutPressedAt != nil { blackoutPressedAt = nil; blackout = false; refresh(layout.master) }
    }

    private func releaseEverything() {
        releaseMomentary()
        blackout = false
        muted = []
        for target in Array(held.keys) { refresh(target) }
    }

    // MARK: brightness

    /// The target's own level, whatever blackout, mute or a hold button is doing to it.
    private func logical(_ target: String) -> Double? { held[target] ?? level(target) }

    private func override(_ target: String) -> Double? {
        if target == layout.master {
            if blackout { return 0 }
            if let h = down.last(where: { !isSceneHold($0) }) { return h == .full ? 100 : Self.dimLevel }
        }
        return muted.contains(target) ? 0 : nil
    }

    private func refresh(_ target: String) {
        guard !target.isEmpty else { return }
        if let forced = override(target) {
            if held[target] == nil { held[target] = level(target) ?? 100 }
            setLevel(target, forced)
        } else if let own = held.removeValue(forKey: target) {
            setLevel(target, own)
        }
    }

    private func change(_ target: String, _ percent: Double) {
        if held[target] != nil { held[target] = percent } else { setLevel(target, percent) }
    }

    private func toggleMute(_ target: String) {
        guard !target.isEmpty else { return }
        if muted.remove(target) == nil { muted.insert(target) }
        refresh(target)
    }

    /// The fader does nothing until it reaches the current level, so the lights never jump.
    private func fader(_ i: Int, _ percent: Double) {
        let target = layout.faders[i]
        let last = faderLast[i]
        faderLast[i] = percent
        guard !target.isEmpty, let current = logical(target) else { return }
        let inCharge = faderSet[i].map { abs($0 - current) <= 2 } ?? false
        let reached = abs(percent - current) <= 3
        let crossed = last.map { ($0 - current) * (percent - current) <= 0 } ?? false
        guard inCharge || reached || crossed else { faderSet[i] = nil; return }
        faderSet[i] = percent
        change(target, percent)
    }

    // MARK: lights

    /// A lamp's red, amber and green notes.
    static func notes(_ key: Int) -> [Int] {
        key == layerButton || key == shiftButton ? [key, key + 4, key + 8] : [key, key + 36, key + 72]
    }

    private func wantedLights() -> [Int: K2Color] {
        var want: [Int: K2Color] = [:]
        for (i, note) in Self.pads.enumerated() {
            let uuid = layout.pages[page][i]
            want[note] = uuid.isEmpty ? .off : (uuid == running ? .green : .amber)
        }
        for (i, note) in Self.holds.enumerated() {
            guard let h = Hold(rawValue: i) else { continue }
            let usable = isSceneHold(h) ? !scene(for: h).isEmpty : !layout.master.isEmpty
            want[note] = down.contains(h) ? .red : (usable ? .amber : .off)
        }
        for (i, note) in Self.encoderPush.enumerated() {
            let target = layout.faders[i]
            want[note] = target.isEmpty ? .off : (muted.contains(target) ? .red : .green)
        }
        want[Self.layerButton] = K2Color(rawValue: page + 1) ?? .red
        want[Self.shiftButton] = blackout ? .red : (layout.master.isEmpty ? .off : .amber)
        return want
    }

    private func refreshLights() {
        guard connected, layout.enabled else { return }
        for (key, color) in wantedLights() where lit[key] != color { show(key, color) }
    }

    private func show(_ key: Int, _ color: K2Color) {
        guard connected else { return }
        lit[key] = color
        for (i, note) in Self.notes(key).enumerated() where i + 1 != color.rawValue { light(note, false) }
        if color != .off { light(Self.notes(key)[color.rawValue - 1], true) }
    }

    private func darken() {
        guard connected else { return }
        for key in Self.pads + Self.holds + Self.encoderPush + [Self.layerButton, Self.shiftButton] { show(key, .off) }
    }
}

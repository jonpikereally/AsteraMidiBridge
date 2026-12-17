// Run with: ./tests/run.sh
import Foundation

@main struct K2Tests {
    static var failures = 0
    static func check(_ ok: Bool, _ what: String) { if !ok { failures += 1 }; print(ok ? "  ok   " : "  FAIL ", what) }

    final class Rig {
        let k = K2Controller()
        var levels = ["1": 80.0, "3": 60.0]
        var launched: [String] = []
        var lamps = Set<Int>()
        var error: K2Error?
        var t = 100.0
        init(strobe: String? = nil) {
            k.level = { self.levels[$0] }
            k.setLevel = { self.levels[$0] = $1 }
            k.launch = { self.launched.append($0 + ($1 ? "!" : "")) }
            k.light = { note, on in if on { self.lamps.insert(note) } else { self.lamps.remove(note) } }
            k.report = { self.error = $0 }
            k.now = { self.t }
            let programs = (0..<20).map { ("u\($0)", "Scene \($0)") } + [("s", "Strobe Flash"), ("w", "Cool White")]
            var settings = K2Settings(); settings.strobe = strobe
            k.apply(K2Layout(settings: settings, programs: programs, mapped: ["u5"], targets: ["3", "1"], master: "1", hasK2Mappings: false))
            k.connect()
        }
        func press(_ n: Int) { k.note(n, pressed: true) }
        func release(_ n: Int) { k.note(n, pressed: false) }
    }

    static func main() {
        print("Automatic layout")
        var r = Rig()
        check(r.k.layout.pages[0][0] == "u5" && r.k.layout.pages[0][1] == "u0", "mapped scenes come first")
        check(r.k.layout.pages[1][5] == "w" && r.k.layout.pages[1][6] == "", "the rest carry on to page 2, then blank")
        check(r.k.layout.faders == ["1", "3", "", ""], "master on fader 1")
        check(r.k.layout.strobe == "s" && r.k.layout.white == "w", "strobe and white found by name")
        let manual = K2Layout(settings: K2Settings(), programs: [], mapped: [], targets: [], master: nil, hasK2Mappings: true)
        check(!manual.enabled, "stays off when the K2 is already mapped by hand")
        var s = K2Settings(); s.enabled = true; s.faders = ["3", "", "", ""]; s.pages = K2Settings.normalized([["a"]]); s.strobe = ""
        check(K2Settings(json: s.json) == s, "settings survive saving and loading")
        check(K2Settings(json: ["pages": [["a"]], "faders": ["1"]]).pages?[2].count == 16, "short saved pages are padded")

        print("Scenes and lights")
        check(r.lamps.contains(36 + 36) && !r.lamps.contains(36), "a ready scene is amber")
        r.press(36); r.release(36)
        check(r.launched == ["u5"], "A launches its scene with the normal fade")
        check(r.lamps.contains(36 + 72) && !r.lamps.contains(36 + 36), "the running scene is green")
        check(r.lamps.contains(12), "LAYER is red on page 1")
        r.press(12); r.release(12)
        check(r.lamps.contains(16) && !r.lamps.contains(12), "LAYER is amber on page 2")
        check(!r.lamps.contains(36 + 72), "the running light doesn't follow to another page")
        r.press(27); check(r.launched.count == 1, "an empty pad does nothing")
        r.press(12); r.press(12); check(r.k.page == 0, "three pages, then back to the first")

        print("Hold buttons")
        r.launched = []; r.press(48)
        check(r.launched == ["s!"], "strobe cuts in")
        r.k.sceneStarted("s"); r.release(48)
        check(r.launched == ["s!", "u5!"], "letting go returns to the scene before")
        r.k.sceneStarted("s"); r.press(48); r.release(48)
        check(r.launched.last == "u5!", "a late report can't make the strobe stick")
        r.t += 10; r.k.sceneStarted("s"); r.press(49); r.release(49)
        check(r.launched.last == "u5!", "nor a very late one")
        r.launched = []; r.press(48); r.press(37); r.release(48)
        check(r.launched == ["s!", "u0!"], "a scene pressed during a strobe starts after it")
        r.launched = []; r.press(48); r.press(49); r.release(49); r.release(48)
        check(r.launched == ["s!", "w!", "s!", "u0!"], "strobe and white can overlap")
        r.launched = []; r.press(48); r.k.disconnect()
        check(r.launched == ["s!", "u0!"], "unplugging the K2 stops the strobe")
        r = Rig(strobe: ""); r.press(48)
        check(r.error == .noHoldScene && r.launched.isEmpty, "no strobe scene gives an error, not a launch")
        r = Rig(); r.press(50); check(r.levels["1"] == 100, "full button raises the master")
        r.press(51); check(r.levels["1"] == 20, "dim on top of full")
        r.release(51); check(r.levels["1"] == 100, "back to full")
        r.release(50); check(r.levels["1"] == 80, "back to the real level")

        r = Rig(); r.press(36); r.k.launchedElsewhere("u0")
        check(r.lamps.contains(37 + 72), "a scene from the MPK or Ableton lights up at once")
        r.press(48); r.release(48); check(r.launched.last == "u0!", "and is the one a strobe returns to")

        print("Blackout")
        r = Rig(); r.press(15); r.t += 0.1; r.release(15)
        check(r.levels["1"] == 0 && r.lamps.contains(15), "a tap latches blackout, red")
        r.k.cc(0, value: 5); check(r.levels["1"] == 0, "the encoder can't break blackout")
        r.press(15); r.t += 0.1; r.release(15)
        check(r.levels["1"] == 90, "the second tap brings back the level, with the change")
        r.press(15); r.t += 2; r.release(15); check(r.levels["1"] == 90, "a long press lasts only while held")
        r.press(15); r.t += 0.1; r.release(15); r.levels["1"] = 55; r.k.levelChangedElsewhere("1")
        check(!r.k.blackout && r.lamps.contains(19), "another controller's brightness ends the blackout")
        r.press(15); r.t += 0.1; r.release(15); r.k.suspend()
        check(r.levels["1"] == 55 && r.lamps.isEmpty, "switching off restores the level and darkens the K2")
        r = Rig(); r.press(50); r.press(15); r.t += 0.1; r.release(15); check(r.levels["1"] == 0, "blackout beats full")
        r.release(50); r.press(15); r.t += 0.1; r.release(15); check(r.levels["1"] == 80, "and the level still comes back")

        print("Faders, encoders, mutes")
        r = Rig(); r.k.cc(16, value: 0); check(r.levels["1"] == 80, "a fader out of place does nothing")
        r.k.cc(16, value: 60); check(r.levels["1"] == 80, "still nothing on the way")
        r.k.cc(16, value: 110); check(abs(r.levels["1"]! - 86.6) < 0.1, "crossing the level picks it up")
        r.k.cc(16, value: 20); check(r.levels["1"]! < 16, "then it follows, however fast")
        r.k.cc(0, value: 10); let nudged = r.levels["1"]!
        r.k.cc(16, value: 19); check(r.levels["1"] == nudged, "an encoder change needs a new pickup")
        r.k.cc(1, value: 126); check(r.levels["3"] == 56, "encoder 2 turns its own target down, 2% a click")
        r.press(53); check(r.levels["3"] == 0 && r.lamps.contains(53), "encoder press mutes, red")
        r.press(53); check(r.levels["3"] == 56 && r.lamps.contains(53 + 72), "press again to bring it back, green")
        r.k.cc(18, value: 64); r.press(54); check(r.levels.count == 2, "unused columns do nothing")

        print("Latching Layers and free controls")
        r.k.cc(38, value: 5); check(r.error == .latchingLayers, "amber-layer faders are spotted")
        r.error = nil; r.press(72); check(r.error == .latchingLayers, "amber-layer buttons are spotted")
        check(!r.k.owns(cc: 4) && !r.k.owns(cc: 20) && !r.k.owns(note: 44) && !r.k.owns(note: 13), "knobs and spare buttons stay free")
        check(r.k.owns(note: 36) && r.k.owns(cc: 16), "used controls are taken")
        print(failures == 0 ? "All passed" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
    }
}

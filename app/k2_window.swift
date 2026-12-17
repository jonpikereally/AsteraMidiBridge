import SwiftUI

/// Chooses what the Xone:K2's scene buttons, hold buttons and faders do.
struct K2View: View {
    @ObservedObject var b: Bridge
    @State private var page = 0

    private static let letters = Array("ABCDEFGHIJKLMNOP").map(String.init)
    private static let pageColors: [Color] = [.red, .orange, .green]
    private static let pageNames = ["Red", "Amber", "Green"]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                if let error = b.k2Error { errorRow(error) }
                scenes
                holds
                faders
                guide
            }.padding()
        }
        .frame(minWidth: 680, minHeight: 620)
    }

    private var header: some View {
        HStack {
            Toggle("Use the Xone:K2 as a lighting desk", isOn: Binding(
                get: { b.k2Layout.enabled }, set: { b.k2Settings.enabled = $0 }))
                .help("When off, the K2 is an ordinary MIDI controller you can map in Configure.")
            Spacer()
            Circle().fill(b.k2Connected ? Color.green : Color.gray).frame(width: 10, height: 10)
            Text(b.k2Connected ? "K2 connected" : "K2 not found")
        }
    }

    private func errorRow(_ error: K2Error) -> some View {
        HStack {
            Image(systemName: "exclamationmark.triangle").foregroundColor(.orange)
            Text("\(error.message) Error code: \(error.rawValue)").fixedSize(horizontal: false, vertical: true)
            Spacer()
            if let url = URL(string: K2Error.listURL) { Link("Error List", destination: url) }
            Button("Copy Error Details") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("""
                    Error code: \(error.rawValue)
                    \(error.message)
                    Astera App Midi Bridge \(b.currentVersion)
                    macOS \(ProcessInfo.processInfo.operatingSystemVersionString)
                    \(K2Error.listURL)
                    """, forType: .string)
            }
        }
        .help("What each code means: \(K2Error.listURL)")
    }

    private var scenes: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Picker("Page", selection: $page) {
                    ForEach(0..<K2Settings.pageCount, id: \.self) { Text("\($0 + 1) · \(Self.pageNames[$0])").tag($0) }
                }.pickerStyle(.segmented).labelsHidden().frame(width: 300)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 8) {
                    ForEach(0..<K2Settings.padCount, id: \.self) { pad($0) }
                }
                HStack {
                    Text("Press LAYER on the K2 to change page.").font(.caption).foregroundColor(.secondary)
                    Spacer()
                    Button("Fill Automatically") { b.k2Settings.pages = nil }
                        .disabled(b.k2Settings.pages == nil)
                        .help("Your mapped scenes first, then the rest in AsteraApp's order. Replaces all three pages.")
                }
            }.padding(4)
        } label: { Text("Scene buttons A–P") }
    }

    private func pad(_ i: Int) -> some View {
        let uuid = b.k2Layout.pages[page][i]
        let running = !uuid.isEmpty && uuid == b.nowPlaying?.uuid
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(Self.letters[i]).font(.caption).bold().foregroundColor(Self.pageColors[page])
                if let image = b.tiles[uuid] {
                    Image(nsImage: image).resizable().frame(width: 18, height: 18).clipShape(RoundedRectangle(cornerRadius: 4))
                }
                Spacer()
            }
            scenePicker("Scene for \(Self.letters[i])", uuid) { choice in
                var pages = b.k2Layout.pages
                pages[page][i] = choice
                b.k2Settings.pages = pages
            }
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 8).fill(running ? Color.green.opacity(0.25) : Color.secondary.opacity(0.1)))
    }

    private func scenePicker(_ label: String, _ uuid: String, set: @escaping (String) -> Void) -> some View {
        Picker(label, selection: Binding(get: { uuid }, set: set)) {
            Text("None").tag("")
            if !uuid.isEmpty && !b.programs.contains(where: { $0.uuid == uuid }) { Text("Unavailable scene").tag(uuid) }
            ForEach(b.programs) { Text($0.name).tag($0.uuid) }
        }.labelsHidden()
    }

    private var holds: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("1 · Strobe").frame(width: 80, alignment: .leading)
                    scenePicker("Strobe scene", b.k2Layout.strobe) { b.k2Settings.strobe = $0 }
                    Text("2 · White").frame(width: 80, alignment: .leading)
                    scenePicker("White scene", b.k2Layout.white) { b.k2Settings.white = $0 }
                }
                Text("3 · Full brightness     4 · Dim to 20%")
                Text("Each lasts only while you hold it, then the lights go back to what they were doing.")
                    .font(.caption).foregroundColor(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading).padding(4)
        } label: { Text("Hold buttons (under the first row of knobs)") }
    }

    private var faders: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    ForEach(0..<K2Settings.faderCount, id: \.self) { i in
                        let id = b.k2Layout.faders[i]
                        Picker("Fader \(i + 1)", selection: Binding(get: { id }, set: { choice in
                            var all = b.k2Layout.faders
                            if !choice.isEmpty { all = all.map { $0 == choice ? "" : $0 } }   // one fader per target
                            all[i] = choice
                            b.k2Settings.faders = all
                        })) {
                            Text("None").tag("")
                            if !id.isEmpty && !b.targets.contains(where: { $0.id == id }) { Text(b.targetName(id)).tag(id) }
                            ForEach(b.targets) { Text($0.title).tag($0.id) }
                        }.labelsHidden()
                    }
                }
                Text("The top encoders fine-tune the same targets. Press one to mute or unmute. A fader takes over once it reaches the current level.")
                    .font(.caption).foregroundColor(.secondary)
            }.padding(4)
        } label: { Text("Faders 1–4") }
    }

    private var guide: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Bottom-right button: tap for blackout, tap again to bring the lights back, or hold for a momentary blackout.")
            Text("Lights: green is running, amber is ready, red is an effect, mute or blackout that's on.")
            Text("The knobs, the other buttons under them and the two bottom encoders are free to map in Configure.")
            Text("The K2's own Latching Layers must be off.")
        }.font(.callout).foregroundColor(.secondary)
    }
}

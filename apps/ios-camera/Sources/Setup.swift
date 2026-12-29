import DenCamCameraKit
import DenCamCore
import SwiftUI

struct Setup: View {
    @Environment(CameraController.self) private var c
    @State private var scanning = false
    @State private var manual = false
    @State private var found: Offered?
    @State private var name = ""
    @State private var update: String?
    @State private var newer = false

    var body: some View {
        let idle = !c.state.busy
        Page {
            Text("Setup").font(.title2.weight(.semibold))
            if !idle { Note("Settings are locked while recording.", Ink.warn) }
            Panel {
                Text("Studio").font(.headline)
                if let s = c.studio { Fact(s.name, "ID " + DenCam.shortFingerprint(s.fingerprint)) } else { Note("In DenCam Studio choose Add camera, then scan the code shown there.") }
                if scanning { Scanner(close: { scanning = false }) { scanning = false; found = Offered(offer: $0) } }
                else {
                    HStack {
                        Button("Scan code") { if !c.armed { c.arm() }; scanning = true }
                        Button("Enter by hand") { manual = true }
                    }.buttonStyle(.bordered)
                }
                if c.studio != nil { Button("Forget this Studio", role: .destructive) { c.unpair() }.buttonStyle(.bordered) }
            }.disabled(!idle)
            Panel {
                Text("Camera").font(.headline)
                TextField("Name", text: $name).textFieldStyle(.roundedBorder).submitLabel(.done).onSubmit(rename)
                if name.trimmingCharacters(in: .whitespaces) != c.settings.name, !name.trimmingCharacters(in: .whitespaces).isEmpty { Button("Save name", action: rename).buttonStyle(.bordered) }
                choice("Lens", Binding(get: { c.lens?.id ?? "" }, set: { id in c.update { $0.lensId = id } })) { ForEach(c.source.lenses) { Text($0.name).tag($0.id) } }
                choice("Format", Binding(get: { c.settings.format }, set: { f in c.update { $0.format = f } })) {
                    let options = c.lens?.options ?? []
                    if !options.contains(c.settings.format) { Text(c.settings.format.label).tag(c.settings.format) }
                    ForEach(options, id: \.self) { Text("\($0.label), \($0.bitrate / 1_000_000) Mb/s").tag($0) }
                }
                choice("Extra rotation", Binding(get: { c.settings.rotation }, set: { r in c.update { $0.rotation = r } })) { ForEach([0, 90, 180, 270], id: \.self) { Text("\($0)°").tag($0) } }
                choice("File length", Binding(get: { Int(c.settings.fileSeconds) }, set: { n in c.update { $0.segmentSeconds = Double(n) } })) {
                    ForEach(Array(Set([30, 60, 120, 300, Int(c.settings.fileSeconds)])).sorted(), id: \.self) { Text($0 < 60 ? "\($0) s" : "\($0 / 60) min").tag($0) }
                }.disabled(c.settings.direct)
                Note("If the phone loses power, the file being written is lost. Shorter files lose less.")
                toggle("Scratch audio", "Records the phone microphone to help line up angles", \.audio)
            }.disabled(!idle)
            Panel {
                Text("At a gig").font(.headline)
                toggle("Arm when opened", "Start the camera as soon as DenCam opens. It never records by itself.", \.autoArm)
                toggle("Studio may arm", "Only while DenCam is open on this phone", \.remoteArm)
                toggle("Send footage straight to Studio", "For a phone with little storage. Records full-quality files of 15 seconds, sends each one at once, and deletes it here when Studio has checked its copy. If the connection stops, files stay here until it is back.", \.direct)
                Note("Before the show: connect power, turn on Do Not Disturb, and keep DenCam on screen. To lock the phone to DenCam, turn on Settings > Accessibility > Guided Access, then triple-click the side button here.")
            }.disabled(!idle)
            Panel { Text("Permissions").font(.headline); Permissions() }
            Panel {
                Text("Diagnostics").font(.headline)
                Note("Version \(appVersion), protocol \(DenCam.major).\(DenCam.minor). Logs hold no video and no keys.")
                if let d = signedUntil { Note("Signed until \(d.formatted(date: .long, time: .omitted)). Install a freshly signed build before then.", d.timeIntervalSinceNow < 30 * 86_400 ? Ink.rec : Ink.muted) }
                if let update { Note(update) }
                HStack {
                    Button("Check for updates") {
                        update = "Checking…"
                        Task {
                            guard let r = await Release.latest() else { return update = "The release page cannot be reached. That is normal without internet." }
                            newer = r.isNewer(than: appVersion)
                            update = newer ? "Version \(r.version) is available. Install it the way you installed this one, for example with Feather. Recordings and pairing stay." : "This is the newest version."
                        }
                    }
                    if newer { Link("Open page", destination: Release.page) }
                }.buttonStyle(.bordered)
                ShareLink("Share log", item: c.logLines.joined(separator: "\n")).buttonStyle(.bordered)
            }
        }
        .onAppear { name = c.settings.name }
        .onChange(of: c.settings.name) { _, n in name = n }
        .onDisappear { scanning = false }
        .sheet(item: $found) { Approve(offer: $0.offer) }
        .sheet(isPresented: $manual) { Manual() }
    }

    private func rename() { let n = name.trimmingCharacters(in: .whitespaces); if !n.isEmpty { c.update { $0.name = String(n.prefix(40)) } } }
    private func choice<V: Hashable, O: View>(_ title: String, _ value: Binding<V>, @ViewBuilder _ options: () -> O) -> some View {
        HStack { Text(title); Spacer(); Picker(title, selection: value, content: options).labelsHidden().tint(Ink.text) }
    }
    private func toggle(_ title: String, _ why: String, _ key: WritableKeyPath<CameraSettings, Bool>) -> some View {
        Toggle(isOn: Binding(get: { c.settings[keyPath: key] }, set: { on in c.update { $0[keyPath: key] = on } })) { VStack(alignment: .leading, spacing: 2) { Text(title); Note(why) } }.tint(Ink.ok)
    }
}

struct Scanner: View {
    let close: () -> Void, found: (PairOffer) -> Void
    @Environment(CameraController.self) private var c
    @State private var hint = "Point the camera at the code in Studio"

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            LivePicture()
            Note(hint)
            Button("Cancel", action: close).buttonStyle(.bordered)
        }
        .onAppear { c.codes.onCode { text in Task { @MainActor in if let o = PairOffer(text) { c.codes.onCode(nil); found(o) } else { hint = "That is not a DenCam code" } } } }
        .onDisappear { c.codes.onCode(nil) }
    }
}

struct Approve: View {
    let offer: PairOffer
    @Environment(CameraController.self) private var c
    @Environment(\.dismiss) private var dismiss
    @State private var busy = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Pair with \(offer.name.isEmpty ? "this Studio" : offer.name)?").font(.title2.weight(.semibold))
            Text("It will be able to control recording and copy recordings while DenCam is open.")
            Text("Studio ID \(DenCam.shortFingerprint(offer.fingerprint))").font(.callout.monospaced())
            if let s = c.studio, s.fingerprint != offer.fingerprint { Note("This replaces \(s.name).", Ink.warn) }
            if let problem { Note(problem, Ink.rec) }
            Big(busy ? "Pairing…" : "Pair") {
                busy = true
                Task { do { try await c.pair(offer); dismiss() } catch { problem = error.localizedDescription; busy = false } }
            }.disabled(busy).accessibilityIdentifier("ConfirmPair")
            Button { dismiss() } label: { Text("Cancel").frame(maxWidth: .infinity) }.buttonStyle(.bordered).controlSize(.large).disabled(busy)
        }.padding(24).frame(maxHeight: .infinity, alignment: .top).background(Ink.panel).foregroundStyle(Ink.text).presentationDetents([.medium, .large]).interactiveDismissDisabled(busy)
    }
}

/// The code is only sent after the owner confirmed that both screens show the same Studio ID.
struct Manual: View {
    @Environment(CameraController.self) private var c
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var code = ""
    @State private var fingerprint: String?
    @State private var problem: String?
    @State private var busy = false

    var body: some View {
        let parts = address.trimmingCharacters(in: .whitespaces).split(separator: ":").map(String.init), host = parts.first ?? "", port = parts.count == 2 ? UInt16(parts[1]) ?? 0 : DenCam.defaultPort
        VStack(alignment: .leading, spacing: 14) {
            Text(fingerprint == nil ? "Pair by hand" : "Compare the Studio ID").font(.title2.weight(.semibold))
            if let f = fingerprint {
                Text(DenCam.shortFingerprint(f)).font(.title3.monospaced())
                Text("Continue only if Studio shows exactly this ID.")
            } else {
                TextField("Address, for example 192.168.1.20:47800", text: $address).keyboardType(.numbersAndPunctuation).accessibilityIdentifier("ManualAddress")
                TextField("Code", text: $code).textInputAutocapitalization(.characters).accessibilityIdentifier("ManualCode")
            }
            if let problem { Note(problem, Ink.rec) }
            Big(busy ? "Connecting…" : fingerprint == nil ? "Continue" : "It matches, pair") {
                (busy, problem) = (true, nil)
                Task {
                    do {
                        if let f = fingerprint { try await c.pair(hosts: [host], port: port, fingerprint: f, name: "Studio", secret: ["code": JSON(DenCam.normalise(code: code))]); dismiss() }
                        else { fingerprint = try await c.client.fingerprint(host: host, port: port) }
                    } catch { problem = fingerprint == nil ? "Cannot reach \(host). \(error.localizedDescription)" : error.localizedDescription; fingerprint = nil }
                    busy = false
                }
            }.disabled(busy || host.isEmpty || port == 0 || DenCam.normalise(code: code).count != 8).accessibilityIdentifier("ManualContinue")
            Button { dismiss() } label: { Text("Cancel").frame(maxWidth: .infinity) }.buttonStyle(.bordered).controlSize(.large).disabled(busy)
        }
        .textFieldStyle(.roundedBorder).autocorrectionDisabled()
        .padding(24).frame(maxHeight: .infinity, alignment: .top).background(Ink.panel).foregroundStyle(Ink.text).presentationDetents([.large]).interactiveDismissDisabled(busy)
    }
}

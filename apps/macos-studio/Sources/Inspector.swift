import DenCamCore
import DenCamStudioKit
import SwiftUI

/// Settings, framing view and detailed health for one camera. Built from what the phone says it supports.
struct Inspector: View {
    let camera: Camera, close: () -> Void
    @Environment(Studio.self) private var studio
    @Environment(Prompter.self) private var prompter
    @State private var name = ""
    @State private var zoom = 1.0
    @State private var ev = 0.0
    @State private var iso = 100.0
    @State private var shutter = 60.0
    @State private var distance = 1.0
    @State private var kelvin = 5000.0
    @State private var turn = 0
    @State private var sliding = false
    @State private var sending = 0
    @State private var thirds = false
    @State private var note = ""
    @Environment(\.openWindow) private var openWindow

    private var lens: JSON { camera.lens }
    /// What the phone says it is set to; the controls show this and not what was last clicked here.
    private var look: JSON { camera.state?["controls"] ?? .null }
    private var controls: JSON { camera.capabilities?["controls"] ?? .null }
    private var formats: [VideoFormat] {
        var out: [VideoFormat] = []
        for f in lens["formats"].array {
            let w = Int(f["width"].int ?? 0), h = Int(f["height"].int ?? 0), ranges = f["dynamicRanges"].array.compactMap(\.string)
            for r in f["fps"].array.compactMap(\.int) { for c in f["codecs"].array.compactMap(\.string) { for range in ranges.isEmpty ? ["sdr"] : ranges where range == "sdr" || c == "hevc" {
                let one = quality.applied(to: VideoFormat(width: w, height: h, fps: Int(r), codec: c, bitrate: VideoFormat.bitrate(width: w, height: h, fps: Int(r), codec: c), dynamicRange: range))
                if !out.contains(where: { $0.same(as: one) }) { out.append(one) }
            } } }
        }
        return out
    }

    var body: some View {
        let online = camera.link() == .online, locked = !online || camera.busy, label = camera.label(Clock.now)
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack { Text("Camera settings").font(.title3.weight(.semibold)); Spacer(); Button("Close", action: close) }
                let upright = camera.previewRotation % 180 != 0
                LivePicture(camera: camera).aspectRatio(upright ? 9 / 16 : 16 / 9, contentMode: .fit).frame(maxHeight: 360).background(.black)
                    .overlay { if thirds { Thirds() } }
                    .overlay { GeometryReader { g in Color.clear.contentShape(Rectangle()).onTapGesture(coordinateSpace: .local) { p in focus(p.x / g.size.width, p.y / g.size.height) } } }
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                zoomButtons(online)
                HStack { Text("Click the picture to focus there.").foregroundStyle(Ink.muted); Spacer(); Toggle("Grid", isOn: $thirds).toggleStyle(.checkbox); Button("Open in window") { openWindow(id: "framing", value: camera.deviceId) } }
                Text(label.text).font(.headline).foregroundStyle(label.color)
                if !note.isEmpty { Text(note).foregroundStyle(Ink.warn) }
                look(online)
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    Picker("Preview pictures", selection: Binding(get: { studio.settings.previewQuality }, set: { studio.settings.previewQuality = $0; note = "" })) { ForEach(Self.previews, id: \.0) { Text($0.1).tag($0.0) } }.accessibilityIdentifier("PreviewQuality")
                    Text("For all phones. Does not change the recording.").font(.callout).foregroundStyle(Ink.muted)
                    if let why = camera.state?["preview"]["limited"].string { Text("Slower at the moment: \(why.prefix(1).lowercased() + why.dropFirst()).").font(.callout).foregroundStyle(Ink.warn) }
                }
                Divider()
                if camera.busy { Text("Lens, format, audio and rotation are locked while recording.").foregroundStyle(Ink.muted) }
                HStack {
                    Button(camera.state?["armed"].bool == true ? "Turn camera off" : "Arm camera") { send(camera.state?["armed"].bool == true ? "DISARM" : "ARM") }.disabled(locked)
                    Button(camera.recState == .recording ? "Stop this camera" : "Record this camera") { Task { await record() } }.disabled(!online || ![.recording, .ready, .complete].contains(camera.recState))
                }
                TextField("Name", text: $name).textFieldStyle(.roundedBorder).disabled(locked).onSubmit { rename() }
                if camera.can("direct") {
                    Toggle("Send footage straight to this Mac", isOn: Binding(get: { camera.direct }, set: { on in Task { let o = await studio.setDirect(camera, on); note = o.ok ? "" : o.message ?? o.code ?? "The camera refused" } })).disabled(!online).accessibilityIdentifier("SendDirect")
                    Text("For a phone with little storage. Full quality in files of 15 seconds. Each one is sent at once and deleted from the phone when this computer has checked its copy. If the connection stops, the phone stores the footage until it is back. It comes first: other phones pause their copying when it falls behind.").font(.callout).foregroundStyle(Ink.muted)
                }
                Group {
                    Picker("Lens", selection: Binding(get: { camera.state?["lensId"].string ?? "" }, set: { send("SET_CAMERA", ["lensId": JSON($0)]) })) {
                        ForEach(camera.capabilities?["lenses"].array ?? [], id: \.["id"].string) { Text($0["name"].string ?? "Lens").tag($0["id"].string ?? "") }
                    }
                    Picker("Format", selection: Binding(get: { formats.first { $0.label == camera.format?.label } }, set: { if let f = $0 { send("SET_FORMAT", f.json(audio: audio)) } })) {
                        ForEach(formats, id: \.self) { Text("\($0.label), about \($0.bitrate / 1_000_000) Mb/s").tag(Optional($0)) }
                    }
                    if let f = camera.format {
                        Picker("Video quality", selection: Binding(get: { quality }, set: { send("SET_FORMAT", $0.applied(to: f).json(audio: audio)) })) {
                            ForEach(VideoQuality.allCases, id: \.self) { q in Text("\(q.label), \(String(format: "%.1f", Double(q.applied(to: f).bitrate) * 3600 / 8e9)) GB per hour").tag(q) }
                        }.accessibilityIdentifier("VideoQuality")
                    }
                    if controls["stabilisation"].bool == true { Toggle("Stabilise the picture", isOn: Binding(get: { look["stabilised"].bool == true }, set: { send("SET_STABILISATION", ["on": JSON($0)]) })).help("For a phone in the hand or on something that shakes. Leave it off on a stand: it crops the picture a little and uses power.") }
                    if let warning = camera.format.flatMap(Self.caution) { Text(warning).font(.callout).foregroundStyle(Ink.warn) }
                    Button("Use this format on all cameras") { if let f = camera.format { Task { await everywhere(f) } } }
                    Toggle("Scratch audio", isOn: Binding(get: { audio }, set: { if let f = camera.format { send("SET_FORMAT", f.json(audio: $0)) } })).disabled(camera.capabilities?["microphone"].bool != true)
                    if camera.can("segment-length"), let length = camera.state?["segmentSeconds"].int {
                        Picker("File length", selection: Binding(get: { length }, set: { send("SET_SEGMENT", ["seconds": JSON($0)]) })) { ForEach(Set([30, 60, 120, 300, length]).sorted(), id: \.self) { Text($0 < 60 ? "\($0) s" : "\($0 / 60) min").tag($0) } }
                            .disabled(camera.direct).help("If a phone loses power, only the file being written is lost.")
                    }
                    Picker("Extra rotation", selection: $turn) { ForEach([0, 90, 180, 270], id: \.self) { Text("\($0)°").tag($0) } }.onChange(of: turn) { _, d in send("SET_ORIENTATION", ["degrees": JSON(d)]) }
                }.disabled(locked)
                Divider()
                facts
                Button("Remove camera", role: .destructive) { Task {
                    if await prompter.ask("Remove \(camera.name)?", "The phone can no longer connect until you pair it again. Its recordings stay on the phone.", action: "Remove", destructive: true) { close(); await studio.unpair(camera) }
                } }
            }.padding(16)
        }
        .background(Ink.panel, in: RoundedRectangle(cornerRadius: 12))
        .onAppear { name = camera.name; studio.watch(camera, true); follow() }
        .onChange(of: camera.state) { follow() }
        .onDisappear { rename(); studio.watch(camera, false) }
    }

    static let previews = [("auto", "Automatic"), ("smooth", "Smoothest"), ("saver", "Save power")]
    private var quality: VideoQuality { camera.format.map(VideoQuality.of) ?? .standard }
    private var previewText: String {
        let r = camera.previewRate
        return r < 0.5 ? "no pictures" : "\(Int(r.rounded())) per second" + (camera.previewDelayMs.map { String(format: ", %.1f s behind", $0 / 1000) } ?? "")
    }

    /// Takes over what the phone reports, except while a slider is being moved.
    private func follow() {
        guard !sliding, sending == 0, let s = camera.state else { return }
        zoom = s["zoom"].double ?? 1
        ev = look["ev"].double ?? ev
        iso = look["iso"].double ?? iso
        if let us = look["shutterUs"].double, us > 0 { shutter = 1e6 / us }
        distance = look["focusDistance"].double ?? distance
        kelvin = look["temperature"].double ?? kelvin
    }

    private func zoomButtons(_ online: Bool) -> some View {
        HStack(spacing: 8) {
            ForEach(camera.zoomStops) { s in
                Button { send("SET_CAMERA", s.otherLens ? ["lensId": JSON(s.lensId), "zoom": JSON(s.zoom)] : ["zoom": JSON(s.zoom)]) } label: { Text(s.label).monospacedDigit().fontWeight(s.selected ? .bold : .regular).frame(minWidth: 30) }
                    .tint(s.selected ? Ink.ok : nil).buttonStyle(.bordered).disabled(!online || s.otherLens && camera.busy)
                    .help(s.otherLens && camera.busy ? "This phone cannot change lens while recording. Choose the lens that joins all cameras before the take, if the list has one." : "Zoom \(s.label)").accessibilityIdentifier("Zoom" + s.label)
            }
            Spacer(minLength: 0)
            if controls["torch"].bool == true {
                Toggle(isOn: Binding(get: { look["torch"].bool == true }, set: { send("SET_TORCH", ["on": JSON($0)]) })) { Label("Light", systemImage: look["torch"].bool == true ? "flashlight.on.fill" : "flashlight.off.fill") }.toggleStyle(.button).disabled(!online || !camera.armed).accessibilityIdentifier("Torch")
            }
        }
    }

    private func slider(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>, _ done: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 2) { Text(title).monospacedDigit(); Slider(value: value, in: range) { sliding = $0; if !$0 { done() } } }
            // The picture follows the slider: the next value goes out as soon as the phone has answered the last one.
            .onChange(of: value.wrappedValue) { if sliding, sending == 0 { done() } }
    }
    /// Shutter speeds and ISO are felt in steps of doubling, so their sliders move that way.
    private func stops(_ v: Binding<Double>) -> Binding<Double> { Binding(get: { log2(max(v.wrappedValue, 0.001)) }, set: { v.wrappedValue = pow(2, $0) }) }

    @ViewBuilder private func look(_ online: Bool) -> some View {
        let manualCamera = camera.can("manual-camera")
        Group {
            let low = lens["minZoom"].double ?? 1, top = lens["maxZoom"].double ?? 1
            if top > low { slider("Zoom \(String(format: "%.1f", zoom * camera.lensFactor))×", $zoom, low...top) { send("SET_CAMERA", ["zoom": JSON(zoom)]) } }

            let exposure = look["exposure"].string ?? "auto", dark = controls["evMin"].double ?? 0, bright = controls["evMax"].double ?? 0
            Picker("Exposure", selection: Binding(get: { exposure }, set: { expose($0) })) {
                Text("Automatic").tag("auto")
                if controls["exposureLock"].bool == true { Text("Locked").tag("locked") }
                if manualCamera, controls["isoMax"].double ?? 0 > 0 { Text("Manual").tag("manual") }
            }.accessibilityIdentifier("Exposure")
            if exposure == "manual", let isoLow = controls["isoMin"].double, let isoHigh = controls["isoMax"].double, let short = controls["shutterMinUs"].double, let long = controls["shutterMaxUs"].double, isoHigh > isoLow, long > short, short > 0 {
                slider("Shutter 1/\(Int(shutter.rounded())) s", stops($shutter), log2(1e6 / long)...log2(1e6 / short)) { expose("manual") }
                slider("ISO \(Int(iso.rounded()))", stops($iso), log2(isoLow)...log2(isoHigh)) { expose("manual") }
                Text("Lights that flicker or show bands: try 1/50 or 1/100 with 50 Hz mains, 1/60 or 1/120 with 60 Hz.").font(.callout).foregroundStyle(Ink.muted)
            } else if bright > dark {
                slider("Brightness \(String(format: "%+.1f", ev))", $ev, dark...bright) { expose(exposure) }
                if let i = look["iso"].double, let us = look["shutterUs"].double, us > 0 { Text("Now 1/\(Int((1e6 / us).rounded())) s, ISO \(Int(i))").font(.callout).foregroundStyle(Ink.muted) }
            }

            let focus = look["focus"].string ?? "auto"
            Picker("Focus", selection: Binding(get: { focus }, set: { send("SET_FOCUS", ["mode": JSON($0)]) })) {
                Text("Automatic").tag("auto")
                if focus == "point" { Text("On the point you clicked").tag("point") }
                if controls["focusLock"].bool == true { Text("Locked").tag("locked") }
                if controls["manualFocus"].bool == true { Text("Manual").tag("manual") }
            }.accessibilityIdentifier("Focus")
            if focus == "manual" { slider("Focus distance, near to far", $distance, 0...1) { send("SET_FOCUS", ["mode": "manual", "distance": JSON(distance)]) } }

            let balance = look["whiteBalance"].string ?? "auto", warmest = controls["temperatureMin"].double ?? 0, coldest = controls["temperatureMax"].double ?? 0
            let modes = controls["whiteBalance"].array.compactMap(\.string) + (coldest > 0 ? ["manual"] : [])
            if modes.count > 1 {
                Picker("White balance", selection: Binding(get: { balance }, set: { send("SET_WHITE_BALANCE", $0 == "manual" ? ["mode": "manual", "temperature": JSON(kelvin.rounded())] : ["mode": JSON($0)]) })) { ForEach(modes, id: \.self) { Text($0 == "auto" ? "Automatic" : $0.replacingOccurrences(of: "-", with: " ").capitalized).tag($0) } }
            }
            if balance == "manual", coldest > warmest { slider("Colour \(Int(kelvin.rounded())) K", $kelvin, warmest...coldest) { send("SET_WHITE_BALANCE", ["mode": "manual", "temperature": JSON(kelvin.rounded())]) } }
        }.disabled(!online)
    }

    private func expose(_ mode: String) {
        var a: JSON = ["mode": JSON(mode), "ev": JSON((ev * 10).rounded() / 10)]
        // Changing to manual keeps the values the camera uses now.
        if mode == "manual", look["exposure"].string == "manual" { a = a.with("iso", JSON(iso.rounded())).with("shutterUs", JSON((1e6 / shutter).rounded())) }
        send("SET_EXPOSURE", a)
    }

    static func caution(_ f: VideoFormat) -> String? {
        var parts: [String] = []
        if f.height >= 2160, f.fps > 30 { parts.append("4K60 heats the phone and needs about \(f.bitrate / 8 * 3600 / 1_000_000_000) GB per hour. Test it for a full set length before a show.") }
        if f.dynamicRange == "hlg" { parts.append("HDR needs an editor set to HLG; on ordinary screens it looks flat or too bright otherwise.") }
        if f.dynamicRange == "log" { parts.append("Log looks grey until you grade it.") }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    private var audio: Bool { camera.state?["format"]["audio"].bool == true }

    private var facts: some View {
        let h = camera.health ?? .null, clips = camera.manifests.values.reduce(0) { $0 + $1["clips"].array.count }
        let rows: [(String, String)] = [
            ("Phone", "\(camera.paired.model) (\(camera.paired.platform))"), ("Temperature", h["thermal"].string ?? "unknown"), ("Battery", h["battery"]["percent"].int.map { "\($0) %" } ?? "unknown"),
            ("Writing", h["writeBytesPerSec"].double.map { String(format: "%.1f Mb/s", $0 * 8 / 1e6) } ?? "idle"), ("Clock", camera.clock.map { String(format: "±%.1f ms", $0.uncertainty) } ?? "measuring"),
            ("Wi-Fi signal", h["network"]["rssi"].int.map { "\($0) dBm" } ?? "not reported"), ("Preview", previewText), ("Clips on phone", "\(clips)"), ("Dropped frames", "\(camera.state?["recording"]["dropped"].int ?? 0)"),
        ]
        return Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) { ForEach(rows, id: \.0) { r in GridRow { Text(r.0).foregroundStyle(Ink.muted); Text(r.1) } } }
    }

    private func send(_ action: String, _ args: JSON = [:]) { sending += 1; Task { let o = await studio.command(camera, action, args); sending -= 1; note = o.ok ? "" : o.message ?? o.code ?? "The camera refused" } }
    /// Applies one format to the group and says what every camera did. A camera that cannot do it keeps its own format.
    private func everywhere(_ f: VideoFormat) async {
        var lines: [String] = []
        for c in studio.cameras {
            let r = await studio.command(c, "SET_FORMAT", f.json(audio: audio && c.capabilities?["microphone"].bool == true))
            lines.append("\(c.name): " + (r.ok ? f.label : "unchanged, \(c.format?.label ?? "unknown"). \(r.message ?? r.code ?? "")"))
        }
        await prompter.tell("Format on all cameras", lines.joined(separator: "\n"))
    }
    private func focus(_ x: Double, _ y: Double) {
        guard controls["focusPoint"].bool == true else { note = "This lens has fixed focus."; return }
        send("SET_FOCUS", ["mode": "point", "x": JSON(min(max(x, 0), 1)), "y": JSON(min(max(y, 0), 1))])
    }
    private func rename() {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, n != camera.name, camera.connected, !camera.busy else { return }
        Task { let o = await studio.command(camera, "SET_NAME", ["name": JSON(n)]); if o.ok { studio.renamed(camera, n) } else { note = o.message ?? "" } }
    }
    private func record() async {
        if camera.recState == .recording {
            if await prompter.ask("Stop \(camera.name)?", "Other cameras keep recording.", action: "Stop", cancel: "Keep recording", destructive: true) { await studio.stop(only: [camera]) }
        } else {
            let s = await studio.record(studio.settings.lastSessionName, [camera])
            note = s.cameras.first { $0.deviceId == camera.deviceId && !$0.started }?.startMessage ?? ""
        }
    }
}

/// Lines at thirds, as in the camera app of a phone.
struct Thirds: View {
    var body: some View {
        GeometryReader { g in
            Path { p in for i in 1...2 { let x = g.size.width * CGFloat(i) / 3, y = g.size.height * CGFloat(i) / 3; p.move(to: .init(x: x, y: 0)); p.addLine(to: .init(x: x, y: g.size.height)); p.move(to: .init(x: 0, y: y)); p.addLine(to: .init(x: g.size.width, y: y)) } }.stroke(.white.opacity(0.35))
        }.allowsHitTesting(false)
    }
}

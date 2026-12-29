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
    @State private var exposureLocked = false
    @State private var focusLocked = false
    @State private var balance = "auto"
    @State private var turn = 0
    @State private var note = ""
    @Environment(\.openWindow) private var openWindow

    private var lens: JSON { camera.capabilities?["lenses"].array.first { $0["id"].string == camera.state?["lensId"].string } ?? .null }
    private var controls: JSON { camera.capabilities?["controls"] ?? .null }
    private var formats: [VideoFormat] {
        var out: [VideoFormat] = []
        for f in lens["formats"].array {
            let w = Int(f["width"].int ?? 0), h = Int(f["height"].int ?? 0), ranges = f["dynamicRanges"].array.compactMap(\.string)
            for r in f["fps"].array.compactMap(\.int) { for c in f["codecs"].array.compactMap(\.string) { for range in ranges.isEmpty ? ["sdr"] : ranges where range == "sdr" || c == "hevc" {
                let one = VideoFormat(width: w, height: h, fps: Int(r), codec: c, bitrate: VideoFormat.bitrate(width: w, height: h, fps: Int(r), codec: c), dynamicRange: range)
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
                    .overlay { GeometryReader { g in Color.clear.contentShape(Rectangle()).onTapGesture(coordinateSpace: .local) { p in focus(p.x / g.size.width, p.y / g.size.height) } } }
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                HStack { Text("Click the picture to focus there.").foregroundStyle(Ink.muted); Spacer(); Button("Open in window") { openWindow(id: "framing", value: camera.deviceId) } }
                Text(label.text).font(.headline).foregroundStyle(label.color)
                if !note.isEmpty { Text(note).foregroundStyle(Ink.warn) }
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
                    if let warning = camera.format.flatMap(Self.caution) { Text(warning).font(.callout).foregroundStyle(Ink.warn) }
                    Button("Use this format on all cameras") { if let f = camera.format { Task { await everywhere(f) } } }
                    Toggle("Scratch audio", isOn: Binding(get: { audio }, set: { if let f = camera.format { send("SET_FORMAT", f.json(audio: $0)) } })).disabled(camera.capabilities?["microphone"].bool != true)
                    if camera.can("segment-length"), let length = camera.state?["segmentSeconds"].int {
                        Picker("File length", selection: Binding(get: { length }, set: { send("SET_SEGMENT", ["seconds": JSON($0)]) })) { ForEach(Set([30, 60, 120, 300, length]).sorted(), id: \.self) { Text($0 < 60 ? "\($0) s" : "\($0 / 60) min").tag($0) } }
                            .disabled(camera.direct).help("If a phone loses power, only the file being written is lost.")
                    }
                    Picker("Extra rotation", selection: $turn) { ForEach([0, 90, 180, 270], id: \.self) { Text("\($0)°").tag($0) } }.onChange(of: turn) { _, d in send("SET_ORIENTATION", ["degrees": JSON(d)]) }
                }.disabled(locked)
                Group {
                    let top = lens["maxZoom"].double ?? 1
                    LabeledContent("Zoom \(zoom, format: .number.precision(.fractionLength(1)))×") { Slider(value: $zoom, in: 1...max(top, 1.01)) { if !$0 { send("SET_CAMERA", ["zoom": JSON(zoom)]) } } }.disabled(top <= 1)
                    let low = controls["evMin"].double ?? 0, high = controls["evMax"].double ?? 0
                    LabeledContent("Exposure \(ev, format: .number.precision(.fractionLength(1)).sign(strategy: .always()))") { Slider(value: $ev, in: low...max(high, low + 0.01)) { if !$0 { exposure() } } }.disabled(high <= low)
                    Toggle("Lock exposure", isOn: Binding(get: { exposureLocked }, set: { exposureLocked = $0; exposure() })).disabled(controls["exposureLock"].bool != true)
                    Toggle("Lock focus", isOn: Binding(get: { focusLocked }, set: { focusLocked = $0; send("SET_FOCUS", ["mode": $0 ? "locked" : "auto"]) })).disabled(controls["focusLock"].bool != true)
                    let modes = controls["whiteBalance"].array.compactMap(\.string)
                    Picker("White balance", selection: Binding(get: { balance }, set: { balance = $0; send("SET_WHITE_BALANCE", ["mode": JSON($0)]) })) { ForEach(modes, id: \.self) { Text($0.replacingOccurrences(of: "-", with: " ").capitalized).tag($0) } }.disabled(modes.count < 2)
                }.disabled(!online)
                Divider()
                facts
                Button("Remove camera", role: .destructive) { Task {
                    if await prompter.ask("Remove \(camera.name)?", "The phone can no longer connect until you pair it again. Its recordings stay on the phone.", action: "Remove", destructive: true) { close(); await studio.unpair(camera) }
                } }
            }.padding(16)
        }
        .background(Ink.panel, in: RoundedRectangle(cornerRadius: 12))
        .onAppear { name = camera.name; zoom = camera.state?["zoom"].double ?? 1; studio.watch(camera, true) }
        .onDisappear { rename(); studio.watch(camera, false) }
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
            ("Wi-Fi signal", h["network"]["rssi"].int.map { "\($0) dBm" } ?? "not reported"), ("Clips on phone", "\(clips)"), ("Dropped frames", "\(camera.state?["recording"]["dropped"].int ?? 0)"),
        ]
        return Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) { ForEach(rows, id: \.0) { r in GridRow { Text(r.0).foregroundStyle(Ink.muted); Text(r.1) } } }
    }

    private func send(_ action: String, _ args: JSON = [:]) { Task { let o = await studio.command(camera, action, args); note = o.ok ? "" : o.message ?? o.code ?? "The camera refused" } }
    /// Applies one format to the group and says what every camera did. A camera that cannot do it keeps its own format.
    private func everywhere(_ f: VideoFormat) async {
        var lines: [String] = []
        for c in studio.cameras {
            let r = await studio.command(c, "SET_FORMAT", f.json(audio: audio && c.capabilities?["microphone"].bool == true))
            lines.append("\(c.name): " + (r.ok ? f.label : "unchanged, \(c.format?.label ?? "unknown"). \(r.message ?? r.code ?? "")"))
        }
        await prompter.tell("Format on all cameras", lines.joined(separator: "\n"))
    }
    private func exposure() { send("SET_EXPOSURE", ["mode": exposureLocked ? "locked" : "auto", "ev": JSON((ev * 10).rounded() / 10)]) }
    private func focus(_ x: Double, _ y: Double) {
        guard controls["focusPoint"].bool == true else { note = "This lens has fixed focus."; return }
        focusLocked = false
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

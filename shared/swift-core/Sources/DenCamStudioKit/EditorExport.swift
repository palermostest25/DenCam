import DenCamCore
import Foundation

/// The evening as an editor sees it: one track per camera, the clean sound, and markers. All times are milliseconds from the start of the timeline.
public struct EditTimeline: Sendable {
    public struct Item: Sendable { public var path: String, name: String, start: Double, length: Double, width: Int, height: Int, fps: Int, range: String?, audio: Bool }
    public struct Track: Sendable { public var name: String, items: [Item] }
    public var name: String, fps: Int, width: Int, height: Int, tracks: [Track] = [], masters: [Item] = [], markers: [(at: Double, text: String)] = []

    /// A whole evening: its sets one after another, each on a full second. Finished files all begin with their set; separate files lie where they were recorded.
    public init?(_ name: String, sets: [SetPlan]) {
        let all = sets.flatMap { $0.tracks.flatMap(\.items) }
        guard let main = all.first else { return nil }
        self.name = name
        fps = Dictionary(grouping: all, by: \.fps).max { ($0.value.count, $0.key) < ($1.value.count, $1.key) }!.key
        (width, height) = (main.width, main.height)
        var at = 0.0
        for s in sets {
            func move(_ i: Item) -> Item { var i = i; i.start += at; return i }
            for t in s.tracks where !t.items.isEmpty {
                if let n = tracks.firstIndex(where: { $0.name == t.name }) { tracks[n].items += t.items.map(move) } else { tracks.append(Track(name: t.name, items: t.items.map(move))) }
            }
            masters += s.sounds.map(move)
            if sets.count > 1 { markers.append((at, s.title)) }
            markers += s.markers.map { ($0.at + at, $0.text) }
            at += (max(s.length, 1000) / 1000).rounded(.up) * 1000
        }
        fromZero()
    }
    public struct SetPlan: Sendable { public var title: String, length: Double, tracks: [Track], sounds: [Item], markers: [(at: Double, text: String)] }

    /// An editor's timeline cannot begin before zero.
    private mutating func fromZero() {
        let first = (tracks.flatMap(\.items) + masters).map(\.start).min()!
        for t in tracks.indices { for i in tracks[t].items.indices { tracks[t].items[i].start -= first } }
        for i in masters.indices { masters[i].start -= first }
        markers = markers.map { (max(0, $0.at - first), $0.text) }.sorted { $0.at < $1.at }
    }

    struct Placed { let item: Item, start: Int, length: Int }

    /// Whole frames. Neighbouring files stay joined: rounding never leaves a one-frame hole or an overlap.
    func placed(_ t: Track) -> [Placed] {
        var out: [Placed] = []
        for i in t.items.sorted(by: { $0.start < $1.start }) {
            var start = Int((i.start * Double(fps) / 1000).rounded())
            let length = max(1, Int(i.length * Double(fps) / 1000 + 0.01))
            if let p = out.last {
                let end = p.start + p.length
                if abs(start - end) == 1 { start = end } else if start < end { out[out.count - 1] = Placed(item: p.item, start: p.start, length: max(1, start - p.start)) }
            }
            out.append(Placed(item: i, start: start, length: length))
        }
        return out
    }
    var frames: Int { (tracks + masters.map { Track(name: "", items: [$0]) }).flatMap(placed).map { $0.start + $0.length }.max() ?? 1 }

    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
    static func url(_ path: String) -> String { escape(URL(fileURLWithPath: path).absoluteString) }

    // MARK: FCPXML

    /// `multicam` makes one Final Cut multicam clip. Otherwise each camera gets its own lane, which DaVinci Resolve reads too.
    public func fcpxml(multicam: Bool) -> String {
        func t(_ frames: Int) -> String { "\(frames)/\(fps)s" }
        func color(_ range: String?) -> String { range == "hlg" ? "9-18-9 (Rec. 2020 HLG)" : "1-1-1 (Rec. 709)" }
        var formats: [String] = [], resources: [String] = [], refs: [String: (asset: String, format: String)] = [:], next = 1
        func id() -> String { defer { next += 1 }; return "r\(next)" }
        func format(_ w: Int, _ h: Int, _ f: Int, _ range: String?) -> String {
            let body = "frameDuration=\"100/\(f * 100)s\" width=\"\(w)\" height=\"\(h)\" colorSpace=\"\(color(range))\"/>"
            if let i = formats.firstIndex(where: { $0.hasSuffix(body) }) { return formats[i].components(separatedBy: "\"")[1] }
            let new = id()
            formats.append("<format id=\"\(new)\" \(body)")
            return new
        }
        let sequence = format(width, height, fps, nil)
        for i in tracks.flatMap(\.items) {
            let f = format(i.width, i.height, i.fps, i.range), a = id()
            refs[i.path] = (a, f)
            resources.append("<asset id=\"\(a)\" name=\"\(Self.escape(i.name))\" start=\"0s\" duration=\"\(max(1, Int(i.length * Double(i.fps) / 1000 + 0.01)))/\(i.fps)s\" hasVideo=\"1\" format=\"\(f)\"\(i.audio ? " hasAudio=\"1\" audioSources=\"1\" audioChannels=\"1\" audioRate=\"48000\"" : "")><media-rep kind=\"original-media\" src=\"\(Self.url(i.path))\"/></asset>")
        }
        for m in masters where refs[m.path] == nil {
            let a = id()
            refs[m.path] = (a, "")
            resources.append("<asset id=\"\(a)\" name=\"\(m.name)\" start=\"0s\" duration=\"\(Int(m.length))/1000s\" hasAudio=\"1\" audioSources=\"1\" audioChannels=\"2\"><media-rep kind=\"original-media\" src=\"\(Self.url(m.path))\"/></asset>")
        }
        func clip(_ p: Placed, _ lane: Int?, sound: Bool) -> String {
            let r = refs[p.item.path]!
            return "<asset-clip ref=\"\(r.asset)\"\(lane.map { " lane=\"\($0)\"" } ?? "") offset=\"\(t(p.start))\" name=\"\(Self.escape(p.item.name))\" start=\"0s\" duration=\"\(t(p.length))\"\(r.format.isEmpty ? "" : " format=\"\(r.format)\"") tcFormat=\"NDF\" audioRole=\"\(sound ? "music" : "dialogue")\"/>"
        }
        let total = frames, marks = markers.map { "<marker start=\"\(t(min(total - 1, Int($0.at * Double(fps) / 1000))))\" duration=\"\(t(1))\" value=\"\(Self.escape($0.text))\"/>" }.joined(separator: "\n")
        let story: String
        if multicam {
            var angles: [String] = []
            for (n, track) in ((masters.isEmpty ? [] : [Track(name: "Clean sound", items: masters)]) + tracks).enumerated() {
                var at = 0, parts: [String] = []
                for p in placed(track) {
                    if p.start > at { parts.append("<gap name=\"Gap\" offset=\"\(t(at))\" start=\"0s\" duration=\"\(t(p.start - at))\"/>") }
                    parts.append(clip(p, nil, sound: p.item.width == 0))
                    at = p.start + p.length
                }
                angles.append("<mc-angle name=\"\(Self.escape(track.name))\" angleID=\"A\(n)\">\n\(parts.joined(separator: "\n"))\n</mc-angle>")
            }
            let media = id()
            resources.append("<media id=\"\(media)\" name=\"\(Self.escape(name))\"><multicam format=\"\(sequence)\" tcStart=\"0s\" tcFormat=\"NDF\">\n\(angles.joined(separator: "\n"))\n</multicam></media>")
            let sources = masters.isEmpty ? "<mc-source angleID=\"A0\" srcEnable=\"all\"/>" : "<mc-source angleID=\"A0\" srcEnable=\"audio\"/><mc-source angleID=\"A1\" srcEnable=\"video\"/>"
            story = "<mc-clip ref=\"\(media)\" offset=\"0s\" name=\"\(Self.escape(name))\" start=\"0s\" duration=\"\(t(total))\">\(sources)\n\(marks)</mc-clip>"
        } else {
            var parts = tracks.enumerated().flatMap { n, track in placed(track).map { clip($0, n + 1, sound: false) } }
            parts += placed(Track(name: "", items: masters)).map { clip($0, -1, sound: true) }
            story = "<gap name=\"Gap\" offset=\"0s\" start=\"0s\" duration=\"\(t(total))\">\n\(parts.joined(separator: "\n"))\n\(marks)</gap>"
        }
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE fcpxml>
        <fcpxml version="1.10">
        <resources>
        \((formats + resources).joined(separator: "\n"))
        </resources>
        <library><event name="\(Self.escape(name))"><project name="\(Self.escape(name))"><sequence format="\(sequence)" duration="\(t(total))" tcStart="0s" tcFormat="NDF" audioLayout="stereo" audioRate="48k"><spine>
        \(story)
        </spine></sequence></project></event></library>
        </fcpxml>

        """
    }

    // MARK: Final Cut Pro 7 XML, the format Premiere Pro imports

    public func premiere() -> String {
        var known: Set<String> = [], n = 0
        func rate(_ f: Int) -> String { "<rate><timebase>\(f)</timebase><ntsc>FALSE</ntsc></rate>" }
        func file(_ i: Item) -> String {
            let id = "file-\(DenCam.sha256(Data(i.path.utf8)).prefix(12))"
            guard known.insert(id).inserted else { return "<file id=\"\(id)\"/>" }
            let url = Self.url(i.path).replacingOccurrences(of: "file:///", with: "file://localhost/")
            return "<file id=\"\(id)\"><name>\(Self.escape((i.path as NSString).lastPathComponent))</name><pathurl>\(url)</pathurl>\(rate(i.fps))<duration>\(max(1, Int(i.length * Double(i.fps) / 1000 + 0.01)))</duration><media>"
                + (i.width > 0 ? "<video><samplecharacteristics><width>\(i.width)</width><height>\(i.height)</height></samplecharacteristics></video>" : "") + (i.audio ? "<audio><channelcount>\(i.width > 0 ? 1 : 2)</channelcount></audio>" : "") + "</media></file>"
        }
        func items(_ t: Track, _ kind: String) -> String {
            placed(t).map { p in
                n += 1
                return "<clipitem id=\"clip-\(n)\"><name>\(Self.escape(p.item.name))</name><duration>\(p.length)</duration>\(rate(fps))<start>\(p.start)</start><end>\(p.start + p.length)</end><in>0</in><out>\(p.length)</out>\(file(p.item))<sourcetrack><mediatype>\(kind)</mediatype><trackindex>1</trackindex></sourcetrack></clipitem>"
            }.joined(separator: "\n")
        }
        let video = tracks.map { "<track>\n\(items($0, "video"))\n</track>" }.joined(separator: "\n")
        let sound = (masters.isEmpty ? [] : [Track(name: "", items: masters)]) + tracks.map { Track(name: $0.name, items: $0.items.filter(\.audio)) }.filter { !$0.items.isEmpty }
        // The microphones are there for reference; only the clean sound is heard.
        let audio = sound.enumerated().map { i, t in "<track>\(!masters.isEmpty && i > 0 ? "<enabled>FALSE</enabled>" : "")\n\(items(t, "audio"))\n</track>" }.joined(separator: "\n")
        let marks = markers.map { "<marker><name>\(Self.escape($0.text))</name><in>\(Int($0.at * Double(fps) / 1000))</in><out>-1</out></marker>" }.joined(separator: "\n")
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE xmeml>
        <xmeml version="5">
        <sequence id="sequence-1"><name>\(Self.escape(name))</name><duration>\(frames)</duration>\(rate(fps))
        <media><video><format><samplecharacteristics>\(rate(fps))<width>\(width)</width><height>\(height)</height><pixelaspectratio>square</pixelaspectratio></samplecharacteristics></format>
        \(video)
        </video><audio>
        \(audio)
        </audio></media>
        \(marks)
        </sequence>
        </xmeml>

        """
    }
}

extension Studio {
    /// What the evening contains, set by set: the finished files where there are any, otherwise the separate ones.
    func plans(_ e: EventRecord) -> [EditTimeline.SetPlan] {
        sets(e).compactMap { g in
            let zero = g.first.zeroMs ?? 0
            func path(_ f: String) -> String? { (try? destination.resolve(e.folder, f)).flatMap { Storage.exists($0) ? $0.path : nil } }
            var tracks: [EditTimeline.Track] = [], marks: [(at: Double, text: String)] = [], sounds: [EditTimeline.Item] = []
            for c in g.cameras {
                var items: [EditTimeline.Item] = [], used: Set<String> = []
                for m in g.first.made ?? [] where m.deviceId == c.deviceId {
                    guard let p = path(m.file) else { continue }
                    used.formUnion(m.clips)
                    items.append(.init(path: p, name: c.name, start: 0, length: m.lengthMs, width: m.width, height: m.height, fps: m.fps, range: m.range, audio: m.audio))
                }
                for p in parts(g, c.deviceId) {
                    let k = p.clip, at = p.offsetMs - zero + Double(k.startPtsUs) / 1000, turned = k.rotation % 180 != 0
                    guard k.durationMs > 0, k.fps > 0 else { continue }
                    if Double(k.gapBeforeUs) > 1e6 / Double(k.fps) { marks.append((at, "\(c.name): \(k.gapBeforeUs / 1000) ms missing here")) }
                    if !used.contains(k.clipId), Storage.exists(p.url) { items.append(.init(path: p.url.path, name: "\(c.name) \(k.seq)", start: at, length: Double(k.durationMs), width: turned ? k.height : k.width, height: turned ? k.width : k.height, fps: k.fps, range: k.dynamicRange, audio: k.audioCodec != nil)) }
                }
                // Two files that begin together, after a change of picture size, each need a track.
                let own = items.filter { $0.start == 0 }, rest = items.filter { $0.start != 0 }
                tracks.append(.init(name: c.name, items: Array(own.prefix(1)) + rest))
                for (n, i) in own.dropFirst().enumerated() { tracks.append(.init(name: "\(c.name) (\(n + 2))", items: [i])) }
            }
            for m in g.sessions.flatMap({ $0.sounds ?? [] }).compactMap(\.made).prefix(1) { if let p = path(m.file) { sounds.append(.init(path: p, name: "Clean sound", start: 0, length: m.lengthMs, width: 0, height: 0, fps: 30, range: nil, audio: true)) } }
            for s in g.sessions { for q in s.cues ?? [] { marks.append((q - zero, "Sync flash")) } }
            return tracks.allSatisfy(\.items.isEmpty) ? nil : .init(title: title(g), length: max(length(g), tracks.flatMap(\.items).map { $0.start + $0.length }.max() ?? 0), tracks: tracks, sounds: sounds, markers: marks)
        }
    }

    /// Writes timeline files that point at the finished files. The footage is not touched and older edit files are kept.
    public func writeEditFiles(_ id: String) async -> (message: String, folder: URL?) {
        guard let e = events[id] else { return ("This event is gone.", nil) }
        let all = plans(e)
        guard let line = EditTimeline(e.name, sets: all) else { return ("No copied footage can be reached. Copy it first and connect the drive.", nil) }
        let folder = "\(e.folder)/Edit files/\(FileNames.date(Date(), "yyyy-MM-dd HH.mm.ss"))", destination = destination
        do {
            let out = try await background { () -> URL in
                let url = try destination.resolve(folder)
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                try Data(line.fcpxml(multicam: false).utf8).write(to: url.appendingPathComponent("DaVinci Resolve.fcpxml"))
                try Data(line.fcpxml(multicam: true).utf8).write(to: url.appendingPathComponent("Final Cut Pro.fcpxml"))
                try Data(line.premiere().utf8).write(to: url.appendingPathComponent("Premiere Pro.xml"))
                return url
            }
            update(event: id) { $0.editFolder = folder }
            let left = transfers.values.count { t in t.state != .verified && sets(e).contains { $0.sessions.contains { $0.id == t.sessionId } } }, silent = all.filter(\.sounds.isEmpty).map(\.title)
            return ("The files for DaVinci Resolve, Final Cut Pro and Premiere Pro are ready." + (left > 0 ? " \(left) clips are not copied yet and are missing from them." : "") + (silent.isEmpty ? "" : " Without clean sound: \(silent.joined(separator: ", "))."), out)
        } catch { return ("The files could not be written: \(error.localizedDescription)", nil) }
    }
}

import DenCamCore
import Foundation

/// The session as an editor sees it: one track per camera, the DJ recording, and markers. All times are milliseconds from the start of the timeline.
public struct EditTimeline: Sendable {
    public struct Item: Sendable { public var path: String, name: String, start: Double, length: Double, width: Int, height: Int, fps: Int, range: String?, audio: Bool }
    public struct Track: Sendable { public var name: String, items: [Item] }
    public var name: String, fps: Int, width: Int, height: Int, tracks: [Track] = [], master: Item?, markers: [(at: Double, text: String)] = []

    /// `files` maps clip IDs to verified copies. Nil when there is nothing to put on a timeline.
    public init?(_ s: SessionRecord, files: [String: String], master: (path: String, length: Double)?) {
        let used = s.cameras.compactMap { c -> (SessionCamera, [Clip])? in
            let clips = c.clips.filter { files[$0.clipId] != nil && $0.durationMs > 0 && $0.fps > 0 }
            return clips.isEmpty ? nil : (c, clips)
        }
        guard let main = used.first?.1.first else { return nil }
        // With the DJ recording aligned, its start is zero. Cameras without a match are placed by their measured start.
        let aligned = used.compactMap { c, _ in c.audioOffsetMs.map { $0 - (c.startOffsetMs ?? 0) } }
        let zero = master != nil && !aligned.isEmpty ? aligned.reduce(0, +) / Double(aligned.count) : 0
        name = s.name
        fps = Dictionary(grouping: used.flatMap(\.1), by: \.fps).max { ($0.value.count, $0.key) < ($1.value.count, $1.key) }!.key
        let upright = main.rotation % 180 != 0
        (width, height) = upright ? (main.height, main.width) : (main.width, main.height)
        for (c, clips) in used {
            let base = (master != nil ? c.audioOffsetMs : nil) ?? zero + (c.startOffsetMs ?? 0), speed = 1 + (master != nil ? c.audioDriftPpm ?? 0 : 0) / 1e6
            func at(_ k: Clip) -> Double { base + c.manualOffsetMs + Double(k.startPtsUs) / 1000 * speed }
            tracks.append(Track(name: c.name, items: clips.map { k in
                let turned = k.rotation % 180 != 0
                return Item(path: files[k.clipId]!, name: "\(c.name) \(k.seq)", start: at(k), length: Double(k.durationMs), width: turned ? k.height : k.width, height: turned ? k.width : k.height, fps: k.fps, range: k.dynamicRange, audio: k.audioCodec != nil)
            }))
            for k in clips where Double(k.gapBeforeUs) > 1e6 / Double(k.fps) { markers.append((at(k), "\(c.name): \(k.gapBeforeUs / 1000) ms missing before this file")) }
        }
        for q in s.cues ?? [] { markers.append((zero + q, "Sync flash")) }
        if let master { self.master = Item(path: master.path, name: "DJ recording", start: 0, length: master.length, width: 0, height: 0, fps: fps, range: nil, audio: true) }
        fromZero()
    }

    /// The part of the DJ recording that lies under the footage, in milliseconds from its beginning. Nil when they do not meet.
    func overlap() -> (from: Double, length: Double)? {
        guard let m = master else { return nil }
        let items = tracks.flatMap(\.items), from = max(items.map(\.start).min()!, m.start), to = min(items.map { $0.start + $0.length }.max()!, m.start + m.length)
        return to - from < 1000 ? nil : (from - m.start, to - from)
    }

    /// Puts the cut piece where the whole recording was. The timeline then begins with the footage.
    mutating func use(cut path: String, _ part: (from: Double, length: Double)) {
        master?.path = path
        master?.start += part.from
        master?.length = part.length
        fromZero()
    }

    /// An editor's timeline cannot begin before zero.
    private mutating func fromZero() {
        let first = min(tracks.flatMap(\.items).map(\.start).min()!, self.master?.start ?? .infinity)
        for t in tracks.indices { for i in tracks[t].items.indices { tracks[t].items[i].start -= first } }
        self.master?.start -= first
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
    var frames: Int { (tracks + (master.map { [Track(name: "", items: [$0])] } ?? [])).flatMap(placed).map { $0.start + $0.length }.max() ?? 1 }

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
        if let m = master {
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
            for (n, track) in ((master.map { [Track(name: "DJ recording", items: [$0])] } ?? []) + tracks).enumerated() {
                var at = 0, parts: [String] = []
                for p in placed(track) {
                    if p.start > at { parts.append("<gap name=\"Gap\" offset=\"\(t(at))\" start=\"0s\" duration=\"\(t(p.start - at))\"/>") }
                    parts.append(clip(p, nil, sound: p.item.path == master?.path))
                    at = p.start + p.length
                }
                angles.append("<mc-angle name=\"\(Self.escape(track.name))\" angleID=\"A\(n)\">\n\(parts.joined(separator: "\n"))\n</mc-angle>")
            }
            let media = id()
            resources.append("<media id=\"\(media)\" name=\"\(Self.escape(name))\"><multicam format=\"\(sequence)\" tcStart=\"0s\" tcFormat=\"NDF\">\n\(angles.joined(separator: "\n"))\n</multicam></media>")
            let sources = master == nil ? "<mc-source angleID=\"A0\" srcEnable=\"all\"/>" : "<mc-source angleID=\"A0\" srcEnable=\"audio\"/><mc-source angleID=\"A1\" srcEnable=\"video\"/>"
            story = "<mc-clip ref=\"\(media)\" offset=\"0s\" name=\"\(Self.escape(name))\" start=\"0s\" duration=\"\(t(total))\">\(sources)\n\(marks)</mc-clip>"
        } else {
            var parts = tracks.enumerated().flatMap { n, track in placed(track).map { clip($0, n + 1, sound: false) } }
            if let m = master { parts += placed(Track(name: "", items: [m])).map { clip($0, -1, sound: true) } }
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
        let sound = (master.map { [Track(name: "", items: [$0])] } ?? []) + tracks.map { Track(name: $0.name, items: $0.items.filter(\.audio)) }.filter { !$0.items.isEmpty }
        // The microphones are there for reference; only the DJ recording is heard.
        let audio = sound.enumerated().map { i, t in "<track>\(master != nil && i > 0 ? "<enabled>FALSE</enabled>" : "")\n\(items(t, "audio"))\n</track>" }.joined(separator: "\n")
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
    /// Writes timeline files that point at the verified copies. The footage itself is not touched and older exports are kept.
    /// `cut` writes a piece of the DJ recording (start and length in milliseconds) to a new file; it is used once an angle is lined up.
    public func exportForEditors(_ sid: String, master: (path: String, length: Double)?, cut: (@Sendable (Double, Double, URL) throws -> Void)? = nil) async -> (message: String, folder: URL?) {
        guard let s = sessions[sid] else { return ("Unknown session.", nil) }
        let mine = transfers.values.filter { $0.sessionId == sid }
        let files = Dictionary(uniqueKeysWithValues: mine.compactMap { t in t.state == .verified ? t.path.flatMap { FileManager.default.fileExists(atPath: $0) ? (t.clip.clipId, $0) : nil } : nil })
        guard let whole = EditTimeline(s, files: files, master: master) else { return ("No copied footage can be reached. Copy the clips first and connect the drive.", nil) }
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM-dd_HHmmss"
        let matched = s.cameras.contains { c in c.audioOffsetMs != nil && c.clips.contains { files[$0.clipId] != nil } }, part = matched ? whole.overlap() : nil
        let folder = "\(s.folder)/exports/\(stamp.string(from: Date()))", destination = destination
        do {
            let (out, isCut) = try await background { () -> (URL, Bool) in
                var line = whole, isCut = false
                let url = try destination.resolve(folder)
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                if let cut, let part {
                    let piece = url.appendingPathComponent("dj-recording-cut.wav")
                    do { try cut(part.from, part.length, piece); line.use(cut: piece.path, part); isCut = true } catch { try? FileManager.default.removeItem(at: piece) }
                }
                try Data(line.fcpxml(multicam: false).utf8).write(to: url.appendingPathComponent("resolve-timeline.fcpxml"))
                try Data(line.fcpxml(multicam: true).utf8).write(to: url.appendingPathComponent("final-cut-multicam.fcpxml"))
                try Data(line.premiere().utf8).write(to: url.appendingPathComponent("premiere.xml"))
                return (url, isCut)
            }
            let left = mine.count - files.count
            return ("Files for DaVinci Resolve, Final Cut Pro and Premiere Pro are ready." + (left > 0 ? " \(left) clips are not copied yet and are missing from them." : "") + (master == nil ? " There is no DJ recording in them." : isCut ? " The DJ recording is lined up and cut to the footage." : !matched ? " The DJ recording could not be lined up with any camera, so it lies at the start, uncut." : " The DJ recording is not cut."), out)
        } catch { return ("The files could not be written: \(error.localizedDescription)", nil) }
    }
}

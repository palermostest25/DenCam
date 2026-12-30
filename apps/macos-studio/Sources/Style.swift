import DenCamCore
import DenCamStudioKit
import SwiftUI

enum Ink {
    static let base = Color(red: 0.047, green: 0.055, blue: 0.067), panel = Color(red: 0.086, green: 0.098, blue: 0.118), line = Color(red: 0.165, green: 0.184, blue: 0.216)
    static let text = Color(red: 0.95, green: 0.957, blue: 0.969), muted = Color(red: 0.604, green: 0.639, blue: 0.686)
    static let rec = Color(red: 1, green: 0.263, blue: 0.22), ok = Color(red: 0.298, green: 0.816, blue: 0.541), warn = Color(red: 0.961, green: 0.722, blue: 0.239)
}

struct Panel<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 10) { content }.padding(16).frame(maxWidth: .infinity, alignment: .leading).background(Ink.panel, in: RoundedRectangle(cornerRadius: 12))
    }
}

struct Page<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) { Text(title).font(.title.weight(.semibold)).padding(.bottom, 4); content }.padding(24).frame(maxWidth: 1080, alignment: .leading).frame(maxWidth: .infinity)
        }.background(Ink.base)
    }
}

/// One question or message at a time, always answered by the operator.
struct Prompt: Identifiable {
    let id = UUID(), title: String, text: String
    var action: String?, cancel = "Cancel", destructive = false
    var answer: (Bool) -> Void = { _ in }
}

@MainActor @Observable final class Prompter {
    var current: Prompt?
    func ask(_ title: String, _ text: String, action: String, cancel: String = "Cancel", destructive: Bool = false) async -> Bool {
        await withCheckedContinuation { c in current = Prompt(title: title, text: text, action: action, cancel: cancel, destructive: destructive) { c.resume(returning: $0) } }
    }
    func tell(_ title: String, _ text: String) async { _ = await withCheckedContinuation { c in current = Prompt(title: title, text: text, cancel: "Close") { c.resume(returning: $0) } } }
    func finish(_ yes: Bool) { let p = current; current = nil; p?.answer(yes) }
}

struct PromptSheet: View {
    let prompt: Prompt
    @Environment(Prompter.self) private var prompter
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(prompt.title).font(.title3.weight(.semibold))
            ScrollView { Text(prompt.text).foregroundStyle(Ink.muted).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 320).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(prompt.cancel) { prompter.finish(false) }.keyboardShortcut(.cancelAction)
                if let a = prompt.action { Button(a) { prompter.finish(true) }.buttonStyle(.borderedProminent).tint(prompt.destructive ? Ink.rec : .accentColor).accessibilityIdentifier("ConfirmPrompt") }
            }
        }.padding(20).frame(width: 460).interactiveDismissDisabled()
    }
}

extension Camera {
    /// What a tile may claim right now. A silent camera is never shown as recording.
    func label(_ now: Int64) -> (text: String, color: Color) {
        if link(now) == .offline { return ("Offline", Ink.muted) }
        switch recState {
        case .recording: return ("REC " + Readable.clock(state?["recording"]["elapsedMs"].double ?? 0), Ink.rec)
        case .ready: return ("Ready", Ink.ok)
        case .complete: return ("Saved", Ink.ok)
        case .startPending: return ("Starting", Ink.warn)
        case .stopPending, .finalising: return ("Saving", Ink.warn)
        case .notArmed: return ("Not armed", Ink.muted)
        case .preview: return ("Starting camera", Ink.muted)
        case .preflightBlocked: return ("Needs attention", Ink.warn)
        case .interrupted: return ("Interrupted", Ink.rec)
        case .error: return ("Camera problem", Ink.rec)
        case nil: return ("Connecting", Ink.muted)
        }
    }
    var format: VideoFormat? { state.flatMap { VideoFormat($0["format"]) } }
    var healthLine: String {
        var parts = [paired.model]
        if let h = health {
            if let b = h["battery"]["percent"].int { parts.append("\(b) %" + (h["battery"]["charging"].bool == true ? " charging" : "")) }
            if let f = h["storage"]["freeBytes"].double { parts.append(Readable.size(f) + (h["estimatedMinutesRemaining"].int.map { ", ~" + Readable.minutes($0) + (direct ? " spare" : "") } ?? "")) }
            if ["serious", "critical"].contains(h["thermal"].string) { parts.append("hot") }
        }
        return parts.joined(separator: "   ")
    }
}

/// The newest frame a phone sent, turned upright.
struct LivePicture: View {
    let camera: Camera
    @State private var picture: (image: CGImage, rotation: Int)?
    @State private var decoding = false

    /// Pictures are unpacked off the main thread, one at a time, and always the newest.
    private func draw() {
        guard !decoding, let d = camera.preview else { return }
        decoding = true
        let count = camera.previewCount, rotation = camera.previewRotation
        Task {
            let image = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                guard let s = CGImageSourceCreateWithData(d as CFData, nil) else { return nil }
                return CGImageSourceCreateImageAtIndex(s, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
            }.value
            if let image { picture = (image, rotation) }
            decoding = false
            if camera.previewCount != count { draw() }
        }
    }

    var body: some View {
        GeometryReader { g in
            if let picture {
                let turned = picture.rotation % 180 != 0
                Image(decorative: picture.image, scale: 1).resizable().interpolation(.medium).aspectRatio(contentMode: .fit)
                    .frame(width: turned ? g.size.height : g.size.width, height: turned ? g.size.width : g.size.height)
                    .rotationEffect(.degrees(Double(picture.rotation))).position(x: g.size.width / 2, y: g.size.height / 2)
            } else { Text("No picture yet").foregroundStyle(Ink.muted).frame(maxWidth: .infinity, maxHeight: .infinity) }
        }.accessibilityHidden(true).onChange(of: camera.preview, initial: true) { draw() }
    }
}

extension Studio {
    var destinationText: String {
        let path = destination.folder?.path(percentEncoded: false) ?? ""
        return switch destinationStatus {
        case .notChosen: "Choose where to save footage"
        case .missing: "Not connected: \(path)"
        case .wrongDrive: "A different drive is at \(path)"
        case .notWritable: "Not writable: \(path)"
        case .lowSpace: "Nearly full: \(path), \(Readable.size(Double(destinationFree))) free"
        case .ready: "\(path), \(Readable.size(Double(destinationFree))) free"
        }
    }

    func pickDestination(_ prompter: Prompter) async {
        let p = NSOpenPanel()
        (p.canChooseDirectories, p.canChooseFiles, p.canCreateDirectories, p.prompt, p.message) = (true, false, true, "Save footage here", "Choose a folder or drive for footage. DenCam creates its own folder inside.")
        guard await p.begin() == .OK, let url = p.url else { return }
        do {
            try await chooseDestination(url)
            let kind = destination.fileSystem ?? ""
            if kind.contains("FAT"), !kind.localizedCaseInsensitiveContains("exfat") { await prompter.tell("This drive is FAT32", "Files on it cannot be larger than 4 GB. DenCam's segments stay below that, but APFS or exFAT is safer for footage.") }
        } catch { await prompter.tell("DenCam cannot write to this folder", error.localizedDescription) }
    }
}

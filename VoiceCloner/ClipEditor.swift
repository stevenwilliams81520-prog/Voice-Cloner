import SwiftUI
import AVFoundation
import CoreMedia
import UniformTypeIdentifiers
import AudioCommon

// MARK: - Loading the sound from audio or video

enum ClipError: LocalizedError {
    case noSound(String)
    var errorDescription: String? {
        switch self {
        case .noSound(let name): return "Couldn't find any sound in \(name). Try a WAV, MP3, M4A or a video with sound."
        }
    }
}

/// Reads the sound from any audio or video file (m4a, mp3, wav, mov, mp4…) as 24 kHz mono.
enum ClipAudio {
    static let sampleRate = 24000

    static func load(_ url: URL) throws -> [Float] {
        if let s = try? loadWithReader(url), !s.isEmpty { return s }
        do {
            let s = try AudioFileLoader.load(url: url, targetSampleRate: sampleRate)
            if !s.isEmpty { return s }
        } catch {}
        throw ClipError.noSound(url.lastPathComponent)
    }

    /// AVAssetReader also takes the soundtrack out of videos, and resamples + mixes to mono for us.
    private static func loadWithReader(_ url: URL) throws -> [Float] {
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .audio).first else { throw ClipError.noSound(url.lastPathComponent) }
        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Double(sampleRate),
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw ClipError.noSound(url.lastPathComponent) }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? ClipError.noSound(url.lastPathComponent) }
        var samples: [Float] = []
        while let buffer = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            guard length >= 4 else { continue }
            var chunk = [Float](repeating: 0, count: length / 4)
            chunk.withUnsafeMutableBytes { raw in
                if let base = raw.baseAddress {
                    _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: chunk.count * 4, destination: base)
                }
            }
            samples.append(contentsOf: chunk)
        }
        if reader.status == .failed { throw reader.error ?? ClipError.noSound(url.lastPathComponent) }
        return samples
    }

    /// Opens a file picked in Files (keeps access to it while reading).
    static func loadPicked(_ url: URL) throws -> [Float] {
        let ok = url.startAccessingSecurityScopedResource()
        defer { if ok { url.stopAccessingSecurityScopedResource() } }
        return try load(url)
    }

    /// 16-bit mono WAV in memory (for playing and sharing).
    static func wavData(_ s: ArraySlice<Float>, sampleRate: Int = ClipAudio.sampleRate) -> Data {
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        let bytes = UInt32(s.count * 2)
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + bytes); d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(UInt32(sampleRate)); u32(UInt32(sampleRate * 2)); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(bytes)
        var pcm = [Int16](repeating: 0, count: s.count)
        var i = 0
        for v in s { let c = v.isFinite ? max(-1, min(1, v)) : 0; pcm[i] = Int16(c < 0 ? c * 32768 : c * 32767); i += 1 }
        pcm.withUnsafeBytes { d.append(contentsOf: $0) }
        return d
    }

    /// Writes samples to a temporary WAV file and returns its URL.
    static func tempWAV(_ s: [Float], name: String = "edited") throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString.prefix(6)).wav")
        try wavData(s[...]).write(to: url)
        return url
    }
}

// MARK: - Sound clean-up (same maths as Audiobook Studio's clip editor)

enum ClipDSP {
    /// Short fades either side of a join so cuts don't click.
    static func smooth(_ s: inout [Float], at: Int, sampleRate: Int) {
        let n = min(sampleRate * 4 / 1000, at, s.count - at)
        guard n > 0 else { return }
        for i in 0..<n {
            let g = Float(i) / Float(n)
            s[at - 1 - i] *= g
            s[at + i] *= g
        }
    }

    static func join(_ a: ArraySlice<Float>, _ b: ArraySlice<Float>, sampleRate: Int) -> [Float] {
        var out = Array(a)
        out.append(contentsOf: b)
        smooth(&out, at: a.count, sampleRate: sampleRate)
        return out
    }

    /// Quietens everything between words (hum, hiss, breaths): a gentle noise gate.
    static func gate(_ s: [Float], sampleRate: Int, amount: Float = 0.06) -> [Float] {
        guard !s.isEmpty else { return s }
        let fr = max(1, sampleRate / 100)
        let n = (s.count + fr - 1) / fr
        var lv = [Float](repeating: 0, count: n)
        for f in 0..<n {
            let a = f * fr, b = min(s.count, a + fr)
            var t: Float = 0
            for i in a..<b { t += s[i] * s[i] }
            lv[f] = (t / Float(max(1, b - a))).squareRoot()
        }
        let sorted = lv.sorted()
        let floor = sorted[min(n - 1, n * 15 / 100)], peak = sorted[n - 1]
        let th = max(floor * 3, peak * 0.03, 0.002)
        var open = [Bool](repeating: false, count: n)
        let hold = 12
        for f in 0..<n where lv[f] > th {
            for k in max(0, f - 3)...min(n - 1, f + hold) { open[k] = true }
        }
        let att = 1 - exp(-1 / (Float(sampleRate) * 0.003)), rel = 1 - exp(-1 / (Float(sampleRate) * 0.04))
        var out = [Float](repeating: 0, count: s.count)
        var g: Float = 1
        for i in 0..<s.count {
            let target: Float = open[i / fr] ? 1 : amount
            g += (target - g) * (target > g ? att : rel)
            out[i] = s[i] * g
        }
        return out
    }

    /// Removes low rumble (traffic, wind, knocks) below about 80 Hz.
    static func highpass(_ s: [Float], sampleRate: Int, hz: Double = 80) -> [Float] {
        let w = 2 * Double.pi * hz / Double(sampleRate), cs = cos(w), al = sin(w) / (2 * 0.70710678), a0 = 1 + al
        let b0 = (1 + cs) / 2 / a0, b1 = -(1 + cs) / a0, b2 = b0, a1 = -2 * cs / a0, a2 = (1 - al) / a0
        var out = [Float](repeating: 0, count: s.count)
        var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
        for i in 0..<s.count {
            let x = Double(s[i])
            let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            out[i] = Float(y)
            x2 = x1; x1 = x; y2 = y1; y1 = y
        }
        return out
    }

    static func level(_ s: [Float]) -> [Float] {
        let peak = s.reduce(Float(0)) { max($0, abs($1)) }
        guard peak > 0 else { return s }
        let k = 0.95 / peak
        return s.map { $0 * k }
    }
}

// MARK: - Editor model

@MainActor
final class ClipEditModel: NSObject, ObservableObject, AVAudioPlayerDelegate {
    let sr = ClipAudio.sampleRate
    @Published private(set) var samples: [Float]
    @Published var selection: Range<Int>?
    @Published var playhead = 0
    @Published var viewStart = 0
    @Published var viewEnd = 1
    @Published private(set) var isPlaying = false
    @Published var flash: String?
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false
    @Published private(set) var hasClipboard = false
    private(set) var changed = false

    /// Shared between editor sessions, so a piece can be copied from one clip into another.
    static var clipboard: [Float]?
    private var undoStack: [(samples: [Float], sel: Range<Int>?, ph: Int)] = []
    private var redoStack: [(samples: [Float], sel: Range<Int>?, ph: Int)] = []
    private var player: AVAudioPlayer?
    private var timer: Timer?
    private var playFrom = 0
    private var playHome = 0

    init(samples: [Float]) {
        self.samples = samples.isEmpty ? [Float](repeating: 0, count: ClipAudio.sampleRate / 2) : samples
        super.init()
        viewEnd = self.samples.count
        hasClipboard = Self.clipboard != nil
    }

    var seconds: Double { Double(samples.count) / Double(sr) }
    func secs(_ n: Int) -> Double { Double(n) / Double(sr) }

    // view
    func setView(_ a: Double, _ b: Double) {
        let minSpan = Double(min(samples.count, sr / 5))
        let span = max(minSpan, min(Double(samples.count), b - a))
        let start = max(0, min(Double(samples.count) - span, a))
        viewStart = Int(start)
        viewEnd = max(viewStart + 1, Int(start + span))
    }
    func zoom(_ f: Double) {
        let c: Double
        if let s = selection { c = Double(s.lowerBound + s.upperBound) / 2 }
        else if playhead >= viewStart && playhead <= viewEnd { c = Double(playhead) }
        else { c = Double(viewStart + viewEnd) / 2 }
        let span = Double(viewEnd - viewStart) * f
        setView(c - span / 2, c + span / 2)
    }
    func fit() { setView(0, Double(samples.count)) }

    // editing
    private func push() {
        undoStack.append((samples, selection, playhead))
        if undoStack.count > 30 { undoStack.removeFirst() }
        redoStack.removeAll()
        changed = true
        canUndo = true; canRedo = false
    }
    private func set(_ s: [Float], sel: Range<Int>?, ph: Int? = nil) {
        samples = s
        selection = sel.map { r in max(0, min(r.lowerBound, s.count))..<max(0, min(r.upperBound, s.count)) }
        playhead = max(0, min(s.count, ph ?? playhead))
        if viewEnd > s.count || viewEnd - viewStart < 1 { fit() } else { setView(Double(viewStart), Double(viewEnd)) }
    }
    private var range: Range<Int> { selection ?? 0..<samples.count }

    func delete() {
        guard let s = selection else { return }
        push()
        set(ClipDSP.join(samples[..<s.lowerBound], samples[s.upperBound...], sampleRate: sr), sel: nil, ph: s.lowerBound)
    }
    func silence() {
        guard let s = selection else { return }
        push()
        var n = samples
        for i in s { n[i] = 0 }
        ClipDSP.smooth(&n, at: s.lowerBound, sampleRate: sr)
        ClipDSP.smooth(&n, at: s.upperBound, sampleRate: sr)
        set(n, sel: s)
    }
    func keepOnly() {
        guard let s = selection else { return }
        push()
        set(Array(samples[s]), sel: nil, ph: 0)
        fit()
    }
    func copy() {
        guard let s = selection else { return }
        Self.clipboard = Array(samples[s]); hasClipboard = true
        say(String(format: "Copied %.1f s", secs(s.count)))
    }
    func cut() {
        guard let s = selection else { return }
        Self.clipboard = Array(samples[s]); hasClipboard = true
        delete()
        say("Cut. Tap where it should go, then Paste.")
    }
    func paste() {
        guard let c = Self.clipboard else { return }
        insert(c, at: playhead, replacingSelection: true)
    }
    func insert(_ x: [Float], at: Int, replacingSelection: Bool = false) {
        guard !x.isEmpty else { return }
        push()
        let a = replacingSelection ? (selection?.lowerBound ?? at) : at
        let b = replacingSelection ? (selection?.upperBound ?? at) : at
        let first = ClipDSP.join(samples[..<a], x[...], sampleRate: sr)
        let all = ClipDSP.join(first[...], samples[b...], sampleRate: sr)
        set(all, sel: a..<(a + x.count), ph: a)
        if a < viewStart || a + x.count > viewEnd { setView(Double(a - sr), Double(a + x.count + sr)) }
    }
    private func applyFx(_ fn: ([Float]) -> [Float]) {
        let r = range
        push()
        var n = samples
        let done = fn(Array(samples[r]))
        n.replaceSubrange(r, with: done)
        if r.lowerBound > 0 { ClipDSP.smooth(&n, at: r.lowerBound, sampleRate: sr) }
        if r.upperBound < n.count { ClipDSP.smooth(&n, at: r.upperBound, sampleRate: sr) }
        set(n, sel: selection)
    }
    func quieten() { applyFx { ClipDSP.gate($0, sampleRate: sr) }; say("Background quietened") }
    func rumble() { applyFx { ClipDSP.highpass($0, sampleRate: sr) }; say("Low rumble removed") }
    func level() { push(); set(ClipDSP.level(samples), sel: selection); say("Volume levelled") }
    func undo() {
        guard let u = undoStack.popLast() else { return }
        redoStack.append((samples, selection, playhead))
        set(u.samples, sel: u.sel, ph: u.ph)
        canUndo = !undoStack.isEmpty; canRedo = true
    }
    func redo() {
        guard let r = redoStack.popLast() else { return }
        undoStack.append((samples, selection, playhead))
        set(r.samples, sel: r.sel, ph: r.ph)
        canUndo = true; canRedo = !redoStack.isEmpty
    }

    // playback
    func togglePlay() { isPlaying ? stop() : play() }
    func play() {
        var a = selection?.lowerBound ?? playhead
        var b = selection?.upperBound ?? samples.count
        if b - a < sr / 20 { a = 0; b = samples.count }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback)
            try AVAudioSession.sharedInstance().setActive(true)
            let p = try AVAudioPlayer(data: ClipAudio.wavData(samples[a..<b], sampleRate: sr))
            p.delegate = self
            p.play()
            player = p
            playFrom = a
            playHome = selection == nil ? playhead : a
            isPlaying = true
            timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.tick() }
            }
        } catch { stop() }
    }
    private func tick() {
        guard let p = player, isPlaying else { return }
        playhead = min(samples.count, playFrom + Int(p.currentTime * Double(sr)))
        if playhead > viewEnd || playhead < viewStart {
            let span = Double(viewEnd - viewStart)
            setView(Double(playhead) - span * 0.1, Double(playhead) + span * 0.9)
        }
    }
    func stop() {
        timer?.invalidate(); timer = nil
        player?.stop(); player = nil
        if isPlaying { playhead = playHome }
        isPlaying = false
    }
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.stop() }
    }

    func say(_ s: String) {
        flash = s
        let now = s
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_400_000_000)
            if self?.flash == now { self?.flash = nil }
        }
    }
}

// MARK: - Waveform

private struct WaveformShape: View {
    let samples: [Float]
    let from: Int
    let to: Int
    var selection: Range<Int>? = nil
    var playhead: Int? = nil
    var ticks = false

    var body: some View {
        Canvas { ctx, size in
            let w = Int(size.width), h = size.height, mid = h / 2
            guard w > 0, to > from, !samples.isEmpty else { return }
            let spp = Double(to - from) / Double(w)
            func x(_ s: Int) -> CGFloat { CGFloat(Double(s - from) / spp) }
            if let sel = selection {
                ctx.fill(Path(CGRect(x: x(sel.lowerBound), y: 0, width: max(2, x(sel.upperBound) - x(sel.lowerBound)), height: h)),
                         with: .color(.accentColor.opacity(0.18)))
            }
            var peak: Float = 0.02
            let probe = samples.count > 2_000_000 ? 2_000_000 : samples.count
            for i in stride(from: 0, to: probe, by: 8) { peak = max(peak, abs(samples[i])) }
            let stepIn = max(1, Int(spp / 48))
            var path = Path()
            for px in 0..<w {
                let a = from + Int(Double(px) * spp)
                if a >= samples.count { break }
                let b = min(samples.count, max(a + 1, from + Int(Double(px + 1) * spp)))
                var lo: Float = 0, hi: Float = 0
                var i = a
                while i < b { let v = samples[i]; if v < lo { lo = v }; if v > hi { hi = v }; i += stepIn }
                let y1 = mid - CGFloat(hi / peak) * mid * 0.92, y2 = mid - CGFloat(lo / peak) * mid * 0.92
                path.addRect(CGRect(x: CGFloat(px), y: y1, width: 1, height: max(1, y2 - y1)))
            }
            ctx.fill(path, with: .color(.primary))
            if let sel = selection {
                for edge in [sel.lowerBound, sel.upperBound] {
                    ctx.fill(Path(CGRect(x: x(edge) - 1, y: 0, width: 3, height: h)), with: .color(.accentColor))
                }
            }
            if ticks {
                let span = Double(to - from) / 24000
                let steps: [Double] = [0.1, 0.25, 0.5, 1, 2, 5, 10, 30, 60, 120, 300]
                let st = steps.first { span / $0 <= 6 } ?? 600
                var t = (Double(from) / 24000 / st).rounded(.up) * st
                while t * 24000 < Double(to) {
                    let px = x(Int(t * 24000))
                    ctx.fill(Path(CGRect(x: px, y: h - 6, width: 1, height: 6)), with: .color(.secondary))
                    ctx.draw(Text(Self.fmt(t)).font(.caption2).foregroundColor(.secondary),
                             at: CGPoint(x: px + 3, y: h - 10), anchor: .leading)
                    t += st
                }
            }
            if let ph = playhead {
                ctx.fill(Path(CGRect(x: x(ph) - 1, y: 0, width: 2, height: h)), with: .color(.red))
            }
        }
    }

    static func fmt(_ t: Double) -> String {
        t < 60 ? String(format: "%.1fs", t) : String(format: "%d:%04.1f", Int(t) / 60, t.truncatingRemainder(dividingBy: 60))
    }
}

/// A small static picture of a clip, for lists and previews.
struct ClipPreview: View {
    let samples: [Float]
    var body: some View {
        WaveformShape(samples: samples, from: 0, to: max(1, samples.count))
            .frame(height: 70)
            .background(Color(.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

// MARK: - Editor screen

/// Full-screen editor: select on the waveform, then Delete / Silence / Keep only / Cut / Copy / Paste,
/// stitch in more files or recordings, quieten background noise, remove rumble, level, undo / redo.
struct ClipEditorView: View {
    let title: String
    let doneTitle: String
    let onDone: ([Float]) -> Void
    @StateObject private var model: ClipEditModel
    @StateObject private var recorder = Recorder()
    @Environment(\.dismiss) private var dismiss
    @State private var picking = false
    @State private var addAtEnd = false
    @State private var confirmCancel = false
    @State private var drag: DragState?

    private enum DragState { case edge(lower: Bool), select(anchor: Int, moved: Bool) }

    init(samples: [Float], title: String, doneTitle: String = "Use this", onDone: @escaping ([Float]) -> Void) {
        _model = StateObject(wrappedValue: ClipEditModel(samples: samples))
        self.title = title
        self.doneTitle = doneTitle
        self.onDone = onDone
    }

    private static let recordURL = FileManager.default.temporaryDirectory.appendingPathComponent("editor_recording.wav")

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("Length ").foregroundColor(.secondary) + Text(String(format: "%.1f s", model.seconds)).bold()
                        Spacer()
                        if let s = model.selection {
                            Text(String(format: "Selected %.1f s", model.secs(s.count))).foregroundStyle(.secondary)
                        } else {
                            Text(String(format: "Playhead %.1f s", model.secs(model.playhead))).foregroundStyle(.secondary)
                        }
                    }
                    .font(.footnote).monospacedDigit()

                    mainWave
                    overview

                    HStack(spacing: 10) {
                        Button { model.togglePlay() } label: {
                            Label(model.isPlaying ? "Stop" : "Play", systemImage: model.isPlaying ? "stop.fill" : "play.fill")
                                .frame(minWidth: 80)
                        }
                        .buttonStyle(.borderedProminent)
                        Button { model.stop(); model.selection = nil; model.playhead = 0 } label: { Image(systemName: "backward.end.fill") }
                            .buttonStyle(.bordered)
                        Spacer()
                        Button { model.zoom(2) } label: { Image(systemName: "minus.magnifyingglass") }.buttonStyle(.bordered)
                        Button { model.zoom(0.5) } label: { Image(systemName: "plus.magnifyingglass") }.buttonStyle(.bordered)
                        Button("Fit") { model.fit() }.buttonStyle(.bordered)
                    }

                    section("Edit the selection")
                    grid([
                        ("Delete", "scissors", model.selection != nil, model.delete),
                        ("Silence", "speaker.slash", model.selection != nil, model.silence),
                        ("Keep only this", "crop", model.selection != nil, model.keepOnly),
                        ("Paste", "doc.on.clipboard", model.hasClipboard, model.paste),
                        ("Cut", "scissors.badge.ellipsis", model.selection != nil, model.cut),
                        ("Copy", "doc.on.doc", model.selection != nil, model.copy),
                        ("Undo", "arrow.uturn.backward", model.canUndo, model.undo),
                        ("Redo", "arrow.uturn.forward", model.canRedo, model.redo),
                    ])

                    section("Stitch in more audio")
                    grid([
                        ("Add a file at the playhead", "plus.rectangle.on.folder", true, { model.stop(); addAtEnd = false; picking = true }),
                        ("Add a file at the end", "text.append", true, { model.stop(); addAtEnd = true; picking = true }),
                        ("Record at the playhead", "mic.fill", true, { model.stop(); recorder.start(to: Self.recordURL) }),
                    ])

                    section("Remove unwanted sounds")
                    grid([
                        ("Quieten background", "waveform.path.badge.minus", true, model.quieten),
                        ("Remove rumble", "line.3.horizontal.decrease", true, model.rumble),
                        ("Level volume", "dial.medium", true, model.level),
                    ])

                    Text("Drag across the waveform to select, tap to move the playhead, and drag the edges of a selection to adjust it. **Delete** removes a cough, click or wrong word and closes the gap; **Silence** mutes it and keeps the timing. Quieten background and Remove rumble work on the selection, or the whole clip if nothing is selected. For a voice, keep 5–15 seconds of clear speech.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .padding()
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        model.stop()
                        if model.changed { confirmCancel = true } else { dismiss() }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(doneTitle) {
                        model.stop()
                        guard model.samples.count >= model.sr * 3 / 10 else { model.say("The clip is too short. Undo, or add some audio."); return }
                        onDone(model.samples)
                        dismiss()
                    }
                    .bold()
                }
            }
            .overlay(alignment: .top) {
                if let f = model.flash {
                    Text(f).font(.footnote.bold()).padding(.horizontal, 14).padding(.vertical, 9)
                        .background(.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 10))
                        .foregroundStyle(.white).padding(.top, 6)
                }
            }
            .overlay { if recorder.isRecording { recordingOverlay } }
            .confirmationDialog("Discard your changes?", isPresented: $confirmCancel, titleVisibility: .visible) {
                Button("Discard", role: .destructive) { dismiss() }
            } message: { Text("The clip goes back to how it was.") }
            .alert("Microphone access is off", isPresented: $recorder.permissionDenied) {
                Button("OK", role: .cancel) {}
            } message: { Text("Turn it on in Settings > Privacy & Security > Microphone > Voice Cloner.") }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.audio, .movie]) { result in
                guard case .success(let url) = result else { return }
                do {
                    let x = try ClipAudio.loadPicked(url)
                    model.insert(x, at: addAtEnd ? model.samples.count : model.playhead)
                    model.say(String(format: "Added %.1f s", Double(x.count) / Double(model.sr)))
                } catch { model.say(error.localizedDescription) }
            }
            .onDisappear { model.stop() }
        }
    }

    private var mainWave: some View {
        GeometryReader { geo in
            WaveformShape(samples: model.samples, from: model.viewStart, to: model.viewEnd,
                          selection: model.selection, playhead: model.playhead, ticks: true)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                    model.stop()
                    let w = max(1, geo.size.width)
                    let span = Double(model.viewEnd - model.viewStart)
                    func at(_ x: CGFloat) -> Int { model.viewStart + Int(max(0, min(1, Double(x / w))) * span) }
                    let s = at(g.location.x)
                    if drag == nil {
                        let start = at(g.startLocation.x), near = Int(16 / Double(w) * span)
                        if let sel = model.selection, abs(start - sel.lowerBound) < near { drag = .edge(lower: true) }
                        else if let sel = model.selection, abs(start - sel.upperBound) < near { drag = .edge(lower: false) }
                        else { drag = .select(anchor: start, moved: false) }
                    }
                    switch drag {
                    case .edge(let lower)?:
                        guard let sel = model.selection else { return }
                        var a = lower ? s : sel.lowerBound, b = lower ? sel.upperBound : s
                        if a > b { swap(&a, &b); drag = .edge(lower: !lower) }
                        model.selection = a..<b
                    case .select(let anchor, let moved)?:
                        let isMoved = moved || abs(g.translation.width) > 5
                        drag = .select(anchor: anchor, moved: isMoved)
                        if isMoved { model.selection = min(anchor, s)..<max(anchor, s); model.playhead = min(anchor, s) }
                    case nil: break
                    }
                }.onEnded { g in
                    if case .select(_, let moved)? = drag, !moved {
                        let w = max(1, geo.size.width)
                        model.playhead = model.viewStart + Int(max(0, min(1, Double(g.location.x / w))) * Double(model.viewEnd - model.viewStart))
                        model.selection = nil
                    }
                    if let sel = model.selection, sel.count < model.sr / 50 { model.selection = nil }
                    if let sel = model.selection { model.playhead = sel.lowerBound }
                    drag = nil
                })
        }
        .frame(height: 220)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private var overview: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                WaveformShape(samples: model.samples, from: 0, to: max(1, model.samples.count), selection: model.selection)
                if model.viewEnd - model.viewStart < model.samples.count {
                    let total = CGFloat(max(1, model.samples.count))
                    RoundedRectangle(cornerRadius: 6).stroke(Color.accentColor, lineWidth: 2)
                        .frame(width: max(4, geo.size.width * CGFloat(model.viewEnd - model.viewStart) / total))
                        .offset(x: geo.size.width * CGFloat(model.viewStart) / total)
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                guard model.viewEnd - model.viewStart < model.samples.count else { return }
                let c = Double(g.location.x / max(1, geo.size.width)) * Double(model.samples.count)
                let span = Double(model.viewEnd - model.viewStart)
                model.setView(c - span / 2, c + span / 2)
            })
        }
        .frame(height: 36)
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var recordingOverlay: some View {
        ZStack {
            Color.black.opacity(0.45).ignoresSafeArea()
            VStack(spacing: 14) {
                Text("Recording…").font(.title3.bold())
                Text(String(format: "%.0f s · it goes in at %.1f s", recorder.elapsed, model.secs(model.playhead)))
                    .monospacedDigit().foregroundStyle(.secondary)
                ProgressView(value: Double(recorder.level)).tint(.red)
                HStack {
                    Button("Cancel") { recorder.stop(); recorder.discard() }.buttonStyle(.bordered)
                    Button {
                        recorder.stop()
                        if let url = recorder.lastRecording, let x = try? ClipAudio.load(url) {
                            model.insert(x, at: model.playhead)
                            model.say(String(format: "Added %.1f s", Double(x.count) / Double(model.sr)))
                        }
                        recorder.discard()
                    } label: { Label("Stop and add", systemImage: "stop.fill") }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(20)
            .frame(maxWidth: 360)
            .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 18))
            .padding()
        }
    }

    private func section(_ t: String) -> some View {
        Text(t).font(.footnote.bold()).foregroundStyle(.secondary).padding(.top, 6)
    }

    private func grid(_ items: [(String, String, Bool, @MainActor () -> Void)]) -> some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
            ForEach(items.indices, id: \.self) { i in
                let item = items[i]
                Button(action: item.3) {
                    Label(item.0, systemImage: item.1)
                        .font(.subheadline)
                        .frame(maxWidth: .infinity, minHeight: 34)
                }
                .buttonStyle(.bordered)
                .disabled(!item.2)
            }
        }
    }
}

/// Something to edit, shown with .fullScreenCover(item:).
struct EditRequest: Identifiable {
    enum Purpose { case take, part(Int), imported, voice(Voice), workspace }
    let id = UUID()
    let samples: [Float]
    let title: String
    let doneTitle: String
    let purpose: Purpose
}

/// UIKit share sheet (for files made on demand, such as an .abvoice).
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

struct ShareItem: Identifiable { let id = UUID(); let urls: [URL] }

import SwiftUI
import UniformTypeIdentifiers
import AudioCommon

/// The "Audio to .abvoice" converter, built into Voice Cloner.
/// Open any audio or video file (or an existing .abvoice), trim it, tidy it up, add its exact
/// words, name and language, then save it as a voice in My Voice and/or as an .abvoice file.
struct ConverterView: View {
    @EnvironmentObject var voices: VoiceStore
    @EnvironmentObject var player: Player

    private let sr = VoiceStore.sampleRate

    // the recording
    @State private var source: [Float] = []
    @State private var fileName = ""
    @State private var peaks: [Float] = []
    @State private var start: Double = 0      // seconds
    @State private var end: Double = 0        // seconds
    @State private var tidy = true
    @State private var outSeconds: Double = 0

    // about the voice
    @State private var native = false
    @State private var name = "Steven"
    @State private var language = "cy"
    @State private var transcript = ""
    @State private var model = "omnivoice"

    @State private var importing = false
    @State private var busy = false
    @State private var error: String?
    @State private var savedTitle = ""
    @State private var savedMessage: String?
    @State private var lastFile: URL?
    @FocusState private var typing: Bool

    private var duration: Double { Double(source.count) / Double(sr) }
    private var label: String { LanguageLabel.of(language) }
    private var chatterboxOK: Bool { Language.chatterbox.contains { $0.code == language } }

    var body: some View {
        NavigationStack {
            Form {
                recordingSection
                if !source.isEmpty {
                    trimSection
                    aboutSection
                    saveSection
                }
                if let error {
                    Section { Text(error).foregroundStyle(.red) }
                }
            }
            .navigationTitle("Convert")
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { typing = false }
                }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.audio, .movie, .item]) { result in
                guard case .success(let url) = result else { return }
                Task { await open(url) }
            }
            .alert(savedTitle, isPresented: Binding(get: { savedMessage != nil }, set: { if !$0 { savedMessage = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(savedMessage ?? "")
            }
            .onChange(of: language) { _, _ in if !chatterboxOK { model = "omnivoice" } }
        }
    }

    // MARK: Sections

    private var recordingSection: some View {
        Section {
            Button {
                importing = true
            } label: {
                Label(source.isEmpty ? "Choose an audio or video file…" : "Choose a different file…",
                      systemImage: "waveform.badge.plus")
            }
            .disabled(busy)
            if busy { ProgressView("Reading the file…") }
            if !fileName.isEmpty {
                Text(String(format: "%@ · %.1f s", fileName, duration)).font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text("1 · Recording")
        } footer: {
            Text("WAV, MP3, M4A, AAC, FLAC, MP4, MOV and more, or an .abvoice file to edit it. Nothing is uploaded; it all happens on this iPhone.")
        }
    }

    private var trimSection: some View {
        Section {
            WaveformView(peaks: peaks, start: duration > 0 ? start / duration : 0,
                         end: duration > 0 ? end / duration : 1)
                .frame(height: 90)
                .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
            VStack(alignment: .leading, spacing: 2) {
                Text(String(format: "Start %.1f s", start)).font(.footnote).monospacedDigit()
                Slider(value: $start, in: 0...max(duration, 0.1), onEditingChanged: { if !$0 { clampAndRefresh(movedStart: true) } })
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(String(format: "End %.1f s", end)).font(.footnote).monospacedDigit()
                Slider(value: $end, in: 0...max(duration, 0.1), onEditingChanged: { if !$0 { clampAndRefresh(movedStart: false) } })
            }
            Toggle("Tidy up like My Voice", isOn: $tidy)
                .onChange(of: tidy) { _, _ in refreshOutput() }
            HStack {
                Button {
                    playOutput()
                } label: {
                    Label(player.playingURL == previewURL ? "Stop" : "Play", systemImage: player.playingURL == previewURL ? "stop.circle" : "play.circle")
                }
                .buttonStyle(.borderless)
                Spacer()
                Text(String(format: "%.1f s of speech", outSeconds)).monospacedDigit()
                    .foregroundStyle(lengthOK ? Color.green : Color.red)
            }
            Text(verdict).font(.footnote).foregroundStyle(.secondary)
        } header: {
            Text("2 · Trim and tidy")
        } footer: {
            Text("Drag Start and End to keep just the part you want. Tidy up trims silence at the ends, shortens long pauses and levels the volume.")
        }
    }

    private var aboutSection: some View {
        Section {
            Picker("This clip is", selection: $native) {
                Text("My voice").tag(false)
                Text("Native speaker").tag(true)
            }
            .pickerStyle(.segmented)
            TextField(native ? "Speaker's name" : "Voice name", text: $name)
            Picker("Language spoken", selection: $language) {
                ForEach(Language.omnivoice) { Text($0.name).tag($0.code) }
            }
            .pickerStyle(.navigationLink)
            if !native {
                Picker("Model", selection: $model) {
                    Text("OmniVoice").tag("omnivoice")
                    if chatterboxOK { Text("Chatterbox").tag("chatterbox") }
                }
            }
            TextField("Exactly what's said, word for word", text: $transcript, axis: .vertical)
                .lineLimit(3...8)
                .focused($typing)
            TranscribeButton(audio: { output() }, text: $transcript)
        } header: {
            Text("3 · About the voice")
        } footer: {
            Text(native
                 ? "A native speaker for a language you don't speak, used with Accent: Native speaker on the Speak tab."
                 : "The exact words spoken in the part you've kept: transcribe them automatically, then correct any mistakes. The voice models need them.")
        }
    }

    private var saveSection: some View {
        Section {
            Text("\(VoiceStore.cleanName(name)) (\(label))").bold()
            Button {
                saveAsVoice()
            } label: {
                Label("Save as a voice in My Voice", systemImage: "person.crop.circle.badge.plus")
            }
            .disabled(!canSave)
            Button {
                saveAsFile()
            } label: {
                Label("Save .abvoice file", systemImage: "doc.badge.arrow.up")
            }
            .disabled(!canSave)
            if let lastFile {
                ShareLink(item: lastFile) {
                    Label("Share \(lastFile.lastPathComponent)", systemImage: "square.and.arrow.up")
                }
            }
        } header: {
            Text("4 · Save")
        } footer: {
            Text(saveHint)
        }
    }

    // MARK: Logic

    private var lengthOK: Bool { outSeconds >= 3 && outSeconds <= VoiceStore.maxSeconds }

    private var verdict: String {
        if outSeconds < 3 { return "Too short: the voice models need at least 3 seconds of speech. Aim for about 10." }
        if outSeconds > VoiceStore.maxSeconds { return "Too long: keep 5–15 seconds. Move Start and End to just the part you want." }
        if outSeconds < 5 { return "Usable, but around 10 seconds usually sounds closer to the speaker." }
        return "Good length."
    }

    private var canSave: Bool {
        !source.isEmpty && lengthOK && !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var saveHint: String {
        if !lengthOK { return "Fix the clip length first." }
        if transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Type the words spoken in the clip." }
        return "Nothing is overwritten: a number is added if the name is taken. .abvoice files go in Files › On My iPhone › Voice Cloner › Voice files, and also open in Audiobook Studio."
    }

    private var selection: [Float] {
        guard !source.isEmpty else { return [] }
        let a = max(0, min(source.count, Int(start * Double(sr))))
        let b = max(a, min(source.count, Int(end * Double(sr))))
        return Array(source[a..<b])
    }

    /// What will be saved.
    private func output() -> [Float] {
        var s = selection
        guard tidy, !s.isEmpty else { return s }
        s = VoiceStore.trimSilence(s, sampleRate: sr)
        s = VoiceStore.shortenPauses(s, sampleRate: sr)
        let peak = s.map { abs($0) }.max() ?? 0
        if peak > 0 { s = s.map { $0 * (0.95 / peak) } }
        return s
    }

    private func refreshOutput() {
        outSeconds = Double(output().count) / Double(sr)
    }

    private func clampAndRefresh(movedStart: Bool) {
        if end - start < 0.3 {
            if movedStart { start = max(0, end - 0.3) } else { end = min(duration, start + 0.3) }
        }
        refreshOutput()
    }

    private var previewURL: URL { FileManager.default.temporaryDirectory.appendingPathComponent("convert-preview.wav") }

    private func playOutput() {
        if player.playingURL == previewURL { player.stop(); return }
        try? FileManager.default.removeItem(at: previewURL)
        guard (try? WAVWriter.write(samples: output(), sampleRate: sr, to: previewURL)) != nil else { return }
        player.toggle(previewURL)
    }

    private func open(_ picked: URL) async {
        error = nil
        busy = true
        defer { busy = false }
        player.stop()
        do {
            let url = try AudioImport.copyPicked(picked)
            if url.pathExtension.lowercased() == "abvoice" {
                let f = try ABVoiceFile.read(url)
                load(f.samples24k, name: picked.lastPathComponent)
                name = f.name
                transcript = f.transcript
                native = f.native
                if Language.omnivoice.contains(where: { $0.code == f.language }) { language = f.language }
                if let m = f.settings?.model { model = m }
                tidy = false
            } else {
                load(try await AudioImport.load(url), name: picked.lastPathComponent)
                tidy = true
            }
            refreshOutput()
        } catch {
            source = []
            fileName = ""
            self.error = error.localizedDescription
        }
    }

    private func load(_ samples: [Float], name file: String) {
        source = samples
        fileName = file
        start = 0
        end = duration
        peaks = WaveformView.peaks(samples, bins: 160)
        lastFile = nil
    }

    private func buildFile() -> ABVoiceFile {
        ABVoiceFile(name: VoiceStore.cleanName(name), label: label, language: language,
                    transcript: transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                        .split(whereSeparator: { $0.isWhitespace }).joined(separator: " "),
                    native: native,
                    settings: native ? nil : .defaults(model: model, language: language),
                    sampleRate: sr, pcm16: ABVoiceFile.encode(output()))
    }

    private func saveAsVoice() {
        typing = false
        do {
            let saved = try voices.importABVoice(buildFile())
            done("Voice saved", "Saved as “\(saved)”. It's in My Voice\(native ? " under speaker clips" : "") and on the Speak tab.")
        } catch {
            fail(error)
        }
    }

    private func saveAsFile() {
        typing = false
        do {
            let url = try voices.writeABVoice(buildFile())
            lastFile = url
            done("File saved", "Saved “\(url.lastPathComponent)” in Files › On My iPhone › Voice Cloner › Voice files. Use Share below to send it to another device or to Audiobook Studio.")
        } catch {
            fail(error)
        }
    }

    private func done(_ title: String, _ message: String) {
        error = nil
        savedTitle = title
        savedMessage = message
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    private func fail(_ e: Error) {
        error = e.localizedDescription
        UINotificationFeedbackGenerator().notificationOccurred(.error)
    }
}

/// A simple waveform with the kept part highlighted.
struct WaveformView: View {
    let peaks: [Float]
    let start: Double   // 0...1
    let end: Double     // 0...1

    static func peaks(_ s: [Float], bins: Int) -> [Float] {
        guard !s.isEmpty else { return [] }
        let step = max(1, s.count / bins)
        var out: [Float] = []
        var i = 0
        while i < s.count {
            var m: Float = 0
            var j = i
            while j < min(s.count, i + step) { m = max(m, abs(s[j])); j += 4 }
            out.append(m)
            i += step
        }
        let top = out.max() ?? 1
        return top > 0 ? out.map { $0 / top } : out
    }

    var body: some View {
        Canvas { ctx, size in
            guard !peaks.isEmpty else { return }
            let w = size.width / CGFloat(peaks.count)
            let a = size.width * start, b = size.width * end
            ctx.fill(Path(CGRect(x: a, y: 0, width: max(2, b - a), height: size.height)),
                     with: .color(.accentColor.opacity(0.15)))
            for (i, p) in peaks.enumerated() {
                let x = CGFloat(i) * w
                let h = max(1, CGFloat(p) * size.height * 0.9)
                let inside = x >= a && x <= b
                ctx.fill(Path(CGRect(x: x, y: (size.height - h) / 2, width: max(1, w - 1), height: h)),
                         with: .color(inside ? .primary : .secondary.opacity(0.4)))
            }
            ctx.fill(Path(CGRect(x: a - 1, y: 0, width: 2, height: size.height)), with: .color(.accentColor))
            ctx.fill(Path(CGRect(x: b - 1, y: 0, width: 2, height: size.height)), with: .color(.accentColor))
        }
        .accessibilityLabel("Waveform of the recording")
    }
}

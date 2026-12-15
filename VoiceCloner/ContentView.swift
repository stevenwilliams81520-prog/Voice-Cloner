import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @StateObject private var player = Player()

    var body: some View {
        TabView {
            CaptureView()
                .tabItem { Label("My Voice", systemImage: "mic.fill") }
            SpeakView()
                .tabItem { Label("Speak", systemImage: "waveform") }
            ClipsView()
                .tabItem { Label("Clips", systemImage: "music.note.list") }
        }
        .environmentObject(player)
    }
}

// MARK: - Capture

struct CaptureView: View {
    @EnvironmentObject var voices: VoiceStore
    @EnvironmentObject var player: Player
    @StateObject private var recorder = Recorder()
    @State private var statement: Statement = .english
    @State private var name = "Steven"
    @State private var importedIsStatement = true
    @State private var importedTranscript = ""
    @State private var message: String?
    @State private var importing = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Statement", selection: $statement) {
                        ForEach(Statement.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Text(statement.text)
                        .font(.title3)
                        .lineSpacing(4)
                        .textSelection(.enabled)
                } header: {
                    Text("Read this out loud")
                } footer: {
                    Text("About 10 seconds. Quiet room, your normal voice, phone a hand's width from your mouth, and read it exactly as written. "
                         + "Record the Cymraeg one too so Welsh comes out in your own accent.")
                }

                Section {
                    VStack(spacing: 14) {
                        Button(action: recorder.toggle) {
                            ZStack {
                                Circle()
                                    .fill(recorder.isRecording ? Color.red : Color.accentColor)
                                    .frame(width: 88, height: 88)
                                    .scaleEffect(1 + CGFloat(recorder.level) * 0.15)
                                    .animation(.easeOut(duration: 0.1), value: recorder.level)
                                Image(systemName: recorder.isRecording ? "stop.fill" : "mic.fill")
                                    .font(.system(size: 34, weight: .bold))
                                    .foregroundStyle(.white)
                            }
                        }
                        .buttonStyle(.plain)
                        Text(recorder.isRecording
                             ? String(format: "Recording… %.0fs", recorder.elapsed)
                             : (recorder.lastRecording == nil ? "Tap to record" : "Recorded"))
                            .font(.headline)
                            .monospacedDigit()
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)

                    if let rec = recorder.lastRecording {
                        Button {
                            player.toggle(rec)
                        } label: {
                            Label(player.playingURL == rec ? "Stop" : "Listen back",
                                  systemImage: player.playingURL == rec ? "stop.circle" : "play.circle")
                        }
                        TextField("Voice name", text: $name)
                        Button("Save this voice") { save(rec, transcript: statement.text) }
                            .bold()
                    }
                }

                Section {
                    Toggle("The recording is the statement above", isOn: $importedIsStatement)
                    if !importedIsStatement {
                        TextField("Type exactly what the recording says", text: $importedTranscript, axis: .vertical)
                            .lineLimit(2...5)
                    }
                    Button {
                        importing = true
                    } label: {
                        Label("Use a recording from Files", systemImage: "folder")
                    }
                } footer: {
                    Text("For example, one made with the Windows version. It should be 5–15 seconds of you speaking in the language picked above.")
                }

                if let message {
                    Section { Text(message) }
                }

                if !voices.voices.isEmpty {
                    Section("Saved voices") {
                        ForEach(voices.voices) { v in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(v.name)
                                    if v.tooLong {
                                        Text("Too long for the voice models. Delete it and record again.")
                                            .font(.caption).foregroundStyle(.orange)
                                    } else {
                                        Text(String(format: "%@ · %.0f s", v.language == "cy" ? "Cymraeg" : (v.language == "en" ? "English" : v.language), v.seconds))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                Button {
                                    player.toggle(v.url)
                                } label: {
                                    Image(systemName: player.playingURL == v.url ? "stop.circle.fill" : "play.circle.fill")
                                        .font(.title2)
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                        .onDelete { idx in
                            for v in idx.map({ voices.voices[$0] }) { voices.delete(v) }
                        }
                    }
                }
            }
            .navigationTitle("My Voice")
            .onChange(of: statement) { _, new in
                // Suggest a matching name, e.g. "Steven" / "Steven Cymraeg"
                if new == .welsh, !name.hasSuffix("Cymraeg") { name += " Cymraeg" }
                if new == .english, name.hasSuffix(" Cymraeg") { name = String(name.dropLast(8)) }
            }
            .alert("Microphone access is off", isPresented: $recorder.permissionDenied) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Turn it on in Settings > Privacy & Security > Microphone > Voice Cloner.")
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.audio]) { result in
                guard case .success(let url) = result else { return }
                let ok = url.startAccessingSecurityScopedResource()
                defer { if ok { url.stopAccessingSecurityScopedResource() } }
                save(url, transcript: importedIsStatement ? statement.text : importedTranscript)
            }
        }
    }

    private func save(_ url: URL, transcript: String?) {
        do {
            let secs = try voices.saveVoice(from: url, name: name, transcript: transcript,
                                            language: statement.rawValue)
            let n = VoiceStore.cleanName(name)
            var text = String(format: "Saved \"%@\" (%.0f seconds). Go to the Speak tab to try it.", n, secs)
            if secs < 5 { text += " A slightly longer clip (around 10 seconds) usually sounds closer to you." }
            message = text
        } catch {
            message = error.localizedDescription
        }
    }
}

// MARK: - Speak

struct SpeakView: View {
    @EnvironmentObject var voices: VoiceStore
    @EnvironmentObject var engine: CloneEngine
    @EnvironmentObject var player: Player
    @AppStorage("engine") private var kindRaw = EngineKind.omnivoice.rawValue
    @State private var voiceName: String?
    @State private var text = ""
    @State private var settings = CloneEngine.Settings()
    @State private var result: URL?
    @State private var info: String?
    @FocusState private var typing: Bool

    private var kind: EngineKind { EngineKind(rawValue: kindRaw) ?? .omnivoice }
    private var voice: Voice? { voices.voices.first { $0.name == voiceName } }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Model", selection: $kindRaw) {
                        ForEach(EngineKind.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                    .disabled(engine.isBusy)
                } header: {
                    Text("Model")
                }

                modelSection

                Section("Voice") {
                    if voices.voices.isEmpty {
                        Text("Record your voice on the My Voice tab first.")
                            .foregroundStyle(.secondary)
                    } else {
                        Picker("Voice", selection: $voiceName) {
                            ForEach(voices.voices) { Text($0.name).tag(Optional($0.name)) }
                        }
                        Picker("Language", selection: $settings.language) {
                            ForEach(kind.languages) { Text($0.name).tag($0.code) }
                        }
                        if let accentNote { Text(accentNote).font(.footnote).foregroundStyle(.secondary) }
                    }
                }

                Section("What should it say?") {
                    TextEditor(text: $text)
                        .frame(minHeight: 140)
                        .focused($typing)
                }

                Section {
                    switch kind {
                    case .chatterbox:
                        DisclosureGroup("Voice controls") {
                            slider("Expressiveness", value: $settings.expressiveness, range: 0.25...1.5,
                                   hint: "0.5 natural, higher is more dramatic")
                            slider("Pacing", value: $settings.pacing, range: 0...1,
                                   hint: "Lower is slower and more deliberate")
                            slider("Variation", value: $settings.variation, range: 0.3...1.2,
                                   hint: "Higher gives each take more variety")
                        }
                    case .omnivoice:
                        Picker("Quality", selection: $settings.qualitySteps) {
                            Text("Faster").tag(12)
                            Text("Best").tag(16)
                            Text("Extra").tag(24)
                        }
                        .pickerStyle(.segmented)
                    }
                }

                Section {
                    Button(action: generate) {
                        HStack {
                            Spacer()
                            if case .generating(let part, let total) = engine.state {
                                ProgressView().padding(.trailing, 6)
                                Text("Speaking part \(part) of \(total)…")
                            } else {
                                Label("Generate", systemImage: "sparkles")
                            }
                            Spacer()
                        }
                        .bold()
                    }
                    .disabled(engine.isBusy || voice == nil || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } footer: {
                    Text("Everything runs on this iPhone. Keep the app open while it works.")
                }

                if let info, result == nil {
                    Section { Text(info).foregroundStyle(.red) }
                }

                if let result {
                    Section("Result") {
                        Button {
                            player.toggle(result)
                        } label: {
                            Label(player.playingURL == result ? "Stop" : "Play",
                                  systemImage: player.playingURL == result ? "stop.circle.fill" : "play.circle.fill")
                        }
                        ShareLink(item: result) { Label("Share or save", systemImage: "square.and.arrow.up") }
                        if let info { Text(info).font(.footnote).foregroundStyle(.secondary) }
                    }
                }
            }
            .navigationTitle("Speak")
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { typing = false }
                }
            }
            .onAppear {
                if voice == nil { voiceName = voices.voices.first?.name }
                matchLanguageToVoice()
            }
            .onChange(of: voiceName) { _, _ in matchLanguageToVoice() }
            .onChange(of: kindRaw) { _, _ in
                if !kind.languages.contains(where: { $0.code == settings.language }) { settings.language = "en" }
                if engine.loadedKind != kind, !engine.isBusy { engine.state = .notLoaded }
            }
        }
    }

    /// Default the language to whatever the voice was recorded in.
    private func matchLanguageToVoice() {
        if let v = voice, kind.languages.contains(where: { $0.code == v.language }) {
            settings.language = v.language
        }
    }

    private var accentNote: String? {
        guard kind == .omnivoice, let v = voice, v.language != settings.language else { return nil }
        let recorded = v.language == "cy" ? "Welsh" : "English"
        return "This voice was recorded in \(recorded), so it will carry that accent. For the most natural result, record the statement in the language you want it to speak."
    }

    @ViewBuilder private var modelSection: some View {
        if engine.isReady(kind) {
            EmptyView()
        } else if case .loading(let p, let msg) = engine.state {
            Section("Preparing \(kind.shortTitle)") {
                ProgressView(value: p) { Text(msg).font(.footnote) }
            }
        } else if case .failed(let msg) = engine.state {
            Section {
                Text(msg).foregroundStyle(.red)
                Button("Try again") { Task { await engine.load(kind) } }
            }
        } else {
            Section {
                if engine.deviceLikelyTooSmall {
                    Text(String(format: "This iPhone has %.0f GB of memory. The voice models need about 8 GB (iPhone 15 Pro or newer), so the app may close while working.", engine.deviceMemoryGB))
                        .foregroundStyle(.orange)
                }
                Button {
                    Task { await engine.load(kind) }
                } label: {
                    Label("Load \(kind.shortTitle)", systemImage: "arrow.down.circle")
                }
            } footer: {
                Text("The first time, this downloads \(kind.downloadSize), best on Wi-Fi. After that it loads from the phone and works offline. Only one model is kept in memory at a time.")
            }
        }
    }

    private func slider(_ title: String, value: Binding<Float>, range: ClosedRange<Float>, hint: String) -> some View {
        VStack(alignment: .leading) {
            HStack {
                Text(title)
                Spacer()
                Text(String(format: "%.2f", value.wrappedValue)).monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: value, in: range)
            Text(hint).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func generate() {
        guard let voice else { return }
        typing = false
        player.stop()
        result = nil
        info = nil
        let out = voices.newClipURL(voiceName: voice.name)
        let started = Date()
        let kind = self.kind
        Task {
            do {
                let secs = try await engine.generate(kind: kind, text: text, voice: voice,
                                                     settings: settings, outputURL: out)
                result = out
                info = String(format: "%.1f seconds of audio, made in %.0f seconds with %@. Saved in Clips.",
                              secs, Date().timeIntervalSince(started), kind.shortTitle)
                voices.refresh()
                player.toggle(out)
            } catch {
                engine.finishWithError(error)
                info = error.localizedDescription
                result = nil
            }
        }
    }
}

// MARK: - Clips

struct ClipsView: View {
    @EnvironmentObject var voices: VoiceStore
    @EnvironmentObject var player: Player

    var body: some View {
        NavigationStack {
            List {
                if voices.clips.isEmpty {
                    Text("Nothing yet. Clips you generate appear here, and in the Files app under On My iPhone > Voice Cloner.")
                        .foregroundStyle(.secondary)
                }
                ForEach(voices.clips) { clip in
                    HStack {
                        Button {
                            player.toggle(clip.url)
                        } label: {
                            Image(systemName: player.playingURL == clip.url ? "stop.circle.fill" : "play.circle.fill")
                                .font(.title)
                        }
                        .buttonStyle(.borderless)
                        Text(clip.title).lineLimit(2)
                        Spacer()
                        ShareLink(item: clip.url) { Image(systemName: "square.and.arrow.up") }
                            .buttonStyle(.borderless)
                    }
                }
                .onDelete { idx in
                    for c in idx.map({ voices.clips[$0] }) { voices.delete(c) }
                }
            }
            .navigationTitle("Clips")
            .onAppear { voices.refresh() }
        }
    }
}

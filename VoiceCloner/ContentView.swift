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
    @State private var name = "Steven"
    @State private var message: String?
    @State private var importing = false

    static let script = """
    Hello, my name is Steven, and this is a recording of my natural speaking voice. \
    I'm reading this short statement so the app can learn how I sound. \
    On a quiet Thursday morning, the fox jumped over a crooked fence, chased a yellow butterfly across the field, \
    and vanished behind the old stone church. Would you believe it? Six thick thistle sticks, a bowl of warm porridge, \
    and a cheerful voice on the phone. I usually speak at an easy, steady pace, sometimes a little faster when I'm excited, \
    and quieter when I'm thinking things through. Thanks for listening, and have a brilliant day.
    """

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(Self.script)
                        .font(.title3)
                        .lineSpacing(4)
                        .textSelection(.enabled)
                } header: {
                    Text("Read this out loud")
                } footer: {
                    Text("Quiet room, normal voice, phone about a hand's width from your mouth. 15–30 seconds is ideal.")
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
                        Button("Save this voice") { save(rec) }
                            .bold()
                    }
                    Button {
                        importing = true
                    } label: {
                        Label("Use a recording from Files instead", systemImage: "folder")
                    }
                }

                if let message {
                    Section { Text(message) }
                }

                if !voices.voices.isEmpty {
                    Section("Saved voices") {
                        ForEach(voices.voices) { v in
                            HStack {
                                Text(v.name)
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
            .alert("Microphone access is off", isPresented: $recorder.permissionDenied) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Turn it on in Settings > Privacy & Security > Microphone > Voice Cloner.")
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.audio]) { result in
                guard case .success(let url) = result else { return }
                let ok = url.startAccessingSecurityScopedResource()
                defer { if ok { url.stopAccessingSecurityScopedResource() } }
                save(url)
            }
        }
    }

    private func save(_ url: URL) {
        do {
            let secs = try voices.saveVoice(from: url, name: name)
            let n = VoiceStore.cleanName(name)
            message = String(format: "Saved \"%@\" (%.0f seconds). Go to the Speak tab to try it.", n, secs)
            if secs < 10 { message! += " A longer clip (15–30 s) usually sounds closer to you." }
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
    @State private var voiceName: String?
    @State private var text = ""
    @State private var settings = CloneEngine.Settings()
    @State private var result: URL?
    @State private var info: String?
    @FocusState private var typing: Bool

    var body: some View {
        NavigationStack {
            Form {
                modelSection

                Section("Voice") {
                    if voices.voices.isEmpty {
                        Text("Record your voice on the My Voice tab first.")
                            .foregroundStyle(.secondary)
                    } else {
                        Picker("Voice", selection: $voiceName) {
                            ForEach(voices.voices) { Text($0.name).tag(Optional($0.name)) }
                        }
                    }
                }

                Section("What should it say?") {
                    TextEditor(text: $text)
                        .frame(minHeight: 140)
                        .focused($typing)
                }

                Section {
                    Picker("Language", selection: $settings.language) {
                        ForEach(CloneEngine.languages) { Text($0.name).tag($0.code) }
                    }
                    DisclosureGroup("Voice controls") {
                        slider("Expressiveness", value: $settings.expressiveness, range: 0.25...1.5,
                               hint: "0.5 natural, higher is more dramatic")
                        slider("Pacing", value: $settings.pacing, range: 0...1,
                               hint: "Lower is slower and more deliberate")
                        slider("Variation", value: $settings.variation, range: 0.3...1.2,
                               hint: "Higher gives each take more variety")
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
                    .disabled(engine.isBusy || voiceName == nil || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } footer: {
                    Text("Everything runs on this iPhone. Keep the app open while it works.")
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
                if voiceName == nil || !voices.voices.contains(where: { $0.name == voiceName }) {
                    voiceName = voices.voices.first?.name
                }
            }
        }
    }

    @ViewBuilder private var modelSection: some View {
        switch engine.state {
        case .notLoaded:
            Section {
                if engine.deviceLikelyTooSmall {
                    Text(String(format: "This iPhone has %.0f GB of memory. The voice model needs about 8 GB (iPhone 15 Pro or newer), so it may close while working.", engine.deviceMemoryGB))
                        .foregroundStyle(.orange)
                }
                Button {
                    Task { await engine.load() }
                } label: {
                    Label("Download voice model (about 1.5 GB)", systemImage: "arrow.down.circle")
                }
            } footer: {
                Text("One-time download, best on Wi-Fi. After that it works offline.")
            }
        case .loading(let p, let msg):
            Section("Preparing the voice model") {
                ProgressView(value: p) { Text(msg).font(.footnote) }
            }
        case .failed(let msg):
            Section {
                Text(msg).foregroundStyle(.red)
                Button("Try again") { Task { await engine.load() } }
            }
        case .ready, .generating:
            EmptyView()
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
        guard let voice = voices.voices.first(where: { $0.name == voiceName }) else { return }
        typing = false
        player.stop()
        result = nil
        info = nil
        let out = voices.newClipURL(voiceName: voice.name)
        let started = Date()
        Task {
            do {
                let secs = try await engine.generate(text: text, referenceURL: voice.url,
                                                     settings: settings, outputURL: out)
                result = out
                info = String(format: "%.1f seconds of audio, made in %.0f seconds. Saved in Clips.",
                              secs, Date().timeIntervalSince(started))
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

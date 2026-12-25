import SwiftUI
import UniformTypeIdentifiers
import AudioCommon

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
            ConverterView()
                .tabItem { Label("Convert", systemImage: "arrow.triangle.2.circlepath") }
            BatchView()
                .tabItem { Label("Batch", systemImage: "list.number") }
        }
        .environmentObject(player)
    }
}

// MARK: - Capture

struct CaptureView: View {
    @EnvironmentObject var voices: VoiceStore
    @EnvironmentObject var player: Player
    @StateObject private var recorder = Recorder()
    @AppStorage("statementLanguage") private var statementLanguage = "en"
    @AppStorage("statementMixed") private var statementMixed = false
    private var statement: Statement {
        Statement(language: statementLanguage, mixed: statementLanguage != "en" && statementMixed)
    }
    @State private var name = "Steven"
    @State private var importedIsStatement = true
    @State private var importedTranscript = ""
    /// A recording picked from Files that isn't the statement (waiting for its words).
    @State private var importedClip: URL?
    @State private var voiceToRename: Voice?
    @State private var voiceToDelete: Voice?
    @State private var addingNative = false
    @State private var importingABVoice = false
    /// The last .abvoice saved from My Voice, offered in a share sheet.
    @State private var exportedFile: SavedFile?
    @State private var savedTitle = "Voice saved"
    /// Parts of a multi-part statement that have been recorded (ticked).
    @State private var partsDone: Set<Int> = []
    /// Shown in a "Voice saved" alert after a successful save.
    @State private var savedMessage: String?

    private var savedBinding: Binding<Bool> {
        Binding(get: { savedMessage != nil }, set: { if !$0 { savedMessage = nil } })
    }

    private func partURL(_ i: Int) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("part_\(statement.rawValue)_\(i).wav")
    }

    private var deleteBinding: Binding<Bool> {
        Binding(get: { voiceToDelete != nil }, set: { if !$0 { voiceToDelete = nil } })
    }
    @State private var message: String?
    @State private var importing = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Language", selection: $statementLanguage) {
                        ForEach(Statement.groups) { group in
                            Section(group.title) {
                                // English sits with its closest relative, Frisian (Anglo-Frisian).
                                if group.title == Statement.englishGroupTitle { Text("English").tag("en") }
                                ForEach(group.languages) { Text($0.menuTitle).tag($0.code) }
                            }
                        }
                    }
                    .pickerStyle(.menu)
                    if let info = statement.info {
                        Picker("Statement", selection: $statementMixed) {
                            Text(info.native).tag(false)
                            Text("\(info.native) + English").tag(true)
                        }
                        .pickerStyle(.segmented)
                    }
                    Text(statement.text)
                        .font(.title3)
                        .lineSpacing(4)
                        .textSelection(.enabled)
                } header: {
                    Text("Read this out loud")
                } footer: {
                    Text(statement.parts == nil
                         ? "About 10 seconds. Quiet room, your normal voice, phone a hand's width from your mouth, and read it exactly as written. Can't read the language? Choose the \"+ English\" option instead."
                         : "Record the English sentence first, then each word on its own, using the IPA and tips as a guide. A tick shows each part is done. When they're all ticked, join them into one voice.")
                }

                if let parts = statement.parts {
                    partsSection(parts)
                } else {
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
                        Button {
                            save(rec, transcript: statement.text)
                        } label: {
                            Label("Save this voice", systemImage: "square.and.arrow.down")
                        }
                        .bold()
                    }
                }
                }

                Section {
                    Toggle("The recording is the statement above", isOn: $importedIsStatement)
                    Button {
                        importing = true
                    } label: {
                        Label(importedClip == nil ? "Use a recording from Files" : "Choose a different recording",
                              systemImage: "folder")
                    }
                    if let clip = importedClip, !importedIsStatement {
                        Text(clip.lastPathComponent.replacingOccurrences(of: "picked-", with: ""))
                            .font(.footnote).foregroundStyle(.secondary)
                        TextField("Exactly what the recording says", text: $importedTranscript, axis: .vertical)
                            .lineLimit(2...6)
                        TranscribeButton(audio: { try await AudioImport.load(clip) }, text: $importedTranscript)
                        Button {
                            if save(clip, transcript: importedTranscript) { importedClip = nil; importedTranscript = "" }
                        } label: {
                            Label("Save this voice", systemImage: "square.and.arrow.down")
                        }
                        .bold()
                        .disabled(importedTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                } footer: {
                    Text(importedIsStatement
                         ? "For example, one made with the Windows version: 5–15 seconds of you reading the statement above."
                         : "Any 5–15 second recording or video of you. Transcribe it automatically, correct any mistakes, then save.")
                }

                if let message {
                    Section { Text(message) }
                }

                Section {
                    Button {
                        addingNative = true
                    } label: {
                        Label("Add a speaker's clip", systemImage: "person.wave.2")
                    }
                } header: {
                    Text("Clear speech & languages you don't speak")
                } footer: {
                    Text("Import 5–15 seconds of another speaker plus what they say. The app uses their pronunciation, then turns the voice into yours. "
                         + "For clear speech (for example without a lisp), choose English and a clear English speaker, ideally with an accent like yours. "
                         + "For Irish, Breton and other languages, use a native speaker.")
                }

                if !voices.myVoices.isEmpty {
                    Section("My voices") {
                        ForEach(voices.myVoices) { voiceRow($0) }
                    }
                }
                Section {
                    Button {
                        importingABVoice = true
                    } label: {
                        Label("Import .abvoice files…", systemImage: "square.and.arrow.down.on.square")
                    }
                } footer: {
                    Text("Voice files from the Convert tab, another device or Audiobook Studio. Existing voices are never replaced. To save a voice as a file, swipe left on it or long-press it.")
                }
                if !voices.nativeClips.isEmpty {
                    Section("Speaker clips (clear speech & native accents)") {
                        ForEach(voices.nativeClips) { voiceRow($0) }
                    }
                }
            }
            .navigationTitle("My Voice")
            .alert(savedTitle, isPresented: savedBinding) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(savedMessage ?? "")
            }
            .onChange(of: statement) { _, _ in
                if recorder.isRecording { recorder.stop() }
                recorder.discard()
                partsDone = []
            }
            .fileImporter(isPresented: $importingABVoice, allowedContentTypes: [.item],
                          allowsMultipleSelection: true) { result in
                guard case .success(let urls) = result else { return }
                importABVoices(urls)
            }
            .sheet(item: $exportedFile) { file in
                let url = file.url
                NavigationStack {
                    VStack(spacing: 16) {
                        Image(systemName: "checkmark.circle.fill").font(.system(size: 48)).foregroundStyle(.green)
                        Text("Saved \(url.lastPathComponent)").font(.headline).multilineTextAlignment(.center)
                        Text("It's in Files › On My iPhone › Voice Cloner › Voice files.").font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        ShareLink(item: url) { Label("Share or send it", systemImage: "square.and.arrow.up") }
                            .buttonStyle(.borderedProminent)
                    }
                    .padding()
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { exportedFile = nil } } }
                }
                .presentationDetents([.medium])
            }
            .sheet(isPresented: $addingNative) { NativeClipSheet().environmentObject(voices) }
            .sheet(item: $voiceToRename) { v in
                RenameSheet(name: v.name, label: v.languageLabel) { voices.rename(v, to: $0) }
            }
            .confirmationDialog("Delete \(voiceToDelete?.displayName ?? "")?", isPresented: deleteBinding,
                                titleVisibility: .visible) {
                Button("Delete", role: .destructive) { if let v = voiceToDelete { voices.delete(v) } }
            } message: {
                Text("The recording will be removed from this iPhone.")
            }
            .alert("Microphone access is off", isPresented: $recorder.permissionDenied) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Turn it on in Settings > Privacy & Security > Microphone > Voice Cloner.")
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.audio, .movie]) { result in
                guard case .success(let picked) = result else { return }
                Task {
                    do {
                        // Video or any audio format → a WAV the voice store can read.
                        let copy = try AudioImport.copyPicked(picked)
                        let samples = try await AudioImport.load(copy)
                        let wav = FileManager.default.temporaryDirectory.appendingPathComponent("picked-" + picked.deletingPathExtension().lastPathComponent + ".wav")
                        try? FileManager.default.removeItem(at: wav)
                        try WAVWriter.write(samples: samples, sampleRate: VoiceStore.sampleRate, to: wav)
                        if importedIsStatement {
                            save(wav, transcript: statement.text)
                        } else {
                            importedClip = wav
                            importedTranscript = ""
                        }
                    } catch {
                        message = error.localizedDescription
                    }
                }
            }
        }
    }

    @ViewBuilder private func voiceRow(_ v: Voice) -> some View {
                HStack {
                    VStack(alignment: .leading) {
                        (Text(v.name) + Text(" (\(v.languageLabel))").foregroundColor(.secondary))
                        if v.tooLong {
                            Text("Too long for the voice models. Delete it and record again.")
                                .font(.caption).foregroundStyle(.orange)
                        } else {
                            Text(String(format: "%.0f seconds", v.seconds))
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
                .swipeActions {
                    Button("Delete", role: .destructive) { voiceToDelete = v }
                    Button("Rename") { voiceToRename = v }.tint(.blue)
                    Button("Save file") { exportVoice(v) }.tint(.green)
                }
                .contextMenu {
                    Button { voiceToRename = v } label: { Label("Rename", systemImage: "pencil") }
                    Button { exportVoice(v) } label: { Label("Save as .abvoice", systemImage: "doc.badge.arrow.up") }
                    Button(role: .destructive) { voiceToDelete = v } label: { Label("Delete", systemImage: "trash") }
                }
    }

    private func exportVoice(_ v: Voice) {
        do {
            exportedFile = SavedFile(url: try voices.exportABVoice(v))
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } catch {
            message = "Couldn't save the file: \(error.localizedDescription)"
        }
    }

    private func importABVoices(_ urls: [URL]) {
        var added: [String] = [], bad: [String] = []
        for picked in urls {
            do {
                let url = try AudioImport.copyPicked(picked)
                added.append(try voices.importABVoice(try ABVoiceFile.read(url)))
            } catch {
                bad.append("\(picked.lastPathComponent): \(error.localizedDescription)")
            }
        }
        if !added.isEmpty { UINotificationFeedbackGenerator().notificationOccurred(.success) }
        savedTitle = added.isEmpty ? "Nothing imported" : "Voices imported"
        savedMessage = (added.isEmpty ? "Nothing imported." : "Imported:\n" + added.joined(separator: "\n"))
            + (bad.isEmpty ? "" : "\n\nNot imported:\n" + bad.joined(separator: "\n"))
    }

    /// Saves a new voice. On success: an alert confirms it, a success haptic plays and the
    /// recording is cleared, so the same take can't be saved twice by accident.
    @discardableResult
    private func save(_ url: URL, transcript: String?) -> Bool {
        do {
            let (n, secs) = try voices.saveVoice(from: url, name: name, transcript: transcript,
                                                 language: statement.rawValue)
            var text = String(format: "Saved as \"%@\" (%.0f seconds). You'll find it under My voices, and on the Speak tab.", n, secs)
            if secs < 5 { text += " A slightly longer clip (around 10 seconds) usually sounds closer to you." }
            player.stop()
            recorder.discard()
            message = nil
            savedTitle = "Voice saved"
            savedMessage = text
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            return true
        } catch {
            message = error.localizedDescription
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            return false
        }
    }

    // MARK: Multi-part recording ("English + Welsh")

    @ViewBuilder private func partsSection(_ parts: [String]) -> some View {
        Section {
            ForEach(Array(parts.enumerated()), id: \.offset) { i, part in
                partRow(i, part)
            }
        } header: {
            Text("Record each part  \(partsDone.count)/\(parts.count)")
        }
        Section {
            TextField("Voice name", text: $name)
            Button {
                joinAndSave(parts)
            } label: {
                Label(partsDone.count == parts.count ? "Join the parts and save voice" : "Record every part first",
                      systemImage: "link")
            }
            .bold()
            .disabled(partsDone.count != parts.count || recorder.isRecording)
        }
    }

    private func partRow(_ i: Int, _ part: String) -> some View {
        let url = partURL(i)
        let isThis = recorder.recordingURL == url
        let done = partsDone.contains(i)
        let sound = statement.sounds.first { $0.word == part }
        return HStack(alignment: .center, spacing: 12) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle")
                .font(.title2)
                .foregroundStyle(done ? Color.green : Color.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(part).font(i == 0 ? .body : .title3).bold(i != 0)
                if let sound {
                    Text(sound.ipa).foregroundStyle(.secondary)
                    Text(sound.hint).font(.footnote).foregroundStyle(.secondary)
                }
                if isThis {
                    Text(String(format: "Recording… %.0fs", recorder.elapsed))
                        .font(.footnote).foregroundStyle(.red).monospacedDigit()
                }
            }
            Spacer()
            if done && !isThis {
                Button {
                    player.toggle(url)
                } label: {
                    Image(systemName: player.playingURL == url ? "stop.circle" : "play.circle")
                        .font(.title2)
                }
                .buttonStyle(.borderless)
            }
            Button {
                if isThis {
                    recorder.stop()
                    recorder.discard()
                    partsDone.insert(i)
                } else {
                    player.stop()
                    partsDone.remove(i)
                    recorder.start(to: url)
                }
            } label: {
                Image(systemName: isThis ? "stop.circle.fill" : (done ? "arrow.counterclockwise.circle" : "mic.circle.fill"))
                    .font(.largeTitle)
                    .foregroundStyle(isThis ? Color.red : Color.accentColor)
            }
            .buttonStyle(.borderless)
            .disabled(recorder.isRecording && !isThis)
        }
        .padding(.vertical, 4)
    }

    /// Trims each part and joins them with short pauses into one clip, then saves it as a voice.
    private func joinAndSave(_ parts: [String]) {
        do {
            let sr = VoiceStore.sampleRate
            let gap = [Float](repeating: 0, count: sr * 3 / 10)
            var all: [Float] = []
            for i in parts.indices {
                let piece = VoiceStore.trimSilence(try AudioFileLoader.load(url: partURL(i), targetSampleRate: sr),
                                                   sampleRate: sr)
                if !all.isEmpty { all += gap }
                all += piece
            }
            let joined = FileManager.default.temporaryDirectory.appendingPathComponent("joined.wav")
            try? FileManager.default.removeItem(at: joined)
            try WAVWriter.write(samples: all, sampleRate: sr, to: joined)
            if save(joined, transcript: statement.text) {
                for i in parts.indices { try? FileManager.default.removeItem(at: partURL(i)) }
                partsDone = []
            }
        } catch {
            message = "Couldn't join the parts: \(error.localizedDescription)"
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
    private var voice: Voice? { voices.myVoices.first { $0.id == voiceName } }
    @AppStorage("nativeAccent") private var nativeAccent = false
    @State private var nativeName: String?
    private var nativeMode: Bool { kind == .omnivoice && nativeAccent }
    private var nativeChoices: [Voice] { voices.nativeClips.filter { $0.language == settings.language } }
    private var nativeClip: Voice? { nativeChoices.first { $0.id == nativeName } ?? nativeChoices.first }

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
                    if voices.myVoices.isEmpty {
                        Text("Record your voice on the My Voice tab first.")
                            .foregroundStyle(.secondary)
                    } else {
                        Picker("Voice", selection: $voiceName) {
                            ForEach(voices.myVoices) { Text($0.displayName).tag(Optional($0.id)) }
                        }
                        Picker("Language", selection: $settings.language) {
                            ForEach(kind.languages) { Text($0.name).tag($0.code) }
                        }
                        if kind == .omnivoice {
                            Picker("Accent", selection: $nativeAccent) {
                                Text("My recording").tag(false)
                                Text(settings.language == "en" ? "Clear speech" : "Native speaker").tag(true)
                            }
                            .pickerStyle(.segmented)
                        }
                        if nativeMode {
                            if nativeChoices.isEmpty {
                                Text(settings.language == "en"
                                     ? "No clear-speech clip yet. On the My Voice tab, tap \"Add a speaker's clip\", choose English, and import a clear English speaker."
                                     : "No native speaker clip for \(LanguageLabel.of(settings.language)) yet. Add one on the My Voice tab with \"Add a speaker's clip\".")
                                    .font(.footnote).foregroundStyle(.orange)
                            } else {
                                Picker("Native speaker", selection: $nativeName) {
                                    ForEach(nativeChoices) { Text($0.displayName).tag(Optional($0.id)) }
                                }
                                Text(settings.language == "en"
                                     ? "Clear speech: pronunciation comes from the speaker's clip, then the voice is changed to yours. Takes about twice as long."
                                     : "Pronunciation comes from the native speaker; the voice is then changed to yours. Takes about twice as long.")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                        } else if let accentNote {
                            Text(accentNote).font(.footnote).foregroundStyle(.secondary)
                        }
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
                                Text(nativeMode ? "Step 1: native speech, part \(part) of \(total)…"
                                                : "Speaking part \(part) of \(total)…")
                            } else if case .converting(let part, let total) = engine.state {
                                ProgressView().padding(.trailing, 6)
                                Text("Step 2: your voice, part \(part) of \(total)…")
                            } else if engine.isBusy, case .loading = engine.state {
                                ProgressView().padding(.trailing, 6)
                                Text("Loading model…")
                            } else {
                                Label("Generate", systemImage: "sparkles")
                            }
                            Spacer()
                        }
                        .bold()
                    }
                    .disabled(engine.isBusy || voice == nil || (nativeMode && nativeClip == nil)
                              || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } footer: {
                    Text("Everything runs on this iPhone. Keep Voice Cloner open on screen until it finishes: the screen stays on by itself while it works. Switching to another app or locking the phone stops it.")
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
                if voice == nil { voiceName = voices.voices.first?.id }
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
        if nativeMode { return }   // your voice can be any language in native-accent mode
        guard let v = voice else { return }
        // "<language> + English" voices (e.g. "en-kw") default to that language.
        let code = v.language.hasPrefix("en-") ? String(v.language.dropFirst(3)) : v.language
        if kind.languages.contains(where: { $0.code == code }) { settings.language = code }
    }

    private var accentNote: String? {
        guard kind == .omnivoice, let v = voice, v.language != settings.language,
              v.language != "en-\(settings.language)" else { return nil }
        let recorded = LanguageLabel.of(v.language)
        return "This voice was recorded in \(recorded), so it will carry that accent. For a native accent, choose \"Native speaker\" above, or record the statement in this language."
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
        let out = voices.newClipURL(voiceName: voice.name, language: settings.language)
        let started = Date()
        let kind = self.kind
        let native = nativeMode ? nativeClip : nil
        Task {
            do {
                let secs: Double
                if let native {
                    secs = try await engine.generateNative(text: text, myVoice: voice, native: native,
                                                           settings: settings, outputURL: out)
                } else {
                    secs = try await engine.generate(kind: kind, text: text, voice: voice,
                                                     settings: settings, outputURL: out)
                }
                result = out
                info = String(format: "%.1f seconds of audio, made in %.0f seconds with %@. Saved in Clips.",
                              secs, Date().timeIntervalSince(started),
                              native == nil ? kind.shortTitle : "OmniVoice + Chatterbox")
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
    @State private var clipToRename: Clip?
    @State private var clipToDelete: Clip?

    private var deleteBinding: Binding<Bool> {
        Binding(get: { clipToDelete != nil }, set: { if !$0 { clipToDelete = nil } })
    }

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
                        VStack(alignment: .leading) {
                            Text(clip.title).lineLimit(2)
                            if let label = clip.languageLabel {
                                Text(label).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        ShareLink(item: clip.url) { Image(systemName: "square.and.arrow.up") }
                            .buttonStyle(.borderless)
                    }
                    .swipeActions {
                        Button("Delete", role: .destructive) { clipToDelete = clip }
                        Button("Rename") { clipToRename = clip }.tint(.blue)
                    }
                    .contextMenu {
                        Button { clipToRename = clip } label: { Label("Rename", systemImage: "pencil") }
                        Button(role: .destructive) { clipToDelete = clip } label: { Label("Delete", systemImage: "trash") }
                    }
                }
            }
            .navigationTitle("Clips")
            .sheet(item: $clipToRename) { c in
                RenameSheet(name: c.title, label: c.languageLabel) { voices.rename(c, to: $0) }
            }
            .confirmationDialog("Delete \(clipToDelete?.displayName ?? "")?", isPresented: deleteBinding,
                                titleVisibility: .visible) {
                Button("Delete", role: .destructive) { if let c = clipToDelete { voices.delete(c) } }
            } message: {
                Text("This clip will be removed from this iPhone.")
            }
            .onAppear { voices.refresh() }
        }
    }
}

// MARK: - Rename

/// Edit the name; the "(Language)" label is shown but can't be changed.
struct RenameSheet: View {
    @State var name: String
    let label: String?
    let onSave: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        TextField("Name", text: $name)
                            .focused($focused)
                            .submitLabel(.done)
                            .onSubmit(save)
                        if let label {
                            Text("(\(label))").foregroundStyle(.secondary)
                        }
                    }
                } footer: {
                    Text("The language in brackets stays the same. If the name is already taken, a number is added so nothing is overwritten.")
                }
            }
            .navigationTitle("Rename")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .onAppear { focused = true }
        }
        .presentationDetents([.height(220)])
    }

    private func save() {
        onSave(name)
        dismiss()
    }
}

// MARK: - Native speaker clip

/// Import a short clip of a native speaker (plus what they say) for a language you don't speak.
struct NativeClipSheet: View {
    @EnvironmentObject var voices: VoiceStore
    @Environment(\.dismiss) private var dismiss
    @State private var language = "en"
    @State private var name = "Clear speaker"
    @State private var transcript = ""
    @State private var importing = false
    @State private var message: String?
    /// The picked clip, converted to WAV, waiting for its words.
    @State private var clip: URL?

    private static let celtic = ["ga", "br", "kw", "gv", "cy"]

    /// e.g. "Gaeilge · Irish"
    private static func title(_ code: String) -> String {
        let english = Language.omnivoice.first(where: { $0.code == code })?.name ?? code
        return "\(LanguageLabel.of(code)) · \(english)"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Language") {
                    Picker("Language", selection: $language) {
                        Text("English (for clear speech)").tag("en")
                        Divider()
                        ForEach(Self.celtic, id: \.self) { code in
                            Text(Self.title(code)).tag(code)
                        }
                        Divider()
                        ForEach(Language.omnivoice.filter { !Self.celtic.contains($0.code) && $0.code != "en" }) {
                            Text($0.name).tag($0.code)
                        }
                    }
                }
                Section {
                    Button {
                        importing = true
                    } label: {
                        Label(clip == nil ? "Choose the audio or video file…" : "Choose a different file…", systemImage: "folder")
                    }
                    if let clip {
                        Text(clip.lastPathComponent.replacingOccurrences(of: "picked-", with: ""))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    TextField("Name", text: $name)
                    TextField("Exactly what they say in the clip", text: $transcript, axis: .vertical)
                        .lineLimit(3...8)
                    if let clip {
                        TranscribeButton(audio: { try await AudioImport.load(clip) }, text: $transcript)
                    }
                } header: {
                    Text("About the clip")
                } footer: {
                    Text(language == "en"
                         ? "5–15 seconds of one clear English speaker, ideally with an accent close to yours, without music. The words must match the recording exactly."
                         : "5–15 seconds of one native speaker, clear and without music. The words must match the recording exactly.")
                }
                Section {
                    Button {
                        saveClip()
                    } label: {
                        Label("Save speaker clip", systemImage: "square.and.arrow.down")
                    }
                    .bold()
                    .disabled(clip == nil || transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if let message { Text(message).font(.footnote) }
                } footer: {
                    Text("Where to find clips: a friend, family member or tutor (with their permission), or free public-domain recordings: Mozilla Common Voice (commonvoice.mozilla.org) and, for English, LibriVox audiobooks (librivox.org), which come with their text.")
                }
            }
            .navigationTitle("Speaker clip")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.audio, .movie]) { result in
                guard case .success(let picked) = result else { return }
                Task {
                    do {
                        let copy = try AudioImport.copyPicked(picked)
                        let samples = try await AudioImport.load(copy)
                        let wav = FileManager.default.temporaryDirectory.appendingPathComponent("picked-" + picked.deletingPathExtension().lastPathComponent + ".wav")
                        try? FileManager.default.removeItem(at: wav)
                        try WAVWriter.write(samples: samples, sampleRate: VoiceStore.sampleRate, to: wav)
                        clip = wav
                        message = nil
                    } catch {
                        message = error.localizedDescription
                    }
                }
            }
        }
    }

    private func saveClip() {
        guard let clip else { return }
        do {
            let (saved, secs) = try voices.saveVoice(from: clip, name: name, transcript: transcript,
                                                     language: language, native: true)
            message = String(format: "✓ Saved \"%@\" (%.0f s). On the Speak tab, pick OmniVoice, the language, and Accent: %@.", saved, secs, language == "en" ? "Clear speech" : "Native speaker")
            transcript = ""
            self.clip = nil
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } catch {
            message = error.localizedDescription
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
    }
}

/// A file just saved, for the "Saved" sheet.
struct SavedFile: Identifiable {
    let url: URL
    var id: URL { url }
}

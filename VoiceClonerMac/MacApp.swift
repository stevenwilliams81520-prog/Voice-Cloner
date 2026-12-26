import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Voice Cloner for Mac: a proper Mac window for long jobs (Batch) and the voices they use.
/// It shares the voice engine, voice store and batch code with the iPhone app.
@main
struct VoiceClonerMacApp: App {
    @StateObject private var voices = VoiceStore()
    @StateObject private var engine = CloneEngine()
    @StateObject private var player = Player()

    init() { CloneEngine.limitCache() }

    var body: some Scene {
        WindowGroup("Voice Cloner") {
            MacRootView()
                .environmentObject(voices)
                .environmentObject(engine)
                .environmentObject(player)
                .frame(minWidth: 900, minHeight: 620)
        }
        .defaultSize(width: 1180, height: 820)
    }
}

private enum Page: String, CaseIterable, Identifiable {
    case batch = "Batch", voices = "Voices"
    var id: String { rawValue }
    var icon: String { self == .batch ? "list.number" : "person.wave.2" }
}

struct MacRootView: View {
    @State private var page: Page? = .batch

    var body: some View {
        NavigationSplitView {
            List(Page.allCases, selection: $page) { p in
                Label(p.rawValue, systemImage: p.icon).tag(p)
            }
            .navigationSplitViewColumnWidth(min: 150, ideal: 170)
        } detail: {
            switch page ?? .batch {
            case .batch: MacBatchView()
            case .voices: MacVoicesView()
            }
        }
    }
}

// MARK: - Helpers

enum MacFiles {
    /// Shows the Open panel. `folder` picks a folder instead of a file.
    static func choose(folder: Bool = false, types: [UTType] = [], message: String) -> URL? {
        let p = NSOpenPanel()
        p.message = message
        p.canChooseFiles = !folder
        p.canChooseDirectories = folder
        p.canCreateDirectories = folder
        p.allowsMultipleSelection = false
        if !folder && !types.isEmpty { p.allowedContentTypes = types }
        return p.runModal() == .OK ? p.url : nil
    }

    static func reveal(_ url: URL) {
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(url.deletingLastPathComponent())
        }
    }

    static var home: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Voice Cloner", isDirectory: true)
    }

    static func duration(_ t: TimeInterval) -> String {
        let s = Int(t.rounded())
        if s < 60 { return "\(s) s" }
        if s < 3600 { return "\(s / 60) min \(s % 60) s" }
        return "\(s / 3600) h \((s % 3600) / 60) min"
    }
}

// MARK: - Batch

struct MacBatchView: View {
    @EnvironmentObject var voices: VoiceStore
    @EnvironmentObject var engine: CloneEngine
    @EnvironmentObject var player: Player
    @ObservedObject private var runner = BatchRunner.shared
    @AppStorage("batchVoice") private var voiceID = ""
    @AppStorage("batchLanguage") private var language = "cy"
    @AppStorage("batchSteps") private var steps = 16
    @AppStorage("batchTestFirst") private var testFirst = true
    @AppStorage("macBatchFolder") private var folderPath = ""
    @AppStorage("macBatchCSV") private var csvPath = ""
    @State private var list: BatchList?
    @State private var existingCount = 0
    @State private var error: String?

    private static let testRows = 50
    private var voice: Voice? { voices.myVoices.first { $0.id == voiceID } ?? voices.myVoices.first }
    private var parent: URL {
        folderPath.isEmpty ? MacFiles.home.appendingPathComponent("Batch", isDirectory: true)
                           : URL(fileURLWithPath: folderPath, isDirectory: true)
    }
    private func outFolder(_ l: BatchList) -> URL { parent.appendingPathComponent(l.name, isDirectory: true) }

    var body: some View {
        HStack(spacing: 0) {
            settings
                .frame(width: 400)
            Divider()
            progressPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle("Batch")
        .onAppear {
            if list == nil, !csvPath.isEmpty, FileManager.default.fileExists(atPath: csvPath) {
                open(URL(fileURLWithPath: csvPath))
            }
        }
        .onChange(of: runner.isRunning) { _, running in if !running { refreshCount() } }
    }

    // left: what to make
    private var settings: some View {
        Form {
            Section("List") {
                HStack {
                    Text(list.map { $0.name + ".csv" } ?? "No CSV chosen").lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Choose CSV…") {
                        if let u = MacFiles.choose(types: [.commaSeparatedText, .plainText], message: "Choose a CSV with id and text columns") { open(u) }
                    }
                }
                if let list {
                    LabeledContent("Rows", value: "\(list.rows.count)")
                    LabeledContent("Already made", value: "\(existingCount) of \(list.rows.count)")
                    Text("Starts with " + list.rows.prefix(3).map { "\($0.id) “\($0.text)”" }.joined(separator: ", "))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .disabled(runner.isRunning)

            Section {
                Text(list.map { outFolder($0).path } ?? parent.path)
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    .lineLimit(2).truncationMode(.head)
                HStack {
                    Button("Choose folder…") {
                        if let u = MacFiles.choose(folder: true, message: "Choose where to save. A folder named after the CSV is made inside it.") {
                            folderPath = u.path; refreshCount()
                        }
                    }
                    .disabled(runner.isRunning)
                    Button("Show in Finder") {
                        let f = list.map(outFolder) ?? parent
                        try? FileManager.default.createDirectory(at: f, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(f)
                    }
                }
            } header: { Text("Save to") } footer: {
                Text("Each row becomes <id>.mp3 (mono, 24 kHz, 48 kbps) in a folder named after the CSV. Clips already there are skipped, so you can stop and carry on later.")
            }

            Section("Voice") {
                if voices.myVoices.isEmpty {
                    Text("No voices yet. Record one or import an .abvoice on the Voices page.").foregroundStyle(.secondary)
                } else {
                    Picker("Voice", selection: Binding(get: { voice?.id ?? "" }, set: { voiceID = $0 })) {
                        ForEach(voices.myVoices) { Text($0.displayName).tag($0.id) }
                    }
                    Picker("Language", selection: $language) {
                        ForEach(EngineKind.omnivoice.languages) { Text($0.name).tag($0.code) }
                    }
                    Stepper("Quality steps: \(steps)", value: $steps, in: 8...32, step: 4)
                    if let v = voice, v.transcript == nil || v.tooLong {
                        Text(v.tooLong ? "This voice is longer than 20 s; record a shorter one (5–15 s works best)."
                                       : "This voice has no words saved with it; OmniVoice needs them.")
                            .font(.caption).foregroundStyle(.orange)
                    }
                }
            }
            .disabled(runner.isRunning)

            Section {
                Toggle("Test: only the first \(Self.testRows) rows", isOn: $testFirst)
                    .disabled(runner.isRunning)
                HStack {
                    if runner.isRunning {
                        Button(role: .destructive) { runner.stop() } label: {
                            Label(runner.stopRequested ? "Stopping after this clip…" : "Stop", systemImage: "stop.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .controlSize(.large)
                        .disabled(runner.stopRequested)
                    } else {
                        Button { start() } label: {
                            Label(existingCount > 0 ? "Carry on" : "Start", systemImage: "play.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .controlSize(.large)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(list == nil || voice == nil || engine.isBusy)
                    }
                }
            } header: { Text("Run") } footer: {
                Text("The Mac won't go to sleep while it runs. The first run downloads OmniVoice (about 2 GB) if it isn't on this Mac yet.")
            }

            if let error {
                Section { Text(error).foregroundStyle(.red) }
            }
        }
        .formStyle(.grouped)
    }

    // right: how it's going
    private var progressPane: some View {
        VStack(alignment: .leading, spacing: 14) {
            if runner.total == 0 && !runner.isRunning {
                ContentUnavailableView("Nothing running", systemImage: "waveform",
                                       description: Text("Choose a CSV and your voice, then press Start."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(alignment: .firstTextBaseline) {
                    Text("\(runner.done) of \(runner.total)").font(.system(size: 34, weight: .bold)).monospacedDigit()
                    Spacer()
                    if runner.isRunning, let eta = runner.eta {
                        Text("about \(MacFiles.duration(eta)) left").font(.title3).foregroundStyle(.secondary)
                    }
                }
                ProgressView(value: Double(runner.done), total: Double(max(1, runner.total)))
                Grid(alignment: .leading, horizontalSpacing: 28, verticalSpacing: 6) {
                    GridRow {
                        stat("Made", "\(runner.made)")
                        stat("Skipped (already there)", "\(runner.existing)")
                        stat("Failed", "\(runner.failed.count)")
                        stat("Per clip", runner.secondsPerClip.map { String(format: "%.1f s", $0) } ?? "–")
                        stat("Running for", runner.started.map { MacFiles.duration(Date().timeIntervalSince($0)) } ?? "–")
                    }
                }
                if runner.isRunning {
                    Group {
                        if case .loading(let p, let msg) = engine.state {
                            Text("\(msg) \(Int(p * 100))%")
                        } else if let c = runner.current {
                            Text("Now: \(c.id)  “\(c.text)”")
                        }
                    }
                    .font(.headline).lineLimit(1)
                }
                if let m = runner.lastMessage {
                    Text(m).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Table(runner.recent) {
                    TableColumn("") { r in
                        Image(systemName: r.ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                            .foregroundStyle(r.ok ? Color.green : Color.red)
                    }
                    .width(22)
                    TableColumn("id", value: \.id).width(min: 70, ideal: 90)
                    TableColumn("Text", value: \.text)
                    TableColumn("Length") { r in
                        Text(r.ok ? String(format: "%.2f s", r.seconds) : r.note).foregroundStyle(r.ok ? Color.primary : Color.red)
                    }
                    .width(min: 70, ideal: 110)
                    TableColumn("") { r in
                        if r.ok, let list {
                            let url = BatchRunner.mp3URL(outFolder(list), r.id)
                            Button { player.toggle(url) } label: {
                                Image(systemName: player.playingURL == url ? "stop.fill" : "play.fill")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    .width(30)
                }
            }
        }
        .padding(20)
    }

    private func stat(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.title3.weight(.semibold)).monospacedDigit()
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func open(_ url: URL) {
        do {
            list = try BatchList.read(url)
            csvPath = url.path
            error = nil
            runner.lastMessage = nil
            refreshCount()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func refreshCount() {
        guard let list else { existingCount = 0; return }
        existingCount = BatchRunner.countExisting(list.rows, in: outFolder(list))
    }

    private func start() {
        guard let list, let voice else { return }
        var s = CloneEngine.Settings()
        s.language = language
        s.qualitySteps = steps
        let folder = outFolder(list)
        Task {
            await runner.run(list: list, limit: testFirst ? Self.testRows : nil, folder: folder,
                             voice: voice, settings: s, engine: engine, access: nil)
        }
    }
}

// MARK: - Voices

struct MacVoicesView: View {
    @EnvironmentObject var voices: VoiceStore
    @EnvironmentObject var player: Player
    @State private var selection: Voice.ID?
    @State private var recording = false
    @State private var confirmDelete: Voice?
    @State private var message: String?

    private var selected: Voice? { voices.voices.first { $0.id == selection } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button { recording = true } label: { Label("Record a new voice…", systemImage: "mic.fill") }
                    .buttonStyle(.borderedProminent)
                Button { importFile() } label: { Label("Import .abvoice…", systemImage: "square.and.arrow.down") }
                Spacer()
                Button { NSWorkspace.shared.open(voices.voicesDir) } label: { Label("Show in Finder", systemImage: "folder") }
            }
            Table(voices.voices, selection: $selection) {
                TableColumn("Voice") { v in Text(v.displayName).fontWeight(.medium) }
                    .width(min: 160, ideal: 220)
                TableColumn("Kind") { v in Text(v.isNative ? "Speaker clip" : "My voice").foregroundStyle(.secondary) }
                    .width(min: 80, ideal: 100)
                TableColumn("Length") { v in
                    Text(String(format: "%.1f s", v.seconds)).foregroundStyle(v.tooLong ? Color.orange : Color.primary)
                }
                .width(min: 60, ideal: 70)
                TableColumn("Words") { v in Text(v.transcript ?? "(none saved)").foregroundStyle(.secondary).lineLimit(2) }
                TableColumn("") { v in
                    Button { player.toggle(v.url) } label: {
                        Image(systemName: player.playingURL == v.url ? "stop.fill" : "play.fill")
                    }
                    .buttonStyle(.borderless)
                }
                .width(30)
            }
            .contextMenu(forSelectionType: Voice.ID.self) { ids in
                if let id = ids.first, let v = voices.voices.first(where: { $0.id == id }) {
                    Button("Save as .abvoice") { export(v) }
                    Button("Delete…", role: .destructive) { confirmDelete = v }
                }
            }
            HStack {
                Button("Save as .abvoice") { if let v = selected { export(v) } }.disabled(selected == nil)
                Button("Delete…", role: .destructive) { confirmDelete = selected }.disabled(selected == nil)
                Spacer()
                if let message { Text(message).foregroundStyle(.secondary).lineLimit(2) }
            }
            Text("OmniVoice copies a voice from one clip of about 5–15 seconds. For Welsh clips, record the Cymraeg statement: OmniVoice picks up your accent and rhythm from it. Voices from your iPhone come across as .abvoice files (AirDrop them, then Import).")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(20)
        .navigationTitle("Voices")
        .sheet(isPresented: $recording) { MacRecordSheet() }
        .confirmationDialog("Delete \(confirmDelete?.displayName ?? "")?", isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } })) {
            Button("Delete", role: .destructive) {
                if let v = confirmDelete { player.stop(); voices.delete(v); message = "Deleted \(v.displayName)." }
                confirmDelete = nil
            }
        } message: { Text("Its recording is deleted. Clips already made with it are kept. Save it as .abvoice first if you might want it again.") }
    }

    private func importFile() {
        let type = UTType(filenameExtension: "abvoice") ?? .data
        guard let url = MacFiles.choose(types: [type, .json, .data], message: "Choose an .abvoice file") else { return }
        do {
            let name = try voices.importABVoice(try ABVoiceFile.read(url))
            message = "Added \(name)."
            selection = name
        } catch {
            message = error.localizedDescription
        }
    }

    private func export(_ v: Voice) {
        do { MacFiles.reveal(try voices.exportABVoice(v)); message = "Saved \(v.displayName).abvoice in Voice files." }
        catch { message = error.localizedDescription }
    }
}

/// Read a statement aloud (Cymraeg by default) and save it as a voice.
struct MacRecordSheet: View {
    @EnvironmentObject var voices: VoiceStore
    @EnvironmentObject var player: Player
    @Environment(\.dismiss) private var dismiss
    @StateObject private var recorder = Recorder()
    @AppStorage("macRecordLanguage") private var language = "cy"
    @AppStorage("macRecordName") private var name = "Steven"
    @State private var error: String?

    private var statement: Statement { Statement(language: language, mixed: false) }
    private struct Choice: Hashable { let code: String; let title: String }
    private var choices: [Choice] {
        [Choice(code: "en", title: "English")] + Statement.languages.map { Choice(code: $0.code, title: $0.menuTitle) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Record a new voice").font(.title2.bold())
            HStack {
                TextField("Name", text: $name).frame(width: 200)
                Picker("Language", selection: $language) {
                    ForEach(choices, id: \.code) { Text($0.title).tag($0.code) }
                }
                .frame(width: 320)
            }
            .disabled(recorder.isRecording)
            Text("Read this aloud, clearly and at your normal pace:").foregroundStyle(.secondary)
            Text(statement.text)
                .font(.system(size: 26, weight: .medium))
                .lineSpacing(6)
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
                .textSelection(.enabled)
            HStack(spacing: 14) {
                Button {
                    player.stop()
                    recorder.isRecording ? recorder.stop() : recorder.start()
                } label: {
                    Label(recorder.isRecording ? "Stop" : (recorder.lastRecording == nil ? "Record" : "Record again"),
                          systemImage: recorder.isRecording ? "stop.fill" : "mic.fill")
                        .frame(minWidth: 120)
                }
                .controlSize(.large)
                .tint(.red)
                .buttonStyle(.borderedProminent)
                ProgressView(value: Double(recorder.level)).frame(width: 160).opacity(recorder.isRecording ? 1 : 0.3)
                Text(String(format: "%.1f s", recorder.elapsed)).monospacedDigit().foregroundStyle(.secondary)
                if let rec = recorder.lastRecording, !recorder.isRecording {
                    Button { player.toggle(rec) } label: {
                        Label(player.playingURL == rec ? "Stop" : "Listen back", systemImage: player.playingURL == rec ? "stop.fill" : "play.fill")
                    }
                }
            }
            if recorder.permissionDenied {
                Text("Microphone access is off: System Settings › Privacy & Security › Microphone › Voice Cloner.")
                    .foregroundStyle(.red)
            }
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { recorder.stop(); player.stop(); dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save voice") { save() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(recorder.lastRecording == nil || recorder.isRecording || name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 720)
    }

    private func save() {
        guard let rec = recorder.lastRecording else { return }
        player.stop()
        do {
            try voices.saveVoice(from: rec, name: name, transcript: statement.text, language: statement.rawValue)
            recorder.discard()
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

import SwiftUI
import AppKit
import AVFoundation
import AudioCommon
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
    case batch = "Batch", review = "Review", voices = "Voices"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .batch: return "list.number"
        case .review: return "checklist"
        case .voices: return "person.wave.2"
        }
    }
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
            case .review: MacReviewView()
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

    /// Where a list's clips go: the chosen folder (or Documents/Voice Cloner/Batch) / <csv name>.
    static func batchParent(_ folderPath: String) -> URL {
        folderPath.isEmpty ? home.appendingPathComponent("Batch", isDirectory: true)
                           : URL(fileURLWithPath: folderPath, isDirectory: true)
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
    @StateObject private var queue = ClipQueue()
    @State private var confirmRestart = false
    @State private var missing: [BatchList.Row] = []
    @State private var showMissing = false

    private static let testRows = 50
    private var voice: Voice? { voices.myVoices.first { $0.id == voiceID } ?? voices.myVoices.first }
    private var parent: URL { MacFiles.batchParent(folderPath) }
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
        .onChange(of: runner.made) { _, _ in refreshCount() }
        .confirmationDialog("Start \(list?.name ?? "this list") again?", isPresented: $confirmRestart, titleVisibility: .visible) {
            Button("Start again") { restart() }
        } message: {
            Text("The \(existingCount) clips made so far aren't deleted: their folder is renamed “\(list?.name ?? "") (before …)” and kept beside the new one. Then choose the voice and press Start.")
        }
        .onDisappear { queue.stop() }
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
                    LabeledContent("Already made") {
                        HStack {
                            Text("\(existingCount) of \(list.rows.count)")
                            if existingCount > 0 {
                                Button("Find static…") { findStatic() }
                                    .help("Listen through the finished clips for any that came out as static / hiss, and set them aside so Carry on makes them again.")
                                    .disabled(runner.checking != nil)
                                Button("Start again…") { confirmRestart = true }
                                    .help("Make every clip afresh, e.g. with a different voice. The clips made so far are kept in a renamed folder.")
                            }
                        }
                    }
                    if let c = runner.checking {
                        ProgressView(value: Double(c.done), total: Double(max(1, c.total))) {
                            Text("Checking for static: \(c.done) of \(c.total)").font(.caption)
                        }
                    }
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
                        Button { runner.isPaused ? runner.resume() : runner.pause() } label: {
                            Label(pauseTitle, systemImage: runner.isPaused ? "play.fill" : "pause.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .controlSize(.large)
                        .buttonStyle(.borderedProminent)
                        .disabled(runner.stopRequested)
                        Button(role: .destructive) { runner.stop() } label: {
                            Label(runner.stopRequested ? "Stopping…" : "Stop", systemImage: "stop.fill")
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
                        .disabled(list == nil || voice == nil || engine.isBusy || runner.checking != nil)
                    }
                }
            } header: { Text("Run") } footer: {
                Text("Pause waits for the clip it's on, keeps the voice model loaded, and Resume carries straight on. Stop ends the run; Carry on later skips everything already made, even after quitting. The Mac won't sleep while it runs (paused, it can), but closing the lid still sleeps it: the run then continues when you open it. Keep it plugged in for long lists. The first run downloads OmniVoice (about 2 GB).")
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
            if list != nil {
                PlayAllBar(queue: queue, count: existingCount,
                           countLabel: existingCount == 0 ? "No finished clips yet" : "\(existingCount) finished clips, in list order",
                           items: finishedClips, onStart: { player.stop() })
            }
            if runner.total == 0 && !runner.isRunning {
                ContentUnavailableView("Nothing running", systemImage: "waveform",
                                       description: Text(existingCount > 0 ? "Press Play all to listen to the clips made so far, or Carry on to make the rest."
                                                                           : "Choose a CSV and your voice, then press Start."))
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
                        stat("Retried (static)", "\(runner.retried)")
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
                if !missing.isEmpty && !runner.isRunning {
                    Picker("Show", selection: $showMissing) {
                        Text("This run").tag(false)
                        Text("Not made (\(missing.count))").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 320)
                }
                if showMissing && !missing.isEmpty && !runner.isRunning {
                    Text("These words have no clip yet. Carry on tries them again with the automatic retries; on the Review page, “Not made” can try them with new settings or let you record them by hand.")
                        .font(.caption).foregroundStyle(.secondary)
                    Table(missing) {
                        TableColumn("") { _ in Image(systemName: "xmark.octagon.fill").foregroundStyle(Color.red) }.width(22)
                        TableColumn("id", value: \.id).width(min: 70, ideal: 90)
                        TableColumn("Text", value: \.text)
                    }
                } else {
                Table(runner.recent) {
                    TableColumn("") { r in
                        Image(systemName: r.ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                            .foregroundStyle(r.ok ? Color.green : Color.red)
                    }
                    .width(22)
                    TableColumn("id", value: \.id).width(min: 70, ideal: 90)
                    TableColumn("Text", value: \.text)
                    TableColumn("Length") { r in
                        Text(r.ok ? String(format: "%.2f s", r.seconds) + (r.note.isEmpty ? "" : " · " + r.note) : r.note)
                            .foregroundStyle(r.ok ? Color.primary : Color.red)
                    }
                    .width(min: 70, ideal: 150)
                    TableColumn("") { r in
                        if r.ok, let list {
                            let url = BatchRunner.mp3URL(outFolder(list), r.id)
                            Button { queue.stop(); player.toggle(url) } label: {
                                Image(systemName: player.playingURL == url ? "stop.fill" : "play.fill")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    .width(30)
                }
                }
            }
        }
        .padding(20)
    }

    private var pauseTitle: String {
        if runner.isPaused { return runner.current == nil ? "Resume" : "Pausing after this clip…" }
        return "Pause"
    }

    /// Finished clips of the chosen list, in the CSV's order.
    private func finishedClips() -> [ClipQueue.Item] {
        guard let list else { return [] }
        let folder = outFolder(list)
        return list.rows.compactMap { r in
            BatchRunner.exists(folder, r.id) ? ClipQueue.Item(id: r.id, text: r.text, url: BatchRunner.mp3URL(folder, r.id)) : nil
        }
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

    private func findStatic() {
        guard let list else { return }
        queue.stop(); player.stop()
        let folder = outFolder(list)
        Task {
            _ = await runner.checkForStatic(list.rows, in: folder)
            refreshCount()
        }
    }

    private func restart() {
        guard let list else { return }
        queue.stop(); player.stop()
        do {
            let old = try BatchRunner.setAside(outFolder(list))
            runner.lastMessage = "Started again. The earlier clips are in “\(old.lastPathComponent)”."
            error = nil
        } catch {
            self.error = "Couldn't rename the folder: \(error.localizedDescription)"
        }
        refreshCount()
    }

    private func refreshCount() {
        guard let list else { existingCount = 0; missing = []; return }
        let f = outFolder(list)
        missing = list.rows.filter { !BatchRunner.exists(f, $0.id) }
        existingCount = list.rows.count - missing.count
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

// MARK: - Play all bar (shared by Batch and Review)

struct PlayAllBar: View {
    @ObservedObject var queue: ClipQueue
    let count: Int
    let countLabel: String
    let items: () -> [ClipQueue.Item]
    var isMarked: ((String) -> Bool)? = nil
    var toggleMark: ((String) -> Void)? = nil
    var onStart: () -> Void = {}
    var onTrim: ((String) -> Void)? = nil
    @State private var startID = ""
    @State private var marks = 0     // redraws the Mark button after a change

    var body: some View {
        HStack(spacing: 10) {
            if queue.isPlaying {
                Button { queue.previous() } label: { Image(systemName: "backward.fill") }
                    .help("Previous word (←)")
                    .keyboardShortcut(.leftArrow, modifiers: [])
                Button { queue.isPaused ? queue.resume() : queue.pause() } label: {
                    Label(queue.isPaused ? "Resume" : "Pause", systemImage: queue.isPaused ? "play.fill" : "pause.fill")
                        .frame(minWidth: 80)
                }
                .buttonStyle(.borderedProminent)
                .help("Pause / resume (space)")
                .keyboardShortcut(.space, modifiers: [])
                Button { queue.replay() } label: { Image(systemName: "arrow.counterclockwise") }
                    .help("Play this word again")
                Button { queue.next() } label: { Image(systemName: "forward.fill") }
                    .help("Next word (→)")
                    .keyboardShortcut(.rightArrow, modifiers: [])
                Button { queue.stop() } label: { Image(systemName: "stop.fill") }.help("Stop playing")
                if let c = queue.current {
                    if let toggleMark, let isMarked {
                        let on = isMarked(c.id)
                        Button { toggleMark(c.id); marks += 1 } label: {
                            Label(on ? "Marked wrong" : "Mark wrong", systemImage: on ? "xmark.circle.fill" : "xmark.circle")
                        }
                        .tint(on ? Color.red : nil)
                        .help("Tick this word as wrong, to re-record it (W)")
                        .keyboardShortcut("w", modifiers: [])
                        .id(marks)
                    }
                    if let onTrim, queue.isPaused {
                        Button { onTrim(c.id) } label: { Label("Trim…", systemImage: "scissors") }
                            .help("Trim this word's clip (T)")
                            .keyboardShortcut("t", modifiers: [])
                    }
                    Text("\(queue.isPaused ? "Paused at" : "Playing") \(queue.index + 1) of \(queue.items.count):  \(c.id)  “\(c.text)”")
                        .font(.headline)
                        .lineLimit(1).monospacedDigit()
                        .textSelection(.enabled)
                }
            } else {
                Button {
                    onStart()
                    queue.play(items(), from: startID)
                } label: { Label("Play all", systemImage: "play.fill") }
                .disabled(count == 0)
                Text("from id").foregroundStyle(.secondary)
                TextField("first", text: $startID).frame(width: 90).textFieldStyle(.roundedBorder)
                Text(countLabel).foregroundStyle(.secondary)
            }
            Spacer()
            Picker("Gap", selection: $queue.gap) {
                Text("No gap").tag(0.0)
                Text("0.5 s gap").tag(0.5)
                Text("1 s gap").tag(1.0)
            }
            .labelsHidden()
            .frame(width: 110)
        }
        .padding(10)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }
}

// MARK: - Review

/// Listen through a list's clips, tick the wrong ones, and re-record them by hand.
struct MacReviewView: View {
    @EnvironmentObject var player: Player
    @EnvironmentObject var voices: VoiceStore
    @EnvironmentObject var engine: CloneEngine
    @ObservedObject private var runner = BatchRunner.shared
    @AppStorage("batchVoice") private var voiceID = ""
    @AppStorage("batchLanguage") private var language = "cy"
    @AppStorage("batchSteps") private var steps = 16
    @AppStorage("macBatchFolder") private var folderPath = ""
    @AppStorage("macBatchCSV") private var csvPath = ""
    @StateObject private var queue = ClipQueue()
    @State private var list: BatchList?
    @State private var notes = ReviewNotes()
    @State private var finished: Set<String> = []
    @State private var filter = Filter.all
    @State private var rerecording = false
    @State private var rerecordRows: [BatchList.Row] = []
    @State private var trimming: BatchList.Row?
    @State private var search = ""
    @State private var selectedID: BatchList.Row.ID?
    @State private var error: String?

    enum Filter: String, CaseIterable, Identifiable {
        case all = "All", retried = "Retried", wrong = "Marked wrong", lastBatch = "Last try again", triedAgain = "All tried again", rerecorded = "Re-recorded", notMade = "Not made"
        var id: String { rawValue }
    }

    private var folder: URL? { list.map { MacFiles.batchParent(folderPath).appendingPathComponent($0.name, isDirectory: true) } }

    private func matches(_ id: String, _ f: Filter) -> Bool {
        if f == .notMade { return !finished.contains(id) }
        if f == .wrong { return notes.wrong.contains(id) }
        if f == .lastBatch { return lastBatchSet.contains(id) }
        guard finished.contains(id) else { return false }
        switch f {
        case .all: return true
        case .retried: return notes.retried.contains(id)
        case .wrong: return notes.wrong.contains(id)
        case .triedAgain: return notes.tries[id] != nil
        case .rerecorded: return notes.rerecorded.contains(id)
        case .notMade, .wrong, .lastBatch: return false
        }
    }
    private var lastBatchSet: Set<String> { Set(notes.lastBatch) }

    private func matchesSearch(_ r: BatchList.Row) -> Bool {
        let q = search.trimmingCharacters(in: .whitespaces)
        return q.isEmpty || r.text.localizedStandardContains(q) || r.id.hasPrefix(q)
    }
    private var rows: [BatchList.Row] { list?.rows.filter { matches($0.id, filter) && matchesSearch($0) } ?? [] }
    /// Rows the shown list can play (those with a clip).
    private var playable: [BatchList.Row] { rows.filter { finished.contains($0.id) } }
    /// What Try again / Re-record work on: the marked words, or on "Not made" every word shown.
    private var actionRows: [BatchList.Row] { filter == .notMade ? rows : wrongRows }
    private func count(_ f: Filter) -> Int { list?.rows.reduce(0) { $0 + (matches($1.id, f) ? 1 : 0) } ?? 0 }
    private var wrongRows: [BatchList.Row] { list?.rows.filter { matches($0.id, .wrong) } ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let list, let folder {
                HStack {
                    Text(list.name + ".csv").font(.title3.bold())
                    Text(folder.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                    Spacer()
                    Button { reload() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                }
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search words or ids (e.g. ymlacio or 01234)", text: $search)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 360)
                        .onChange(of: search) { _, _ in queue.stop() }
                    if !search.isEmpty {
                        Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.borderless)
                        Text("\(rows.count) found").foregroundStyle(.secondary)
                    }
                }
                Picker("Show", selection: $filter) {
                    ForEach(Filter.allCases) { f in Text("\(f.rawValue) (\(count(f)))").tag(f) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .onChange(of: filter) { _, _ in queue.stop() }

                PlayAllBar(queue: queue, count: playable.count,
                           countLabel: filter == .notMade ? "These words have no clip yet" : "\(playable.count) clips: \(filter.rawValue.lowercased())",
                           items: { playable.map { ClipQueue.Item(id: $0.id, text: $0.text, url: BatchRunner.mp3URL(folder, $0.id)) } },
                           isMarked: { notes.wrong.contains($0) },
                           toggleMark: { toggleWrong($0) },
                           onStart: { player.stop() },
                           onTrim: { id in trimming = list.rows.first { $0.id == id } })

                // follows Play all: the word being spoken is highlighted and kept in the middle
                ScrollViewReader { proxy in
                    Table(rows, selection: $selectedID) {
                        TableColumn("Wrong") { r in
                            Toggle("", isOn: Binding(get: { notes.wrong.contains(r.id) }, set: { _ in toggleWrong(r.id) }))
                                .toggleStyle(.checkbox)
                                .labelsHidden()
                        }
                        .width(46)
                        TableColumn("id", value: \.id).width(min: 70, ideal: 90)
                        TableColumn("Text", value: \.text)
                        TableColumn("Notes") { r in
                            Text([finished.contains(r.id) ? nil : "not made yet",
                                  notes.retried.contains(r.id) ? "retried" : nil,
                                  notes.tries[r.id].map { "tried again ×\($0)" + (lastBatchSet.contains(r.id) ? " (last)" : "") },
                                  notes.rerecorded.contains(r.id) ? "re-recorded" : nil,
                                  notes.trimmed.contains(r.id) ? "trimmed" : nil].compactMap { $0 }.joined(separator: ", "))
                                .foregroundStyle(.secondary)
                        }
                        .width(min: 80, ideal: 130)
                        TableColumn("") { r in
                            let url = BatchRunner.mp3URL(folder, r.id)
                            HStack(spacing: 12) {
                                Button { queue.stop(); player.toggle(url) } label: {
                                    Image(systemName: player.playingURL == url ? "stop.fill" : "play.fill")
                                }
                                .help("Play")
                                Button { queue.stop(); player.stop(); trimming = r } label: { Image(systemName: "scissors") }
                                    .help("Trim this clip (cut static at the start or end)")
                            }
                            .disabled(!finished.contains(r.id))
                            .buttonStyle(.borderless)
                        }
                        .width(56)
                    }
                    .onChange(of: queue.current?.id) { _, id in
                        guard let id else { return }
                        selectedID = id
                        withAnimation(.easeInOut(duration: 0.25)) { proxy.scrollTo(id, anchor: .center) }
                    }
                }

                if runner.isRunning {
                    HStack(spacing: 12) {
                        ProgressView(value: Double(runner.made + runner.failed.count), total: Double(max(1, runner.total)))
                            .frame(maxWidth: 260)
                        Text(runner.current.map { "Trying again: \($0.id) “\($0.text)”" } ?? "Working…").lineLimit(1)
                        Spacer()
                        Button("Stop") { runner.stop() }.disabled(runner.stopRequested)
                    }
                } else if let m = runner.lastMessage {
                    Text(m).foregroundStyle(.secondary)
                }
                HStack {
                    Button { tryAgain() } label: {
                        Label(filter == .notMade ? "Try these again with new settings (\(actionRows.count))"
                                                 : "Try again with new settings (\(actionRows.count))", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(actionRows.isEmpty || runner.isRunning || engine.isBusy || voice == nil)
                    .help("Remake the marked words with OmniVoice using different settings each time. The old clips are kept in _replaced.")
                    Button { queue.stop(); player.stop(); rerecordRows = actionRows; rerecording = true } label: {
                        Label(filter == .notMade ? "Record these by hand (\(actionRows.count))…"
                                                 : "Re-record by hand (\(actionRows.count))…", systemImage: "mic.fill")
                    }
                    .disabled(actionRows.isEmpty || runner.isRunning)
                    if !notes.wrong.isEmpty {
                        Button("Clear all marks") {
                            notes = ReviewNotes.edit(folder) { $0.wrong.removeAll() }
                        }
                    }
                    Spacer()
                    Text(voice.map { "Try again uses \($0.displayName) (set on the Batch page)." } ?? "Choose a voice on the Batch page.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let error { Text(error).foregroundStyle(.red) }
            } else {
                ContentUnavailableView("No list yet", systemImage: "checklist",
                                       description: Text("Choose a CSV on the Batch page first."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(20)
        .navigationTitle("Review")
        .onAppear { reload() }
        .onDisappear { queue.stop() }
        .onChange(of: runner.isRunning) { _, running in if !running { reload() } }
        .sheet(item: $trimming, onDismiss: reload) { r in
            if let folder { MacTrimSheet(row: r, folder: folder) }
        }
        .sheet(isPresented: $rerecording, onDismiss: reload) {
            if let folder { MacRerecordSheet(rows: rerecordRows, folder: folder, voice: voice) }
        }
    }

    private func reload() {
        guard !csvPath.isEmpty, FileManager.default.fileExists(atPath: csvPath) else { list = nil; return }
        do {
            let l = try BatchList.read(URL(fileURLWithPath: csvPath))
            list = l
            let f = MacFiles.batchParent(folderPath).appendingPathComponent(l.name, isDirectory: true)
            notes = ReviewNotes.load(f)
            finished = Set(l.rows.filter { BatchRunner.exists(f, $0.id) }.map(\.id))
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private var voice: Voice? { voices.myVoices.first { $0.id == voiceID } ?? voices.myVoices.first }

    private func tryAgain() {
        guard let folder, let voice else { return }
        queue.stop(); player.stop()
        var st = CloneEngine.Settings()
        st.language = language
        st.qualitySteps = steps
        let todo = actionRows
        Task {
            await runner.tryAgain(todo, in: folder, voice: voice, settings: st, engine: engine)
            reload()
            filter = .lastBatch
        }
    }

    private func toggleWrong(_ id: String) {
        guard let folder else { return }
        notes = ReviewNotes.edit(folder) { n in
            if n.wrong.contains(id) { n.wrong.remove(id) } else { n.wrong.insert(id) }
        }
    }
}

/// Goes through the marked words one at a time: say the word yourself, optionally turned into
/// the batch voice (e.g. Lucy's), listen, then save it in place of the clip.
struct MacRerecordSheet: View {
    let rows: [BatchList.Row]
    let folder: URL
    let voice: Voice?                 // the batch voice to turn recordings into
    @EnvironmentObject var player: Player
    @EnvironmentObject var engine: CloneEngine
    @Environment(\.dismiss) private var dismiss
    @StateObject private var recorder = Recorder()
    @AppStorage("rerecordConvert") private var convert = true
    @State private var index = 0
    @State private var done: Set<String> = []
    @State private var message: String?
    @State private var result: [Float]?        // what Save will write (converted or as recorded)
    @State private var resultURL: URL?
    @State private var working = false

    private var row: BatchList.Row? { rows.indices.contains(index) ? rows[index] : nil }
    private static let recURL = FileManager.default.temporaryDirectory.appendingPathComponent("rerecord.wav")
    private var converting: Bool { convert && voice != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Re-record marked words").font(.title2.bold())
                Spacer()
                Text("\(min(index + 1, rows.count)) of \(rows.count) · \(done.count) saved").foregroundStyle(.secondary).monospacedDigit()
            }
            if let row {
                VStack(spacing: 6) {
                    Text(row.text).font(.system(size: 56, weight: .bold)).minimumScaleFactor(0.4).lineLimit(2)
                    Text("id \(row.id)" + (done.contains(row.id) ? " · saved" : "")).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 14))

                Toggle(isOn: $convert) {
                    Text(voice.map { "Turn my recording into \($0.displayName)'s voice" } ?? "Turn my recording into the batch voice (choose one on the Batch page)")
                }
                .disabled(voice == nil || recorder.isRecording || working)
                .onChange(of: convert) { _, _ in Task { await prepare() } }

                HStack(spacing: 14) {
                    let old = BatchRunner.mp3URL(folder, row.id)
                    Button { player.toggle(old) } label: {
                        Label(player.playingURL == old ? "Stop" : "Hear the current clip", systemImage: "speaker.wave.2")
                    }
                    .disabled(recorder.isRecording || !FileManager.default.fileExists(atPath: old.path))
                    Spacer()
                    Button {
                        player.stop()
                        if recorder.isRecording {
                            recorder.stop()
                            Task { await prepare() }
                        } else {
                            result = nil; resultURL = nil; message = nil
                            recorder.start(to: Self.recURL)
                        }
                    } label: {
                        Label(recorder.isRecording ? "Stop" : (recorder.lastRecording == nil ? "Record" : "Record again"),
                              systemImage: recorder.isRecording ? "stop.fill" : "mic.fill")
                            .frame(minWidth: 120)
                    }
                    .controlSize(.large)
                    .tint(.red)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut("r", modifiers: [])
                    .disabled(working)
                    ProgressView(value: Double(recorder.level)).frame(width: 110).opacity(recorder.isRecording ? 1 : 0.3)
                    Text(String(format: "%.1f s", recorder.elapsed)).monospacedDigit().foregroundStyle(.secondary)
                }
                HStack(spacing: 14) {
                    if working {
                        ProgressView().controlSize(.small)
                        Text(engine.state.loadingText ?? "Turning it into \(voice?.displayName ?? "the voice")…")
                            .foregroundStyle(.secondary)
                    } else if let url = resultURL {
                        Button { player.toggle(url) } label: {
                            Label(player.playingURL == url ? "Stop" : (converting ? "Listen (in \(voice?.name ?? "the") voice)" : "Listen back"),
                                  systemImage: "play.fill")
                        }
                        .keyboardShortcut("l", modifiers: [])
                        if converting, let rec = recorder.lastRecording {
                            Button { player.toggle(rec) } label: {
                                Label(player.playingURL == rec ? "Stop" : "Hear what I recorded", systemImage: "person.wave.2")
                            }
                        }
                    }
                }
                if recorder.permissionDenied {
                    Text("Microphone access is off: System Settings › Privacy & Security › Microphone › Voice Cloner.").foregroundStyle(.red)
                }
            } else {
                Text(rows.isEmpty ? "No words are marked." : "That's all the marked words.").font(.title3)
                    .frame(maxWidth: .infinity, minHeight: 160)
            }
            if let message { Text(message).foregroundStyle(.secondary) }
            HStack {
                Button { go(-1) } label: { Label("Previous", systemImage: "chevron.left") }
                    .disabled(index == 0 || recorder.isRecording || working)
                Button { go(1) } label: { Label("Skip", systemImage: "chevron.right") }
                    .disabled(row == nil || recorder.isRecording || working)
                Spacer()
                Button("Done") { recorder.stop(); player.stop(); dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(working)
                Button("Save and next") { save() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(row == nil || result == nil || recorder.isRecording || working)
            }
            Text("Say the word clearly, the way it should sound. With the switch on, the voice converter keeps your pronunciation and gives it \(voice?.name ?? "the batch voice")'s voice (the first time downloads the converter, about 1 GB). R records / stops, L listens, Return saves.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(24)
        .frame(width: 780)
    }

    /// Makes what Save will write: the recording trimmed and levelled, converted if switched on.
    private func prepare() async {
        guard let rec = recorder.lastRecording, !recorder.isRecording else { return }
        result = nil; resultURL = nil; message = nil
        do {
            var s = try AudioFileLoader.load(url: rec, targetSampleRate: BatchRunner.sampleRate)
            s = BatchRunner.tidy(s)
            guard s.count > BatchRunner.sampleRate / 10 else { message = "That recording was too quiet or too short. Record again."; return }
            if converting, let voice {
                working = true
                defer { working = false }
                s = BatchRunner.tidy(try await engine.convert(s, into: voice))
            }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("rerecord-result-\(UUID().uuidString.prefix(6)).wav")
            try WAVWriter.write(samples: s, sampleRate: BatchRunner.sampleRate, to: url)
            result = s; resultURL = url
            player.toggle(url)              // play it straight away
        } catch {
            working = false
            message = "Couldn't make it: \(error.localizedDescription)"
        }
    }

    private func go(_ n: Int) {
        player.stop()
        recorder.discard()
        result = nil; resultURL = nil; message = nil
        index = max(0, min(rows.count, index + n))
    }

    private func save() {
        guard let row, let s = result else { return }
        player.stop()
        do {
            try BatchRunner.setOldClipAside(folder, row.id)     // the old clip is kept in _replaced
            try BatchRunner.writeMP3(s, to: BatchRunner.mp3URL(folder, row.id))
            ReviewNotes.edit(folder) { $0.wrong.remove(row.id); $0.rerecorded.insert(row.id) }
            done.insert(row.id)
            message = "Saved \(row.id) “\(row.text)”."
            recorder.discard()
            result = nil; resultURL = nil
            index += 1
        } catch {
            message = "Couldn't save: \(error.localizedDescription)"
        }
    }
}

/// Trim one clip: drag the start and end handles (or Auto to cut static at the start), listen, save.
struct MacTrimSheet: View {
    let row: BatchList.Row
    let folder: URL
    @EnvironmentObject var player: Player
    @Environment(\.dismiss) private var dismiss
    @State private var samples: [Float] = []
    @State private var start = 0
    @State private var end = 0
    @State private var message: String?
    @State private var previewURL: URL?
    @State private var dragging: Bool?          // true = start handle, false = end handle

    private let sr = BatchRunner.sampleRate
    private var url: URL { BatchRunner.mp3URL(folder, row.id) }
    private func secs(_ n: Int) -> String { String(format: "%.2f s", Double(n) / Double(sr)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("Trim “\(row.text)”").font(.title2.bold())
                Text("id \(row.id)").foregroundStyle(.secondary)
                Spacer()
                Text("Keeping \(secs(start)) – \(secs(end)) (\(secs(end - start)) of \(secs(samples.count)))")
                    .monospacedDigit().foregroundStyle(.secondary)
            }
            GeometryReader { geo in
                let w = max(1, geo.size.width), total = max(1, samples.count)
                let xs = w * CGFloat(start) / CGFloat(total), xe = w * CGFloat(end) / CGFloat(total)
                ZStack(alignment: .topLeading) {
                    Canvas { ctx, size in
                        guard !samples.isEmpty else { return }
                        let mid = size.height / 2, cols = Int(size.width)
                        let per = max(1, samples.count / max(1, cols))
                        let peak = max(0.01, samples.reduce(Float(0)) { max($0, abs($1)) })
                        var path = Path()
                        for c in 0..<cols {
                            let a = c * samples.count / cols, b = min(samples.count, a + per)
                            var lo: Float = 0, hi: Float = 0
                            var i = a
                            while i < b { lo = min(lo, samples[i]); hi = max(hi, samples[i]); i += 1 }
                            let y1 = mid - CGFloat(hi / peak) * mid * 0.92, y2 = mid - CGFloat(lo / peak) * mid * 0.92
                            path.addRect(CGRect(x: CGFloat(c), y: y1, width: 1, height: max(1, y2 - y1)))
                        }
                        ctx.fill(path, with: .color(.primary))
                    }
                    // cut parts dimmed
                    Rectangle().fill(Color.black.opacity(0.45)).frame(width: max(0, xs))
                    Rectangle().fill(Color.black.opacity(0.45)).frame(width: max(0, w - xe)).offset(x: xe)
                    // handles
                    Rectangle().fill(Color.accentColor).frame(width: 3).offset(x: xs - 1.5)
                    Rectangle().fill(Color.accentColor).frame(width: 3).offset(x: xe - 1.5)
                    if let ph = playheadX(w) {
                        Rectangle().fill(Color.red).frame(width: 2).offset(x: ph)
                    }
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                    let pos = Int(max(0, min(1, g.location.x / w)) * CGFloat(total))
                    if dragging == nil { dragging = abs(g.startLocation.x - xs) <= abs(g.startLocation.x - xe) }
                    if dragging == true { start = min(pos, end - sr / 20) } else { end = max(pos, start + sr / 20) }
                    start = max(0, start); end = min(samples.count, end)
                    previewURL = nil
                }.onEnded { _ in dragging = nil })
            }
            .frame(height: 200)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .clipShape(RoundedRectangle(cornerRadius: 12))

            HStack(spacing: 10) {
                Button { playKept() } label: {
                    Label(previewURL != nil && player.playingURL == previewURL ? "Stop" : "Play what's kept", systemImage: "play.fill")
                }
                .keyboardShortcut(.space, modifiers: [])
                Button { player.toggle(url) } label: { Label(player.playingURL == url ? "Stop" : "Play the whole clip", systemImage: "speaker.wave.2") }
                Spacer()
                Button { autoTrim() } label: { Label("Auto: cut static at start and end", systemImage: "wand.and.stars") }
                Button("Reset") { start = 0; end = samples.count; previewURL = nil }
            }
            if let message { Text(message).foregroundStyle(.secondary) }
            HStack {
                Text("Drag the blue lines (the nearest one moves). Darkened parts are cut. The old clip is kept in _replaced.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { player.stop(); dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(samples.isEmpty || (start == 0 && end == samples.count))
            }
        }
        .padding(24)
        .frame(width: 820)
        .onAppear(perform: load)
    }

    private func playheadX(_ w: CGFloat) -> CGFloat? { nil }

    private func load() {
        do {
            samples = try AudioFileLoader.load(url: url, targetSampleRate: sr)
            start = 0; end = samples.count
            if let r = NoiseCheck.voicedRange(samples), r.lowerBound > sr * 12 / 100 || samples.count - r.upperBound > sr * 25 / 100 {
                message = "This clip seems to have \(r.lowerBound > sr * 12 / 100 ? "static at the start" : "a long tail"): try Auto."
            }
        } catch {
            message = "Couldn't open the clip: \(error.localizedDescription)"
        }
    }

    private func autoTrim() {
        guard let r = NoiseCheck.voicedRange(samples) else { message = "Couldn't find the word in this clip."; return }
        start = r.lowerBound; end = r.upperBound; previewURL = nil
        message = "Keeping \(secs(start)) – \(secs(end)). Play it to check, then Save."
        playKept()
    }

    /// The kept part with very short fades, so the cut doesn't click.
    private func kept() -> [Float] {
        var k = Array(samples[start..<end])
        let n = min(sr * 8 / 1000, k.count / 2)
        for i in 0..<n {
            let g = Float(i) / Float(n)
            k[i] *= g
            k[k.count - 1 - i] *= g
        }
        return k
    }

    private func playKept() {
        if let u = previewURL, player.playingURL == u { player.stop(); return }
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("trim-\(UUID().uuidString.prefix(6)).wav")
        guard (try? WAVWriter.write(samples: kept(), sampleRate: sr, to: u)) != nil else { return }
        previewURL = u
        player.toggle(u)
    }

    private func save() {
        player.stop()
        do {
            let k = kept()
            try BatchRunner.setOldClipAside(folder, row.id)
            try BatchRunner.writeMP3(k, to: url)
            ReviewNotes.edit(folder) { $0.wrong.remove(row.id); $0.trimmed.insert(row.id) }
            dismiss()
        } catch {
            message = "Couldn't save: \(error.localizedDescription)"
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

// MARK: - Play all

/// Plays a list of clips one after another, with an optional gap between them.
@MainActor
final class ClipQueue: NSObject, ObservableObject, AVAudioPlayerDelegate {
    struct Item: Identifiable { let id: String; let text: String; let url: URL }

    @Published private(set) var items: [Item] = []
    @Published private(set) var index = 0
    @Published private(set) var isPlaying = false
    /// Paused: nothing moves on by itself. ⏮ / ⏭ / ↺ still play a word, then it waits again.
    @Published private(set) var isPaused = false
    @Published var gap: Double = 0.5
    /// The current word has finished (we're in the gap before the next one).
    private var finishedCurrent = false
    private var player: AVAudioPlayer?
    private var pending: Task<Void, Never>?

    var current: Item? { isPlaying && items.indices.contains(index) ? items[index] : nil }

    /// Starts at the clip whose id is `from` (or the first one after it); empty = the start.
    func play(_ list: [Item], from: String = "") {
        stop()
        guard !list.isEmpty else { return }
        items = list
        isPaused = false
        let start = from.trimmingCharacters(in: .whitespaces)
        index = start.isEmpty ? 0 : (list.firstIndex { $0.id >= start } ?? 0)
        isPlaying = true
        playCurrent()
    }

    func next() { guard isPlaying else { return }; advance(by: 1) }
    func previous() { guard isPlaying else { return }; advance(by: -1) }
    func replay() { guard isPlaying else { return }; advance(by: 0) }

    func pause() {
        guard isPlaying, !isPaused else { return }
        pending?.cancel(); pending = nil
        player?.pause()
        isPaused = true
    }

    /// Carries on: finishes the word if it was paused part-way, otherwise goes on to the next.
    func resume() {
        guard isPlaying, isPaused else { return }
        isPaused = false
        if !finishedCurrent, let p = player, p.currentTime > 0, p.currentTime < p.duration {
            p.play()
        } else {
            advance(by: 1)
        }
    }

    func stop() {
        pending?.cancel(); pending = nil
        player?.stop(); player = nil
        isPlaying = false
        isPaused = false
    }

    private func advance(by n: Int) {
        pending?.cancel(); pending = nil
        player?.stop()
        index = max(0, index + n)
        if index >= items.count { stop() } else { playCurrent() }
    }

    private func playCurrent() {
        guard isPlaying, items.indices.contains(index) else { stop(); return }
        finishedCurrent = false
        do {
            let p = try AVAudioPlayer(contentsOf: items[index].url)
            p.delegate = self
            p.play()
            player = p
        } catch {
            advance(by: 1)      // skip a clip that can't be read
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ p: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            guard self.isPlaying, p === self.player else { return }
            self.finishedCurrent = true
            if self.isPaused { return }      // paused: wait here until Resume
            let wait = self.gap
            self.pending = Task { @MainActor in
                if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
                if !Task.isCancelled { self.advance(by: 1) }
            }
        }
    }
}

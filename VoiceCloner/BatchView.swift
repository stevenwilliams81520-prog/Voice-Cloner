import SwiftUI
import UniformTypeIdentifiers
import MLX

// MARK: - CSV

/// A CSV with at least the columns `id` and `text` (any other columns are ignored).
struct BatchList {
    struct Row { let id: String; let text: String }
    let name: String        // file name without .csv: the output folder's name
    let rows: [Row]

    enum ReadError: LocalizedError {
        case unreadable, noColumns, empty
        var errorDescription: String? {
            switch self {
            case .unreadable: return "Couldn't read that file. It should be a UTF-8 .csv file."
            case .noColumns: return "The first line must name the columns, including id and text (for example: id,text)."
            case .empty: return "There are no rows with both an id and a text."
            }
        }
    }

    static func read(_ url: URL) throws -> BatchList {
        let ok = url.startAccessingSecurityScopedResource()
        defer { if ok { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
        else { throw ReadError.unreadable }
        let table = parse(text)
        guard let header = table.first else { throw ReadError.noColumns }
        let cols = header.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        guard let idCol = cols.firstIndex(of: "id"), let textCol = cols.firstIndex(of: "text") else { throw ReadError.noColumns }
        var rows: [Row] = []
        for r in table.dropFirst() where r.count > max(idCol, textCol) {
            let id = safeID(r[idCol])
            let t = r[textCol].trimmingCharacters(in: .whitespacesAndNewlines)
            if !id.isEmpty && !t.isEmpty { rows.append(Row(id: id, text: t)) }
        }
        guard !rows.isEmpty else { throw ReadError.empty }
        return BatchList(name: url.deletingPathExtension().lastPathComponent, rows: rows)
    }

    /// RFC 4180 CSV: commas, "quoted, fields", doubled "" quotes, CRLF or LF line ends, optional BOM.
    static func parse(_ s: String) -> [[String]] {
        var table: [[String]] = []
        var row: [String] = []
        var field = ""
        var quoted = false
        var chars = Array(s.unicodeScalars)
        if chars.first == "\u{FEFF}" { chars.removeFirst() }
        var i = 0
        func endField() { row.append(field); field = "" }
        func endRow() {
            endField()
            if !(row.count == 1 && row[0].isEmpty) { table.append(row) }
            row = []
        }
        while i < chars.count {
            let c = chars[i]
            if quoted {
                if c == "\"" {
                    if i + 1 < chars.count && chars[i + 1] == "\"" { field.unicodeScalars.append("\""); i += 1 }
                    else { quoted = false }
                } else {
                    field.unicodeScalars.append(c)
                }
            } else if c == "\"" {
                quoted = true
            } else if c == "," {
                endField()
            } else if c == "\r" {
                if i + 1 < chars.count && chars[i + 1] == "\n" { i += 1 }
                endRow()
            } else if c == "\n" {
                endRow()
            } else {
                field.unicodeScalars.append(c)
            }
            i += 1
        }
        if !field.isEmpty || !row.isEmpty { endRow() }
        return table
    }

    /// Keeps ids usable as file names (they're 00001, 0003_a and so on, so normally unchanged).
    static func safeID(_ raw: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: bad).joined(separator: "_")
    }
}

// MARK: - Runner

/// Generates every row of a CSV as <id>.mp3 in a folder named after the CSV.
/// Clips that already exist are skipped, so a batch can be stopped and started again.
@MainActor
final class BatchRunner: ObservableObject {
    static let shared = BatchRunner()

    nonisolated static let sampleRate = 24000
    nonisolated static let kbps = 48

    @Published private(set) var isRunning = false
    @Published private(set) var stopRequested = false
    @Published private(set) var total = 0          // rows in this run (all, or the first N)
    @Published private(set) var existing = 0       // already made before this run started
    @Published private(set) var made = 0           // made in this run
    @Published private(set) var failed: [String] = []
    @Published private(set) var current: BatchList.Row?
    @Published private(set) var secondsPerClip: Double?
    @Published private(set) var started: Date?
    @Published var lastMessage: String?

    var done: Int { existing + made + failed.count }
    var remaining: Int { max(0, total - done) }
    var eta: TimeInterval? { secondsPerClip.map { $0 * Double(remaining) } }

    private var genSeconds: Double = 0

    nonisolated static func mp3URL(_ folder: URL, _ id: String) -> URL { folder.appendingPathComponent(id + ".mp3") }

    nonisolated static func exists(_ folder: URL, _ id: String) -> Bool {
        let u = mp3URL(folder, id)
        let size = (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return size > 0
    }

    /// How many of `rows` already have a clip in `folder`.
    nonisolated static func countExisting(_ rows: [BatchList.Row], in folder: URL) -> Int {
        rows.reduce(0) { $0 + (exists(folder, $1.id) ? 1 : 0) }
    }

    func stop() { if isRunning { stopRequested = true } }

    func run(list: BatchList, limit: Int?, folder: URL, voice: Voice, settings: CloneEngine.Settings,
             engine: CloneEngine, access: URL?) async {
        guard !isRunning else { return }
        let scoped = access?.startAccessingSecurityScopedResource() ?? false
        defer { if scoped { access?.stopAccessingSecurityScopedResource() } }

        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        catch { lastMessage = "Couldn't make the folder \(folder.lastPathComponent): \(error.localizedDescription)"; return }

        let rows = limit.map { Array(list.rows.prefix($0)) } ?? list.rows
        total = rows.count
        existing = Self.countExisting(rows, in: folder)
        made = 0; failed = []; genSeconds = 0; secondsPerClip = nil
        started = Date(); lastMessage = nil
        isRunning = true; stopRequested = false
        ScreenAwake.set("batch", true)
        defer {
            isRunning = false; stopRequested = false; current = nil
            ScreenAwake.set("batch", false)
            MLX.Memory.clearCache()
        }

        var log = "id,result,seconds\n"
        for row in rows {
            if stopRequested { break }
            if Self.exists(folder, row.id) { continue }
            current = row
            let t0 = Date()
            do {
                var s = try await engine.speakSamples(text: row.text, voice: voice, settings: settings)
                s = Self.tidy(s)
                try Self.writeMP3(s, to: Self.mp3URL(folder, row.id))
                made += 1
                genSeconds += Date().timeIntervalSince(t0)
                secondsPerClip = genSeconds / Double(made)
                log += "\(row.id),ok,\(String(format: "%.2f", Double(s.count) / Double(Self.sampleRate)))\n"
            } catch {
                failed.append(row.id)
                log += "\(row.id),failed: \(error.localizedDescription.replacingOccurrences(of: ",", with: ";")),\n"
                // problems that would fail every row: stop instead of trying them all
                if let ce = error as? CloneError, ce == .notReady || ce == .noTranscript || ce == .voiceTooLong {
                    lastMessage = ce == .notReady ? "The voice model couldn't be loaded." : ce.localizedDescription
                    break
                }
            }
            if made > 0 && made % 25 == 0 { MLX.Memory.clearCache() }
            await Task.yield()
        }
        // a small record of this run, kept beside the clips
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        try? log.write(to: folder.appendingPathComponent("_batch_log_\(stamp).csv"), atomically: true, encoding: .utf8)

        let word = stopRequested ? "Stopped" : "Finished"
        lastMessage = (lastMessage.map { $0 + " " } ?? "") +
            "\(word): made \(made), skipped \(existing) that already existed" +
            (failed.isEmpty ? "." : ", \(failed.count) failed (\(failed.prefix(8).joined(separator: ", "))\(failed.count > 8 ? "…" : "")). Start again to retry them.")
    }

    /// Trims silence at both ends (keeping 60 ms), and levels to a steady peak so words match in volume.
    nonisolated static func tidy(_ s: [Float]) -> [Float] {
        guard !s.isEmpty else { return s }
        let peak = s.reduce(Float(0)) { max($0, abs($1)) }
        guard peak > 0 else { return s }
        let th = max(peak * 0.02, 0.002)
        let pad = sampleRate * 6 / 100
        var a = 0, b = s.count - 1
        while a < b && abs(s[a]) < th { a += 1 }
        while b > a && abs(s[b]) < th { b -= 1 }
        let out = Array(s[max(0, a - pad)...min(s.count - 1, b + pad)])
        let k = 0.89 / peak    // about -1 dB
        return out.map { $0 * k }
    }

    /// Writes mono 24 kHz 48 kbps MP3 via LAME, first to a temporary name, so a clip interrupted
    /// half-way never counts as done.
    nonisolated static func writeMP3(_ s: [Float], to url: URL) throws {
        let part = url.appendingPathExtension("part")
        try? FileManager.default.removeItem(at: part)
        let rc = s.withUnsafeBufferPointer { buf in
            part.path.withCString { path in
                vc_write_mp3(buf.baseAddress, Int32(buf.count), Int32(sampleRate), Int32(kbps), path)
            }
        }
        guard rc == 0 else {
            try? FileManager.default.removeItem(at: part)
            throw NSError(domain: "MP3", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: "MP3 encoding failed (\(rc))."])
        }
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: part, to: url)
    }
}

// MARK: - Screen

struct BatchView: View {
    @EnvironmentObject var voices: VoiceStore
    @EnvironmentObject var engine: CloneEngine
    @ObservedObject private var runner = BatchRunner.shared
    @AppStorage("batchVoice") private var voiceName = ""
    @AppStorage("batchLanguage") private var language = "cy"
    @AppStorage("batchSteps") private var steps = 16
    @AppStorage("batchTestFirst") private var testFirst = true
    @AppStorage("batchFolderBookmark") private var folderBookmark = Data()
    @State private var list: BatchList?
    @State private var error: String?
    @State private var picking: Pick?
    @State private var existingCount = 0
    private enum Pick: Identifiable { case csv, folder; var id: Int { self == .csv ? 0 : 1 } }

    private static let testRows = 50
    private var voice: Voice? { voices.myVoices.first { $0.id == voiceName } ?? voices.myVoices.first }

    /// The parent folder chosen by the user (kept between launches), or the app's own Documents/Batch.
    private var parent: (url: URL, scoped: URL?) {
        if !folderBookmark.isEmpty {
            var stale = false
            if let u = try? URL(resolvingBookmarkData: folderBookmark, bookmarkDataIsStale: &stale) { return (u, u) }
        }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return (docs.appendingPathComponent("Batch", isDirectory: true), nil)
    }
    private func outFolder(_ l: BatchList) -> URL { parent.url.appendingPathComponent(l.name, isDirectory: true) }
    private var rowsThisRun: Int { guard let list else { return 0 }; return testFirst ? min(Self.testRows, list.rows.count) : list.rows.count }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button { picking = .csv } label: { Label(list == nil ? "Choose a CSV file" : "Choose a different CSV", systemImage: "doc.text") }
                        .disabled(runner.isRunning)
                    if let list {
                        LabeledContent("File", value: list.name + ".csv")
                        LabeledContent("Rows", value: "\(list.rows.count)")
                        LabeledContent("Already made", value: "\(existingCount) of \(list.rows.count)")
                        Text("First: \(list.rows.prefix(3).map { "\($0.id) “\($0.text)”" }.joined(separator: ", "))")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } header: { Text("List") } footer: {
                    Text("Columns id and text (others are ignored). Each row's text is spoken and saved as <id>.mp3: mono, 24 kHz, 48 kbps.")
                }

                Section {
                    LabeledContent("Saving to", value: list.map { "\(parent.url.lastPathComponent)/\($0.name)" } ?? parent.url.lastPathComponent)
                    Button { picking = .folder } label: { Label("Choose where to save…", systemImage: "folder") }
                        .disabled(runner.isRunning)
                    if !folderBookmark.isEmpty {
                        Button("Use the app's own folder instead") { folderBookmark = Data(); refreshCount() }
                            .disabled(runner.isRunning)
                    }
                } header: { Text("Folder") } footer: {
                    Text("A folder named after the CSV is made inside the one you choose. Clips already in it are skipped, so you can stop and carry on later. On a Mac, choose something like Documents or Desktop; otherwise they go in the app's own folder (Files › Voice Cloner › Batch).")
                }

                Section("Voice") {
                    if voices.myVoices.isEmpty {
                        Text("Record your voice on the My Voice tab first.").foregroundStyle(.secondary)
                    } else {
                        Picker("Voice", selection: Binding(get: { voice?.id ?? "" }, set: { voiceName = $0 })) {
                            ForEach(voices.myVoices) { Text($0.displayName).tag($0.id) }
                        }
                        Picker("Language", selection: $language) {
                            ForEach(EngineKind.omnivoice.languages) { Text($0.name).tag($0.code) }
                        }
                        Stepper("Quality steps: \(steps)", value: $steps, in: 8...32, step: 4)
                        if let v = voice, v.transcript == nil || v.tooLong {
                            Text(v.tooLong ? "This voice is longer than 20 s; re-record it (5–15 s works best)." : "This voice has no words saved with it; OmniVoice needs them.")
                                .font(.footnote).foregroundStyle(.orange)
                        }
                    }
                }
                .disabled(runner.isRunning)

                Section {
                    Toggle("Test: only the first \(Self.testRows) rows", isOn: $testFirst)
                        .disabled(runner.isRunning)
                    if runner.isRunning {
                        Button(role: .destructive) { runner.stop() } label: {
                            Label(runner.stopRequested ? "Stopping after this clip…" : "Stop", systemImage: "stop.fill")
                        }
                        .disabled(runner.stopRequested)
                    } else {
                        Button { start() } label: {
                            Label(existingCount > 0 ? "Carry on" : "Start", systemImage: "play.fill").bold()
                        }
                        .disabled(list == nil || voice == nil || engine.isBusy)
                    }
                    progress
                } header: { Text("Run") } footer: {
                    Text("Keep Voice Cloner open while it runs (the screen stays on). The first run downloads OmniVoice (about 2 GB) if it isn't already on this device.")
                }

                if let m = runner.lastMessage {
                    Section { Text(m) }
                }
                if let error {
                    Section { Text(error).foregroundStyle(.red) }
                }
            }
            .navigationTitle("Batch")
            .sheet(item: $picking) { p in
                DocumentPicker(types: p == .csv ? [.commaSeparatedText, .plainText, .text] : [.folder]) { url in
                    p == .csv ? openCSV(url) : setFolder(url)
                }
            }
            .onChange(of: runner.isRunning) { _, running in if !running { refreshCount() } }
        }
    }

    @ViewBuilder private var progress: some View {
        if runner.total > 0 && (runner.isRunning || runner.done > 0) {
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: Double(runner.done), total: Double(max(1, runner.total)))
                Text("\(runner.done) of \(runner.total) · \(runner.made) made, \(runner.existing) skipped\(runner.failed.isEmpty ? "" : ", \(runner.failed.count) failed")")
                    .font(.footnote).monospacedDigit()
                if let spc = runner.secondsPerClip {
                    Text(String(format: "%.1f s per clip", spc) + (runner.isRunning ? " · about \(Self.duration(runner.eta ?? 0)) left" : ""))
                        .font(.footnote).foregroundStyle(.secondary).monospacedDigit()
                } else if runner.isRunning {
                    Text(engine.state == .ready ? "Working out the time left…" : statusText).font(.footnote).foregroundStyle(.secondary)
                }
                if let c = runner.current, runner.isRunning {
                    Text("Now: \(c.id) “\(c.text)”").font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .padding(.vertical, 4)
        }
    }

    private var statusText: String {
        if case .loading(let p, let msg) = engine.state { return "\(msg) \(Int(p * 100))%" }
        return "Working out the time left…"
    }

    static func duration(_ t: TimeInterval) -> String {
        let s = Int(t.rounded())
        if s < 60 { return "\(s) s" }
        if s < 3600 { return "\(s / 60) min" }
        return "\(s / 3600) h \((s % 3600) / 60) min"
    }

    private func openCSV(_ url: URL) {
        do { list = try BatchList.read(url); error = nil; runner.lastMessage = nil; refreshCount() }
        catch { self.error = error.localizedDescription }
    }

    private func setFolder(_ url: URL) {
        let ok = url.startAccessingSecurityScopedResource()
        defer { if ok { url.stopAccessingSecurityScopedResource() } }
        if let b = try? url.bookmarkData() { folderBookmark = b; error = nil; refreshCount() }
        else { error = "Couldn't keep access to that folder. Try another one." }
    }

    private func refreshCount() {
        guard let list else { existingCount = 0; return }
        let p = parent
        let ok = p.scoped?.startAccessingSecurityScopedResource() ?? false
        defer { if ok { p.scoped?.stopAccessingSecurityScopedResource() } }
        existingCount = BatchRunner.countExisting(list.rows, in: outFolder(list))
    }

    private func start() {
        guard let list, let voice else { return }
        var s = CloneEngine.Settings()
        s.language = language
        s.qualitySteps = steps
        let p = parent
        Task {
            await runner.run(list: list, limit: testFirst ? Self.testRows : nil, folder: outFolder(list),
                             voice: voice, settings: s, engine: engine, access: p.scoped)
        }
    }
}

/// UIKit's file / folder picker (one sheet for both, so the two never clash).
struct DocumentPicker: UIViewControllerRepresentable {
    let types: [UTType]
    let onPick: (URL) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let vc = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: false)
        vc.allowsMultipleSelection = false
        vc.delegate = context.coordinator
        return vc
    }
    func updateUIViewController(_ vc: UIDocumentPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(onPick) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        init(_ onPick: @escaping (URL) -> Void) { self.onPick = onPick }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let u = urls.first { onPick(u) }
        }
    }
}

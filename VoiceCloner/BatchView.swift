import SwiftUI
import UniformTypeIdentifiers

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
                        Button { runner.isPaused ? runner.resume() : runner.pause() } label: {
                            Label(runner.isPaused ? "Resume" : "Pause (after this clip)", systemImage: runner.isPaused ? "play.fill" : "pause.fill")
                        }
                        .disabled(runner.stopRequested)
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

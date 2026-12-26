import Foundation
import MLX

// Batch mode's engine, shared by the iPhone Batch tab and the Mac app.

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
    /// Paused between clips: the voice model stays loaded, so Resume carries straight on.
    @Published private(set) var isPaused = false
    @Published private(set) var total = 0          // rows in this run (all, or the first N)
    @Published private(set) var existing = 0       // already made before this run started
    @Published private(set) var made = 0           // made in this run
    @Published private(set) var failed: [String] = []
    @Published private(set) var current: BatchList.Row?
    @Published private(set) var secondsPerClip: Double?
    @Published private(set) var started: Date?
    @Published var lastMessage: String?
    /// The clips handled in this run, newest first (shown as a table on the Mac).
    @Published private(set) var recent: [Result] = []

    struct Result: Identifiable {
        let id: String
        let text: String
        let ok: Bool
        let seconds: Double     // length of the clip
        let note: String
    }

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

    /// Start again without losing anything: the folder of clips made so far is renamed
    /// "<name> (before 26 Dec 2026 14.30)" beside it, so the next run makes every clip afresh.
    nonisolated static func setAside(_ folder: URL) throws -> URL {
        let f = DateFormatter()
        f.dateFormat = "d MMM yyyy HH.mm"
        let base = "\(folder.lastPathComponent) (before \(f.string(from: Date())))"
        var dest = folder.deletingLastPathComponent().appendingPathComponent(base, isDirectory: true)
        var n = 2
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = folder.deletingLastPathComponent().appendingPathComponent("\(base) \(n)", isDirectory: true)
            n += 1
        }
        try FileManager.default.moveItem(at: folder, to: dest)
        return dest
    }

    func stop() { if isRunning { stopRequested = true; isPaused = false } }
    func pause() { if isRunning && !stopRequested { isPaused = true } }
    func resume() { isPaused = false }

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
        made = 0; failed = []; genSeconds = 0; secondsPerClip = nil; recent = []
        started = Date(); lastMessage = nil
        isRunning = true; stopRequested = false; isPaused = false
        ScreenAwake.set("batch", true)
        defer {
            isRunning = false; stopRequested = false; isPaused = false; current = nil
            ScreenAwake.set("batch", false)
            MLX.Memory.clearCache()
        }

        var log = "id,result,seconds\n"
        for row in rows {
            if isPaused {
                // let the Mac / iPhone sleep while paused; nothing is lost
                current = nil
                ScreenAwake.set("batch", false)
                while isPaused && !stopRequested { try? await Task.sleep(nanoseconds: 300_000_000) }
                ScreenAwake.set("batch", true)
            }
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
                let secs = Double(s.count) / Double(Self.sampleRate)
                log += "\(row.id),ok,\(String(format: "%.2f", secs))\n"
                note(Result(id: row.id, text: row.text, ok: true, seconds: secs, note: ""))
            } catch {
                failed.append(row.id)
                note(Result(id: row.id, text: row.text, ok: false, seconds: 0, note: error.localizedDescription))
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

    private func note(_ r: Result) {
        recent.insert(r, at: 0)
        if recent.count > 500 { recent.removeLast(recent.count - 500) }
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


import Foundation
import Accelerate
import AudioCommon
import MLX

// Batch mode's engine, shared by the iPhone Batch tab and the Mac app.

// MARK: - CSV

/// A CSV with at least the columns `id` and `text` (any other columns are ignored).
struct BatchList {
    struct Row: Identifiable { let id: String; let text: String }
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
    /// Words that first came out as static and were fixed by a retry, in this run.
    @Published private(set) var retried = 0
    /// While checking finished clips for static: (checked, total).
    @Published private(set) var checking: (done: Int, total: Int)?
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

    /// What to try, in order, until a word sounds like speech.
    nonisolated static func attempts(for text: String, steps: Int) -> [(text: String, duration: Double?, steps: Int?)] {
        let stop = text.last.map { ".!?…".contains($0) } == true ? text : text + "."
        return [
            (text, nil, nil),       // as written, length estimated from the text
            (stop, nil, nil),       // with a full stop
            (stop, 1.8, nil),       // a fixed, slightly longer length
            (text, 2.4, nil),
            (stop, 2.0, max(32, steps * 2)),   // more quality steps
        ]
    }

    /// The n-th "try again" for a word (n = 1, 2, 3…): each uses settings the batch didn't, so the
    /// result is different every time (OmniVoice gives the same clip for the same settings).
    nonisolated static func variant(_ n: Int, text: String, steps: Int) -> (text: String, duration: Double?, steps: Int?) {
        let stop = text.last.map { ".!?…".contains($0) } == true ? text : text + "."
        let cap = text.prefix(1).uppercased() + text.dropFirst()
        let list: [(String, Double?, Int?)] = [
            (stop, 1.5, 24), (text, 2.0, 24), (cap + ".", nil, 24), (stop, 2.8, nil),
            (text, 1.6, 40), (cap + "!", 2.2, nil), (stop, 2.4, 40), (text, 3.0, 24),
        ]
        let v = list[(max(1, n) - 1) % list.count]
        let round = (max(1, n) - 1) / list.count          // later rounds nudge the length again
        let dur: Double? = v.1.map { $0 + 0.3 * Double(round) } ?? (round > 0 ? 1.4 + 0.3 * Double(round) : nil)
        let st: Int? = v.2 ?? steps
        return (text: v.0, duration: dur, steps: st)
    }

    /// Review's "Try again": remakes `rows` with new settings each time. The old clip goes into
    /// _replaced (never overwritten) and the word is unmarked, ready to listen to again.
    func tryAgain(_ rows: [BatchList.Row], in folder: URL, voice: Voice, settings: CloneEngine.Settings,
                  engine: CloneEngine) async {
        guard !isRunning, !rows.isEmpty else { return }
        ReviewNotes.edit(folder) { $0.lastBatch = rows.map(\.id) }
        total = rows.count; existing = 0; made = 0; failed = []; retried = 0
        genSeconds = 0; secondsPerClip = nil; recent = []; started = Date(); lastMessage = nil
        isRunning = true; stopRequested = false; isPaused = false
        ScreenAwake.set("batch", true)
        defer {
            isRunning = false; stopRequested = false; isPaused = false; current = nil
            ScreenAwake.set("batch", false)
            MLX.Memory.clearCache()
        }
        for row in rows {
            if stopRequested { break }
            current = row
            let t0 = Date()
            var n = ReviewNotes.load(folder).tries[row.id] ?? 0
            do {
                var s: [Float] = []
                for _ in 0..<4 {                       // skip any setting that comes out as static
                    n += 1
                    let v = Self.variant(n, text: row.text, steps: settings.qualitySteps)
                    let raw = try await engine.speakSamples(text: v.text, voice: voice, settings: settings,
                                                            duration: v.duration, steps: v.steps)
                    if !NoiseCheck.isStatic(raw) { s = raw; break }
                }
                if s.isEmpty { throw BatchError.staticOnly(4) }
                s = Self.tidy(s)
                try Self.setOldClipAside(folder, row.id)
                try Self.writeMP3(s, to: Self.mp3URL(folder, row.id))
                ReviewNotes.edit(folder) { $0.wrong.remove(row.id); $0.tries[row.id] = n }
                made += 1
                genSeconds += Date().timeIntervalSince(t0)
                secondsPerClip = genSeconds / Double(made)
                note(Result(id: row.id, text: row.text, ok: true, seconds: Double(s.count) / Double(Self.sampleRate), note: "try \(n)"))
            } catch {
                ReviewNotes.edit(folder) { $0.tries[row.id] = n }
                failed.append(row.id)
                note(Result(id: row.id, text: row.text, ok: false, seconds: 0, note: error.localizedDescription))
            }
        }
        lastMessage = "Tried again: \(made) remade\(failed.isEmpty ? "" : ", \(failed.count) failed"). Listen to them under “Last try again”; tick any still wrong to try once more or re-record."
    }

    /// Moves an existing <id>.mp3 into _replaced (as "<id> 2.mp3" etc. if one is already there).
    nonisolated static func setOldClipAside(_ folder: URL, _ id: String) throws {
        let target = mp3URL(folder, id)
        guard FileManager.default.fileExists(atPath: target.path) else { return }
        let keep = folder.appendingPathComponent("_replaced", isDirectory: true)
        try FileManager.default.createDirectory(at: keep, withIntermediateDirectories: true)
        var dest = keep.appendingPathComponent(target.lastPathComponent)
        var n = 2
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = keep.appendingPathComponent("\(id) \(n).mp3"); n += 1
        }
        try FileManager.default.moveItem(at: target, to: dest)
    }

    /// Checks the finished clips of `rows` for static. Static ones are moved into "_static" inside
    /// the folder (not deleted), so Carry on makes them again, with the automatic retries.
    /// Returns their ids.
    func checkForStatic(_ rows: [BatchList.Row], in folder: URL) async -> [String] {
        guard !isRunning, checking == nil else { return [] }
        let todo = rows.filter { Self.exists(folder, $0.id) }
        checking = (0, todo.count)
        defer { checking = nil }
        var bad: [String] = []
        let staticDir = folder.appendingPathComponent("_static", isDirectory: true)
        for (i, row) in todo.enumerated() {
            let url = Self.mp3URL(folder, row.id)
            let isStatic = await Task.detached(priority: .userInitiated) { () -> Bool in
                guard let s = try? AudioFileLoader.load(url: url, targetSampleRate: BatchRunner.sampleRate), !s.isEmpty else { return false }
                return NoiseCheck.isStatic(s)
            }.value
            if isStatic {
                try? FileManager.default.createDirectory(at: staticDir, withIntermediateDirectories: true)
                let dest = staticDir.appendingPathComponent(url.lastPathComponent)
                try? FileManager.default.removeItem(at: dest)
                if (try? FileManager.default.moveItem(at: url, to: dest)) != nil { bad.append(row.id) }
            }
            if i % 10 == 0 || i == todo.count - 1 { checking = (i + 1, todo.count) }
        }
        lastMessage = bad.isEmpty
            ? "Checked \(todo.count) clips: none were static."
            : "Found \(bad.count) static clip\(bad.count == 1 ? "" : "s"): \(bad.prefix(12).joined(separator: ", "))\(bad.count > 12 ? "…" : ""). They've been moved into the _static folder; press Carry on to make them again (static words are now retried automatically)."
        return bad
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
        made = 0; failed = []; retried = 0; genSeconds = 0; secondsPerClip = nil; recent = []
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
                // OmniVoice is deterministic, so a word that comes out as static would do so every time.
                // Very short words sometimes do; changing the inputs (a full stop, a fixed length,
                // more steps) gives the model a different start, so try those until it sounds like speech.
                var s: [Float] = []
                var tries = 0
                for a in Self.attempts(for: row.text, steps: settings.qualitySteps) {
                    if tries > 0 && stopRequested { break }
                    tries += 1
                    let raw = try await engine.speakSamples(text: a.text, voice: voice, settings: settings,
                                                            duration: a.duration, steps: a.steps)
                    if !NoiseCheck.isStatic(raw) { s = raw; break }
                }
                if s.isEmpty { throw BatchError.staticOnly(tries) }
                if tries > 1 {
                    retried += 1
                    ReviewNotes.edit(folder) { $0.retried.insert(row.id) }
                }
                s = Self.tidy(s)
                try Self.writeMP3(s, to: Self.mp3URL(folder, row.id))
                made += 1
                genSeconds += Date().timeIntervalSince(t0)
                secondsPerClip = genSeconds / Double(made)
                let secs = Double(s.count) / Double(Self.sampleRate)
                log += "\(row.id),ok,\(String(format: "%.2f", secs))\n"
                note(Result(id: row.id, text: row.text, ok: true, seconds: secs, note: tries > 1 ? "fixed on try \(tries)" : ""))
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
            "\(word): made \(made)\(retried > 0 ? " (\(retried) needed a retry)" : ""), skipped \(existing) that already existed" +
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


enum BatchError: LocalizedError {
    case staticOnly(Int)
    var errorDescription: String? {
        switch self {
        case .staticOnly(let n): return "came out as static on all \(n) tries"
        }
    }
}

/// Tells a spoken word from static / hiss: real voiced speech has a steady pitch (found with YIN),
/// noise doesn't. Tested on static from OmniVoice, white / pink / brown noise and spoken words.
enum NoiseCheck {
    struct Frame { let start: Int; let loud: Bool; let pitched: Bool }   // start in input samples

    /// 40 ms frames every 20 ms: is each one loud, and does it have a voice-like pitch (YIN)?
    static func frames(_ s: [Float], sampleRate: Int = 24000) -> [Frame] {
        let n = s.count / 2
        guard n > 0 else { return [] }
        // half the sample rate is plenty for pitch, and four times quicker
        var x = [Float](repeating: 0, count: n)
        for i in 0..<n { x[i] = (s[2 * i] + s[2 * i + 1]) * 0.5 }
        let r = sampleRate / 2
        let win = r * 40 / 1000, hop = r * 20 / 1000, w = win / 2
        let tmin = r / 400, tmax = r / 70          // 70–400 Hz voices
        guard x.count > win, w + tmax <= win else { return [] }
        var starts: [Int] = []
        var i = 0
        while i + win < x.count { starts.append(i); i += hop }
        guard !starts.isEmpty else { return [] }
        var out: [Frame] = []
        x.withUnsafeBufferPointer { xp in
            guard let base = xp.baseAddress else { return }
            var rms = [Float](repeating: 0, count: starts.count)
            for (k, st) in starts.enumerated() {
                var m: Float = 0
                vDSP_measqv(base + st, 1, &m, vDSP_Length(win))
                rms[k] = m.squareRoot()
            }
            let th = max((rms.max() ?? 0) * 0.15, 0.005)
            var d = [Float](repeating: 0, count: tmax + 1)
            for (k, st) in starts.enumerated() {
                guard rms[k] > th else { out.append(Frame(start: st * 2, loud: false, pitched: false)); continue }
                let f = base + st
                var zc = 0
                for j in 1..<win where (f[j] >= 0) != (f[j - 1] >= 0) { zc += 1 }
                if Double(zc) / Double(win - 1) >= 0.3 {          // clearly unvoiced
                    out.append(Frame(start: st * 2, loud: true, pitched: false)); continue
                }
                var e0: Float = 0
                vDSP_svesq(f, 1, &e0, vDSP_Length(w))
                var et = e0
                for t in 0...tmax {
                    if t > 0 { et += f[t + w - 1] * f[t + w - 1] - f[t - 1] * f[t - 1] }
                    var c: Float = 0
                    vDSP_dotpr(f, 1, f + t, 1, &c, vDSP_Length(w))
                    d[t] = max(0, e0 + et - 2 * c)
                }
                var cum: Float = 0, best = Float.greatestFiniteMagnitude
                for t in 1...tmax {
                    cum += d[t]
                    let dn = cum > 1e-12 ? d[t] * Float(t) / cum : 1
                    if t >= tmin && dn < best { best = dn }
                }
                out.append(Frame(start: st * 2, loud: true, pitched: best < 0.25))
            }
        }
        return out
    }

    /// Share (0...1) of the clip's loud frames that have a voice-like pitch. Static ≈ 0, speech ≈ 0.8–1.
    static func pitchedFraction(_ s: [Float], sampleRate: Int = 24000) -> Double {
        let f = frames(s, sampleRate: sampleRate).filter(\.loud)
        return f.isEmpty ? 0 : Double(f.filter(\.pitched).count) / Double(f.count)
    }

    static func isStatic(_ s: [Float]) -> Bool { pitchedFraction(s) < 0.2 }

    /// Where the voice is: from a little before its first pitched frame (so a starting consonant
    /// like c / p / s is kept) to a little after its last. Static before or after is left out.
    static func voicedRange(_ s: [Float], sampleRate: Int = 24000) -> Range<Int>? {
        let f = frames(s, sampleRate: sampleRate)
        // need two pitched frames in a row, so a lone blip in the static isn't taken for the word
        var first: Int?
        for k in 0..<max(0, f.count - 1) where f[k].pitched && f[k + 1].pitched { first = k; break }
        guard let a = first, let b = f.lastIndex(where: \.pitched) else { return nil }
        let frameLen = sampleRate * 40 / 1000
        let lo = max(0, f[a].start - sampleRate * 9 / 100)            // 90 ms before
        let hi = min(s.count, f[b].start + frameLen + sampleRate * 15 / 100)   // 150 ms after
        return lo < hi ? lo..<hi : nil
    }
}

/// Review notes for a folder of clips, kept beside them in _review.json: which words needed a
/// retry, which were marked wrong while listening, and which were re-recorded by hand.
struct ReviewNotes: Codable, Equatable {
    var retried: Set<String> = []
    var wrong: Set<String> = []
    var rerecorded: Set<String> = []
    /// How many times each word has been tried again from Review (each time with different settings).
    var tries: [String: Int] = [:]
    /// Words whose clip was trimmed by hand.
    var trimmed: Set<String> = []
    /// The words in the most recent Review "Try again", so they can be found and checked afterwards.
    var lastBatch: [String] = []

    enum CodingKeys: String, CodingKey { case retried, wrong, rerecorded, tries, trimmed, lastBatch }
    init() {}
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        retried = try c.decodeIfPresent(Set<String>.self, forKey: .retried) ?? []
        wrong = try c.decodeIfPresent(Set<String>.self, forKey: .wrong) ?? []
        rerecorded = try c.decodeIfPresent(Set<String>.self, forKey: .rerecorded) ?? []
        tries = try c.decodeIfPresent([String: Int].self, forKey: .tries) ?? [:]
        trimmed = try c.decodeIfPresent(Set<String>.self, forKey: .trimmed) ?? []
        lastBatch = try c.decodeIfPresent([String].self, forKey: .lastBatch) ?? []
    }

    static func url(_ folder: URL) -> URL { folder.appendingPathComponent("_review.json") }

    static func load(_ folder: URL) -> ReviewNotes {
        guard let d = try? Data(contentsOf: url(folder)),
              let n = try? JSONDecoder().decode(ReviewNotes.self, from: d) else { return ReviewNotes() }
        return n
    }

    func save(_ folder: URL) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? JSONEncoder().encode(self).write(to: Self.url(folder), options: .atomic)
    }

    @discardableResult
    static func edit(_ folder: URL, _ change: (inout ReviewNotes) -> Void) -> ReviewNotes {
        var n = load(folder)
        change(&n)
        n.save(folder)
        return n
    }
}

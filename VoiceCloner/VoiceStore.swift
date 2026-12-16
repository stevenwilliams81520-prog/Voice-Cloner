import Foundation
import AudioCommon

/// Fixed language labels shown in brackets after voice and clip names, e.g. "Steven (Cymraeg)".
enum LanguageLabel {
    /// Safe for file names: "Basa (Cameroon)" → "Basa - Cameroon", no slashes, colons or brackets.
    static func of(_ code: String) -> String {
        let raw = rawName(code)
        let cleaned = raw
            .replacingOccurrences(of: " (", with: " - ")
            .components(separatedBy: CharacterSet(charactersIn: "()/\\:,;\"*?<>|")).joined()
            .trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? code : cleaned
    }

    private static func rawName(_ code: String) -> String {
        // "<language> + English" voices, e.g. "en-kw" → "English + Kernewek"
        if code.hasPrefix("en-") { return "English + " + rawName(String(code.dropFirst(3))) }
        if let statement = Statement.languages.first(where: { $0.code == code }) { return statement.native }
        switch code {
        case "cy": return "Cymraeg"
        case "ga": return "Gaeilge"
        case "br": return "Brezhoneg"
        case "kw": return "Kernewek"
        case "gv": return "Gaelg"
        case "en": return "English"
        default:
            return Language.omnivoice.first { $0.code == code }?.name
                ?? Locale(identifier: "en_GB").localizedString(forLanguageCode: code)
                ?? code
        }
    }

    /// Splits "Name (Label)" into ("Name", "Label"). No brackets → (whole, nil).
    static func split(_ stem: String) -> (name: String, label: String?) {
        guard stem.hasSuffix(")"), let open = stem.lastIndex(of: "("), open > stem.startIndex else {
            return (stem, nil)
        }
        let name = stem[..<open].trimmingCharacters(in: .whitespaces)
        let label = String(stem[stem.index(after: open)..<stem.index(before: stem.endIndex)])
        return name.isEmpty ? (stem, nil) : (name, label)
    }
}

struct Voice: Identifiable, Hashable {
    /// The editable part of the name, e.g. "Steven".
    let name: String
    let url: URL
    /// What was said in the recording (helps OmniVoice). nil if unknown.
    var transcript: String?
    /// Language the recording was spoken in, e.g. "en" or "cy".
    var language: String
    /// A clip of a native speaker, used only for pronunciation in native-accent mode.
    var isNative = false
    /// File name without extension, e.g. "Steven (Cymraeg)". Unique.
    var id: String { url.deletingPathExtension().lastPathComponent }
    var languageLabel: String { LanguageLabel.of(language) }
    var displayName: String { "\(name) (\(languageLabel))" }

    /// Length of the saved clip (16-bit mono 24 kHz WAV).
    var seconds: Double {
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return Double(max(0, bytes - 44)) / 2 / 24000
    }

    /// Voices saved by the first version used the long statement; OmniVoice works best with 3–15 s.
    var tooLong: Bool { seconds > 20.5 }
}

/// Saved next to each voice's WAV as <name>.json
private struct VoiceInfo: Codable {
    var transcript: String?
    var language: String
    var native: Bool?
}

struct Clip: Identifiable, Hashable {
    let url: URL
    let date: Date
    var id: URL { url }
    private var parts: (name: String, label: String?) { LanguageLabel.split(url.deletingPathExtension().lastPathComponent) }
    /// The editable part of the name.
    var title: String { parts.name }
    /// The fixed language label (may be nil for clips made before labels existed).
    var languageLabel: String? { parts.label }
    var displayName: String { languageLabel.map { "\(title) (\($0))" } ?? title }
}

enum VoiceError: LocalizedError {
    case tooShort(Double)
    case tooLong(Double)
    var errorDescription: String? {
        switch self {
        case .tooShort(let s):
            return String(format: "That clip is only %.1f seconds of speech. Read the whole statement (about 10 seconds).", s)
        case .tooLong(let s):
            return String(format: "That clip is %.0f seconds of speech. The voice models work best with 5–15 seconds, so record just the statement, or pick a shorter clip.", s)
        }
    }
}

/// Saves voice reference clips (Documents/Voices) and generated audio (Documents/Clips).
/// Both folders show up in the Files app under "On My iPhone > Voice Cloner".
@MainActor
final class VoiceStore: ObservableObject {
    @Published private(set) var voices: [Voice] = []
    /// Your own voices (not native-speaker clips).
    var myVoices: [Voice] { voices.filter { !$0.isNative } }
    var nativeClips: [Voice] { voices.filter { $0.isNative } }
    @Published private(set) var clips: [Clip] = []

    static let sampleRate = 24000
    /// OmniVoice recommends a 3–10 s reference; Chatterbox only uses the first ~10 s anyway.
    static let maxSeconds = 20.0
    let voicesDir: URL
    let clipsDir: URL

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        voicesDir = docs.appendingPathComponent("Voices", isDirectory: true)
        clipsDir = docs.appendingPathComponent("Clips", isDirectory: true)
        for d in [voicesDir, clipsDir] {
            try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        refresh()
    }

    func refresh() {
        let fm = FileManager.default
        voices = ((try? fm.contentsOfDirectory(at: voicesDir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.lowercased() == "wav" }
            .map { url -> Voice in
                let infoURL = url.deletingPathExtension().appendingPathExtension("json")
                let info = (try? Data(contentsOf: infoURL)).flatMap { try? JSONDecoder().decode(VoiceInfo.self, from: $0) }
                let lang = info?.language ?? "en"
                let stem = url.deletingPathExtension().lastPathComponent
                // Strip the "(Label)" suffix to get the editable name.
                let parts = LanguageLabel.split(stem)
                let name = parts.label == LanguageLabel.of(lang) ? parts.name : stem
                return Voice(name: name, url: url, transcript: info?.transcript, language: lang,
                             isNative: info?.native ?? false)
            }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        clips = ((try? fm.contentsOfDirectory(at: clipsDir, includingPropertiesForKeys: [.creationDateKey])) ?? [])
            .filter { $0.pathExtension.lowercased() == "wav" }
            .map { url in
                let date = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                return Clip(url: url, date: date)
            }
            .sorted { $0.date > $1.date }
    }

    static func cleanName(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " -_"))
        let cleaned = String(raw.unicodeScalars.filter { allowed.contains($0) })
            .trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? "My voice" : cleaned
    }

    /// A file URL in `dir` named "<name> (<label>).<ext>" that doesn't exist yet.
    /// Never overwrites: adds " 2", " 3"… to the name until it's free.
    static func freeURL(in dir: URL, name: String, label: String?, ext: String, ignoring: URL? = nil) -> URL {
        let fm = FileManager.default
        var n = 1
        while true {
            let base = n == 1 ? name : "\(name) \(n)"
            let file = label.map { "\(base) (\($0)).\(ext)" } ?? "\(base).\(ext)"
            let url = dir.appendingPathComponent(file)
            if url == ignoring || !fm.fileExists(atPath: url.path) { return url }
            n += 1
        }
    }

    /// Converts any recording (wav, m4a, mp3...) into a clean 24 kHz reference clip,
    /// saved as a NEW voice (existing voices are never overwritten).
    /// Returns the saved voice's display name and length in seconds.
    @discardableResult
    func saveVoice(from source: URL, name: String, transcript: String?, language: String,
                   native: Bool = false) throws -> (name: String, seconds: Double) {
        let samples = try AudioFileLoader.load(url: source, targetSampleRate: Self.sampleRate)
        return try saveVoice(samples: samples, name: name, transcript: transcript, language: language, native: native)
    }

    /// Same as above, from samples already at 24 kHz (for example from the clip editor).
    @discardableResult
    func saveVoice(samples input: [Float], name: String, transcript: String?, language: String,
                   native: Bool = false) throws -> (name: String, seconds: Double) {
        var samples = Self.trimSilence(input, sampleRate: Self.sampleRate)
        // Shorten long pauses inside the clip, as OmniVoice's own preparation does.
        samples = Self.shortenPauses(samples, sampleRate: Self.sampleRate)
        let seconds = Double(samples.count) / Double(Self.sampleRate)
        if seconds < 3 { throw VoiceError.tooShort(seconds) }
        // Cutting a clip would stop it matching its transcript, so ask for a shorter one instead.
        if seconds > Self.maxSeconds { throw VoiceError.tooLong(seconds) }
        let peak = samples.map { abs($0) }.max() ?? 1
        if peak > 0 { samples = samples.map { $0 * (0.95 / peak) } }

        let url = Self.freeURL(in: voicesDir, name: Self.cleanName(name),
                               label: LanguageLabel.of(language), ext: "wav")
        try WAVWriter.write(samples: samples, sampleRate: Self.sampleRate, to: url)
        let cleanTranscript = transcript?.trimmingCharacters(in: .whitespacesAndNewlines)
        let info = VoiceInfo(transcript: (cleanTranscript?.isEmpty ?? true) ? nil : cleanTranscript,
                             language: language, native: native ? true : nil)
        try JSONEncoder().encode(info).write(to: url.deletingPathExtension().appendingPathExtension("json"))
        refresh()
        return (url.deletingPathExtension().lastPathComponent, seconds)
    }

    /// Renames the editable part of a voice; the "(Language)" label stays.
    func rename(_ voice: Voice, to newName: String) {
        let target = Self.freeURL(in: voicesDir, name: Self.cleanName(newName),
                                  label: voice.languageLabel, ext: "wav", ignoring: voice.url)
        guard target != voice.url else { return }
        let fm = FileManager.default
        do {
            try fm.moveItem(at: voice.url, to: target)
            let oldInfo = voice.url.deletingPathExtension().appendingPathExtension("json")
            if fm.fileExists(atPath: oldInfo.path) {
                try fm.moveItem(at: oldInfo, to: target.deletingPathExtension().appendingPathExtension("json"))
            }
        } catch {}
        refresh()
    }

    /// Renames the editable part of a clip; its "(Language)" label stays.
    func rename(_ clip: Clip, to newName: String) {
        let target = Self.freeURL(in: clipsDir, name: Self.cleanName(newName), label: clip.languageLabel,
                                  ext: "wav", ignoring: clip.url)
        guard target != clip.url else { return }
        try? FileManager.default.moveItem(at: clip.url, to: target)
        refresh()
    }

    func delete(_ voice: Voice) {
        try? FileManager.default.removeItem(at: voice.url)
        try? FileManager.default.removeItem(at: voice.url.deletingPathExtension().appendingPathExtension("json"))
        refresh()
    }

    func delete(_ clip: Clip) {
        try? FileManager.default.removeItem(at: clip.url)
        refresh()
    }

    /// e.g. "Steven 2026-12-15 13-20 (Cymraeg).wav", never replacing an existing clip.
    func newClipURL(voiceName: String, language: String) -> URL {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH-mm"
        return Self.freeURL(in: clipsDir, name: Self.cleanName("\(voiceName) \(f.string(from: Date()))"),
                            label: LanguageLabel.of(language), ext: "wav")
    }

    /// Any pause longer than `keepMs` inside the clip is shortened to `keepMs`
    /// (OmniVoice's `remove_silence` does the same before cloning).
    static func shortenPauses(_ s: [Float], sampleRate: Int, keepMs: Int = 200) -> [Float] {
        let frame = sampleRate / 100                 // 10 ms
        guard s.count > frame * 10 else { return s }
        let peak = s.map { abs($0) }.max() ?? 0
        let threshold = max(peak * 0.04, 0.003)
        let keepFrames = keepMs / 10
        var out: [Float] = []
        out.reserveCapacity(s.count)
        var quietRun = 0
        var i = 0
        while i < s.count {
            let end = min(i + frame, s.count)
            var sum: Float = 0
            for j in i..<end { sum += s[j] * s[j] }
            let quiet = (sum / Float(end - i)).squareRoot() <= threshold
            quietRun = quiet ? quietRun + 1 : 0
            if quietRun <= keepFrames { out.append(contentsOf: s[i..<end]) }
            i = end
        }
        return out
    }

    /// Cuts quiet sections from the start and end (simple loudness gate on 20 ms frames).
    static func trimSilence(_ s: [Float], sampleRate: Int) -> [Float] {
        let frame = sampleRate / 50
        guard s.count > frame * 4 else { return s }
        let peak = s.map { abs($0) }.max() ?? 0
        let threshold = max(peak * 0.04, 0.003)
        func loud(_ i: Int) -> Bool {
            let end = min(i + frame, s.count)
            var sum: Float = 0
            for j in i..<end { sum += s[j] * s[j] }
            return (sum / Float(end - i)).squareRoot() > threshold
        }
        var start = 0
        while start < s.count - frame, !loud(start) { start += frame }
        var end = s.count - frame
        while end > start, !loud(end) { end -= frame }
        let pad = sampleRate / 10   // keep 100 ms either side
        return Array(s[max(0, start - pad)..<min(s.count, end + frame + pad)])
    }
}


// MARK: - .abvoice files (shared with Audiobook Studio)

/// Audiobook Studio's voice file: JSON with the recording as base64 16-bit PCM.
struct ABVoiceFile: Codable {
    var format: String
    var version: Int?
    var name: String?
    var label: String?
    var language: String?
    var transcript: String?
    var native: Bool?
    var sampleRate: Int?
    var pcm16: String
    static let formatName = "audiobook-studio-voice"
}

enum ABVoiceError: LocalizedError {
    case notVoice(String)
    var errorDescription: String? {
        switch self {
        case .notVoice(let n): return "\(n) isn't an .abvoice file saved from Voice Cloner or Audiobook Studio."
        }
    }
}

extension VoiceStore {
    func samples(of voice: Voice) throws -> [Float] {
        try AudioFileLoader.load(url: voice.url, targetSampleRate: Self.sampleRate)
    }

    static func pcm16Base64(_ s: [Float]) -> String {
        var bytes = [UInt8](repeating: 0, count: s.count * 2)
        for (i, v) in s.enumerated() {
            let c = v.isFinite ? max(-1, min(1, v)) : 0
            let x = Int16(c < 0 ? c * 32768 : c * 32767)
            let u = UInt16(bitPattern: x)
            bytes[2 * i] = UInt8(u & 0xff)
            bytes[2 * i + 1] = UInt8(u >> 8)
        }
        return Data(bytes).base64EncodedString()
    }

    static func floats(fromPCM16 data: Data) -> [Float] {
        let bytes = [UInt8](data)
        let n = bytes.count / 2
        var out = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let u = UInt16(bytes[2 * i]) | (UInt16(bytes[2 * i + 1]) << 8)
            out[i] = Float(Int16(bitPattern: u)) / 32768
        }
        return out
    }

    /// Writes an .abvoice file to a temporary folder (for the share sheet / Save to Files).
    func makeABVoice(samples: [Float], name: String, language: String, transcript: String?, native: Bool) throws -> URL {
        let label = LanguageLabel.of(language)
        let file = ABVoiceFile(format: ABVoiceFile.formatName, version: 1, name: Self.cleanName(name), label: label,
                               language: language, transcript: transcript ?? "", native: native,
                               sampleRate: Self.sampleRate, pcm16: Self.pcm16Base64(samples))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("abvoice", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(Self.cleanName(name)) (\(label)).abvoice")
        try? FileManager.default.removeItem(at: url)
        try JSONEncoder().encode(file).write(to: url)
        return url
    }

    func exportABVoice(_ voice: Voice) throws -> URL {
        try makeABVoice(samples: try samples(of: voice), name: voice.name, language: voice.language,
                        transcript: voice.transcript, native: voice.isNative)
    }

    /// Reads an .abvoice file: its recording and details.
    static func readABVoice(_ url: URL) throws -> (samples: [Float], file: ABVoiceFile) {
        let ok = url.startAccessingSecurityScopedResource()
        defer { if ok { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(ABVoiceFile.self, from: data),
              file.format == ABVoiceFile.formatName,
              let pcm = Data(base64Encoded: file.pcm16) else { throw ABVoiceError.notVoice(url.lastPathComponent) }
        var s = floats(fromPCM16: pcm)
        if let sr = file.sampleRate, sr != sampleRate, sr > 0 {
            s = AudioFileLoader.resample(s, from: sr, to: sampleRate, quality: .mastering)
        }
        return (s, file)
    }

    /// Adds the voice in an .abvoice file. Existing voices are never replaced: a number is added if the name is taken.
    @discardableResult
    func importABVoice(_ url: URL) throws -> String {
        let (s, file) = try Self.readABVoice(url)
        let language = file.language ?? "en"
        let target = Self.freeURL(in: voicesDir, name: Self.cleanName(file.name ?? "Imported voice"),
                                  label: LanguageLabel.of(language), ext: "wav")
        try WAVWriter.write(samples: s, sampleRate: Self.sampleRate, to: target)
        let t = file.transcript?.trimmingCharacters(in: .whitespacesAndNewlines)
        let info = VoiceInfo(transcript: (t?.isEmpty ?? true) ? nil : t, language: language,
                             native: (file.native ?? false) ? true : nil)
        try JSONEncoder().encode(info).write(to: target.deletingPathExtension().appendingPathExtension("json"))
        refresh()
        return target.deletingPathExtension().lastPathComponent
    }
}

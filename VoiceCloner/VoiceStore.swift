import Foundation
import AudioCommon

struct Voice: Identifiable, Hashable {
    let name: String
    let url: URL
    /// What was said in the recording (helps OmniVoice). nil if unknown.
    var transcript: String?
    /// Language the recording was spoken in, e.g. "en" or "cy".
    var language: String
    var id: String { name }
}

/// Saved next to each voice's WAV as <name>.json
private struct VoiceInfo: Codable {
    var transcript: String?
    var language: String
}

struct Clip: Identifiable, Hashable {
    let url: URL
    let date: Date
    var id: URL { url }
    var title: String { url.deletingPathExtension().lastPathComponent }
}

enum VoiceError: LocalizedError {
    case tooShort(Double)
    var errorDescription: String? {
        switch self {
        case .tooShort(let s):
            return String(format: "That clip is only %.1f seconds after trimming the silence. Aim for 10–30 seconds of speech.", s)
        }
    }
}

/// Saves voice reference clips (Documents/Voices) and generated audio (Documents/Clips).
/// Both folders show up in the Files app under "On My iPhone > Voice Cloner".
@MainActor
final class VoiceStore: ObservableObject {
    @Published private(set) var voices: [Voice] = []
    @Published private(set) var clips: [Clip] = []

    static let sampleRate = 24000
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
                return Voice(name: url.deletingPathExtension().lastPathComponent, url: url,
                             transcript: info?.transcript, language: info?.language ?? "en")
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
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

    /// Converts any recording (wav, m4a, mp3...) into a clean 24 kHz reference clip.
    /// Returns the length in seconds that was kept.
    @discardableResult
    func saveVoice(from source: URL, name: String, transcript: String?, language: String) throws -> Double {
        var samples = try AudioFileLoader.load(url: source, targetSampleRate: Self.sampleRate)
        samples = Self.trimSilence(samples, sampleRate: Self.sampleRate)
        let seconds = Double(samples.count) / Double(Self.sampleRate)
        if seconds < 5 { throw VoiceError.tooShort(seconds) }
        // Keep up to 45 s: enough for the whole statement, so it still matches its transcript.
        samples = Array(samples.prefix(45 * Self.sampleRate))
        let peak = samples.map { abs($0) }.max() ?? 1
        if peak > 0 { samples = samples.map { $0 * (0.95 / peak) } }

        let url = voicesDir.appendingPathComponent(Self.cleanName(name) + ".wav")
        try? FileManager.default.removeItem(at: url)
        try WAVWriter.write(samples: samples, sampleRate: Self.sampleRate, to: url)
        // A clip cut short no longer matches the full statement, so drop the transcript then.
        let info = VoiceInfo(transcript: seconds > 45 ? nil : transcript, language: language)
        try JSONEncoder().encode(info).write(to: url.deletingPathExtension().appendingPathExtension("json"))
        refresh()
        return min(seconds, 45)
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

    func newClipURL(voiceName: String) -> URL {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH-mm-ss"
        return clipsDir.appendingPathComponent("\(voiceName) \(f.string(from: Date())).wav")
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

import Foundation
import AudioCommon
import ChatterboxTTS
import OmniVoiceTTS
import MLX

/// The two on-device voice cloning models the app can use.
enum EngineKind: String, CaseIterable, Identifiable {
    case omnivoice
    case chatterbox

    var id: String { rawValue }

    var title: String {
        switch self {
        case .omnivoice: return "OmniVoice: Welsh and 600+ languages"
        case .chatterbox: return "Chatterbox: expressive English"
        }
    }

    var shortTitle: String {
        switch self {
        case .omnivoice: return "OmniVoice"
        case .chatterbox: return "Chatterbox"
        }
    }

    var downloadSize: String {
        switch self {
        case .omnivoice: return "about 2 GB"
        case .chatterbox: return "about 1.5 GB"
        }
    }

    var languages: [Language] {
        switch self {
        case .omnivoice: return Language.omnivoice
        case .chatterbox: return Language.chatterbox
        }
    }
}

struct Language: Identifiable, Hashable {
    let code: String
    let name: String
    var id: String { code }

    /// Celtic languages first, then every other OmniVoice language A–Z.
    static let omnivoice: [Language] = {
        struct Row: Decodable { let id: String; let name: String }
        guard let url = Bundle.main.url(forResource: "omnivoice_languages", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let rows = try? JSONDecoder().decode([Row].self, from: data)
        else { return [Language(code: "cy", name: "Welsh"), Language(code: "en", name: "English")] }
        let all = rows.map { Language(code: $0.id, name: $0.name) }
        let pinned = ["cy", "en", "ga", "br", "kw", "gv"]
        let top = pinned.compactMap { code in all.first { $0.code == code } }
        return top + all.filter { !pinned.contains($0.code) }.sorted { $0.name < $1.name }
    }()

    static let chatterbox: [Language] = {
        let names = Locale(identifier: "en_GB")
        let all = MTLTokenizer.supportedLanguages.map { code in
            Language(code: code, name: names.localizedString(forLanguageCode: code) ?? code)
        }
        return all.filter { $0.code == "en" } + all.filter { $0.code != "en" }.sorted { $0.name < $1.name }
    }()
}

/// Loads one model at a time (each needs a few GB of memory) and runs cloning on-device.
@MainActor
final class CloneEngine: ObservableObject {
    enum State: Equatable {
        case notLoaded
        case loading(progress: Double, message: String)
        case ready
        case generating(part: Int, of: Int)
        /// Native-accent mode, step 2: turning the native speaker's voice into yours.
        case converting(part: Int, of: Int)
        case failed(String)
    }

    @Published var state: State = .notLoaded {
        didSet { ScreenAwake.set("engine", isBusy) }
    }
    @Published private(set) var loadedKind: EngineKind?

    /// iPhones with 8 GB+ of memory (15 Pro, 16, 17 series) are needed for these models.
    let deviceMemoryGB = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
    var deviceLikelyTooSmall: Bool { deviceMemoryGB < 7.0 }

    private var box: ModelBox?

    var isBusy: Bool {
        switch state {
        case .loading, .generating, .converting: return true
        default: return false
        }
    }

    /// Frees the loaded model and MLX's GPU buffer cache (2–3.5 GB), so other apps don't slow
    /// down while Voice Cloner sits in the background. The next Generate reloads it from the
    /// phone's storage (no download).
    func unload() {
        guard !isBusy else { return }
        box = nil
        loadedKind = nil
        state = .notLoaded
        MLX.Memory.clearCache()
    }

    /// Caps MLX's reusable-buffer cache so it can't grow without limit between runs.
    static func limitCache() {
        MLX.Memory.cacheLimit = 256 * 1024 * 1024
    }

    func isReady(_ kind: EngineKind) -> Bool {
        loadedKind == kind && box != nil
    }

    func load(_ kind: EngineKind) async {
        if isReady(kind) { state = .ready; return }
        box = nil              // free the other model's memory first
        loadedKind = nil
        state = .loading(progress: 0, message: "Getting ready…")
        let progress: (Double, String) -> Void = { p, msg in
            Task { @MainActor in self.state = .loading(progress: p, message: msg) }
        }
        do {
            switch kind {
            case .chatterbox:
                let m = try await ChatterboxTTSModel.fromPretrained(progressHandler: progress)
                box = ModelBox(chatterbox: m)
            case .omnivoice:
                let m = try await OmniVoiceTTSModel.fromPretrained(progressHandler: progress)
                box = ModelBox(omnivoice: m)
            }
            loadedKind = kind
            state = .ready
        } catch {
            state = .failed("Couldn't load \(kind.shortTitle): \(error.localizedDescription)")
        }
    }

    struct Settings: Sendable {
        var language = "en"
        // Chatterbox
        var expressiveness: Float = 0.5
        var pacing: Float = 0.5
        var variation: Float = 0.8
        // OmniVoice: more steps = slightly better, slower
        var qualitySteps = 16
    }

    /// Speaks `text` in `voice`, writing a 24 kHz WAV to `outputURL`. Returns seconds of audio.
    func generate(kind: EngineKind, text: String, voice: Voice, settings: Settings, outputURL: URL) async throws -> Double {
        if !isReady(kind) { await load(kind) }
        guard isReady(kind), let box else { throw CloneError.notReady }

        if kind == .omnivoice {
            if voice.tooLong { throw CloneError.voiceTooLong }
            if voice.transcript == nil { throw CloneError.noTranscript }
        }
        let chunks = Self.splitIntoChunks(text)
        guard !chunks.isEmpty else { throw CloneError.noText }
        let reference = try AudioFileLoader.load(url: voice.url, targetSampleRate: 24000)
        let refURL = voice.url
        let refText = voice.transcript
        let gap = [Float](repeating: 0, count: 24000 * 18 / 100)   // 0.18 s between parts

        var audio: [Float] = []
        for (i, chunk) in chunks.enumerated() {
            state = .generating(part: i + 1, of: chunks.count)
            let piece = try await Task.detached(priority: .userInitiated) { () throws -> [Float] in
                if let m = box.chatterbox {
                    return try m.clone(
                        referenceSamples: reference,
                        sampleRate: 24000,
                        text: chunk,
                        languageId: settings.language,
                        exaggeration: settings.expressiveness,
                        temperature: settings.variation,
                        cfgWeight: settings.pacing)
                } else if let m = box.omnivoice {
                    return try m.generate(
                        text: chunk,
                        referenceAudio: refURL,
                        referenceText: refText,
                        language: settings.language,
                        numSteps: settings.qualitySteps)
                }
                throw CloneError.notReady
            }.value
            if !audio.isEmpty { audio += gap }
            audio += piece
        }
        try WAVWriter.write(samples: audio, sampleRate: 24000, to: outputURL)
        MLX.Memory.clearCache()
        state = .ready
        return Double(audio.count) / 24000
    }

    /// Batch mode: speaks one short text with OmniVoice in `voice` and returns the 24 kHz samples
    /// (nothing is written). Doesn't clear MLX's cache each time; the batch does that now and then.
    /// `duration` (seconds) fixes the output length instead of estimating it from the text;
    /// `steps` overrides the quality steps. Batch mode uses both to retry a word that came out as static.
    func speakSamples(text: String, voice: Voice, settings: Settings,
                      duration: Double? = nil, steps: Int? = nil) async throws -> [Float] {
        if !isReady(.omnivoice) { await load(.omnivoice) }
        guard isReady(.omnivoice), let box, box.omnivoice != nil else { throw CloneError.notReady }
        if voice.tooLong { throw CloneError.voiceTooLong }
        guard let refText = voice.transcript else { throw CloneError.noTranscript }
        let chunks = Self.splitIntoChunks(text)
        guard !chunks.isEmpty else { throw CloneError.noText }
        let refURL = voice.url
        let gap = [Float](repeating: 0, count: 24000 * 18 / 100)
        var audio: [Float] = []
        state = .generating(part: 1, of: 1)
        defer { state = .ready }
        for chunk in chunks {
            let piece = try await Task.detached(priority: .userInitiated) { () throws -> [Float] in
                guard let m = box.omnivoice else { throw CloneError.notReady }
                return try m.generate(text: chunk, referenceAudio: refURL, referenceText: refText,
                                      language: settings.language, duration: duration,
                                      numSteps: steps ?? settings.qualitySteps)
            }.value
            if !audio.isEmpty { audio += gap }
            audio += piece
        }
        return audio
    }

    /// Turns a recording of anyone into `target`'s voice, keeping how the word was said
    /// (Chatterbox's voice converter). Used to fix a mispronounced word: say it yourself,
    /// and it comes out in the batch voice.
    func convert(_ source24k: [Float], into target: Voice) async throws -> [Float] {
        await load(.chatterbox)                      // unloads OmniVoice first
        guard isReady(.chatterbox), let cbBox = box else { throw CloneError.notReady }
        let ref = try AudioFileLoader.load(url: target.url, targetSampleRate: 24000)
        state = .converting(part: 1, of: 1)
        defer { state = .ready }
        let out = try await Task.detached(priority: .userInitiated) { () throws -> [Float] in
            guard let m = cbBox.chatterbox else { throw CloneError.notReady }
            return Self.convertVoice(model: m, source24k: source24k, targetRef24k: ref)
        }.value
        return out
    }

    /// Native-accent mode, for languages you don't speak:
    ///  1. OmniVoice speaks the text cloning a NATIVE speaker's clip (correct pronunciation).
    ///  2. Chatterbox's voice converter (its S3Gen half) swaps that voice for yours.
    /// The two models are loaded one after the other, so only one is in memory at a time.
    func generateNative(text: String, myVoice: Voice, native: Voice, settings: Settings,
                        outputURL: URL) async throws -> Double {
        guard let nativeText = native.transcript else { throw CloneError.noTranscript }
        let chunks = Self.splitIntoChunks(text)
        guard !chunks.isEmpty else { throw CloneError.noText }

        // Step 1: native pronunciation with OmniVoice (in its own function so the
        // OmniVoice model is released before Chatterbox loads).
        let parts = try await speakNative(chunks: chunks, native: native, nativeText: nativeText,
                                          settings: settings)

        // Step 2: convert each part into your voice with Chatterbox.
        await load(.chatterbox)                      // unloads OmniVoice first
        guard isReady(.chatterbox), let cbBox = box else { throw CloneError.notReady }
        let myRef = try AudioFileLoader.load(url: myVoice.url, targetSampleRate: 24000)
        let gap = [Float](repeating: 0, count: 24000 * 18 / 100)
        var audio: [Float] = []
        for (i, part) in parts.enumerated() {
            state = .converting(part: i + 1, of: parts.count)
            let converted = try await Task.detached(priority: .userInitiated) { () throws -> [Float] in
                guard let m = cbBox.chatterbox else { throw CloneError.notReady }
                return Self.convertVoice(model: m, source24k: part, targetRef24k: myRef)
            }.value
            if !audio.isEmpty { audio += gap }
            audio += converted
        }
        try WAVWriter.write(samples: audio, sampleRate: 24000, to: outputURL)
        MLX.Memory.clearCache()
        state = .ready
        return Double(audio.count) / 24000
    }

    private func speakNative(chunks: [String], native: Voice, nativeText: String,
                             settings: Settings) async throws -> [[Float]] {
        if !isReady(.omnivoice) { await load(.omnivoice) }
        guard isReady(.omnivoice), let omniBox = box else { throw CloneError.notReady }
        let nativeURL = native.url
        var parts: [[Float]] = []
        for (i, chunk) in chunks.enumerated() {
            state = .generating(part: i + 1, of: chunks.count)
            let piece = try await Task.detached(priority: .userInitiated) { () throws -> [Float] in
                guard let m = omniBox.omnivoice else { throw CloneError.notReady }
                return try m.generate(text: chunk, referenceAudio: nativeURL, referenceText: nativeText,
                                      language: settings.language, numSteps: settings.qualitySteps)
            }.value
            parts.append(piece)
        }
        return parts
    }

    /// Chatterbox voice conversion (mirrors chatterbox/vc.py): tokenise the source
    /// speech, then re-synthesise those tokens with the target speaker's voice.
    nonisolated static func convertVoice(model m: ChatterboxTTSModel, source24k: [Float],
                                         targetRef24k: [Float]) -> [Float] {
        let ref24k = Array(targetRef24k.prefix(ChatterboxTTSModel.decCondLen))
        let ref16k = AudioFileLoader.resample(ref24k, from: ChatterboxS3Gen.sampleRate,
                                              to: ChatterboxS3Gen.tokenSampleRate, quality: .mastering)
        let ref = m.s3gen.embedRef(refWav24k: ref24k, refWav16k: ref16k)
        let src16k = AudioFileLoader.resample(source24k, from: ChatterboxS3Gen.sampleRate,
                                              to: ChatterboxS3Gen.tokenSampleRate, quality: .mastering)
        let tokens = m.s3gen.tokenizer.encode(src16k)
        return m.s3gen.synthesize(speechTokens: tokens, ref: ref)
    }

    func finishWithError(_ error: Error) {
        state = box == nil ? .failed(error.localizedDescription) : .ready
    }

    /// Splits long text into sentence groups (≤ ~250 characters) so each part stays stable.
    nonisolated static func splitIntoChunks(_ text: String, maxChars: Int = 250) -> [String] {
        let clean = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        var sentences: [String] = []
        clean.enumerateSubstrings(in: clean.startIndex..., options: .bySentences) { sub, _, _, _ in
            if let s = sub?.trimmingCharacters(in: .whitespaces), !s.isEmpty { sentences.append(s) }
        }
        if sentences.isEmpty && !clean.isEmpty { sentences = [clean] }

        var chunks: [String] = []
        var current = ""
        for var s in sentences {
            while s.count > maxChars {   // one very long sentence: break at a comma or space
                let head = String(s.prefix(maxChars))
                let cut = head.lastIndex(of: ",") ?? head.lastIndex(of: " ") ?? head.endIndex
                let part = String(head[..<cut]) + (cut < head.endIndex && head[cut] == "," ? "," : "")
                if !current.isEmpty { chunks.append(current); current = "" }
                chunks.append(part.trimmingCharacters(in: .whitespaces))
                s = String(s.dropFirst(part.count)).trimmingCharacters(in: CharacterSet(charactersIn: " ,"))
            }
            if current.isEmpty {
                current = s
            } else if current.count + 1 + s.count <= maxChars {
                current += " " + s
            } else {
                chunks.append(current)
                current = s
            }
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }
}

enum CloneError: LocalizedError {
    case notReady, noText, voiceTooLong, noTranscript
    var errorDescription: String? {
        switch self {
        case .voiceTooLong:
            return "This voice was saved from the old, long statement. OmniVoice copies voices best from about 10 seconds, so delete it on the My Voice tab and record the new statement."
        case .noTranscript:
            return "OmniVoice needs to know what the voice recording says. Record the statement on the My Voice tab, or import the clip again and type what it says."
        case .notReady: return "The voice model isn't loaded yet."
        case .noText: return "Type something for it to say."
        }
    }
}

/// Lets the (non-Sendable) models be used from a background task. Only one generation runs at a time.
final class ModelBox: @unchecked Sendable {
    let chatterbox: ChatterboxTTSModel?
    let omnivoice: OmniVoiceTTSModel?
    init(chatterbox: ChatterboxTTSModel) { self.chatterbox = chatterbox; self.omnivoice = nil }
    init(omnivoice: OmniVoiceTTSModel) { self.omnivoice = omnivoice; self.chatterbox = nil }
}

extension CloneEngine.State {
    /// "Downloading … 40%" while a model loads, otherwise nil.
    var loadingText: String? {
        if case .loading(let p, let msg) = self { return "\(msg) \(Int(p * 100))%" }
        return nil
    }
}

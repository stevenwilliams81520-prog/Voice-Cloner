import Foundation
import AudioCommon
import ChatterboxTTS

/// Holds the Chatterbox model (downloaded once, ~1.5 GB) and runs voice cloning on-device.
@MainActor
final class CloneEngine: ObservableObject {
    enum State: Equatable {
        case notLoaded
        case loading(progress: Double, message: String)
        case ready
        case generating(part: Int, of: Int)
        case failed(String)
    }

    @Published var state: State = .notLoaded

    /// iPhones with 8 GB+ of memory (15 Pro, 16, 17 series) are needed for this model.
    let deviceMemoryGB = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
    var deviceLikelyTooSmall: Bool { deviceMemoryGB < 7.0 }

    struct Language: Identifiable {
        let code: String
        let name: String
        var id: String { code }
    }

    static let languages: [Language] = {
        let names = Locale(identifier: "en_GB")
        let all = MTLTokenizer.supportedLanguages.map { code in
            Language(code: code, name: names.localizedString(forLanguageCode: code) ?? code)
        }
        // English first, then the rest alphabetically.
        return all.filter { $0.code == "en" } + all.filter { $0.code != "en" }.sorted { $0.name < $1.name }
    }()

    private var box: ModelBox?

    var isBusy: Bool {
        switch state {
        case .loading, .generating: return true
        default: return false
        }
    }

    func load() async {
        if box != nil { state = .ready; return }
        state = .loading(progress: 0, message: "Getting ready…")
        do {
            let model = try await ChatterboxTTSModel.fromPretrained(progressHandler: { p, msg in
                Task { @MainActor in self.state = .loading(progress: p, message: msg) }
            })
            box = ModelBox(model: model)
            state = .ready
        } catch {
            state = .failed("Couldn't load the voice model: \(error.localizedDescription)")
        }
    }

    struct Settings: Sendable {
        var language = "en"
        var expressiveness: Float = 0.5
        var pacing: Float = 0.5
        var variation: Float = 0.8
    }

    /// Speaks `text` in the voice from `referenceURL`, writing a 24 kHz WAV to `outputURL`.
    func generate(text: String, referenceURL: URL, settings: Settings, outputURL: URL) async throws -> Double {
        if box == nil { await load() }
        guard let box else { throw CloneError.notReady }

        let chunks = Self.splitIntoChunks(text)
        guard !chunks.isEmpty else { throw CloneError.noText }
        let reference = try AudioFileLoader.load(url: referenceURL, targetSampleRate: 24000)
        let gap = [Float](repeating: 0, count: 24000 * 18 / 100)   // 0.18 s between sentences

        var audio: [Float] = []
        for (i, chunk) in chunks.enumerated() {
            state = .generating(part: i + 1, of: chunks.count)
            let piece = try await Task.detached(priority: .userInitiated) {
                try box.model.clone(
                    referenceSamples: reference,
                    sampleRate: 24000,
                    text: chunk,
                    languageId: settings.language,
                    exaggeration: settings.expressiveness,
                    temperature: settings.variation,
                    cfgWeight: settings.pacing
                )
            }.value
            if !audio.isEmpty { audio += gap }
            audio += piece
        }
        try WAVWriter.write(samples: audio, sampleRate: 24000, to: outputURL)
        state = .ready
        return Double(audio.count) / 24000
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
    case notReady, noText
    var errorDescription: String? {
        switch self {
        case .notReady: return "The voice model isn't loaded yet."
        case .noText: return "Type something for it to say."
        }
    }
}

/// Lets the (non-Sendable) model be used from a background task. Only one generation runs at a time.
final class ModelBox: @unchecked Sendable {
    let model: ChatterboxTTSModel
    init(model: ChatterboxTTSModel) { self.model = model }
}

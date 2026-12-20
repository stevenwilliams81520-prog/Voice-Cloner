import Foundation
import SwiftUI
import OmnilingualASR

/// On-device speech-to-text for filling in "exactly what's said" (Meta's Omnilingual ASR,
/// 1,600+ languages including Welsh, Irish, Breton, Cornish and Manx; about 312 MB, downloaded once).
/// It works out the language itself. The result is a starting point to correct by hand.
@MainActor
final class Transcriber: ObservableObject {
    static let shared = Transcriber()

    enum State: Equatable {
        case idle
        case loading(Double, String)
        case transcribing
    }

    @Published private(set) var state: State = .idle {
        didSet { ScreenAwake.set("transcriber", state != .idle) }
    }
    var isBusy: Bool { state != .idle }

    private var box: ASRBox?

    /// Frees the transcriber (about 300 MB) when the app goes to the background.
    func unload() {
        guard state == .idle, let box else { return }
        box.model.unload()
        self.box = nil
    }

    /// Transcribes 24 kHz mono audio (up to 40 s). Returns tidied text.
    func transcribe(_ samples24k: [Float]) async throws -> String {
        guard !samples24k.isEmpty else { return "" }
        if box == nil {
            state = .loading(0, "Getting the transcriber ready…")
            do {
                let model = try await OmnilingualASRModel.fromPretrained(progressHandler: { p, msg in
                    Task { @MainActor in self.state = .loading(p, msg) }
                })
                box = ASRBox(model: model)
            } catch {
                state = .idle
                throw error
            }
        }
        guard let box else { return "" }
        state = .transcribing
        defer { state = .idle }
        let clip = Array(samples24k.prefix(24000 * 39))   // the model's limit is 40 s
        let raw = try await Task.detached(priority: .userInitiated) {
            try box.model.transcribeAudio(clip, sampleRate: 24000)
        }.value
        return Self.tidy(raw)
    }

    /// The model gives lowercase words without punctuation: tidy spacing,
    /// capitalise the first letter and end with a full stop.
    nonisolated static func tidy(_ raw: String) -> String {
        var t = raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard let first = t.first else { return "" }
        t = first.uppercased() + t.dropFirst()
        if let last = t.last, !".!?".contains(last) { t += "." }
        return t
    }
}

/// Lets the model be used from a background task (one transcription at a time).
final class ASRBox: @unchecked Sendable {
    let model: OmnilingualASRModel
    init(model: OmnilingualASRModel) { self.model = model }
}

/// "Transcribe" button that fills a words box from a clip, with progress.
struct TranscribeButton: View {
    @ObservedObject private var transcriber = Transcriber.shared
    /// Provides the audio (24 kHz mono) to transcribe when tapped.
    let audio: () async throws -> [Float]
    @Binding var text: String
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                Task { await run() }
            } label: {
                switch transcriber.state {
                case .loading(let p, _):
                    HStack { ProgressView(value: p).frame(width: 60); Text("Downloading transcriber…") }
                case .transcribing:
                    HStack { ProgressView(); Text("Listening…") }
                case .idle:
                    Label(text.isEmpty ? "Transcribe automatically" : "Transcribe again", systemImage: "text.bubble")
                }
            }
            .disabled(transcriber.isBusy)
            if let error { Text(error).font(.footnote).foregroundStyle(.red) }
            else if case .loading(_, let msg) = transcriber.state { Text(msg).font(.footnote).foregroundStyle(.secondary) }
            else { Text("Then check it and correct any mistakes. The first time downloads about 300 MB.").font(.footnote).foregroundStyle(.secondary) }
        }
    }

    private func run() async {
        error = nil
        do {
            let result = try await transcriber.transcribe(try await audio())
            if result.isEmpty { error = "No speech was found in the clip." } else { text = result }
        } catch {
            self.error = "Couldn't transcribe: \(error.localizedDescription)"
        }
    }
}

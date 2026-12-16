import Foundation
import AVFoundation
import AudioCommon

/// The .abvoice file format (shared with Audiobook Studio and the "Audio to .abvoice" converter):
/// JSON with the recording as base64 16-bit little-endian mono PCM, its exact words,
/// language, label, whether it's a native speaker clip, and voice settings.
struct ABVoiceFile: Codable {
    var format = "audiobook-studio-voice"
    var version = 1
    var name: String
    var label: String
    var language: String
    var transcript: String
    var native: Bool
    var settings: Settings?
    var sampleRate: Int
    var pcm16: String

    struct Settings: Codable {
        var model: String          // "omnivoice" or "chatterbox"
        var language: String
        var accent: String         // "mine" or "native"
        var nativeId: String
        var steps: Int
        var exaggeration: Double
        var cfgWeight: Double
        var temperature: Double

        static func defaults(model: String, language: String) -> Settings {
            Settings(model: model, language: language, accent: "mine", nativeId: "", steps: 16,
                     exaggeration: 0.5, cfgWeight: 0.5, temperature: 0.8)
        }
    }

    static let formatID = "audiobook-studio-voice"

    // MARK: PCM <-> base64

    static func encode(_ samples: [Float]) -> String {
        var data = Data(capacity: samples.count * 2)
        for s in samples {
            let v = max(-1, min(1, s))
            var i = Int16(v < 0 ? v * 32768 : v * 32767).littleEndian
            withUnsafeBytes(of: &i) { data.append(contentsOf: $0) }
        }
        return data.base64EncodedString()
    }

    static func decode(_ b64: String) -> [Float] {
        guard let data = Data(base64Encoded: b64) else { return [] }
        var out = [Float](repeating: 0, count: data.count / 2)
        data.withUnsafeBytes { raw in
            for i in 0..<out.count {
                let v = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))
                out[i] = Float(v) / 32768
            }
        }
        return out
    }

    /// The recording at 24 kHz.
    var samples24k: [Float] {
        let s = Self.decode(pcm16)
        let sr = sampleRate > 0 ? sampleRate : 24000
        return sr == 24000 ? s : AudioFileLoader.resample(s, from: sr, to: 24000)
    }

    static func read(_ url: URL) throws -> ABVoiceFile {
        let f = try JSONDecoder().decode(ABVoiceFile.self, from: Data(contentsOf: url))
        guard f.format == formatID, !f.pcm16.isEmpty else { throw ABVoiceError.notVoiceFile }
        return f
    }
}

enum ABVoiceError: LocalizedError {
    case notVoiceFile, unreadable(String)
    var errorDescription: String? {
        switch self {
        case .notVoiceFile: return "That isn't an .abvoice file saved from Voice Cloner or Audiobook Studio."
        case .unreadable(let name): return "Couldn't read the sound in \(name). Try a WAV, MP3 or M4A copy."
        }
    }
}

enum AudioImport {
    /// Any audio or video file → 24 kHz mono. Video (or unusual containers) has its sound
    /// track extracted first.
    static func load(_ url: URL) async throws -> [Float] {
        if let s = try? AudioFileLoader.load(url: url, targetSampleRate: 24000), !s.isEmpty { return s }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("extracted.m4a")
        try? FileManager.default.removeItem(at: out)
        let asset = AVURLAsset(url: url)
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw ABVoiceError.unreadable(url.lastPathComponent)
        }
        do {
            try await export.export(to: out, as: .m4a)
            return try AudioFileLoader.load(url: out, targetSampleRate: 24000)
        } catch {
            throw ABVoiceError.unreadable(url.lastPathComponent)
        }
    }

    /// Copies a file picked from Files into the app's temporary folder (the picker's
    /// permission only lasts while the file is open).
    static func copyPicked(_ url: URL) throws -> URL {
        let ok = url.startAccessingSecurityScopedResource()
        defer { if ok { url.stopAccessingSecurityScopedResource() } }
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("picked-" + url.lastPathComponent)
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.copyItem(at: url, to: dest)
        return dest
    }
}

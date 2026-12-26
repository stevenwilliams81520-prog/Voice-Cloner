import AVFoundation
import Foundation

/// Records the microphone to a temporary WAV file and reports level + duration.
@MainActor
final class Recorder: NSObject, ObservableObject {
    @Published var isRecording = false
    @Published var elapsed: TimeInterval = 0
    @Published var level: Float = 0          // 0...1 for the meter
    @Published var lastRecording: URL?
    @Published var permissionDenied = false

    private var recorder: AVAudioRecorder?
    private var timer: Timer?

    func toggle() {
        isRecording ? stop() : start()
    }

    /// The file currently being recorded into (nil when not recording).
    @Published private(set) var recordingURL: URL?

    static let defaultURL = FileManager.default.temporaryDirectory.appendingPathComponent("recording.wav")

    /// Records into `url` (the main recording by default, or one part of a multi-part statement).
    func start(to url: URL = Recorder.defaultURL) {
        AVAudioApplication.requestRecordPermission { granted in
            Task { @MainActor in
                if granted { self.beginRecording(url: url) } else { self.permissionDenied = true }
            }
        }
    }

    /// Clears the finished recording, e.g. once it has been saved.
    func discard() {
        lastRecording = nil
        elapsed = 0
    }

    private func beginRecording(url: URL) {
        do {
            #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
            try session.setActive(true)
            #endif
            try? FileManager.default.removeItem(at: url)
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 44100,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
            ]
            let r = try AVAudioRecorder(url: url, settings: settings)
            r.isMeteringEnabled = true
            r.record()
            recorder = r
            recordingURL = url
            lastRecording = nil
            elapsed = 0
            isRecording = true
            timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.tick() }
            }
        } catch {
            isRecording = false
        }
    }

    private func tick() {
        guard let r = recorder else { return }
        r.updateMeters()
        elapsed = r.currentTime
        let db = r.averagePower(forChannel: 0)          // -160...0
        level = max(0, min(1, (db + 55) / 55))
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        guard let r = recorder else { return }
        r.stop()
        lastRecording = r.url
        recordingURL = nil
        recorder = nil
        isRecording = false
        level = 0
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        #endif
    }
}

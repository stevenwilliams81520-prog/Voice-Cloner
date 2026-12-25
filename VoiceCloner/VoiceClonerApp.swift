import SwiftUI

@main
struct VoiceClonerApp: App {
    @StateObject private var voices = VoiceStore()
    @StateObject private var engine = CloneEngine()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        CloneEngine.limitCache()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(voices)
                .environmentObject(engine)
        }
        .onChange(of: scenePhase) { _, phase in
            // Leaving the app: give the models' memory back so other apps stay quick.
            // (Not while a job is running: the screen is kept on so that doesn't happen.)
            if phase == .background && !BatchRunner.shared.isRunning {
                engine.unload()
                Transcriber.shared.unload()
            }
        }
    }
}

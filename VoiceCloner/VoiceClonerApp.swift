import SwiftUI

@main
struct VoiceClonerApp: App {
    @StateObject private var voices = VoiceStore()
    @StateObject private var engine = CloneEngine()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(voices)
                .environmentObject(engine)
        }
        }
    }
}

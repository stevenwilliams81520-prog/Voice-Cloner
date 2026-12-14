# Voice Cloner for iPhone

Record yourself reading a short statement, then type anything and hear it in your voice. It runs entirely on the iPhone with no server, using Resemble AI's Chatterbox model (MIT licence) through the open-source speech-swift library (Apache 2.0).

**Needs:** iPhone 15 Pro or newer (8 GB memory) on iOS 18+. There's a one-time model download of about 1.5 GB.

## Tabs
- **My Voice**: read the statement and record, or import a recording from Files (wav, m4a, mp3). Saved voices are listed underneath.
- **Speak**: pick a voice, type text, choose a language (23 available, but no Welsh), adjust Expressiveness, Pacing and Variation, then Generate.
- **Clips**: everything you've made, with play, share and swipe-to-delete. It's also in the Files app under On My iPhone > Voice Cloner.

## One-time setup (no Mac needed)
1. **GitHub**: push this folder to a repo (e.g. `Voice-Cloner`).
2. **Apple Developer > Identifiers > +**: create the App ID `com.stevenwilliams.voicecloner` and tick the **Increased Memory Limit** capability. The model needs it.
3. **App Store Connect > Apps > +**: create the app "Voice Cloner" with that bundle ID. Copy its **Apple ID** number (shown under App Information) into `APP_STORE_APPLE_ID` in `codemagic.yaml`.
4. **Codemagic**: add the repo as a new app. In Team settings > Code signing identities > iOS provisioning profiles, fetch an App Store profile for `com.stevenwilliams.voicecloner`. Do this after step 2, so the profile includes the memory capability.
5. Start the **iOS TestFlight** workflow. The first build takes longer because it downloads the Swift packages.

## Files
- `project.yml`: XcodeGen project definition (Codemagic turns it into an Xcode project)
- `VoiceCloner/CloneEngine.swift`: loads the model and does the cloning
- `VoiceCloner/VoiceStore.swift`: saves voices and clips
- `VoiceCloner/Recorder.swift` and `Player.swift`: microphone and playback
- `VoiceCloner/ContentView.swift`: the three screens

Only clone voices you have permission to use.

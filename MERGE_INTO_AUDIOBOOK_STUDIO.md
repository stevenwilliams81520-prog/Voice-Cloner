# Handover: merge Voice Cloner into Audiobook Studio

**Goal:** bring Voice Cloner's features into Audiobook Studio (repo `stevenwilliams81520-prog/audiobook-studio`), so you can make your own cloned voices and use them for Quick speech and for project characters.
**Leave out:** the Clear speech option (cleaning up a lisp using an English speaker's clip).
**Source:** this repo, `stevenwilliams81520-prog/voice-cloner`. The iPhone version is SwiftUI at the top level; the Windows version (Python) is in `windows/`.

---

## 1. What to bring across

### Making a voice ("My Voice")
- **Statement menu:** grouped by family › branch, in `VoiceCloner/statements.json`, which can be reused as-is. It covers:
  - Germanic › Anglo-Frisian: English, Frysk
  - Germanic › West: Deutsch, Nederlands
  - Germanic › North: Svenska, Norsk, Dansk, Íslenska
  - Celtic › Brythonic: Cymraeg, Kernewek, Brezhoneg
  - Celtic › Goidelic: Gaeilge, Gaelg
  - Romance: Français, Español, Português, Italiano, Română, Català
- **Two statement types for each language:**
  - **Full statement**, about 10 seconds, recorded in one go.
  - **"<language> + English":** an English sentence, then 5 sound words with IPA and tips. Each part is recorded separately, gets a ✓ tick when done, and the parts are joined into one clip with 0.3 s gaps.
- **Importing a clip:** from Files, either "this is the statement above", or a typed transcript.
- **Reference rules:** these matter, because they fixed the "weird Welsh" output.
  - Trim silence at both ends, and shorten pauses inside the clip to 0.2 s (`VoiceStore.shortenPauses`).
  - Refuse clips under 3 s or over 20 s, because OmniVoice clones best from 3–10 s.
  - Normalise to a 0.95 peak, mono, 24 kHz WAV.
  - Store the transcript (the exact statement text) and the language with each voice: "kw", or "en-kw" for "+ English".
- **Saving:**
  - Never overwrite. Names look like `Steven (Kernewek)`, and if the name is taken it becomes `Steven 2 (Kernewek)`.
  - Renaming changes only the name; the "(Language)" label is fixed. Brackets typed into names are stripped.
  - Ask before deleting.
  - After a save: show a "Voice saved" alert, play a success haptic, and clear the take so it can't be saved twice.
- **Speaker clips (native accent):** a 5–15 s clip of a native speaker plus their exact words, stored as `native: true`. Used for languages you can't speak.

### Speaking with a cloned voice
- **Models (on-device, one in memory at a time):**
  - **OmniVoice** (k2-fsa, Apache 2.0): 646 languages, including Welsh, Irish, Breton, Cornish, Manx and Frisian. Needs the reference transcript.
  - **Chatterbox** (Resemble AI, MIT): expressive English. Its controls are expressiveness, pacing and variation.
- **Accent:** choose **My recording** or **Native speaker**.
  - Native speaker mode works in two steps: OmniVoice clones the native clip, then Chatterbox's voice converter turns that into your voice.
  - Keep this mode. Only its use with an *English* clip (Clear speech) is left out.
- **Language handling:**
  - The language defaults to the voice's language, and "en-xx" voices default to xx.
  - Warn when the voice's language differs from the target, because OmniVoice copies the accent of the reference recording.
- **Long text:** split into chunks of up to about 250 characters at sentence ends, with 0.18 s gaps. Audiobook Studio already has `chunkText`.
- **Output:** 24 kHz mono float. Clip names include the language label.

### In Audiobook Studio this means
- A **"Cloned"** voice engine sits beside Apple, Kokoro web and native. Each cloned voice becomes selectable anywhere a voice is picked: Quick speech, and project characters.
- A **My Voice** screen for recording and managing voices and speaker clips.

## 2. iPhone architecture (Capacitor)

Add a local plugin **`plugins/voice-clone`**, structured like `plugins/apple-tts`, with Swift code from this repo:

| From voice-cloner | Becomes |
|---|---|
| `VoiceCloner/CloneEngine.swift` (load, generate, generateNative, convertVoice, splitIntoChunks, ModelBox) | the plugin's engine, almost unchanged |
| `VoiceCloner/VoiceStore.swift` (trimSilence, shortenPauses, freeURL, labels) | prepare-reference + file naming |
| `VoiceCloner/Recorder.swift` | optional: recording can stay in JS (getUserMedia works in WKWebView) or use this |
| `VoiceCloner/omnivoice_languages.json`, `statements.json` | ship in `www/` and read from JS |

**Suggested JS contract** (in the same style as KokoroTTS):
- `status()` returns `{ deviceMemoryGB, loaded: "omnivoice" | "chatterbox" | null }`.
- `load({ engine })` sends `progress` events `{ progress, message }`. The first run downloads about 2 GB (OmniVoice) or 1.5 GB (Chatterbox).
- `prepareReference({ path, transcript, language, native })` returns `{ path, seconds }`. Errors are TOO_SHORT and TOO_LONG.
- `synthesize({ engine, text, refPath, refText, language, numSteps | exaggeration/cfgWeight/temperature })` returns `{ sampleRate: 24000, pcm16 }` (base64), matching the existing KokoroTTS contract.
- `synthesizeNative({ text, myRefPath, nativeRefPath, nativeText, language, numSteps })` returns the same.

**Plugin `Package.swift`:**
- `platforms: [.iOS(.v18)]`.
- Dependency: `https://github.com/soniqo/speech-swift`, **revision `e2fbb6d3de66ab5cb60440608ce1567e12778e87`**. That's the version tested in voice-cloner; it has OmniVoice + Chatterbox and public `s3gen` / `tokenizer` / `embedRef` / `synthesize` for voice conversion.
- Products: `ChatterboxTTS`, `OmniVoiceTTS`, `AudioCommon`.

## 3. Build changes Audiobook Studio will need (all learned the hard way)

1. **Minimum iOS 18:** speech-swift requires it. Change the "Raise minimum iOS version to 15.0" steps in `codemagic.yaml` to 18.0, including the Podfile/SPM/Pods seds. This drops iPhones that can't run iOS 18; the cloning itself needs an 8 GB iPhone anyway (15 Pro or newer).
2. **Increased Memory Limit:**
   - Enable it on the App ID `com.stevenwilliams.audiobookstudio` (Identifiers → search "memory").
   - Regenerate the "Audiobook Studio App Store" profile, then delete and re-fetch it in Codemagic. A stale profile causes "doesn't include the Increased Memory Limit capability".
   - Add the entitlement `com.apple.developer.kernel.increased-memory-limit = true` to `ios/App/App/App.entitlements`, plus `CODE_SIGN_ENTITLEMENTS`, via a Codemagic script step.
3. **Metal Toolchain:** Xcode 27 doesn't include it, and MLX needs it. Add a step before building: `xcodebuild -downloadComponent MetalToolchain`.
4. **Package plug-ins:** MLX's "CudaBuild" plug-in fails validation on CI. Add:
   - `defaults write com.apple.dt.Xcode IDESkipPackagePluginFingerprintValidatation -bool YES` (Apple's own misspelling),
   - `defaults write com.apple.dt.Xcode IDESkipMacroFingerprintValidation -bool YES`,
   - and pass `-skipPackagePluginValidation -skipMacroValidation` to the archive (`--archive-flags` in `xcode-project build-ipa`).
5. **Microphone permission:** `NSMicrophoneUsageDescription` via `plutil`, like the camera message.
6. **Files app:** `UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace`, if voices and clips should show in Files.

## 4. Windows (Electron, `desktop/`)

The Python version in `windows/` works:

- `app.py` holds the Chatterbox, voice conversion, statements and part-joining logic.
- `omni_worker.py` is the OmniVoice worker. It runs in its own environment, because OmniVoice needs `transformers>=5.3` and Chatterbox pins 5.2.
- `install.bat` sets up both environments: `venv` and `venv_omni`.

For Electron, run these as **sidecar workers** spawned from `desktop/main.js`, using the same JSON-lines protocol as `omni_worker.py`. Add a small `chatterbox_worker.py` for clone and voice conversion. Expose them through `preload.js` the same way `WindowsTTS` is.

The Python and model downloads total several GB, so make "Install voice cloning" an optional step, rather than putting it in the main installer.

## 5. Decisions already made (keep them)
- Statements about 10 s, and joined "+ English" clips about 8–9 s. Don't add more English: it shifts the accent towards English.
- No Scottish Gaelic, because OmniVoice doesn't support it. Don't fake it by reading Gaelic text with the Irish setting.
- No automatic speech-impediment detection.
- The **Clear speech** feature is **not** carried over (the user's decision).
- Native speaker clip sources: friends or tutors with permission, or Mozilla Common Voice (public domain).
- Every statement other than Welsh was written without a native-speaker check. They should be reviewed before an App Store release.

## 6. Status when this was written
- **iPhone build:** works on device (OmniVoice Welsh generated).
- **Later features:** each was compiled on Codemagic only if a build has been run since. Check the latest voice-cloner build.
- **Windows:** logic tested with stand-in models; not yet run with the real models.

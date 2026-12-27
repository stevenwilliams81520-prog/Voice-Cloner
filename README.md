# Voice Cloner

Read a short statement, then type anything and hear it in your own voice, in English, Welsh or 600+ other languages. Everything runs on your own device.

- **`/` (this folder)**: native iPhone app (SwiftUI), built with Codemagic
- **`windows/`**: Windows app (runs in your browser), see `windows/README.md`

## Batch tab (make many clips from a CSV)
For lists such as the Berfau vocal dictionary. Choose a CSV with the columns `id` and `text` (other columns are ignored), your voice and the language (Welsh by default). Every row's text is spoken with OmniVoice and saved as `<id>.mp3` (mono, 24 kHz, 48 kbps) in a folder named after the CSV, inside the folder you choose (or Files › Voice Cloner › Batch).
- Clips that already exist are skipped, so you can Stop and Carry on later; a clip is written under a temporary name first, so one cut off half-way never counts.
- Progress shows done / total, seconds per clip and the time left. Each run leaves `_batch_log_<time>.csv` in the folder.
- "Test: only the first 50 rows" is on by default; turn it off for the whole list.
- Pause waits for the current clip and keeps the model loaded; Resume carries straight on. Stop ends the run (Carry on later skips what's made).
- Mac app, Review page: filter the list's clips (all / retried for static / marked wrong / re-recorded), Play all with Mark wrong (W), tick boxes, *Try again with new settings* (OmniVoice remakes marked words with a different full stop / length / steps each time) and *Re-record by hand…* (say the word yourself; optionally Chatterbox's voice converter turns your recording into the batch voice, keeping your pronunciation) and a Trim sheet per clip (drag start/end, or Auto: cut static at start and end via the pitch test). The old clip moves to `_replaced` every time. Notes are kept in `_review.json` beside the clips.
- Mac app: Play all plays every finished clip in list order (from a chosen id, with an optional gap), with Previous / Next / Stop.
- Every clip is checked for static (YIN pitch test: speech has a voice pitch, hiss doesn't). OmniVoice is deterministic, so a static word is retried with a full stop, a fixed 1.8 / 2.4 s length, then more quality steps. The Mac's *Find static…* sets aside finished clips that are static (into `_static`) so Carry on remakes them.
- Each clip has the silence trimmed from its ends (60 ms kept) and is levelled to about -1 dB.
- MP3s are made with LAME 3.100 (`VoiceCloner/LAME`, LGPL, see `COPYING.LAME.txt`); `vc_mp3.c` is the small wrapper Swift calls.

## Models
| | OmniVoice (default) | Chatterbox |
|---|---|---|
| Languages | 646, including Welsh, Irish, Breton, Cornish and Manx | English, plus 22 others |
| Best for | Welsh and everything non-English | Expressive English |
| Licence | Apache 2.0 | MIT |

**Native accent (languages you don't speak):** add a 5–15 s clip of a native speaker plus what they say (My Voice → *Languages you don't speak*). On Speak, choose OmniVoice, the language and **Accent: Native speaker**. OmniVoice speaks with the native speaker's pronunciation, then Chatterbox's voice converter turns it into your voice. Celtic languages first: Gaeilge (Irish), Brezhoneg (Breton), Kernewek (Cornish), Gaelg (Manx), and Cymraeg. Scottish Gaelic isn't supported by OmniVoice. Free native clips: Mozilla Common Voice (public domain), or a native speaker you know, with their permission.

**Clear speech (e.g. if you have a lisp):** add a 5–15 s clip of a clear English speaker (My Voice → *Add a speaker's clip*, language English), ideally with an accent like yours. On Speak, choose OmniVoice, English and **Accent: Clear speech**. Their pronunciation is used and the voice is converted to yours. Free clips: Mozilla Common Voice or LibriVox (public domain).

**Convert tab (Audio → .abvoice):** open any audio or video file (or an .abvoice to edit), trim it with Start/End, tidy it up, type the exact words, pick name, language and whether it's your voice or a native speaker, then **Save as a voice** (straight into My Voice) and/or **Save .abvoice file** (Files › Voice Cloner › Voice files; opens in Audiobook Studio too). My Voice also has **Import .abvoice files…**, and swipe left on a voice to **Save file**.

**Automatic transcription:** the Convert tab, *Use a recording from Files* (when it isn't the statement) and speaker clips have **Transcribe automatically**: on-device Omnilingual ASR (Meta, 1,600+ languages incl. Welsh, Irish, Breton, Cornish, Manx; ~300 MB once). Correct the text by hand afterwards. Windows uses Whisper (no Irish, Cornish, Manx or Frisian).

**Files are never overwritten.** Names look like `Steven (Cymraeg)`. Rename by swiping left (the language in brackets stays fixed), and deleting asks first.

**Statements:** on My Voice, pick a language from the menu: English, Cymraeg (Welsh), Gaeilge (Irish), Brezhoneg (Breton), Kernewek (Cornish) or Gaelg (Manx). (more Romance and Germanic languages are in the menu too, grouped by family and branch, e.g. Celtic › Brythonic). Then choose the statement in full, or **<language> + English**: an English sentence followed by five words with that language's own sounds, each recorded separately with IPA and tips, then joined. All the wording is in `VoiceCloner/statements.json`, shared with the Windows app.

**Tip:** OmniVoice copies the accent of your recording. Record the **Cymraeg** statement for natural Welsh, and the English one for English.

## iPhone app
**Needs:** iPhone 15 Pro or newer (8 GB memory), iOS 18+. Each model is a one-time download of about 2 GB, and only one is kept in memory at a time.

**Tabs:**
- **My Voice:** pick the English or Cymraeg statement (about 10 seconds), read it, and save. You can also import a 5–15 second recording from Files and type what it says.
- **Speak:** pick the model, voice, language and text, then Generate.
- **Clips:** everything you've made. It's also in the Files app under On My iPhone > Voice Cloner.

### One-time setup (no Mac needed)
1. **Apple Developer > Identifiers > +:** create the App ID `com.stevenwilliams.voicecloner` and tick **Increased Memory Limit**.
2. **App Store Connect > Apps > +:** create "Voice Cloner" with that bundle ID. Put its Apple ID number into `APP_STORE_APPLE_ID` in `codemagic.yaml`.
3. **Codemagic:** add this repo. Under Team settings > Code signing identities, fetch an App Store provisioning profile for the bundle ID. Do this after step 1.
4. Run the **iOS TestFlight** workflow.

### Code
- `project.yml`: XcodeGen project (speech-swift library pinned to a fixed commit)
- `VoiceCloner/CloneEngine.swift`: loads OmniVoice or Chatterbox and does the cloning
- `VoiceCloner/Scripts.swift`: the English and Welsh statements
- `VoiceCloner/VoiceStore.swift`: voices (WAV plus transcript and language) and clips
- `VoiceCloner/ContentView.swift`: the screens

Only clone voices you have permission to use.

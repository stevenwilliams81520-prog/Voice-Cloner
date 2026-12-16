# Voice Cloner for Windows

## Setup
1. Install **Python 3.11.9** from python.org (Windows installer, 64-bit). Tick "Add python.exe to PATH".
2. Double-click `install.bat`. It sets up two environments: `venv` for the app and Chatterbox, and `venv_omni` for OmniVoice. This takes 10-20 minutes the first time, and it's safe to run again.
3. Double-click `run.bat`. The app opens in your browser.

## Use
1. **Capture your voice:** choose English or Cymraeg, read the statement, and save. Record both if you want both languages in your own accent.
2. **Speak:** pick the voice, model, language and text, then Generate. Results go in `outputs\`.
3. **Edit clip:** open audio or a video (the sound is taken from it), one of your saved voices, or an .abvoice file. The editor cuts out coughs, clicks and wrong words (Delete closes the gap, Silence keeps the timing), keeps just the part you want, cuts/copies/pastes, stitches in more files or a new recording, quietens background noise, removes low rumble and levels the volume, with Undo/Redo. Then save it as a new voice (or speaker clip), or download it as .abvoice or WAV.

## Moving voices (.abvoice)
On **3. Edit clip**, *Upload .abvoice files* adds voices saved on another device (never replacing one you have), and *Download* saves one voice or all of them (zip). The same files work in the iPhone Voice Cloner and in Audiobook Studio.

The first OmniVoice generate downloads the model (a few GB) and loads it in the background, so expect a wait. After that it's quick.

## Models
- **OmniVoice:** Welsh, Irish, Breton, Cornish, Manx and 600+ languages. It uses your statement's transcript for a closer match.
- **Chatterbox / Turbo / Multilingual:** expressive English (Turbo is faster), plus 23 languages in Multilingual.

## Statements
Pick a language (English, Welsh, Irish, Breton, Cornish, Manx), then the statement in full or **+ English** (an English sentence, then five words recorded one by one with IPA and tips, joined into one voice). The wording is in `statements.json`.

## Native accent (languages you don't speak)
On tab 1, open **Languages you don't speak** and upload 5-15 s of a native speaker plus exactly what they say. On Speak, choose OmniVoice, the language and **Accent: Native speaker**. OmniVoice speaks with the native pronunciation, then Chatterbox converts it to your voice.

## Clear speech
If you have a lisp, add a clip of a clear English speaker (language: English) under *Clear speech & languages you don't speak*. On Speak choose OmniVoice, English and **Pronunciation: Native speaker / clear speech**.

## Files
Nothing is overwritten: names look like `Steven (Cymraeg)`, with a number added if the name is taken. Rename on the Speak tab; the language in brackets stays fixed.

## Tips
- The statement takes about 10 seconds, which is the length the models like best (5-15 s). Clips over 20 s are refused. Avoid echo, music and TV.
- Read the way you want it to sound.
- In Chatterbox, set a Seed to repeat a take you like.

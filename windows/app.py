"""
Voice Cloner (Windows)

Two on-device voice cloning models:
  * OmniVoice (k2-fsa, Apache 2.0): Welsh, Irish, Breton, Cornish, Manx and 600+ languages.
    It runs in its own environment (venv_omni) through omni_worker.py.
  * Chatterbox (Resemble AI, MIT): expressive English plus 22 other languages.

Tab 1: read a statement (English or Cymraeg) -> saved as a voice
Tab 2: type text -> spoken in that voice, saved to /outputs
Tab 3: clip editor (clip_editor.html + clipedit.js, served below): cut out unwanted sounds,
       trim, cut/copy/paste and stitch audio or video, then save it as a voice;
       .abvoice files (shared with Audiobook Studio) are uploaded and downloaded there too
"""

import os
import re
import json
import time
import datetime
import subprocess
import threading
import base64
import io
import zipfile
import webbrowser

import numpy as np
import soundfile as sf
import librosa
import torch
import gradio as gr

APP_DIR = os.path.dirname(os.path.abspath(__file__))
VOICES_DIR = os.path.join(APP_DIR, "voices")
OUTPUT_DIR = os.path.join(APP_DIR, "outputs")
OMNI_PYTHON = os.path.join(APP_DIR, "venv_omni", "Scripts", "python.exe")
os.makedirs(VOICES_DIR, exist_ok=True)
os.makedirs(OUTPUT_DIR, exist_ok=True)


def read(name):
    with open(os.path.join(APP_DIR, name), encoding="utf-8") as f:
        return f.read().strip()


# Statements live in statements.json (shared with the iPhone app).
# Keys: "en" = English, "kw" = Cornish in full, "en-kw" = an English sentence then Cornish
# sound words, recorded part by part and joined.
_S = json.loads(read("statements.json"))
STMT_LANGS = {l["code"]: l for l in _S["languages"]}
# Menu entries grouped by family and branch, e.g. "Celtic › Brythonic › Cymraeg (Welsh)".
# English is listed with its closest relative, Frisian (Germanic › Anglo-Frisian).
_EG = _S.get("englishGroup") or {}
STMT_LANG_CHOICES = []
for _l in _S["languages"]:
    if _EG and (_l["family"], _l["branch"]) == (_EG["family"], _EG["branch"]) and ("en" not in [c for _, c in STMT_LANG_CHOICES]):
        STMT_LANG_CHOICES.append((f'{_EG["family"]} › {_EG["branch"]} › English', "en"))
    STMT_LANG_CHOICES.append((f'{_l["family"]} › {_l["branch"]} › {_l["native"]} ({_l["english"]})', _l["code"]))
if "en" not in [c for _, c in STMT_LANG_CHOICES]:
    STMT_LANG_CHOICES.insert(0, ("English", "en"))


def stmt_key(lang, mode):
    return lang if lang == "en" or mode != "mixed" else f"en-{lang}"


def stmt_label(key):
    if key == "en":
        return "English"
    if key.startswith("en-"):
        return f'{STMT_LANGS[key[3:]]["native"]} + English'
    return STMT_LANGS[key]["native"]


def stmt_sounds(key):
    return STMT_LANGS[key[3:]]["sounds"] if key.startswith("en-") else []


def statement_text(key):
    if key == "en":
        return _S["english"]
    if key.startswith("en-"):
        return _S["mixedEnglish"] + " " + ", ".join(w["word"] for w in stmt_sounds(key)) + "."
    return STMT_LANGS[key]["statement"]


def stmt_parts(key):
    """[(text, ipa)] for a part-by-part statement."""
    return [(_S["mixedEnglish"], "")] + [(w["word"], w["ipa"]) for w in stmt_sounds(key)]


def sounds_md(key):
    rows = "\n".join(f'| {w["word"]} | {w["ipa"]} | {w["hint"]} |' for w in stmt_sounds(key))
    return ("**How to say the words**\n\n| Word | IPA | Tip |\n|---|---|---|\n" + rows) if rows else ""


N_PARTS = 6   # English sentence + 5 words for every language

# ---------------------------------------------------------------- languages
_omni_rows = json.loads(read("omnivoice_languages.json"))
_pinned = ["cy", "en", "ga", "br", "kw", "gv"]
_by_id = {r["id"]: r["name"] for r in _omni_rows}
OMNI_LANGS = [(f'{_by_id[c]} ({c})', c) for c in _pinned if c in _by_id] + sorted(
    (f'{r["name"]} ({r["id"]})', r["id"]) for r in _omni_rows if r["id"] not in _pinned)

CB_CODES = ["en", "ar", "da", "de", "el", "es", "fi", "fr", "he", "hi", "it", "ja", "ko",
            "ms", "nl", "no", "pl", "pt", "ru", "sv", "sw", "tr", "zh"]
CB_LANGS = [(f"{_by_id.get(c, c)} ({c})", c) for c in CB_CODES]

OMNI = "OmniVoice (Welsh + 600 languages)"
CB_STANDARD = "Chatterbox (English, expressive)"
CB_TURBO = "Chatterbox Turbo (English, fast)"
CB_MULTI = "Chatterbox Multilingual (23 languages)"
MODEL_CHOICES = [OMNI, CB_STANDARD, CB_TURBO, CB_MULTI]

# ---------------------------------------------------------------- device
if torch.cuda.is_available():
    DEVICE = "cuda"
    DEVICE_LABEL = f"NVIDIA GPU ({torch.cuda.get_device_name(0)})"
else:
    DEVICE = "cpu"
    DEVICE_LABEL = "CPU (no NVIDIA GPU found, so this works but is slower)"

# ---------------------------------------------------------------- Chatterbox (in this process)
_cb_models = {}


def get_chatterbox(kind):
    if kind in _cb_models:
        return _cb_models[kind]
    if kind == CB_STANDARD:
        from chatterbox.tts import ChatterboxTTS
        m = ChatterboxTTS.from_pretrained(device=DEVICE)
    elif kind == CB_TURBO:
        from chatterbox.tts_turbo import ChatterboxTurboTTS
        m = ChatterboxTurboTTS.from_pretrained(device=DEVICE)
    else:
        from chatterbox.mtl_tts import ChatterboxMultilingualTTS
        m = ChatterboxMultilingualTTS.from_pretrained(device=DEVICE)
    _cb_models[kind] = m
    return m

# ---------------------------------------------------------------- OmniVoice (worker process)


class OmniWorker:
    def __init__(self):
        self.proc = None
        self.lock = threading.Lock()

    def _readline(self):
        # Skip any stray non-JSON output from native libraries.
        while True:
            line = self.proc.stdout.readline()
            if not line or line.lstrip().startswith("{"):
                return line

    def _start(self):
        if not os.path.exists(OMNI_PYTHON):
            raise gr.Error("OmniVoice isn't installed yet. Run install.bat again (it now installs OmniVoice too).")
        env = dict(os.environ, PYTHONIOENCODING="utf-8")
        self.proc = subprocess.Popen(
            [OMNI_PYTHON, "-u", os.path.join(APP_DIR, "omni_worker.py")],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=None,
            text=True, encoding="utf-8", bufsize=1, env=env, cwd=APP_DIR)
        first = self._readline()        # waits while the model loads/downloads
        if not first:
            self.proc = None
            raise gr.Error("OmniVoice failed to start. Check the black console window for the error.")

    def request(self, payload):
        with self.lock:
            if self.proc is None or self.proc.poll() is not None:
                self._start()
            self.proc.stdin.write(json.dumps(payload) + "\n")
            self.proc.stdin.flush()
            line = self._readline()
            if not line:
                self.proc = None
                raise gr.Error("OmniVoice stopped unexpectedly. Check the console window.")
            res = json.loads(line)
            if not res.get("ok"):
                raise gr.Error(f"OmniVoice error: {res.get('error')}")
            return res


omni = OmniWorker()

# ---------------------------------------------------------------- voice profiles


def list_voices(native=False, language=None):
    """Your voices (default) or native-speaker clips, optionally for one language."""
    out = []
    for f in sorted(os.listdir(VOICES_DIR)):
        if not f.lower().endswith(".wav"):
            continue
        info = voice_info(f[:-4])
        if bool(info.get("native")) != native:
            continue
        if language and info.get("language") != language:
            continue
        out.append(f[:-4])
    return out


def voice_info(name):
    p = os.path.join(VOICES_DIR, f"{name}.json")
    if os.path.exists(p):
        with open(p, encoding="utf-8") as f:
            return json.load(f)
    return {"transcript": None, "language": "en"}


def safe_name(name):
    name = re.sub(r"[^\w -]", "", (name or "").strip()).strip()
    return name or "My voice"


def lang_label(code):
    """Fixed label shown in brackets, e.g. 'Cymraeg'. Safe for file names."""
    if code.startswith("en-"):
        return "English + " + lang_label(code[3:])
    raw = ({"en": "English"}.get(code) or (STMT_LANGS[code]["native"] if code in STMT_LANGS else None)
           or _by_id.get(code, code))
    raw = raw.replace(" (", " - ")
    return re.sub(r'[()/\\:,;"*?<>|]', "", raw).strip() or code


def free_stem(folder, name, label, ext=".wav", ignore=None):
    """'<name> (<label>)' that doesn't exist yet - adds 2, 3... so nothing is overwritten."""
    n = 1
    while True:
        base = name if n == 1 else f"{name} {n}"
        stem = f"{base} ({label})" if label else base
        if stem == ignore or not os.path.exists(os.path.join(folder, stem + ext)):
            return stem
        n += 1


def split_label(stem):
    m = re.match(r"^(.*\S)\s*\(([^()]+)\)$", stem)
    return (m.group(1), m.group(2)) if m else (stem, None)


def rename_voice(stem, new_name):
    if not stem or not os.path.exists(os.path.join(VOICES_DIR, stem + ".wav")):
        return "Pick a voice to rename.", gr.update()
    name, label = split_label(stem)
    if label != lang_label(voice_info(stem).get("language", "en")):
        label = lang_label(voice_info(stem).get("language", "en"))
    new_stem = free_stem(VOICES_DIR, safe_name(new_name), label, ignore=stem)
    if new_stem != stem:
        for ext in (".wav", ".json"):
            old = os.path.join(VOICES_DIR, stem + ext)
            if os.path.exists(old):
                os.rename(old, os.path.join(VOICES_DIR, new_stem + ext))
    return f"Renamed to '{new_stem}'.", gr.update(choices=list_voices(), value=new_stem)


MAX_REF_SECONDS = 20   # OmniVoice clones best from 3-10 s; Chatterbox only uses ~10 s anyway


def shorten_pauses(y, sr, keep=0.2, top_db=35):
    """Trim the ends and shorten any pause inside the clip to `keep` seconds
    (OmniVoice's own remove_silence does the same)."""
    parts = librosa.effects.split(y, top_db=top_db)
    if len(parts) == 0:
        return y
    gap, pad = int(keep * sr), int(0.1 * sr)
    out = [np.zeros(0, dtype=y.dtype)]
    start0 = max(0, parts[0][0] - pad)
    out.append(y[start0:parts[0][0]])
    for i, (a, b) in enumerate(parts):
        out.append(y[a:b])
        if i + 1 < len(parts):
            out.append(y[b:min(parts[i + 1][0], b + gap)])
    out.append(y[parts[-1][1]:parts[-1][1] + pad])
    return np.concatenate(out)


def voice_seconds(name):
    p = os.path.join(VOICES_DIR, f"{name}.wav")
    return sf.info(p).duration if os.path.exists(p) else 0


def save_voice(audio_path, name, statement, is_statement, typed_text):
    if not audio_path:
        return "Record or upload a clip first.", gr.update()
    y, sr = librosa.load(audio_path, sr=None, mono=True)
    y = shorten_pauses(y, sr)
    dur = len(y) / sr
    if dur < 3:
        return f"That clip is only {dur:.1f}s of speech. Read the whole statement (about 10 seconds).", gr.update()
    if dur > MAX_REF_SECONDS:
        return (f"That clip is {dur:.0f}s of speech. The models work best with 5-15 seconds, "
                "so record just the statement or use a shorter clip."), gr.update()
    peak = np.max(np.abs(y)) or 1.0
    y = 0.95 * y / peak
    lang, text = statement, statement_text(statement)
    name = free_stem(VOICES_DIR, safe_name(name), lang_label(lang))   # never overwrites
    transcript = text if is_statement else ((typed_text or "").strip() or None)
    sf.write(os.path.join(VOICES_DIR, name + ".wav"), y, sr)
    with open(os.path.join(VOICES_DIR, name + ".json"), "w", encoding="utf-8") as f:
        json.dump({"transcript": transcript, "language": lang}, f, ensure_ascii=False)
    note = "" if transcript else " No transcript, so this voice works with Chatterbox only."
    gr.Info(f"Voice saved as '{name}'")
    return f"✅ Saved voice '{name}' ({dur:.1f}s, {stmt_label(statement)}).{note}", gr.update(choices=list_voices(), value=name)


def save_and_clear(audio_path, name, statement, is_statement, typed_text):
    """Save, then clear the recording so the same take can't be saved twice by accident."""
    msg, dd = save_voice(audio_path, name, statement, is_statement, typed_text)
    return msg, dd, (None if msg.startswith("✅") else gr.update())


def parts_status(key, *paths):
    if not key.startswith("en-"):
        return ""
    parts = stmt_parts(key)
    lines = [("✅ " if p else "⬜ ") + (f"**{w}** {ipa}" if ipa else w) for p, (w, ipa) in zip(paths, parts)]
    done = sum(1 for p in paths if p)
    return f"**Recorded {done}/{len(parts)}**\n\n" + "\n\n".join(lines)


def join_and_save(name, key, *paths):
    """Trim each part, join them with short pauses, and save as one voice."""
    if not all(paths):
        return ("Record every part first.", gr.update()) + tuple(gr.update() for _ in paths)
    sr = 24000
    pieces = []
    for p in paths:
        y, _ = librosa.load(p, sr=sr, mono=True)
        y, _ = librosa.effects.trim(y, top_db=35)
        pieces += [y, np.zeros(int(0.3 * sr), dtype=np.float32)]
    tmp = os.path.join(OUTPUT_DIR, "_joined_tmp.wav")
    sf.write(tmp, np.concatenate(pieces[:-1]), sr)
    msg, dd = save_voice(tmp, name, key, True, "")
    os.remove(tmp)
    ok = msg.startswith("✅")
    return (msg, dd) + tuple((None if ok else gr.update()) for _ in paths)


CELTIC = ["ga", "br", "kw", "gv", "cy"]
NATIVE_LANGS = [("English (for clear speech)", "en")] + [(f"{lang_label(c)} - {_by_id[c]}", c) for c in CELTIC] + [
    (n, c) for n, c in OMNI_LANGS if c not in CELTIC and c != "en"]


def save_native(audio_path, language, name, transcript):
    """A native speaker's clip, used only for pronunciation in native-accent mode."""
    if not audio_path:
        return "Upload a clip of a native speaker first.", gr.update()
    if not (transcript or "").strip():
        return "Type exactly what they say in the clip.", gr.update()
    y, sr = librosa.load(audio_path, sr=None, mono=True)
    y = shorten_pauses(y, sr)
    dur = len(y) / sr
    if dur < 3 or dur > MAX_REF_SECONDS:
        return f"That clip is {dur:.0f}s of speech. Use 5-15 seconds of one native speaker.", gr.update()
    y = 0.95 * y / (np.max(np.abs(y)) or 1.0)
    stem = free_stem(VOICES_DIR, safe_name(name or "Native speaker"), lang_label(language))
    sf.write(os.path.join(VOICES_DIR, stem + ".wav"), y, sr)
    with open(os.path.join(VOICES_DIR, stem + ".json"), "w", encoding="utf-8") as f:
        json.dump({"transcript": transcript.strip(), "language": language, "native": True}, f, ensure_ascii=False)
    return (f"✅ Saved speaker clip '{stem}' ({dur:.1f}s). On the Speak tab choose OmniVoice, the language, "
            "and Pronunciation: Native speaker / clear speech."), gr.update(choices=list_voices(native=True), value=stem)


def delete_voice(name):
    if not name:
        return "Pick a voice to delete.", gr.update()
    for ext in (".wav", ".json"):
        p = os.path.join(VOICES_DIR, name + ext)
        if os.path.exists(p):
            os.remove(p)
    return f"Deleted '{name}'.", gr.update(choices=list_voices(), value=None)


def delete_native(stem):
    if not stem:
        return "Pick a native clip to delete.", gr.update()
    for ext in (".wav", ".json"):
        p = os.path.join(VOICES_DIR, stem + ext)
        if os.path.exists(p):
            os.remove(p)
    return f"Deleted '{stem}'.", gr.update(choices=list_voices(native=True), value=None)


_vc = None


def get_vc():
    global _vc
    if _vc is None:
        from chatterbox.vc import ChatterboxVC
        _vc = ChatterboxVC.from_pretrained(DEVICE)
    return _vc


NATIVE = "Native speaker"
MINE = "From my recording"

# ---------------------------------------------------------------- generation


def split_text(text, max_chars=280):
    """Split long text into sentence chunks so each generation stays stable."""
    sentences = re.split(r"(?<=[.!?])\s+", re.sub(r"\s+", " ", text.strip()))
    chunks, cur = [], ""
    for s in sentences:
        if len(cur) + len(s) + 1 <= max_chars:
            cur = f"{cur} {s}".strip()
        else:
            if cur:
                chunks.append(cur)
            while len(s) > max_chars:
                cut = s.rfind(",", 0, max_chars)
                cut = cut if cut > 50 else s.rfind(" ", 0, max_chars)
                chunks.append(s[:cut + 1].strip())
                s = s[cut + 1:].strip()
            cur = s
    if cur:
        chunks.append(cur)
    return chunks


def generate(text, voice, model_kind, language, exaggeration, cfg_weight, temperature, seed,
             speed, steps, accent=MINE, native=None, progress=gr.Progress()):
    if not text or not text.strip():
        raise gr.Error("Type something to say.")
    if not voice:
        raise gr.Error("Pick a voice (save one on the first tab).")
    ref = os.path.join(VOICES_DIR, f"{voice}.wav")
    info = voice_info(voice)
    stamp = datetime.datetime.now().strftime("%Y-%m-%d %H-%M")
    voice_name = split_label(voice)[0]
    out_stem = free_stem(OUTPUT_DIR, safe_name(f"{voice_name} {stamp}"), lang_label(language))
    out_path = os.path.join(OUTPUT_DIR, out_stem + ".wav")
    t0 = time.time()

    if model_kind == OMNI and accent == NATIVE:
        # Step 1: native pronunciation (OmniVoice cloning the native speaker),
        # Step 2: Chatterbox voice conversion into your voice. Done per sentence group.
        if not native:
            raise gr.Error("Add a clear English speaker's clip on the first tab (language: English), then pick it here."
                           if language == "en" else
                           f"Add a native speaker clip for {lang_label(language)} on the first tab, then pick it here.")
        ninfo = voice_info(native)
        nref = os.path.join(VOICES_DIR, f"{native}.wav")
        chunks = split_text(text)
        vc = None
        pieces = []
        for i, chunk in enumerate(chunks):
            progress((i + 0.1) / len(chunks), desc=f"Native speech, part {i + 1} of {len(chunks)}")
            tmp = os.path.join(OUTPUT_DIR, f"_native_tmp_{i}.wav")
            omni.request({"text": chunk, "ref_audio": nref, "ref_text": ninfo.get("transcript"),
                          "language": language, "speed": speed, "num_step": int(steps), "out": tmp})
            progress((i + 0.6) / len(chunks), desc=f"Your voice, part {i + 1} of {len(chunks)}")
            vc = vc or get_vc()
            wav = vc.generate(tmp, target_voice_path=ref)
            os.remove(tmp)
            pieces += [wav.squeeze().detach().cpu().numpy().astype(np.float32),
                       np.zeros(int(vc.sr * 0.18), dtype=np.float32)]
        audio = np.concatenate(pieces[:-1])
        sf.write(out_path, audio, vc.sr)
        secs, where = len(audio) / vc.sr, "OmniVoice + Chatterbox"
    elif model_kind == OMNI:
        if voice_seconds(voice) > MAX_REF_SECONDS + 0.5:
            raise gr.Error("This voice was saved from the old, long statement. Delete it and record the new ~10 second statement.")
        if not info.get("transcript"):
            raise gr.Error("OmniVoice needs to know what the voice recording says. Record the statement, or upload again and type what it says.")
        progress(0.05, desc="Starting OmniVoice (first time downloads the model)...")
        res = omni.request({"text": text, "ref_audio": ref, "ref_text": info.get("transcript"),
                            "language": language, "speed": speed, "num_step": int(steps), "out": out_path})
        secs, where = res["seconds"], "OmniVoice"
    else:
        progress(0, desc="Loading Chatterbox (first time downloads it)...")
        model = get_chatterbox(model_kind)
        if seed and int(seed) > 0:
            torch.manual_seed(int(seed))
            np.random.seed(int(seed))
        chunks = split_text(text)
        gap = np.zeros(int(model.sr * 0.18), dtype=np.float32)
        pieces = []
        for i, chunk in enumerate(chunks):
            progress((i + 0.1) / len(chunks), desc=f"Speaking part {i + 1} of {len(chunks)}")
            kwargs = dict(audio_prompt_path=ref)
            if model_kind == CB_TURBO:
                kwargs.update(temperature=temperature)
            else:
                kwargs.update(exaggeration=exaggeration, cfg_weight=cfg_weight, temperature=temperature)
            if model_kind == CB_MULTI:
                kwargs.update(language_id=language)
            try:
                wav = model.generate(chunk, **kwargs)
            except TypeError:
                wav = model.generate(chunk, audio_prompt_path=ref)
            pieces += [wav.squeeze().detach().cpu().numpy().astype(np.float32), gap]
        audio = np.concatenate(pieces[:-1])
        sf.write(out_path, audio, model.sr)
        secs, where = len(audio) / model.sr, "Chatterbox"

    note = ""
    if (model_kind == OMNI and accent != NATIVE and info.get("language") != language
            and info.get("language") != f"en-{language}"):
        rec = lang_label(info.get("language", "en"))
        note = (f"\n\nThis voice was recorded in {rec}, so it carries that accent. For a native accent, "
                "choose Accent: Native speaker, or record the statement in this language.")
    return out_path, (f"Made {secs:.1f}s of audio in {time.time() - t0:.0f}s with {where}. "
                      f"Saved to outputs\\{os.path.basename(out_path)}{note}")


def on_model_change(kind, voice):
    langs = OMNI_LANGS if kind == OMNI else CB_LANGS
    want = voice_info(voice).get("language", "en") if voice else "en"
    want = want[3:] if want.startswith("en-") else want   # "<language> + English" voices speak that language
    codes = [c for _, c in langs]
    is_omni = kind == OMNI
    return (gr.update(choices=langs, value=want if want in codes else "en",
                      interactive=kind in (OMNI, CB_MULTI)),
            gr.update(visible=not is_omni), gr.update(visible=is_omni))


def native_choices(language, accent, kind):
    show = kind == OMNI and accent == NATIVE
    choices = list_voices(native=True, language=language)
    return gr.update(choices=choices, value=choices[0] if choices else None, visible=show)


def on_voice_change(voice, kind):
    path = os.path.join(VOICES_DIR, f"{voice}.wav") if voice else None
    lang_update, _, _ = on_model_change(kind, voice)
    return path, lang_update

# ---------------------------------------------------------------- clip editor + .abvoice files
from fastapi import FastAPI, Request
from fastapi.responses import HTMLResponse, FileResponse, JSONResponse, Response

ABVOICE = "audiobook-studio-voice"
web = FastAPI()


def _all_voices():
    return [f[:-4] for f in sorted(os.listdir(VOICES_DIR)) if f.lower().endswith(".wav")]


def _pcm16(y):
    return base64.b64encode((np.clip(y, -1, 1) * 32767).astype("<i2").tobytes()).decode()


def _from_pcm16(b64):
    return np.frombuffer(base64.b64decode(b64), dtype="<i2").astype(np.float32) / 32768


def _abvoice(stem):
    info = voice_info(stem)
    y, _ = librosa.load(os.path.join(VOICES_DIR, stem + ".wav"), sr=24000, mono=True)
    lang = info.get("language", "en")
    return {"format": ABVOICE, "version": 1, "name": split_label(stem)[0], "label": lang_label(lang),
            "language": lang, "transcript": info.get("transcript") or "", "native": bool(info.get("native")),
            "sampleRate": 24000, "pcm16": _pcm16(y)}


def _write_voice(y, sr, name, language, transcript, native):
    stem = free_stem(VOICES_DIR, safe_name(name), lang_label(language))   # never overwrites
    sf.write(os.path.join(VOICES_DIR, stem + ".wav"), y, sr)
    meta = {"transcript": (transcript or "").strip() or None, "language": language}
    if native:
        meta["native"] = True
    with open(os.path.join(VOICES_DIR, stem + ".json"), "w", encoding="utf-8") as f:
        json.dump(meta, f, ensure_ascii=False)
    return stem


@web.get("/clip-editor", response_class=HTMLResponse)
def clip_editor_page():
    return read("clip_editor.html")


@web.get("/clip-editor/clipedit.js")
def clip_editor_js():
    return FileResponse(os.path.join(APP_DIR, "clipedit.js"), media_type="text/javascript")


@web.get("/clip-editor/api/info")
def clip_editor_info():
    seen, langs = set(), []
    for label, code in [("English", "en")] + [(f'{l["native"]} ({l["english"]})', l["code"]) for l in _S["languages"]] + OMNI_LANGS:
        if code not in seen:
            seen.add(code)
            langs.append({"code": code, "name": label, "label": lang_label(code)})
    vs = []
    for stem in _all_voices():
        info = voice_info(stem)
        vs.append({"stem": stem, "name": split_label(stem)[0], "language": info.get("language", "en"),
                   "label": lang_label(info.get("language", "en")),
                   "transcript": info.get("transcript") or "", "native": bool(info.get("native"))})
    return {"voices": vs, "languages": langs}


@web.get("/clip-editor/api/voice/{stem}")
def clip_editor_voice(stem: str):
    if stem not in _all_voices():
        return Response(status_code=404)
    return FileResponse(os.path.join(VOICES_DIR, stem + ".wav"), media_type="audio/wav")


@web.post("/clip-editor/api/save")
async def clip_editor_save(req: Request):
    """An edited clip -> a new voice, prepared the same way as recordings on tab 1."""
    d = await req.json()
    if not (d.get("transcript") or "").strip():
        return {"ok": False, "message": "Type exactly what the clip says first."}
    sr = int(d.get("sampleRate") or 24000)
    y = shorten_pauses(_from_pcm16(d["pcm16"]), sr)
    dur = len(y) / sr
    if dur < 3:
        return {"ok": False, "message": f"That's only {dur:.1f}s of speech after trimming silence. A voice needs at least 3 seconds (about 10 is best)."}
    if dur > MAX_REF_SECONDS:
        return {"ok": False, "message": f"That's {dur:.0f}s of speech. Keep 5-15 seconds: open the editor, select the part you want and use Keep only this."}
    y = 0.95 * y / (np.max(np.abs(y)) or 1.0)
    native = bool(d.get("native"))
    stem = _write_voice(y, sr, d.get("name") or ("Speaker" if native else "My voice"), d.get("language") or "en",
                        d.get("transcript"), native)
    where = "Pronunciation: Native speaker / clear speech on the Speak tab" if native else "the Speak tab (press ↻)"
    return {"ok": True, "message": f"✅ Saved '{stem}' ({dur:.1f}s). Use it from {where}.", "stem": stem}


@web.post("/clip-editor/api/import")
async def clip_editor_import(req: Request):
    """Adds the voice in an .abvoice file; never replaces an existing one."""
    try:
        d = await req.json()
        if d.get("format") != ABVOICE or not d.get("pcm16"):
            raise ValueError
        y = _from_pcm16(d["pcm16"])
        sr = int(d.get("sampleRate") or 24000)
        stem = _write_voice(y, sr, d.get("name") or "Imported voice", d.get("language") or "en",
                            d.get("transcript"), bool(d.get("native")))
        return {"ok": True, "stem": stem}
    except Exception:
        return JSONResponse({"ok": False}, status_code=400)


@web.get("/clip-editor/api/export/{stem}")
def clip_editor_export(stem: str):
    if stem not in _all_voices():
        return Response(status_code=404)
    return Response(json.dumps(_abvoice(stem), ensure_ascii=False), media_type="application/octet-stream",
                    headers={"Content-Disposition": f"attachment; filename*=UTF-8''{_quote(stem)}.abvoice"})


@web.get("/clip-editor/api/export-all")
def clip_editor_export_all():
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as z:
        for stem in _all_voices():
            z.writestr(stem + ".abvoice", json.dumps(_abvoice(stem), ensure_ascii=False))
    return Response(buf.getvalue(), media_type="application/zip",
                    headers={"Content-Disposition": "attachment; filename=Voice Cloner voices.zip"})


def _quote(s):
    from urllib.parse import quote
    return quote(s)

# ---------------------------------------------------------------- UI


with gr.Blocks(title="Voice Cloner") as demo:
    gr.Markdown(f"# 🎙️ Voice Cloner\nRunning on: **{DEVICE_LABEL}**. "
                "Only clone voices you have permission to use.")

    with gr.Tab("1. Capture your voice"):
        gr.Markdown("Read the statement (about 10 seconds) exactly as written, in your normal voice: quiet room, "
                    "mic a hand's width away, no music or TV. Record the **Cymraeg** one too so Welsh comes out in your own accent.")
        with gr.Row():
            stmt_lang = gr.Dropdown(STMT_LANG_CHOICES, value="en", label="Language")
            stmt_mode = gr.Radio([("In full", "full"), ("+ English", "mixed")], value="full",
                                 label="Statement", visible=False)
        stmt = gr.State("en")      # "en", "kw" or "en-kw"
        stmt_text = gr.Textbox(value=statement_text("en"), label="Statement to read", lines=3, interactive=False)
        sounds_help = gr.Markdown("", visible=False)
        with gr.Group(visible=False) as parts_box:
            part_audios = [gr.Audio(sources=["microphone"], type="filepath",
                                    label=f"Part {i + 1}") for i in range(N_PARTS)]
            parts_md = gr.Markdown("")
            join_btn = gr.Button("Join the parts and save voice", variant="primary")
        rec = gr.Audio(sources=["microphone", "upload"], type="filepath", label="Record or upload (wav/mp3/m4a)")
        gr.Markdown("To cut out coughs or background noise, stitch clips, or use the sound from a video, use the **3. Edit clip** tab.")
        is_stmt = gr.Checkbox(value=True, label="The recording is me reading the statement above")
        typed = gr.Textbox(label="Otherwise, type exactly what the recording says", lines=2, visible=False)
        vname = gr.Textbox(label="Voice name", value="Steven")
        save_btn = gr.Button("Save voice", variant="primary")
        save_msg = gr.Markdown()

        with gr.Accordion("Clear speech & languages you don't speak: add a speaker's clip", open=False):
            gr.Markdown("Upload **5-15 seconds of one speaker** and type exactly what they say. The app uses their "
                        "pronunciation, then turns the voice into yours.\n\n"
                        "* **Clear speech** (e.g. without a lisp): choose **English** and a clear English speaker, ideally with an accent like yours.\n"
                        "* **Other languages:** a native speaker of that language.\n\n"
                        "Clips: a friend, family member or tutor (with permission), or free public-domain recordings from "
                        "Mozilla Common Voice (commonvoice.mozilla.org) and, for English, LibriVox audiobooks (librivox.org).")
            n_audio = gr.Audio(sources=["upload", "microphone"], type="filepath", label="Native speaker clip")
            with gr.Row():
                n_lang = gr.Dropdown(NATIVE_LANGS, value="en", label="Language")
                n_name = gr.Textbox(value="Clear speaker", label="Name")
            n_text = gr.Textbox(label="Exactly what they say", lines=2)
            n_save = gr.Button("Save speaker clip", variant="primary")
            with gr.Row():
                n_list = gr.Dropdown(choices=list_voices(native=True), label="Saved speaker clips", scale=4)
                n_del = gr.Button("Delete", scale=0)
            n_msg = gr.Markdown()

    with gr.Tab("2. Speak"):
        with gr.Row():
            voice_dd = gr.Dropdown(choices=list_voices(), label="Voice", value=(list_voices() or [None])[0])
            refresh = gr.Button("↻", scale=0, min_width=40)
            del_btn = gr.Button("Delete voice", scale=0)
        with gr.Row():
            new_name = gr.Textbox(label="Rename voice to (the language in brackets stays)", scale=4)
            ren_btn = gr.Button("Rename", scale=0)
        voice_msg = gr.Markdown()
        ref_preview = gr.Audio(label="Reference clip", interactive=False)
        text = gr.Textbox(label="What should it say?", lines=6,
                          placeholder="Type anything. Long text is split into parts automatically.")
        with gr.Row():
            model_dd = gr.Dropdown(MODEL_CHOICES, value=OMNI, label="Model")
            lang_dd = gr.Dropdown(OMNI_LANGS, value="en", label="Language", interactive=True)
        with gr.Row():
            accent = gr.Radio([(MINE, MINE), ("Native speaker / clear speech", NATIVE)], value=MINE,
                              label="Pronunciation (OmniVoice)")
            native_dd = gr.Dropdown(choices=[], label="Speaker clip", visible=False)
        with gr.Accordion("OmniVoice controls", open=False, visible=True) as omni_box:
            speed = gr.Slider(0.7, 1.3, value=1.0, step=0.05, label="Speed (1.0 = natural)")
            steps = gr.Slider(12, 48, value=32, step=4, label="Quality steps (higher = better but slower)")
        with gr.Accordion("Chatterbox controls", open=False, visible=False) as cb_box:
            exag = gr.Slider(0.25, 1.5, value=0.5, step=0.05,
                             label="Expressiveness (0.5 = natural, higher = more dramatic)")
            cfg = gr.Slider(0.0, 1.0, value=0.5, step=0.05,
                            label="Pacing (lower = slower, more deliberate)")
            temp = gr.Slider(0.3, 1.2, value=0.8, step=0.05, label="Variation (temperature)")
            seed = gr.Number(value=0, precision=0, label="Seed (0 = random; set a number to repeat a take)")
        go = gr.Button("Generate", variant="primary")
        out_audio = gr.Audio(label="Result", type="filepath")
        out_info = gr.Markdown()

    with gr.Tab("3. Edit clip"):
        gr.HTML('<iframe src="/clip-editor" title="Clip editor" '
                'style="width:100%;height:1500px;border:0;border-radius:12px"></iframe>')

    def on_statement(lang, mode):
        key = stmt_key(lang, mode)
        mixed = key.startswith("en-")
        native = STMT_LANGS[lang]["native"] if lang != "en" else ""
        mode_upd = gr.update(visible=lang != "en",
                             choices=[(native or "In full", "full"), (f"{native} + English", "mixed")])
        labels = [gr.update(label=f"{i + 1}. {w}  {ipa}".strip(), value=None)
                  for i, (w, ipa) in enumerate(stmt_parts(key))] if mixed else [gr.update(value=None)] * N_PARTS
        return ([key, statement_text(key), gr.update(value=sounds_md(key), visible=mixed), mode_upd,
                 gr.update(visible=mixed), gr.update(visible=not mixed), gr.update(visible=not mixed),
                 gr.update(visible=not mixed), parts_status(key, *[None] * N_PARTS)] + labels)

    stmt_outputs = [stmt, stmt_text, sounds_help, stmt_mode, parts_box, rec, is_stmt, save_btn, parts_md] + part_audios
    stmt_lang.change(on_statement, [stmt_lang, stmt_mode], stmt_outputs)
    stmt_mode.change(on_statement, [stmt_lang, stmt_mode], stmt_outputs)
    is_stmt.change(lambda v: gr.update(visible=not v), is_stmt, typed)
    save_btn.click(save_and_clear, [rec, vname, stmt, is_stmt, typed], [save_msg, voice_dd, rec])
    for a in part_audios:
        a.change(parts_status, [stmt] + part_audios, parts_md)
    join_btn.click(join_and_save, [vname, stmt] + part_audios, [save_msg, voice_dd] + part_audios)
    refresh.click(lambda: gr.update(choices=list_voices()), None, voice_dd)
    del_btn.click(delete_voice, voice_dd, [voice_msg, voice_dd])
    ren_btn.click(rename_voice, [voice_dd, new_name], [voice_msg, voice_dd])
    voice_dd.change(on_voice_change, [voice_dd, model_dd], [ref_preview, lang_dd])
    model_dd.change(on_model_change, [model_dd, voice_dd], [lang_dd, cb_box, omni_box])
    demo.load(on_voice_change, [voice_dd, model_dd], [ref_preview, lang_dd])
    n_save.click(save_native, [n_audio, n_lang, n_name, n_text], [n_msg, n_list])
    n_del.click(delete_native, n_list, [n_msg, n_list])
    for trigger in (accent.change, lang_dd.change, model_dd.change):
        trigger(native_choices, [lang_dd, accent, model_dd], native_dd)
    model_dd.change(lambda k: gr.update(visible=k == OMNI), model_dd, accent)
    go.click(generate, [text, voice_dd, model_dd, lang_dd, exag, cfg, temp, seed, speed, steps,
                        accent, native_dd], [out_audio, out_info])

if __name__ == "__main__":
    import uvicorn
    demo.queue()
    app = gr.mount_gradio_app(web, demo, path="/")   # the clip editor's pages sit beside the Gradio app
    threading.Timer(2.0, lambda: webbrowser.open("http://127.0.0.1:7860")).start()
    uvicorn.run(app, host="127.0.0.1", port=7860)

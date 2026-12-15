"""
Voice Cloner (Windows)

Two on-device voice cloning models:
  * OmniVoice (k2-fsa, Apache 2.0): Welsh, Irish, Breton, Cornish, Manx and 600+ languages.
    It runs in its own environment (venv_omni) through omni_worker.py.
  * Chatterbox (Resemble AI, MIT): expressive English plus 22 other languages.

Tab 1: read a statement (English or Cymraeg) -> saved as a voice
Tab 2: type text -> spoken in that voice, saved to /outputs
"""

import os
import re
import json
import time
import datetime
import subprocess
import threading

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


STATEMENTS = {"English": ("en", read("reading_script.txt")),
              "Cymraeg": ("cy", read("reading_script_cy.txt"))}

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


def list_voices():
    return sorted(f[:-4] for f in os.listdir(VOICES_DIR) if f.lower().endswith(".wav"))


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
    raw = {"cy": "Cymraeg", "en": "English"}.get(code) or _by_id.get(code, code)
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
    lang, text = STATEMENTS[statement]
    name = free_stem(VOICES_DIR, safe_name(name), lang_label(lang))   # never overwrites
    transcript = text if is_statement else ((typed_text or "").strip() or None)
    sf.write(os.path.join(VOICES_DIR, name + ".wav"), y, sr)
    with open(os.path.join(VOICES_DIR, name + ".json"), "w", encoding="utf-8") as f:
        json.dump({"transcript": transcript, "language": lang}, f, ensure_ascii=False)
    note = "" if transcript else " No transcript, so this voice works with Chatterbox only."
    return f"Saved voice '{name}' ({dur:.1f}s, {statement}).{note}", gr.update(choices=list_voices(), value=name)


def delete_voice(name):
    if not name:
        return "Pick a voice to delete.", gr.update()
    for ext in (".wav", ".json"):
        p = os.path.join(VOICES_DIR, name + ext)
        if os.path.exists(p):
            os.remove(p)
    return f"Deleted '{name}'.", gr.update(choices=list_voices(), value=None)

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
             speed, steps, progress=gr.Progress()):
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

    if model_kind == OMNI:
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
    if model_kind == OMNI and info.get("language") != language:
        rec = "Welsh" if info.get("language") == "cy" else "English"
        note = f"\n\nThis voice was recorded in {rec}, so it carries that accent. Record the statement in the target language for the most natural result."
    return out_path, (f"Made {secs:.1f}s of audio in {time.time() - t0:.0f}s with {where}. "
                      f"Saved to outputs\\{os.path.basename(out_path)}{note}")


def on_model_change(kind, voice):
    langs = OMNI_LANGS if kind == OMNI else CB_LANGS
    want = voice_info(voice).get("language", "en") if voice else "en"
    codes = [c for _, c in langs]
    is_omni = kind == OMNI
    return (gr.update(choices=langs, value=want if want in codes else "en",
                      interactive=kind in (OMNI, CB_MULTI)),
            gr.update(visible=not is_omni), gr.update(visible=is_omni))


def on_voice_change(voice, kind):
    path = os.path.join(VOICES_DIR, f"{voice}.wav") if voice else None
    lang_update, _, _ = on_model_change(kind, voice)
    return path, lang_update

# ---------------------------------------------------------------- UI


with gr.Blocks(title="Voice Cloner") as demo:
    gr.Markdown(f"# 🎙️ Voice Cloner\nRunning on: **{DEVICE_LABEL}**. "
                "Only clone voices you have permission to use.")

    with gr.Tab("1. Capture your voice"):
        gr.Markdown("Read the statement (about 10 seconds) exactly as written, in your normal voice: quiet room, "
                    "mic a hand's width away, no music or TV. Record the **Cymraeg** one too so Welsh comes out in your own accent.")
        stmt = gr.Radio(list(STATEMENTS), value="English", label="Statement")
        stmt_text = gr.Textbox(value=STATEMENTS["English"][1], label="Statement to read", lines=3, interactive=False)
        rec = gr.Audio(sources=["microphone", "upload"], type="filepath", label="Record or upload (wav/mp3/m4a)")
        is_stmt = gr.Checkbox(value=True, label="The recording is me reading the statement above")
        typed = gr.Textbox(label="Otherwise, type exactly what the recording says", lines=2, visible=False)
        vname = gr.Textbox(label="Voice name", value="Steven")
        save_btn = gr.Button("Save voice", variant="primary")
        save_msg = gr.Markdown()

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

    stmt.change(lambda s: STATEMENTS[s][1], stmt, stmt_text)
    stmt.change(lambda s, n: (n if n.endswith("Cymraeg") else f"{n} Cymraeg") if s == "Cymraeg"
                else (n[:-8] if n.endswith(" Cymraeg") else n), [stmt, vname], vname)
    is_stmt.change(lambda v: gr.update(visible=not v), is_stmt, typed)
    save_btn.click(save_voice, [rec, vname, stmt, is_stmt, typed], [save_msg, voice_dd])
    refresh.click(lambda: gr.update(choices=list_voices()), None, voice_dd)
    del_btn.click(delete_voice, voice_dd, [voice_msg, voice_dd])
    ren_btn.click(rename_voice, [voice_dd, new_name], [voice_msg, voice_dd])
    voice_dd.change(on_voice_change, [voice_dd, model_dd], [ref_preview, lang_dd])
    model_dd.change(on_model_change, [model_dd, voice_dd], [lang_dd, cb_box, omni_box])
    demo.load(on_voice_change, [voice_dd, model_dd], [ref_preview, lang_dd])
    go.click(generate, [text, voice_dd, model_dd, lang_dd, exag, cfg, temp, seed, speed, steps],
             [out_audio, out_info])

if __name__ == "__main__":
    demo.queue().launch(inbrowser=True, server_name="127.0.0.1")

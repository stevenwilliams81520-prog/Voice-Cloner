"""
OmniVoice worker. Runs in its own Python environment (venv_omni) because OmniVoice
needs newer library versions than Chatterbox. app.py starts this once and sends it
one JSON request per line on stdin; it answers with one JSON line on stdout.

Request:  {"text": ..., "ref_audio": path, "ref_text": str|null, "language": "cy",
           "speed": 1.0, "num_step": 32, "out": path}
Response: {"ok": true, "seconds": 12.3}  or  {"ok": false, "error": "..."}
"""

import json
import sys

import numpy as np
import soundfile as sf
import torch


def reply(obj):
    sys.__stdout__.write(json.dumps(obj) + "\n")
    sys.__stdout__.flush()


def main():
    # Library chatter goes to stderr so stdout stays clean for replies.
    sys.stdout = sys.stderr
    from omnivoice import OmniVoice
    from omnivoice.models.omnivoice import OmniVoiceGenerationConfig

    if torch.cuda.is_available():
        model = OmniVoice.from_pretrained("k2-fsa/OmniVoice", device_map="cuda:0", dtype=torch.float16)
    else:
        model = OmniVoice.from_pretrained("k2-fsa/OmniVoice", device_map="cpu", dtype=torch.float32)
    sr = model.sampling_rate or 24000
    reply({"ok": True, "ready": True, "device": "cuda" if torch.cuda.is_available() else "cpu"})

    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
            cfg = OmniVoiceGenerationConfig(num_step=int(req.get("num_step", 32)))
            audio = model.generate(
                text=req["text"],
                language=req.get("language") or None,
                ref_audio=req["ref_audio"],
                ref_text=req.get("ref_text") or None,
                speed=float(req.get("speed", 1.0)),
                generation_config=cfg,
            )
            wav = audio[0]
            if hasattr(wav, "detach"):
                wav = wav.detach().cpu().numpy()
            wav = np.asarray(wav, dtype=np.float32).squeeze()
            sf.write(req["out"], wav, sr)
            reply({"ok": True, "seconds": len(wav) / sr})
        except Exception as e:  # keep the worker alive for the next request
            reply({"ok": False, "error": f"{type(e).__name__}: {e}"})


if __name__ == "__main__":
    main()

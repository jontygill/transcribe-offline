"""One-time model download. This is the ONLY part of Local Transcriber that uses the network.

Usage:  .venv/bin/python download_models.py            # all three models
        .venv/bin/python download_models.py small      # just one
"""
import os
import sys

from faster_whisper.utils import download_model

HERE = os.path.dirname(os.path.abspath(__file__))
MODELS = {
    "base": "base",                       # Fast
    "small": "small",                     # Balanced
    "large-v3-turbo": "large-v3-turbo",   # Accurate
}

wanted = sys.argv[1:] or list(MODELS)
for name in wanted:
    out = os.path.join(HERE, "models", name)
    print(f"Downloading {name} -> {out}", flush=True)
    download_model(MODELS[name], output_dir=out)
    for f in ("model.bin", "config.json", "tokenizer.json"):
        if not os.path.isfile(os.path.join(out, f)):
            sys.exit(f"ERROR: {name} is missing {f}")
    print(f"OK {name}", flush=True)

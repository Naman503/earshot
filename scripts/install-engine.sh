#!/bin/bash
# Installs the speech engine (Kokoro, plus the optional Phonon voices) where Earshot looks for it:
#   ~/Library/Application Support/Earshot/engine
# Needs uv (https://docs.astral.sh/uv/). Downloads ~1 GB (voice model, Python packages) once;
# after that the engine runs fully offline.
set -euo pipefail
SRC="$(cd "$(dirname "$0")/../engine" && pwd)"
DEST="$HOME/Library/Application Support/Earshot/engine"

command -v uv >/dev/null || { echo "Install uv first: brew install uv"; exit 1; }
mkdir -p "$DEST"
cp "$SRC/server.py" "$SRC/pyproject.toml" "$SRC/uv.lock" "$DEST/"
cd "$DEST"
uv sync --frozen
# The model is kept next to the engine (not ~/.cache, which cleaners empty).
export HF_HOME="$DEST/hf"
# Fetch the model, voices and the English text pipeline now, while online.
uv run python - <<'PY'
from huggingface_hub import snapshot_download
from mlx_audio.tts.utils import load_model
snapshot_download("prince-canuma/Kokoro-82M")  # every voice, Hindi included
m = load_model("prince-canuma/Kokoro-82M")
for voice in ("af_heart", "bf_emma"):
    for _ in m.generate("Installed.", voice=voice, lang_code=voice[0]):
        pass
print("Kokoro voice ready")
# Phonon (optional English voices): the model and the voices offered in the picker.
import ptts
tts = ptts.TTS("hf://gradium/phonon-31m-en", lang="en", quant="q8")
for voice in ("Pippa", "Sterling", "Toby", "Reuben", "Imogen", "Elodie-Rose", "Everly", "Edwin", "Maeve", "Hadley", "Miles", "Master Aldric"):
    tts.synth("Installed.", voice=voice)
print("Phonon voices ready")
PY
echo "Installed to $DEST — restart Earshot to use it."

#!/usr/bin/env python3
"""One-shot local GigaAM v3 ONNX transcriber.

Decodes audio via ffmpeg (16 kHz mono s16le), runs onnx_asr gigaam-v3-e2e-rnnt
(int8) with silero VAD for recordings >20s, prints UTF-8 text to stdout, and
exits immediately so 0 MB of model memory stays resident in idle.
"""

from __future__ import annotations

import os
import subprocess
import sys

SAMPLE_RATE = 16000
VAD_THRESHOLD_SEC = 20.0


def default_models_dir() -> str:
    env_dir = os.environ.get("ASR_MODELS_DIR", "").strip()
    if env_dir:
        return os.path.expanduser(env_dir)
    return os.path.join(os.path.expanduser("~"), ".local", "share", "asr", "models")


def decode_pcm_s16le(audio_path: str) -> bytes:
    ffmpeg_bin = os.environ.get("ASR_FFMPEG_BIN", "ffmpeg").strip() or "ffmpeg"
    cmd = [
        ffmpeg_bin,
        "-y",
        "-v",
        "error",
        "-i",
        audio_path,
        "-vn",
        "-ac",
        "1",
        "-ar",
        str(SAMPLE_RATE),
        "-f",
        "s16le",
        "pipe:1",
    ]
    proc = subprocess.run(cmd, capture_output=True, check=False)
    if proc.returncode != 0:
        err = proc.stderr.decode("utf-8", errors="replace").strip()
        raise RuntimeError(f"ffmpeg failed ({proc.returncode}): {err}")
    return proc.stdout


def extract_text(result: object) -> str:
    if isinstance(result, str):
        return result.strip()
    parts: list[str] = []
    for item in result:  # type: ignore[union-attr]
        if isinstance(item, str):
            chunk = item.strip()
        elif hasattr(item, "text"):
            chunk = str(getattr(item, "text") or "").strip()
        elif isinstance(item, dict):
            chunk = str(item.get("text") or "").strip()
        else:
            chunk = str(item).strip()
        if chunk:
            parts.append(chunk)
    return " ".join(parts).strip()


def transcribe(audio_path: str) -> str:
    if not os.path.isfile(audio_path):
        raise FileNotFoundError(f"audio file not found: {audio_path}")

    models_dir = default_models_dir()
    if models_dir:
        os.makedirs(models_dir, exist_ok=True)
        os.environ.setdefault("HF_HOME", models_dir)
        os.environ.setdefault("HF_HUB_CACHE", models_dir)
        os.environ.setdefault("HUGGINGFACE_HUB_CACHE", models_dir)

    pcm = decode_pcm_s16le(audio_path)
    if len(pcm) < 2:
        return ""

    import numpy as np
    import onnx_asr
    import onnxruntime as rt

    samples = np.frombuffer(pcm, dtype=np.int16).astype(np.float32) / 32768.0
    if samples.size == 0:
        return ""

    duration_sec = float(samples.size) / float(SAMPLE_RATE)
    so = rt.SessionOptions()
    so.intra_op_num_threads = 4
    so.inter_op_num_threads = 1
    providers = ["CPUExecutionProvider"]

    local_model_dir = None
    for cand in ("gigaam-v3", "gigaam-v3-e2e-rnnt"):
        p = os.path.join(models_dir, cand)
        if os.path.isdir(p):
            local_model_dir = p
            break

    if local_model_dir:
        model = onnx_asr.load_model(
            "gigaam-v3-e2e-rnnt",
            local_model_dir,
            quantization="int8",
            sess_options=so,
            providers=providers,
        )
    else:
        model = onnx_asr.load_model(
            "gigaam-v3-e2e-rnnt",
            quantization="int8",
            sess_options=so,
            providers=providers,
        )

    if duration_sec > VAD_THRESHOLD_SEC:
        local_vad_dir = None
        for cand in ("silero-vad", "silero"):
            p = os.path.join(models_dir, cand)
            if os.path.isdir(p):
                local_vad_dir = p
                break
        if local_vad_dir:
            vad = onnx_asr.load_vad("silero", local_vad_dir, sess_options=so, providers=providers)
        else:
            vad = onnx_asr.load_vad("silero", sess_options=so, providers=providers)
        model = model.with_vad(vad)

    result = model.recognize(samples, sample_rate=SAMPLE_RATE)
    return extract_text(result)


def main(argv: list[str]) -> int:
    if len(argv) != 2 or argv[1] in ("-h", "--help"):
        sys.stderr.write("usage: gigaam-oneshot.py <audio_path>\n")
        return 2
    try:
        text = transcribe(argv[1])
    except Exception as exc:
        sys.stderr.write(f"gigaam-oneshot error: {exc}\n")
        return 1
    sys.stdout.buffer.write((text + "\n").encode("utf-8"))
    sys.stdout.buffer.flush()
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))

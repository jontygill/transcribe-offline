"""Local Transcriber worker: audio extraction + Faster-Whisper transcription, fully offline.

Emits one JSON object per line on stdout:
  {"type":"status","message":...}
  {"type":"progress","stage":"extract"|"transcribe","fraction":0..1,"message":...}
  {"type":"segment","start":s,"end":s,"text":...}
  {"type":"done","txt":path,"srt":path,"summary":...}
  {"type":"error","message":...}
"""
import os

# --- Privacy: hard offline before any library is imported ------------------
os.environ["HF_HUB_OFFLINE"] = "1"
os.environ["HF_HUB_DISABLE_TELEMETRY"] = "1"
os.environ["TRANSFORMERS_OFFLINE"] = "1"
os.environ["DO_NOT_TRACK"] = "1"

import socket  # noqa: E402


def _no_network(*_a, **_k):
    raise RuntimeError("Network access is blocked inside Local Transcriber.")


# Python-level guard (the app ALSO runs this process in a macOS sandbox that denies all network).
socket.socket.connect = _no_network
socket.socket.connect_ex = _no_network
socket.socket.sendto = _no_network
socket.getaddrinfo = _no_network
socket.create_connection = _no_network

import argparse  # noqa: E402
import json  # noqa: E402
import shutil  # noqa: E402
import subprocess  # noqa: E402
import sys  # noqa: E402
import tempfile  # noqa: E402
import time  # noqa: E402
import traceback  # noqa: E402
import wave  # noqa: E402

import numpy as np  # noqa: E402

SAMPLE_RATE = 16000
CPU_THREADS = 4  # i5-1030NG7: 4 physical cores; more threads than cores slows CTranslate2 down


def emit(**obj):
    sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
    sys.stdout.flush()


class Fail(Exception):
    pass


# --- FFmpeg ------------------------------------------------------------------
def find_tool(name):
    here = os.path.dirname(os.path.abspath(__file__))
    for c in (os.environ.get("LT_" + name.upper()),
              os.path.join(here, "bin", name),
              os.path.expanduser("~/.local/bin/" + name),
              "/usr/local/bin/" + name, "/opt/homebrew/bin/" + name,
              shutil.which(name)):
        if c and os.path.isfile(c) and os.access(c, os.X_OK):
            return c
    raise Fail(f"{name} was not found. Install FFmpeg (for example `brew install ffmpeg`) or set LT_{name.upper()} to its path.")


def probe(path):
    ffprobe = find_tool("ffprobe")
    r = subprocess.run([ffprobe, "-v", "error", "-show_entries", "format=duration:stream=codec_type",
                        "-of", "json", path], capture_output=True, text=True)
    if r.returncode != 0:
        raise Fail("Could not read this file. It may be damaged or not a media file.\n" + r.stderr.strip()[-500:])
    info = json.loads(r.stdout or "{}")
    kinds = [s.get("codec_type") for s in info.get("streams", [])]
    if "audio" not in kinds:
        raise Fail("This file has no audio track, so there is nothing to transcribe.")
    try:
        dur = float(info.get("format", {}).get("duration"))
    except (TypeError, ValueError):
        dur = None
    return dur


def extract_audio(src, wav, container_dur):
    ffmpeg = find_tool("ffmpeg")
    cmd = [ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-i", src,
           "-map", "0:a:0", "-vn", "-sn", "-dn", "-ac", "1", "-ar", str(SAMPLE_RATE),
           "-c:a", "pcm_s16le", "-progress", "pipe:1", "-nostats", wav]
    p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    last = 0.0
    for line in p.stdout:
        if line.startswith("out_time_us=") and container_dur:
            try:
                t = int(line.split("=", 1)[1]) / 1e6
            except ValueError:
                continue
            if t - last > 1 or t >= container_dur:
                last = t
                emit(type="progress", stage="extract", fraction=min(t / container_dur, 1.0),
                     message=f"Extracting audio… {fmt_clock(t)} / {fmt_clock(container_dur)}")
    err = p.stderr.read()
    if p.wait() != 0:
        raise Fail("Audio extraction failed:\n" + err.strip()[-800:])


def load_wav(wav):
    with wave.open(wav, "rb") as w:
        if w.getframerate() != SAMPLE_RATE or w.getnchannels() != 1 or w.getsampwidth() != 2:
            raise Fail("Unexpected extracted audio format.")
        n = w.getnframes()
        raw = w.readframes(n)
    audio = np.frombuffer(raw, dtype=np.int16).astype(np.float32) / 32768.0
    if audio.size == 0:
        raise Fail("The audio track is empty.")
    return audio


# --- Formatting --------------------------------------------------------------
def fmt_clock(t):
    t = max(0, int(t))
    return f"{t // 3600:02d}:{t % 3600 // 60:02d}:{t % 60:02d}"


def fmt_srt(t):
    ms = max(0, int(round(t * 1000)))
    return f"{ms // 3600000:02d}:{ms % 3600000 // 60000:02d}:{ms % 60000 // 1000:02d},{ms % 1000:03d}"


def wrap2(text, width=42):
    """Wrap a cue into at most two balanced lines."""
    if len(text) <= width:
        return text
    words = text.split()
    best, best_score = text, None
    for i in range(1, len(words)):
        a, b = " ".join(words[:i]), " ".join(words[i:])
        score = max(len(a), len(b))
        if best_score is None or score < best_score:
            best, best_score = a + "\n" + b, score
    return best


def build_cues(segments, max_chars=84, max_dur=6.0):
    """Split segments into subtitle-sized cues using word timestamps."""
    cues = []
    for seg in segments:
        words = [w for w in (seg["words"] or []) if w["word"].strip()]
        if not words:
            cues.append([seg["start"], seg["end"], seg["text"].strip()])
            continue
        cur = None
        for w in words:
            token = w["word"]
            if cur is None:
                cur = [w["start"], w["end"], token.strip()]
                continue
            candidate = (cur[2] + token).strip()
            too_long = len(candidate) > max_chars or (w["end"] - cur[0]) > max_dur
            if too_long:
                cues.append(cur)
                cur = [w["start"], w["end"], token.strip()]
            else:
                cur[1], cur[2] = w["end"], candidate
                if cur[2][-1:] in ".?!" and cur[1] - cur[0] > 1.5:
                    cues.append(cur)
                    cur = None
        if cur:
            cues.append(cur)
    # Ensure monotonic, non-overlapping, non-zero-length cues.
    for i, c in enumerate(cues):
        if i and c[0] < cues[i - 1][1]:
            c[0] = cues[i - 1][1]
        if c[1] <= c[0]:
            c[1] = c[0] + 0.3
        if i + 1 < len(cues) and c[1] > cues[i + 1][0]:
            c[1] = max(c[0] + 0.05, cues[i + 1][0])
    return [c for c in cues if c[2]]


def write_outputs(base, src_name, segments, meta):
    txt_path, srt_path = base + ".txt", base + ".srt"
    with open(txt_path, "w", encoding="utf-8") as f:
        f.write(f"Transcript: {src_name}\n")
        f.write(f"Duration: {fmt_clock(meta['duration'])}   Language: {meta['language']}   "
                f"Model: {meta['model']}\n")
        f.write("Transcribed locally with Local Transcriber (Faster-Whisper). Nothing left this Mac.\n\n")
        for s in segments:
            f.write(f"[{fmt_clock(s['start'])} → {fmt_clock(s['end'])}]  {s['text'].strip()}\n")
    with open(srt_path, "w", encoding="utf-8") as f:
        for i, (a, b, text) in enumerate(build_cues(segments), 1):
            f.write(f"{i}\n{fmt_srt(a)} --> {fmt_srt(b)}\n{wrap2(text)}\n\n")
    return txt_path, srt_path


# --- Gap detection & repair ----------------------------------------------------
GAP_MIN = 2.0  # seconds of speech with no transcript that counts as a gap


def find_gaps(audio, segments):
    """Speech regions (per Silero VAD) not covered by any transcribed segment."""
    from faster_whisper.vad import VadOptions, get_speech_timestamps
    regions = get_speech_timestamps(audio, VadOptions(min_silence_duration_ms=1000, speech_pad_ms=0))
    covered = sorted((s["start"] - 0.5, s["end"] + 0.5) for s in segments)
    gaps = []
    for r in regions:
        a, b = r["start"] / SAMPLE_RATE, r["end"] / SAMPLE_RATE
        cur = a
        for c0, c1 in covered:
            if c1 <= cur or c0 >= b:
                continue
            if c0 - cur >= GAP_MIN:
                gaps.append((cur, c0))
            cur = max(cur, c1)
        if b - cur >= GAP_MIN:
            gaps.append((cur, b))
    return gaps


def retry_gap(model, audio, g0, g1, language, beam, segments):
    """Re-transcribe one gap on its own, with Whisper's skip heuristics relaxed.

    The window reaches back/forward to the neighbouring transcribed segments (max 3 s),
    and only words that fall between those neighbours are kept, so nothing is duplicated."""
    lo = max([s["end"] for s in segments if s["end"] <= g0 + 0.6] + [g0 - 3.0, 0.0])
    hi = min([s["start"] for s in segments if s["start"] >= g1 - 0.6] + [g1 + 3.0, len(audio) / SAMPLE_RATE])
    s0 = max(0.0, lo - 0.2)
    chunk = audio[int(s0 * SAMPLE_RATE):int((hi + 0.2) * SAMPLE_RATE)]
    segs, _ = model.transcribe(chunk, language=language, beam_size=beam, word_timestamps=True,
                               vad_filter=False, condition_on_previous_text=False,
                               compression_ratio_threshold=None, log_prob_threshold=None,
                               no_speech_threshold=None)
    out = []
    for s in segs:
        words = [{"start": w.start + s0, "end": w.end + s0, "word": w.word} for w in (s.words or [])
                 if w.start + s0 >= lo - 0.05 and w.end + s0 <= hi + 0.05]
        if not words:
            continue
        out.append({"start": words[0]["start"], "end": words[-1]["end"],
                    "text": "".join(w["word"] for w in words), "words": words})
    return out


# --- Main ----------------------------------------------------------------------
def run(args):
    src = os.path.abspath(args.input)
    if not os.path.isfile(src):
        raise Fail(f"File not found: {src}")
    if not os.path.isfile(os.path.join(args.model_dir, "model.bin")):
        raise Fail(f"Model not installed: {args.model_dir}\nRun: .venv/bin/python download_models.py")

    os.makedirs(args.outdir, exist_ok=True)
    t0 = time.time()
    emit(type="status", message="Reading file…")
    container_dur = probe(src)

    tmp = tempfile.mkdtemp(prefix="lt-", dir=args.outdir)
    wav = os.path.join(tmp, "audio.wav")
    try:
        emit(type="progress", stage="extract", fraction=0.0, message="Extracting audio…")
        extract_audio(src, wav, container_dur)
        audio = load_wav(wav)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    duration = audio.size / SAMPLE_RATE
    warnings = []
    if container_dur and container_dur - duration > 2.0:
        warnings.append(f"The audio track ({fmt_clock(duration)}) is shorter than the file "
                        f"({fmt_clock(container_dur)}); the whole audio track was transcribed.")

    emit(type="status", message=f"Loading {args.label} model…")
    from faster_whisper import WhisperModel
    model = WhisperModel(args.model_dir, device="cpu", compute_type="int8",
                         cpu_threads=CPU_THREADS, num_workers=1, local_files_only=True)

    emit(type="progress", stage="transcribe", fraction=0.0, message="Detecting language…")
    seg_iter, info = model.transcribe(
        audio,
        language=None,                       # automatic detection
        task="transcribe",
        beam_size=args.beam,
        word_timestamps=True,
        vad_filter=True,                     # skip long silences (faster); timestamps stay on the original timeline
        vad_parameters={"min_silence_duration_ms": 1000, "speech_pad_ms": 400},
        condition_on_previous_text=False,    # prevents repetition loops on long recordings
    )
    lang = f"{info.language} ({info.language_probability:.0%})"
    segments = []
    for s in seg_iter:  # consume the generator to the very end: never stop early
        seg = {"start": s.start, "end": s.end, "text": s.text,
               "words": [{"start": w.start, "end": w.end, "word": w.word} for w in (s.words or [])]}
        segments.append(seg)
        emit(type="segment", start=s.start, end=s.end, text=s.text.strip())
        frac = min(s.end / duration, 1.0)
        emit(type="progress", stage="transcribe", fraction=frac,
             message=f"Transcribing… {fmt_clock(s.end)} / {fmt_clock(duration)}  ({lang})")

    if os.environ.get("LT_TEST_DROP"):  # test hook: simulate Whisper dropping a window
        d0, d1 = map(float, os.environ["LT_TEST_DROP"].split("-"))
        segments = [s for s in segments if s["end"] < d0 or s["start"] > d1]

    # --- Completeness check: every stretch of detected speech must be covered by transcript ---
    gaps = find_gaps(audio, segments)
    if gaps:
        emit(type="status", message=f"Checking {len(gaps)} untranscribed section(s) again…")
        for g0, g1 in gaps:
            emit(type="progress", stage="transcribe", fraction=1.0,
                 message=f"Re-checking {fmt_clock(g0)}–{fmt_clock(g1)}…")
            segments.extend(retry_gap(model, audio, g0, g1, info.language, args.beam, segments))
        segments.sort(key=lambda s: s["start"])
        for g0, g1 in find_gaps(audio, segments):
            segments.append({"start": g0, "end": g1, "words": [], "gap": True,
                             "text": "[⚠ speech-like audio here could not be transcribed]"})
            warnings.append(f"Audio between {fmt_clock(g0)} and {fmt_clock(g1)} sounded like speech but "
                            f"could not be transcribed. It is marked in the transcript.")
        segments.sort(key=lambda s: s["start"])

    if not segments:
        warnings.append("No speech was detected in this recording.")
    last_end = segments[-1]["end"] if segments else 0.0
    speech = info.duration_after_vad
    base = os.path.join(args.outdir, os.path.splitext(os.path.basename(src))[0])
    txt, srt = write_outputs(base, os.path.basename(src), segments,
                             {"duration": duration, "language": lang, "model": args.label})
    elapsed = time.time() - t0
    summary = (f"Done: processed the full {fmt_clock(duration)} recording in {fmt_clock(elapsed)}. "
               f"{len(segments)} segments, {fmt_clock(speech)} of speech, last words at {fmt_clock(last_end)}. "
               f"Language: {lang}.")
    emit(type="done", txt=txt, srt=srt, summary=summary, warnings=warnings,
         duration=duration, last_end=last_end, segments=len(segments), elapsed=elapsed)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--input", required=True)
    ap.add_argument("--model-dir", required=True)
    ap.add_argument("--outdir", required=True)
    ap.add_argument("--label", default="model")
    ap.add_argument("--beam", type=int, default=5)
    args = ap.parse_args()
    try:
        run(args)
    except Fail as e:
        emit(type="error", message=str(e))
        sys.exit(1)
    except MemoryError:
        emit(type="error", message="Ran out of memory. Try the Fast model or close other apps.")
        sys.exit(1)
    except Exception as e:  # never fail silently
        emit(type="error", message=f"Unexpected error: {e}\n\n{traceback.format_exc()[-1500:]}")
        sys.exit(1)


if __name__ == "__main__":
    main()

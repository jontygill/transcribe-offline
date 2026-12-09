# transcribe-offline (Local Transcriber)

Drag in a video or audio file and get a timestamped transcript (.txt + .srt), made entirely on your Mac. There are no accounts, cloud APIs or telemetry, and no network access while it transcribes.

A native macOS app (SwiftUI) that uses [faster-whisper](https://github.com/SYSTRAN/faster-whisper) for local speech recognition.

## Privacy
- Everything runs on your Mac. There are no APIs, accounts, telemetry or analytics.
- The app has no networking code. The transcription worker (Python plus FFmpeg) runs under `sandbox-exec` with `(deny network*)`, so macOS itself blocks every network connection, including localhost.
- Models load from `./models` with Hugging Face offline mode forced on.
- Working files go to a private temp folder. They are deleted when the next file starts, when the app quits or when it restarts.
- The only networked step is the one-time `download_models.py`.

## Requirements
- macOS 13 or later. The build targets Intel (x86_64); on Apple Silicon it runs under Rosetta.
- Xcode Command Line Tools (`xcode-select --install`), which provide `swiftc`
- Python 3.11 or later
- FFmpeg (`brew install ffmpeg`). The worker looks in `./bin`, `~/.local/bin`, `/usr/local/bin`, `/opt/homebrew/bin` and your `PATH`, or you can set `LT_FFMPEG` and `LT_FFPROBE`.
- About 2.1 GB of disk space for all three models (base is about 150 MB)

## Install
```sh
git clone https://github.com/jontygill/transcribe-offline.git
cd transcribe-offline
python3 -m venv .venv
.venv/bin/pip install -r requirements.txt
.venv/bin/python download_models.py          # all three models, or e.g. `download_models.py small`
./build.sh                                   # builds build/Local Transcriber.app
open "build/Local Transcriber.app"
```
The built app finds its Python environment and models through the folder it was built from. If you move the project folder, run `./build.sh` again. You can move the `.app` itself anywhere.

## Use
Drop a file (MP4, MOV, MKV, AVI, MP3, WAV, M4A) onto the window or click **Choose File…**. Transcription starts straight away. When it finishes, check the preview and click **Export TXT + SRT…**. You can also drop a file onto the Dock icon, or right-click it and choose Open With → Local Transcriber.

Models: **Fast** (base) · **Balanced** (small, default) · **Accurate** (large-v3-turbo). All three run on the CPU with int8 quantisation and 4 threads.

Measured on a 2020 Intel MacBook Air with non-stop speech: Fast took about 0.6×, Balanced about 1.7× and Accurate about 2.3× the recording length. Silence is skipped, so most recordings are quicker.

## Completeness
The worker reads the transcription to the very end. Then it compares every region where the voice detector heard speech against the transcript. Any uncovered stretch of 2 s or more is transcribed again on its own. If it still can't be transcribed, a visible `[⚠ … could not be transcribed]` line is added at that timestamp and the app shows a warning. (`LT_TEST_DROP=start-end` is a test-only switch that deletes first-pass segments to exercise this repair.)

## Files
- `app/LocalTranscriber.swift`: the SwiftUI app
- `worker.py`: audio extraction and faster-whisper transcription
- `build.sh`: builds the app bundle
- `download_models.py`: one-time model download

## Limitations
- No speaker separation. The offline options (pyannote) need PyTorch and a Hugging Face token, and they aren't reliable on Intel Macs.
- The app is ad-hoc signed, not notarized. On first launch, right-click it and choose **Open**.

## Licence
MIT. See [LICENSE](LICENSE).

Third-party components are not bundled in this repository. They are installed or downloaded by you:
- faster-whisper and CTranslate2: MIT
- PyAV: BSD-3-Clause. Its wheels include FFmpeg libraries under the LGPL.
- tokenizers, huggingface_hub: Apache-2.0
- onnxruntime: MIT
- FFmpeg: LGPL/GPL, depending on how it was built. You install it separately.
- Whisper model weights (OpenAI, MIT), in the CTranslate2 conversions downloaded from the Hugging Face Hub by faster-whisper (the Systran and mobiuslabsgmbh repositories)

See [CONTRIBUTING.md](CONTRIBUTING.md) and [CHANGELOG.md](CHANGELOG.md).

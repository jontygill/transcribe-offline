# Changelog

## 1.0.0 (first public release)

- Native macOS app (SwiftUI) to drag in a video or audio file and get a timestamped transcript (TXT + SRT).
- Runs fully offline with faster-whisper (CTranslate2, int8, CPU). Three model sizes: Fast (base), Balanced (small, default) and Accurate (large-v3-turbo).
- The transcription worker runs under macOS `sandbox-exec` with `(deny network*)`, so the OS blocks every network connection.
- Completeness check: speech regions the first pass missed are transcribed again. Anything that still can't be transcribed is marked in the transcript and shown as a warning.
- Opens files dropped on the Dock icon or chosen with "Open With".

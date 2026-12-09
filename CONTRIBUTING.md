# Contributing

Thanks for helping. Keep changes small and focused.

- **Privacy is the rule.** No networking code, telemetry, analytics or cloud APIs in the app or the worker. The only networked step is `download_models.py`. Pull requests that add network access will be closed.
- **Never drop text silently.** Keep the completeness check in `worker.py`. Errors should be shown to the user, not hidden.
- **Test with your own synthetic audio.** For example, `say -o test.aiff "hello world"`. Don't commit media, transcripts or models.
- To check gap repair, set `LT_TEST_DROP=start-end` (in seconds). It removes first-pass segments so the repair runs.
- Before you open a pull request, run `./build.sh` and transcribe one short clip.
- Bugs: open an issue with your macOS version, your chip (Intel or Apple Silicon), the model you used and the error text. Don't attach private recordings.

By contributing, you agree to license your work under the MIT License.

# Product benchmark

Can a user get both captions without a background translation server? This test compares two **committed macOS trees** on the same machine. The [main results](../../README.md#product-benchmark) show completion, recognition, translation and latency separately. The [older Ollama report](../benchmark_report.md) measures translation requests alone. The [instruction experiment](../agent/README.md) measures maintenance work.

## Reproduce

On an Apple silicon Mac with Xcode, Metal tools, a stable signing identity, Python 3.9+ and FFmpeg, download Qwen3-ASR 1.7B 8-bit and its VAD assets in Settings, then download the Qwen2.5 1.5B Instruct Q4_K_M translation model. Quit LCT. The connected baseline requires the local Ollama service with `qwen3.5:4b-mlx` ready. Without it the connected comparison is reported as unavailable. Current LCT itself does not need Ollama.

From the repository root, with both revisions available in Git, run the following. Output paths must be new. The two signed builds and downloaded video need temporary disk space.

```sh
python3 benchmark/product/run.py --baseline 22bb57e --ref HEAD --repeat 3 --out /tmp/lct-pair.json
python3 benchmark/product/run.py --baseline 22bb57e --ref HEAD --repeat 1 --holdout --out /tmp/lct-speech.json
python3 benchmark/product/scorecard.py /tmp/lct-pair.json
```

For another change, replace the two refs with its baseline and candidate. The runner reads Git archives and ignores uncommitted application edits. It downloads [Kennedy inauguration footage](https://commons.wikimedia.org/wiki/File:Kennedy_inauguration_footage.ogv) or takes an existing copy via `--video /path/to/source.ogv`. The whole-file SHA-256 must match [news.json](news.json). Three non-identical narration cuts total 26.27 seconds and 81 normalized words. The [separate 16.3-second clip](holdout.json) contains a different speaker. The narration was used during development. The speech clip was selected after the prompt change. No clip is an independent sample of meetings or other languages.

For actual playback, silence other applications first. This mode captures all system audio during the trial and requires consent. It uses ffplay and the Mac's existing output settings. It does not request microphone access or fall back to screen recording.

```sh
python3 benchmark/product/run.py --ref HEAD --repeat 1 --live --out /tmp/lct-live.json
```

## Published run

The [aggregate snapshot](results.json) covers 42 launches on a shared M2 Pro. The connected translator changed from Qwen3.5 4B to Qwen2.5 1.5B. Timing includes differences in model size, system load and caching. It cannot isolate the cost of Ollama alone. Development builds overlapped some trials. The runner was interrupted after 41 launches. Their saved counts and timings were checked against the individual outputs before resuming just the missing trial with the same signed build and PCM input.

The short clips fit within the five visible cards. The second speaker produced more than five captions and exposed a counting error in an early run. That score was discarded. The runner now reads the full session used for export and checks the visible cards for unfinished translations. The separate playback and second-speaker measurements are excluded from the 42-run aggregate.

## Measurement

- The runner replaces the entry point only in each disposable checkout, builds the signed release configuration and starts the bundle through LaunchServices. All runs use Qwen3-ASR, English to Chinese, translation temperature zero, system input only and history off. This controls sampling separately from user preferences. Production initialization, onboarding and permission dialogs are outside the file benchmark.
- A raw ASR self-test runs once per clip and revision. File replay feeds 16 kHz mono PCM into the system tap callback at 20 ms intervals through the real view model, speech engine, segmenter, queue and translator. Each trial uses a new process and a ten-second silence tail before Stop. The old build uses a reachable local server if present. Its auto-launch path is disabled in the harness. The new build verifies and loads its embedded model before capture. Trial order alternates by clip and repetition. Model and OS caches can be warm.
- The offline lane denies outbound IP in the instrumented process and checks for EPERM on a real connection to loopback port 11434. Missing sandbox support or missing output fails the run. The policy is absent from the shipped product and leaves system network settings unchanged. Live playback uses the same isolation.
- **Started** means capture began. **Completed** requires a nonempty final source, Chinese text in every final transcript entry, every visible segment marked translated, and no visible control markers. Failed or empty trials remain in the denominator. **WER** is total word edit distance divided by reference words after case, punctuation and fixed number normalization. A blocked source counts as deletions in JSON and has no ASR estimate in the table.
- **Terms** counts matches of fixed alternatives in the final Chinese text, zeroing incomplete trials. The 13 narration checks include numbers, names and locations. An incorrect given name can pass a surname check. Negation, attribution, tone and fluency require human review.
- Times are medians among completed trials. First source and translation start at the first buffer and include drafts. With setup adds measured model preparation and capture startup **per trial** before taking the median. The video download, one-time model download and process launch are excluded. JSON includes sample counts, nearest-rank p95 and wall time including playback, silence and shutdown. On nine samples p95 is the maximum. Playback also includes player startup.
- The command writes counts and timings without caption text, then exits nonzero on incomplete candidate runs, broken controls, worse WER or fewer term matches. A baseline offline refusal specifically at the Ollama check is expected. CI runs deterministic scorer and lifecycle tests. Full model timing requires the hardware and assets above.

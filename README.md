# LCT for macOS

LCT is a native macOS app for real-time captions and local AI translation.
It captures system audio or microphone input and transcribes speech locally.
Start with original captions immediately after speech permissions and resources
are ready; enable optional offline translation after downloading its model.

The default branch (`master`) is maintained for **macOS**. The Windows app is
[archived](docs/WINDOWS_ARCHIVE.md), including its latest unmerged development
work. Its source and earlier releases remain available.

## Product benchmark

**Offline bilingual completion rose from 0/9 to 9/9.** The old build stopped at its Ollama check on every offline run. With local services available, the median time to first translated text fell from 5.08 s to 2.48 s.

| Run | Commit | Started | Completed | WER | Terms | First source | First translation | With setup |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| IP blocked | `22bb57e` | 0/9 | 0/9 | — | 0/39 | — | — | — |
| IP blocked | `7573918` | 9/9 | 9/9 | 0.00% | 39/39 | 1.81 s | 2.72 s | 7.94 s |
| Local services reachable | `22bb57e` | 9/9 | 9/9 | 0.00% | 37/39 | 1.92 s | 5.08 s | 19.51 s |
| Local services reachable | `7573918` | 9/9 | 9/9 | 0.00% | 39/39 | 1.80 s | 2.48 s | 6.99 s |
| Qwen3-ASR only | `22bb57e` | 3/3 | 3/3 | 0.00% | — | — | — | — |
| Qwen3-ASR only | `7573918` | 3/3 | 3/3 | 0.00% | — | — | — | — |

Measured on 2026-12-19 on an M2 Pro with 16 GB RAM and macOS 27.2. Three [public newsreel clips](https://commons.wikimedia.org/wiki/File:Kennedy_inauguration_footage.ogv), 81 English words, three repeats with alternating build order and one ASR control per clip and build. Both builds used Qwen3-ASR. The old build used local Ollama with Qwen3.5 4B. The candidate used bundled llama.cpp with Qwen2.5 1.5B. Model downloads were complete before testing.

Times are medians for completed runs. First text can be a draft. **With setup** includes model preparation and capture startup. WER measures source word errors. Term matches measure coverage only. The new translator got Eisenhower’s surname right but mistranslated his first name. The three short development clips give limited evidence about translation quality. File replay uses a signed test entry point and does not exercise first-run permissions.

```bash
python3 benchmark/product/run.py --baseline 22bb57e --ref HEAD --out /tmp/lct-pair.json
```

[Setup, second speaker and live playback](benchmark/product/README.md) · [Aggregate measurements](benchmark/product/results.json) · [Agent instruction study](benchmark/agent/README.md)

## Requirements

- macOS 15 or later; macOS 26 is recommended for concurrent system-audio and
  microphone recognition using `SpeechAnalyzer` / `SpeechTranscriber`.
- Xcode 16 / Swift 6 or later to build. Xcode 26 is needed to include the newer
  speech engine; older toolchains use `SFSpeechRecognizer`.
- Original captions need no translation model or separate service. Optional
  translation uses the bundled llama.cpp engine and a 1.12 GB Qwen model
  downloaded inside LCT. Apple silicon users can also select Qwen3-ASR 1.7B
  in Speech Recognition and download the speech assets separately.
- Microphone, speech recognition, and system-audio permissions as needed for
  the selected audio sources.

## Development

```bash
cd macos
./Scripts/dev-run.sh
```

Use `dev-run.sh` to build, sign, and launch the app with a consistent identity.
Do not launch it with `swift run` or the raw `.build/.../LCTMac` executable:
macOS privacy permissions would not match the packaged app.

```bash
cd macos
swift build                # Debug build
./Scripts/run_tests.sh     # Debug, release, warnings-as-errors, and XCTest
./package-app.sh           # Package the app
```

## Repository layout

```text
macos/LCTMac/              App, views, view models, services, and models
macos/Tests/LCTMacTests/   XCTest suite
macos/Scripts/             Development, packaging, and release tools
docs/                     User documentation and Windows archive reference
benchmark/product/         Signed app replay and scoring
benchmark/agent/           Instruction study and inventory
benchmark/                 Historical Ollama translation benchmark
.github/workflows/        macOS build, test, and manual delivery workflow
```

## Documentation and delivery

- [macOS development guide](macos/README.md)
- [User guide](macos/USER_GUIDE.md)
- [Testing](macos/TESTING.md)
- [Signing and release](macos/RELEASE.md)
- [Windows archive and recovery instructions](docs/WINDOWS_ARCHIVE.md)

Pull requests and mainline pushes run the macOS build and test workflow.
Signing, notarization, and DMG upload are a separate, manually triggered
delivery job requiring the configured Apple signing credentials. Merging a PR
does not publish a release.

## License

See [LICENSE](LICENSE).

# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Repository layout

A monorepo with two **independent** implementations of the same offline transcription product. They share no code, only a **data format contract**: both read and write the same `library.json` and transcript Markdown. `FORMAT.md` is referenced in the docs but has not been written yet. The format is defined by `mac/Sources/Transcriber/MarkdownWriter.swift` and `Library.swift`, and mirrored in `windows/src/Transcriber.Core/Library.cs` / `TranscriptWriter.cs`. If you change one side's format, change the other side too.

- `mac/`: native macOS SwiftUI app. This is the primary product, in a TestFlight pilot.
- `windows/`: .NET 10 port aimed at a legal/immigration-firm user (WinUI 3 GUI plus a portable core).
- `issues/`: lightweight in-repo issue tracker. Files are `NNN-short-title.md` (problem, evidence, intended behaviour, implementation notes, acceptance criteria). Register each one in the table in `issues/README.md`, and keep finished issues in the folder.
- `design/`: static HTML design prototypes ("Ledger" v2, docs in Russian). `design/IMPLEMENTATION.md` maps the design onto the code. These are mockups, not app code.

## macOS app (`mac/`)

### Commands (run from `mac/`)

```bash
swift build                                  # debug build → .build/debug/Transcriber
Scripts/build-app.sh [--install] [--no-bundle]  # release .app in build/ (optionally → /Applications)
xcodegen generate                            # regenerate Transcriber.xcodeproj from project.yml
```

- The SwiftPM package (`Package.swift`) is the day-to-day build. The XcodeGen project (`project.yml` → `Transcriber.xcodeproj`) exists only for App Store / TestFlight archiving, because SwiftPM can't embed a provisioning profile. Edit `project.yml`, never the `.xcodeproj` directly. The build number is `CURRENT_PROJECT_VERSION` in `project.yml`. Release flow: `DISTRIBUTION.md`.
- Native tools (whisper-cli, whisper-server, llama-server) are built into `mac/vendor/` (gitignored) by `Scripts/build-whisper.sh` / `build-llama.sh`, then copied into the app by `Scripts/bundle-tools.sh` (dev/notarized build) or `Scripts/appstore-bundle-tools.sh` (Xcode post-build phase).

### Tests

There is no XCTest target. Tests are **hidden CLI self-test modes** of the app binary, dispatched in `SelfTest.runIfRequested()` (`SelfTest.swift`) before any UI starts:

```bash
.build/debug/Transcriber --selftest-markdown        # pure-logic tests need no audio
.build/debug/Transcriber --selftest-heuristics
.build/debug/Transcriber --selftest-library
.build/debug/Transcriber --selftest-history
.build/debug/Transcriber --selftest-mcp
.build/debug/Transcriber --selftest-diarize <audio>       # full pipeline on a real file
.build/debug/Transcriber --selftest-multilingual <audio>
```

Other modes: `--selftest-diarize-only`, `--selftest-dualtrack`, `--selftest-avformats`, `--selftest-silences`, `--selftest-mixrepair`, `--selftest-meeting[-live]`, `--selftest-llm-ab <transcript.md>`. When adding a test, add a new mode in `SelfTest.swift`.

The MCP server can be driven by hand over stdio:

```bash
printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' | .build/debug/Transcriber --mcp
```

### Architecture

- **One binary, three modes.** `TranscriberApp.init` calls `MCPServer.runIfRequested()` (`--mcp`: stdio MCP server for Claude/Codex) and `SelfTest.runIfRequested()`. Both exit before the SwiftUI scene is built. The app keeps running when its window is closed (menu bar extra, background meeting detection via `MeetingWatcher` / `MeetingDetection`).
- **`AppState`** is the central `ObservableObject` and the largest file. It owns the job queue (`Job.swift`), settings, the `LibraryStore`, the recorder and the model manager, and it orchestrates the pipeline. Most features touch it.
- **Pipeline:** decode → 16 kHz mono WAV → whisper.cpp segments → FluidAudio diarization (CoreML) → `TranscriptMerger` → `MarkdownWriter`.
  - Decoding goes through AVFoundation first (`MediaDecoder.swift`). ffmpeg is an *optional*, user-configured fallback for containers AVFoundation can't read (ogg/opus, mkv/webm…). Silence detection and extraction are pure Swift (`PCMAnalysis.swift`). Don't reintroduce a hard ffmpeg dependency: the bundled Homebrew ffmpeg is GPL and blocks the public App Store release. Parts of `mac/README.md` predate this change and still describe ffmpeg as required.
  - `Engine.swift` / `Shell.swift` run whisper-cli as a subprocess. `WhisperServer.swift` keeps a resident whisper-server for the chunked paths.
  - **Mixed-language mode** (`MultilingualTranscriber`, `MixedLanguageRepair`): diarize first, cut at turns and pauses, transcribe each chunk with its own language detection, then re-transcribe chunks in a negligible language toward the dominant one.
  - **Recording** (`AudioRecorder`, `SystemAudioTap`): mic via AVAudioEngine plus system audio via a Core Audio process tap. The separate `.mic.m4a` / `.system.m4a` tracks are kept. `DualTrackTranscriber` uses them for deterministic speaker attribution (the mic track is the local user). Background on the failure mode: `RECORDING.md`.
- **Diarization tuning lives in `Diarizer.swift`.** The AHC threshold is 0.80, not FluidAudio's 0.6 default. A phantom-speaker merge folds speakers under 3% of speech *and* under 45 s into a neighbour. These numbers were tuned empirically on real meetings (see the `mac/README.md` tuning notes), so don't change them without re-validating on real audio.
- **Library** (`Library.swift`, `LibraryView.swift`): the app owns its storage at `~/Library/Application Support/Transcriber/Library/` (`library.json` plus `<itemUUID>/transcript.md` and audio). Imports are copied in, and exporting is an explicit action. "Delete" never touches files outside the library. `TranscriptIndex` / `MCPServer` read `library.json` directly. Design record: `PROJECTS.md`.
  - Projects nest one level deep (`Project.parentID`). Selecting a project shows its subprojects' transcripts too. The hierarchy helpers live on `LibraryIndex`, so the app and the MCP `project` filter share them. Windows `Library.cs` doesn't know `parentID` yet, so saving the library from the Windows app flattens the tree.
- **Summaries** (`Summarizer`, `LlamaServer`, `LLMModel`): Apple Intelligence or a downloaded GGUF model through llama-server. Whisper and LLM model downloads go through `ModelManager`.
- Other docs in `mac/`: `INTEGRATIONS.md` (MCP / Ask Claude), `MODEL-COMPARISON.md`, `ROADMAP.md`.

## Windows app (`windows/`)

### Commands (run from `windows/`; `global.json` pins .NET SDK 10.0.100)

```bash
dotnet test                                              # Core tests; runs on macOS too
dotnet test --filter "FullyQualifiedName~TranscriptMergerTests"   # single class/test
dotnet run --project src/Transcriber.Cli -- <audio> --language ru \
  --ffmpeg /opt/homebrew/bin/ffmpeg --whisper /opt/homebrew/bin/whisper-cli \
  --model "<models>/ggml-large-v3-turbo-q5_0.bin" --vad "<models>/ggml-silero-v5.1.2.bin"
```

On macOS you may need `export PATH="$HOME/.dotnet:$PATH"`. The Mac app's downloaded models live in `~/Library/Application Support/Transcriber/models`.

### Architecture

- `Transcriber.Core` (plain `net10.0`): pipeline, `WhisperCommand` (CLI flags and JSON parsing), `TranscriptMerger`, `SpeakerDiarizer` (sherpa-onnx), `LibraryStore`, Markdown/HTML writers, `RecordingPolicy`. Keep logic here so it builds and tests on macOS.
- `Transcriber.Cli`: a headless driver that isolates tool and asset problems from UI problems.
- `Transcriber.App`: the WinUI 3 GUI (MVVM, WASAPI mic + loopback recording). It is **deliberately excluded from `Transcriber.slnx`** and can only be built on Windows: `dotnet build src\Transcriber.App\Transcriber.App.csproj -r win-x64`. Native tools and models are fetched by `scripts/fetch-assets.ps1`. The installer is built by `scripts/build-friend-installer.ps1` (Inno Setup, `installer/`).
- Accuracy decisions to preserve: whisper always runs with VAD (`--vad --suppress-nst`), because without it whisper fabricates text in silence. Paragraph merging uses the same thresholds as the Mac app (3 s gap, ~120 s cap applied only at a sentence boundary).
- Further docs: `DEV-SETUP.md` (Windows VM), `FEATURE-GAPS.md` (Mac parity matrix), `PERFORMANCE.md`.

## Conventions

- `.gitattributes` normalizes line endings to LF.
- Commit messages are short imperative summaries. Prefix them with the platform when a change is platform-specific (e.g. `Windows: …`).

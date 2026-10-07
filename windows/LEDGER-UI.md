# Ledger UI — first implementation

The Windows app now uses the Ledger light/dark palette, a project sidebar and a full-width recording library. Selecting a recording opens a document view; Back returns to the library. Existing project IDs and library files are unchanged.

Implemented:

- Search by recording title or project, duration/date columns, recording warning indicators and an empty/search state.
- Serif transcript paragraphs with separate speaker labels and clickable timestamps. The player stays below the document; unknown-format paragraphs remain readable without invented timestamps.
- Copy and direct transcript export, existing recording controls, cancellation and source warnings.
- Breadcrumb navigation (library → project → recording), a responsive document header and a dedicated right panel for project context, participants and expandable source details.
- A custom audio transport with elapsed/total time, seeking and ±5 seconds; timestamp links and speaker labels use the theme accent.
- An explicitly disabled Ask this transcript section preserves the planned workspace placement without fabricated answers. Quality choices describe user tradeoffs; diagnostic logs are in advanced settings.
- Light, dark and high-contrast resources; a narrower sidebar and shorter toolbar at smaller window widths.

Ask this transcript answers, review status, per-recording notes, automatic confidence highlights and PDF export remain later work. The HTML proposal includes these future workflows; the native app does not display fake results for them. macOS is unchanged.

Validation: 65 Core tests pass, including six new reader cases. Windows x64 build passes with zero warnings/errors. After the user disabled Smart App Control, startup exposed a separate packaging error: the custom build output directory generated incorrectly named embedded XAML resources. A standard rebuild followed by copying the complete output fixes startup; the preview process and its window were verified running. The desktop automation provider misidentifies the window owner, so visual testing is still incomplete. Recording hardware, export dialogs, theme switching and scaled/narrow layouts still need manual smoke testing.

Build a separate preview (close any running development/preview build first):

```powershell
& ./windows/scripts/build-ledger-preview.ps1
```

Open `windows/artifacts/ledger-preview/Transcriber.App.exe`. This uses the existing local library. Build outputs are ignored by Git. This preview does not replace the installed application or rebuild the installer.

Do not use `dotnet build -o` for this preview: the build can succeed while embedding `ledger-previewMainWindow.xbf` instead of `MainWindow.xbf`. The script validates the resource names before copying the complete output. Startup exceptions now include WinRT details in `startup-error.log` beside the executable when the directory is writable.

Recognition settings include Maximum accuracy (Whisper large-v3 Q5, approximately 1.01 GiB). Missing models download with size and SHA-256 verification before selection is saved; cancellation keeps the previous selection. More accurate (large-v3-turbo Q5) remains the app and installer default. Existing saved selections are preserved. The installer downloads Turbo by default; the full model is available later through Settings.

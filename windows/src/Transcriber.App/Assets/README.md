# Temporary Transcriber icon

User-provided purple/blue ribbon ring with a five-element waveform.

- `User-icon-reference.jpeg`: original user reference, preserved unchanged.
- `Transcriber-source.png`: transparent raster extraction prepared from the reference with ImageGen; canonical build source.
- `Transcriber.png`: 256 px preview.
- `Transcriber.ico`: 16, 20, 24, 32, 40, 48, 64, 128 and 256 px frames.
- `Previous-ledger.svg`: previous icon retained for reference, no longer used.

Run `windows/scripts/build-icon.ps1` to reproduce PNG/ICO from the source, preserving transparency. The app embeds the ICO into the executable and copies it to Assets for AppWindow.SetIcon. Replace the source PNG when final artwork is ready.

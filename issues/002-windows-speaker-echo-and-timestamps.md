# 002 — Windows: speaker echo and transcript timing

- **Status:** open
- **Priority:** P1
- **Platform:** Windows
- **Found:** 2026-09-28

## Problem and evidence

With laptop speakers, remote speech is also captured by the microphone. Assigning every microphone
segment to the local participant duplicates remote paragraphs under the wrong name. The 4:32 test
recording from 2026-09-28 17:43:49 reproduces this. Original mic/system tracks survive in Recordings;
new recordings also retain them with capture metadata in the library. Keep private audio out of Git.

Whisper VAD also gives inaccurate segment starts after long pauses. Splitting the entire recording
into small windows made residual echo fragments worse and substantially increased processing time.
The manually corrected demo transcript is editorial work, not evidence that automatic attribution
and timing are solved.

## Current baseline

- Optional correlation-gated SpeexDSP cancellation plus residual suppression on a temporary mic copy.
- Original audio is preserved; unavailable processing falls back with a transcript warning.
- A preliminary synthetic overlap test preserved local speech to about 1 dB gain loss; this is not
  sufficient validation of quiet interruptions or different devices.
- Plain NLMS and heuristic adaptation freezing were tried and rejected after full-recording checks.

## Remaining work / acceptance criteria

- [ ] Compare automatic transcripts with a reviewed reference, measuring remote words assigned locally.
- [ ] Test quiet/loud local interruptions, simultaneous speech, variable speaker volume and routing.
- [ ] Validate echo-path delay drift, room reflections, clipping and independent soundcard clocks.
- [ ] Preserve local speech at call startup and after long remote monologues; reduce remaining echo.
- [ ] Correct VAD-to-original timestamp mapping for both tracks without one-word fragmentation.
- [ ] Benchmark processing time; avoid loading the ASR model separately for every short window.
- [ ] Add reproducible native DSP regression tests for overlap, latency, tail preservation and fallback.
- [ ] Validate a packaged clean install including the native DLL/license; native ARM64 needs an asset.

Deferred at the user's request on 2026-09-29 to prioritize the boss-demo transcript.

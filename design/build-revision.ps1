$ErrorActionPreference = 'Stop'
# Rebuild from the untouched export; embedded fonts/runtime remain self-contained.
$original = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '01-original.html'))
$pattern = '(?s)(<script type="__bundler/template">)(.*?)(</script>)'
$match = [regex]::Match($original, $pattern)
if (!$match.Success) { throw 'Missing bundled template' }
$script:page = $match.Groups[2].Value | ConvertFrom-Json
function Replace-Text([string]$from, [string]$to) {
    if (!$script:page.Contains($from)) { throw "Missing source text: $from" }
    $script:page = $script:page.Replace($from, $to)
}
Replace-Text 'Transcriber — design system + five screens, light &amp; dark' 'Transcriber — v2 · matter, transcript, review · light &amp; dark'
Replace-Text 'On-device · 0 network calls' 'Transcribed on this device'
Replace-Text 'Low confidence' 'Needs review'
Replace-Text '14 low-confidence spans' '14 passages to check'
Replace-Text '1 low-confidence span · 0.61 · verify against audio before citing' 'Check this date against the audio'
Replace-Text 'Confidence 0.61 — verify against audio' 'Listen to confirm the date'
Replace-Text 'Show confidence' 'Review highlights'
Replace-Text '>Summarize</button>' '>Copy transcript</button>'
Replace-Text 'Local · ANE' 'On this device'
Replace-Text 'Export exhibit' 'Export transcript'
Replace-Text 'exhibit PDF + SRT' 'transcript PDF + SRT'
Replace-Text 'Privileged &amp; confidential' 'Draft · not reviewed'
Replace-Text '>Privileged</span>' '>Not reviewed</span>'
Replace-Text '41.2 GB · 24 items · encrypted volume' '24 recordings · stored on this device'
Replace-Text '<div>~/Transcriber/Recordings</div>' '<div>Organized by matter</div>'
Replace-Text '<span>Model whisper.cpp large-v3-turbo · local</span><span>·</span><span>Diarization: pyannote (bundled)</span>' '<span>Choose a recording to read, check and export</span>'
Replace-Text 'No cloud services configured' 'Local transcription'
Replace-Text '36:04 of 58:12 · segment 214 / 341 · whisper.cpp large-v3-turbo' '36:04 of 58:12 processed · you can keep working'
Replace-Text 'Word-level alignment, confidence scores, audio hash' 'Preparing readable paragraphs and timestamps'
Replace-Text 'Aligning timestamps &amp; writing record' 'Preparing your transcript'
Replace-Text '● Writing to disk · ~/Transcriber/Recordings' '● Saving recording on this device'
Replace-Text 'Dual track · 48 kHz' 'Microphone + call audio'
Replace-Text 'Network: 0 B sent' 'Check both sound meters'
Replace-Text 'Everything runs on this Mac' 'Audio is transcribed on this device'
Replace-Text 'No account · no telemetry · no cloud transcription endpoint configured · 0 B sent since install' 'Internet is needed to download recognition files. Transcription uses local audio.'
Replace-Text 'View network log' 'Processing details'
Replace-Text 'Transcription model' 'Transcription quality'
Replace-Text '>Model</div>' '>Quality</div>'
Replace-Text 'Larger models are slower but reduce low-confidence spans.' 'Choose between processing time and recognition quality. Always check important quotes.'
Replace-Text '>large-v3-turbo</div>' '>More accurate</div>'
Replace-Text '1.6 GB · 3.1× realtime on M3 Pro · recommended for privileged work' 'For detailed conversations · takes longer · download about 547 MB'
Replace-Text '>medium.en</div>' '>Balanced</div>'
Replace-Text '769 MB · 6.4× realtime · English only' 'For everyday conversations · multiple languages · download about 515 MB'
Replace-Text 'Audio, transcripts and hashes are written here only.' 'Choose where recordings and transcripts are kept.'
Replace-Text 'FileVault encrypted · 41.2 GB used · 288 GB free' 'Encryption status: not checked'
Replace-Text 'Not inside iCloud Drive, Dropbox or OneDrive — checked 3 Sep' 'Check whether your chosen folder is synced by another application.'
Replace-Text 'Speakers &amp; diarization' 'Participants'
Replace-Text 'pyannote 3.1, bundled locally.' 'Label who said what. Names can be corrected after transcription.'
Replace-Text 'Keeps names honest in depositions' 'Speaker labels still need checking'
# A numeric attribution threshold is not a useful everyday setting.
$threshold = '(?s)<div><div style="[^"]*">Flag uncertain attribution</div>.*?Speaker labels still need checking</span></div>'
if ([regex]::Matches($script:page,$threshold).Count -ne 2) { throw 'Expected two attribution settings' }
$script:page = [regex]::Replace($script:page,$threshold, [System.Text.RegularExpressions.MatchEvaluator]{ param($m)
    $ink = if ($m.Value.Contains('#E8EBED')) { '#E8EBED' } else { '#16191D' }
    return '<div class="participant-review-help" style="grid-column:1 / -1;color:' + $ink + ';font:13px/1.6 system-ui"><b>Check participant names after transcription</b><br>Speaker labels are suggestions. Confirm who said what before quoting the conversation.</div>'
})

# Replace entire technical/assistant rails in both themes, preserving the surrounding layout.
foreach ($theme in @('light','dark')) {
    $dark = $theme -eq 'dark'
    $ink = if ($dark) { '#E8EBED' } else { '#16191D' }
    $muted = if ($dark) { '#9AA4AC' } else { '#5A626B' }
    $line = if ($dark) { '#2A3238' } else { '#DCDFE3' }
    $surface = if ($dark) { '#171B1F' } else { '#FFFFFF' }
    $accent = if ($dark) { '#7FB2E0' } else { '#1F4E79' }
    $start = $script:page.IndexOf('<div style="width:318px;')
    if ($start -lt 0) { throw 'Missing record rail' }
    $endMarker = '</div>' + "`n" + '</div>' + "`n" + '</div>' + "`n" + '</div>'
    $ask = $script:page.IndexOf('Answers are generated on this device', $start)
    $end = $script:page.IndexOf($endMarker, $ask)
    if ($end -lt 0) { throw 'Missing rail end' }
    # Four closing divs finish the helper text, input footer, assistant and rail.
    $end += $endMarker.Length
    $rail = @"
<aside class="work-rail" style="width:318px;flex:none;border-left:1px solid $line;background:$surface;color:$ink;padding:20px;box-sizing:border-box;font:14px/1.55 'IBM Plex Sans',sans-serif">
<div style="font-size:11px;letter-spacing:.08em;color:$muted;text-transform:uppercase">Matter workspace</div>
<h3 style="font-size:17px;margin:10px 0 4px">Arden Trust</h3>
<div style="color:$muted">Client consultation · 3 Sep 2026</div>
<section style="margin-top:22px;padding-top:16px;border-top:1px solid $line"><b>Review before sharing</b><p style="margin:8px 0;color:$muted">Draft transcript. Check names, dates and any passage you intend to quote.</p><a href="#1c" style="color:$accent">1 highlighted passage · 13:19</a></section>
<section style="margin-top:18px;padding-top:16px;border-top:1px solid $line"><b>Participants</b><p style="margin:8px 0">M. Reyes <span style="color:$muted">· Counsel</span><br>D. Arden <span style="color:$muted">· Client</span></p><span style="color:$muted;font-size:12px">Names shown are sample labels.</span></section>
<section style="margin-top:18px;padding-top:16px;border-top:1px solid $line"><b>My notes</b><p style="margin:8px 0;color:$muted">Confirm the date mentioned at 13:19.</p><span style="font-size:12px;color:$muted">Example note · separate from the transcript</span></section>
<section class="transcript-assistant" style="margin-top:18px;padding-top:16px;border-top:1px solid $line"><b>Ask this transcript</b><p style="margin:8px 0;padding:10px;border:1px solid $line;border-radius:3px">What did the client commit to, and by when?</p><div style="padding:10px;border-left:2px solid $accent;color:$muted">Mr Arden asked for the structure to be settled before the tenancy renewal in November. Counsel undertook to circulate a note of the three trustee decisions the following day.<div style="margin-top:8px;color:$accent;font-variant-numeric:tabular-nums">14:02 · 14:21</div></div><input aria-label="Ask this transcript — design preview" placeholder="Ask about this transcript…" disabled style="box-sizing:border-box;width:100%;margin-top:12px;padding:10px;background:$surface;color:$ink;border:1px solid $line;border-radius:3px;font:13px system-ui"><p style="font-size:12px;color:$muted;margin:8px 0 0">Example answer · planned feature. Check cited passages against the recording.</p></section>
<details style="margin-top:22px;border-top:1px solid $line;padding-top:14px;color:$muted;font-size:12px"><summary style="cursor:pointer;color:$accent">Recording details</summary><p>Source: arden-2026-09-03.wav<br>Duration: 47:05<br>Microphone + call audio<br>Recognition: whisper.cpp large-v3-turbo<br>Processing: on this device</p><p>Sample metadata. A review history and source integrity checks require implementation.</p></details>
</aside>
"@
    $script:page = $script:page.Substring(0,$start) + $rail + $script:page.Substring($end)
}

# Collapse compute settings, including hardware choice and model-file path.
$compute = '(?s)<div><div style="[^"]*">Compute</div>.*?Model files:.*?</span></div>'
$computeMatches = [regex]::Matches($script:page,$compute)
if ($computeMatches.Count -ne 2) { throw 'Expected two compute settings sections' }
$script:page = [regex]::Replace($script:page,$compute, [System.Text.RegularExpressions.MatchEvaluator]{ param($m)
    $dark = $m.Value.Contains('#E8EBED')
    $ink = if ($dark) { '#E8EBED' } else { '#16191D' }
    $accent = if ($dark) { '#7FB2E0' } else { '#1F4E79' }
    return '<details class="advanced-processing" style="grid-column:1 / -1;color:' + $ink + ';font:13px/1.6 system-ui"><summary style="cursor:pointer;color:' + $accent + ';padding:6px 0">Advanced processing details</summary><p>Recognition engine: whisper.cpp. Acceleration is configured for this device. Technical logs belong here, away from everyday work.</p></details>'
})

# Editorial commentary describes the revised design, never the original unsupported promises.
$notes = @(
'The Ledger palette, compact borders and document typography are preserved. Monospaced text is reserved for timestamps and aligned numbers. Teal indicates local processing, not legal status or verified accuracy.',
'The library answers: which matter, which conversation, when, and what needs checking? Model names leave the footer. The review marker is a proposed workflow; counts are examples until supported by stored review data.',
'The transcript is the main workspace. Names and timestamps stay separate from spoken words. The right rail contains matter context, participants, personal notes and Ask this transcript with timestamp references. The assistant is a planned feature shown with an example answer, without model badges; technical details are collapsed. Highlighting asks for an audio check without implying that a numeric confidence is a probability of truth. Playback is a timer simulation with a decorative waveform, not real audio.',
'Recording, paused and missing-call-audio states remain prominent. Keep the two source meters and clear stop/pause actions. A local recording indicator does not claim that the whole machine sent zero bytes.',
'Progress describes the work being done in plain language. Keep the recording visible in its matter and allow cancellation. Do not display precise remaining time unless measured reliably.',
'Quality settings describe the user tradeoff. Technical information is collapsed. Storage protection and sync status are unknown unless checked. Participant review is a proposed workflow, not a guarantee of correct attribution.'
)
$noteMatches = [regex]::Matches($script:page,'(?s)<p class="dv-note">.*?</p>')
if ($noteMatches.Count -ne $notes.Count) { throw "Unexpected note count: $($noteMatches.Count)" }
for ($i=$notes.Count-1;$i -ge 0;$i--) {
    $n=$noteMatches[$i]
    $script:page=$script:page.Remove($n.Index,$n.Length).Insert($n.Index,'<p class="dv-note">'+$notes[$i]+'</p>')
}
$script:page=[regex]::Replace($script:page,'(?s)<p class="dv-next">.*?</p>','<p class="dv-next">v2 · Design proposal with sample data. Existing screens retain their original demo controls. Review workflow, notes and PDF export are implementation proposals.</p>')
Replace-Text 'Settings — model, storage, diarization (privacy surface)' 'Settings — quality, storage, participants'
$banner = '<div style="max-width:1240px;padding:16px 20px;margin-bottom:24px;background:#fff;border:1px solid #C3C8CE;border-left:3px solid #1F4E79;font:14px/1.6 system-ui;color:#16191D"><b>v2 · Work comes first</b><br>Same Ledger design, less technical noise. Matter context, checking the transcript and sharing are primary. Technical details are available on demand.<br><small>Design proposal · sample data · controls are illustrative except the simulated play timer and disclosure panels.</small></div>'
Replace-Text '<div class="dv-opts">' ($banner + '<div class="dv-opts">')
# Keep the existing product vocabulary, including the component's default navigation label.
$script:page = [regex]::Replace($script:page, '\bMATTERS\b', 'PROJECTS')
$script:page = [regex]::Replace($script:page, '\bMATTER\b', 'PROJECT')
$script:page = [regex]::Replace($script:page, '\bMatters\b', 'Projects')
$script:page = [regex]::Replace($script:page, '\bMatter\b', 'Project')
$script:page = [regex]::Replace($script:page, '\bmatters\b', 'projects')
$script:page = [regex]::Replace($script:page, '\bmatter\b', 'project')
[IO.File]::WriteAllText((Join-Path $PSScriptRoot '02-revised.source.html'),$script:page)
$json = ConvertTo-Json -InputObject $script:page -Compress -Depth 10
# Do not let embedded closing tags terminate the JSON script island.
$json = $json.Replace('</script','<\/script')
$revised = $original.Substring(0,$match.Groups[2].Index) + $json + $original.Substring($match.Groups[2].Index+$match.Groups[2].Length)
$revised = $revised.Replace('<title>Bundled Page</title>','<title>Transcriber · Ledger v2</title>')
[IO.File]::WriteAllText((Join-Path $PSScriptRoot '02-revised.html'),$revised)
Write-Output 'Built 02-revised.html and readable 02-revised.source.html'

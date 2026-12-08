import Foundation

/// Transcribes a call that was recorded with isolated per-speaker tracks — `mic` (the person
/// running the app) and `system` (the far side) — and merges them onto one timeline.
///
/// Because each track physically contains a single voice, attribution is *deterministic*: no
/// clustering, no speaker-flip errors, and simultaneous speech is fully recovered (each side
/// keeps its own words instead of one being discarded on the mix). This replaces the
/// mixed-file + `Diarizer` path for app-recorded two-party calls; imported/mixed files with no
/// sibling tracks still take the diarization path.
enum DualTrackTranscriber {
    struct Output {
        let blocks: [TranscriptBlock]
        let languages: [String]
    }

    /// How a track's speakers should be labeled. `.fixed` treats the whole track as one known
    /// voice (today's behaviour: the mic is the local user, a 2-party system track is "the
    /// other side"). `.diarize` splits the track into `count` voices — used for the system
    /// track when 3+ participants were on the call, since it then holds more than one voice.
    enum TrackSpeakerPlan: Equatable {
        case fixed(String)
        case diarize(count: Int)
    }

    /// `transcribeTrack(wav, plan, onProgress)` transcribes one isolated track under the given
    /// plan and returns its blocks plus the languages it detected. The two tracks are
    /// transcribed sequentially — they share one whisper-server / the CPU — then merged. Each
    /// track drives the first/second half of the overall progress bar.
    static func transcribe(
        micWav: URL,
        systemWav: URL,
        mic: TrackSpeakerPlan = .fixed("Speaker 1"),
        system: TrackSpeakerPlan = .fixed("Speaker 2"),
        onProgress: ((Double) -> Void)? = nil,
        transcribeTrack: (_ wav: URL, _ plan: TrackSpeakerPlan, _ onProgress: @escaping (Double) -> Void) async throws -> (blocks: [TranscriptBlock], languages: [String])
    ) async throws -> Output {
        let micResult = try await transcribeTrack(micWav, mic) { onProgress?($0 * 0.5) }
        let systemResult = try await transcribeTrack(systemWav, system) { onProgress?(0.5 + $0 * 0.5) }
        onProgress?(1.0)
        let merged = mergeByTimeline(micResult.blocks, systemResult.blocks)
        let languages = mergeLanguages(
            mic: micResult.blocks, micLangs: micResult.languages,
            system: systemResult.blocks, systemLangs: systemResult.languages
        )
        return Output(blocks: merged, languages: languages)
    }

    /// Interleaves two single-speaker block lists onto one timeline. Both tracks were recorded
    /// concurrently off the same clock, so `start` is directly comparable. Overlaps (both
    /// sides talking at once) stay as two separate blocks — nothing is dropped.
    static func mergeByTimeline(_ a: [TranscriptBlock], _ b: [TranscriptBlock]) -> [TranscriptBlock] {
        (a + b).sorted { $0.start < $1.start }
    }

    /// Union of the two sides' languages. Blocks don't carry a per-block language, so we order
    /// by which side carries more text (that side's ranked list first, then the other side's
    /// remaining languages). Good enough for the frontmatter list; downstream only relies on
    /// the first entry being the dominant language to write summaries in.
    static func mergeLanguages(
        mic: [TranscriptBlock], micLangs: [String],
        system: [TranscriptBlock], systemLangs: [String]
    ) -> [String] {
        let micChars = mic.reduce(0) { $0 + $1.text.count }
        let systemChars = system.reduce(0) { $0 + $1.text.count }
        let primary = micChars >= systemChars ? micLangs : systemLangs
        let secondary = micChars >= systemChars ? systemLangs : micLangs
        var ordered: [String] = []
        for language in primary + secondary where !ordered.contains(language) {
            ordered.append(language)
        }
        return ordered
    }
}

import Foundation

enum JobStatus: Equatable {
    /// Waiting on the participant-count sheet before joining the queue. Deliberately distinct
    /// from `.queued` — the processing loop only ever dequeues `.queued` jobs, so a job sitting
    /// here can never be picked up and started with `participantCount` still unset.
    case awaitingParticipantCount
    case queued
    case converting
    case transcribing(progress: Double?)
    case diarizing
    case done(outputURL: URL)
    case failed(message: String)
    case cancelled

    var isFinished: Bool {
        switch self {
        case .done, .failed, .cancelled: return true
        default: return false
        }
    }

    var isRunning: Bool {
        switch self {
        case .converting, .transcribing, .diarizing: return true
        default: return false
        }
    }

    /// Determinate progress 0…1 for the unified bar, or nil when the stage has no
    /// measurable progress (audio conversion, speaker detection) and the bar should
    /// animate indeterminately. Only whisper-cli reports a real fraction.
    var fraction: Double? {
        if case .transcribing(let progress) = self { return progress }
        return nil
    }

    /// Human-readable stage label shown under the progress bar.
    var caption: String {
        switch self {
        case .awaitingParticipantCount: return "Waiting for your answer…"
        case .queued: return "Queued"
        case .converting: return "Preparing audio…"
        case .transcribing: return "Transcribing…"
        case .diarizing: return "Detecting speakers…"
        case .done: return "Done"
        case .failed(let message): return message
        case .cancelled: return "Stopped"
        }
    }
}

struct TranscriptionJob: Identifiable, Equatable {
    let id = UUID()
    let sourceURL: URL
    var diarize = false
    var status: JobStatus = .queued
    var durationSeconds: Double?
    var finishedAt: Date?
    /// Set when the capture itself was faulty (a track died, buffers dropped). Persisted,
    /// because the user needs to know that months later when reading the transcript.
    var recordingWarning: String?
    /// True only for a job created by `stopRecordingAndTranscribe()` — i.e. this app made the
    /// recording. Gates local-identity inference: guessing "the first voice is the local user"
    /// only makes sense for the app's own mic capture, never for an arbitrary imported file.
    var isRecording = false
    /// How many people the user said were on this call/recording, if asked and answered.
    /// Nil means "decide automatically" (today's clustering behaviour, unchanged).
    var participantCount: Int?
    var summarizing = false  // transient, not persisted

    var isVideo: Bool {
        MediaTypes.videoExtensions.contains(sourceURL.pathExtension.lowercased())
    }

    var sourceExists: Bool {
        FileManager.default.fileExists(atPath: sourceURL.path)
    }
}

// MARK: - Persistence

/// Snapshot of a job saved to disk so the list survives app restarts.
/// Jobs that were mid-flight are restored as queued.
struct PersistedJob: Codable {
    let sourcePath: String
    let diarize: Bool
    let state: String
    let outputPath: String?
    let message: String?
    let duration: Double?
    let finishedAt: Date?
    let recordingWarning: String?
    let isRecording: Bool
    let participantCount: Int?

    init(from job: TranscriptionJob) {
        sourcePath = job.sourceURL.path
        diarize = job.diarize
        duration = job.durationSeconds
        finishedAt = job.finishedAt
        recordingWarning = job.recordingWarning
        isRecording = job.isRecording
        participantCount = job.participantCount
        switch job.status {
        case .done(let outputURL):
            state = "done"
            outputPath = outputURL.path
            message = nil
        case .failed(let failureMessage):
            state = "failed"
            outputPath = nil
            message = failureMessage
        case .cancelled:
            state = "cancelled"
            outputPath = nil
            message = nil
        default:
            state = "queued"
            outputPath = nil
            message = nil
        }
    }

    // Custom decode so history.json files written before `isRecording`/`participantCount`
    // existed still load (missing keys default instead of failing the whole decode).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sourcePath = try c.decode(String.self, forKey: .sourcePath)
        diarize = try c.decode(Bool.self, forKey: .diarize)
        state = try c.decode(String.self, forKey: .state)
        outputPath = try c.decodeIfPresent(String.self, forKey: .outputPath)
        message = try c.decodeIfPresent(String.self, forKey: .message)
        duration = try c.decodeIfPresent(Double.self, forKey: .duration)
        finishedAt = try c.decodeIfPresent(Date.self, forKey: .finishedAt)
        recordingWarning = try c.decodeIfPresent(String.self, forKey: .recordingWarning)
        isRecording = try c.decodeIfPresent(Bool.self, forKey: .isRecording) ?? false
        participantCount = try c.decodeIfPresent(Int.self, forKey: .participantCount)
    }

    func toJob() -> TranscriptionJob {
        var job = TranscriptionJob(sourceURL: URL(fileURLWithPath: sourcePath), diarize: diarize)
        job.durationSeconds = duration
        job.finishedAt = finishedAt
        job.recordingWarning = recordingWarning
        job.isRecording = isRecording
        job.participantCount = participantCount
        switch state {
        case "done" where outputPath != nil:
            job.status = .done(outputURL: URL(fileURLWithPath: outputPath!))
        case "failed":
            job.status = .failed(message: message ?? "Failed")
        case "cancelled":
            job.status = .cancelled
        default:
            job.status = .queued
        }
        return job
    }
}

enum HistoryStore {
    static let url: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Transcriber/history.json")
    }()

    static func load(from url: URL = url) -> [TranscriptionJob] {
        loadPersisted(from: url).map { $0.toJob() }
    }

    /// The raw snapshots — used by the MCP server, which reports job states without
    /// rebuilding the app's in-memory model.
    static func loadPersisted(from url: URL = url) -> [PersistedJob] {
        guard let data = try? Data(contentsOf: url),
              let persisted = try? JSONDecoder().decode([PersistedJob].self, from: data)
        else { return [] }
        return persisted
    }

    static func save(_ jobs: [TranscriptionJob], to url: URL = url) {
        let persisted = jobs.map { PersistedJob(from: $0) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(persisted) else { return }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? data.write(to: url, options: .atomic)
    }
}

enum MediaTypes {
    static let audioExtensions: Set<String> = [
        "ogg", "oga", "opus", "m4a", "mp3", "wav", "aac", "flac",
        "amr", "wma", "caf", "aif", "aiff", "aifc", "au", "mka",
    ]
    static let videoExtensions: Set<String> = [
        "mp4", "mov", "mkv", "avi", "webm", "m4v", "3gp", "mpg",
        "mpeg", "wmv", "flv", "ts",
    ]
    static var all: Set<String> { audioExtensions.union(videoExtensions) }
}

import Foundation

/// A user-created grouping of transcripts, like a ChatGPT/Claude project.
struct Project: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var name: String
    var notes: String = ""
    var created: Date = Date()
    /// The project this one is nested under (a subproject); nil for a top-level project.
    /// Optional, so a `library.json` written before nesting existed still decodes.
    var parentID: UUID?
}

/// One transcript in the managed library. The transcript `.md` and (optionally) a copy of the
/// source audio live in `Library/<id>/`; the fields below are denormalised from the transcript's
/// frontmatter so the list can render without opening every file.
struct LibraryItem: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var projectID: UUID?          // nil == the built-in "Unsorted" bucket
    var title: String
    var transcriptFile: String    // filename inside Library/<id>/
    var audioFile: String?        // filename inside Library/<id>/, if audio was copied in
    var created: Date = Date()
    var modified: Date = Date()

    // Denormalised for display.
    var durationSeconds: Double?
    var language: String?
    var speakers: [String] = []
    var hasSummary: Bool = false
    var recordingWarning: String?
    var sourceName: String?
}

/// The on-disk index. Bumping `version` lets future migrations detect an old layout.
struct LibraryIndex: Codable {
    var version: Int = 1
    var projects: [Project] = []
    var items: [LibraryItem] = []
}

// MARK: - Project hierarchy

/// Nesting rules, shared by `LibraryStore` and the MCP process (which reads `library.json`
/// directly). A project's view includes everything in its subprojects; a subproject shows only
/// its own transcripts. The app only creates two levels, but these work at any depth and are
/// cycle-safe, so a hand-edited index can't hang the sidebar.
extension LibraryIndex {
    func project(_ id: UUID) -> Project? { projects.first { $0.id == id } }

    /// The parent that actually exists — a dangling `parentID` makes the project top-level
    /// rather than invisible.
    func parentID(of project: Project) -> UUID? {
        guard let parent = project.parentID, parent != project.id, self.project(parent) != nil else { return nil }
        return parent
    }

    var topLevelProjects: [Project] {
        projects.filter { parentID(of: $0) == nil }.sorted { $0.created < $1.created }
    }

    func subprojects(of id: UUID) -> [Project] {
        projects.filter { $0.id != id && parentID(of: $0) == id }.sorted { $0.created < $1.created }
    }

    /// `id` plus every project nested under it, at any depth.
    func projectTree(_ id: UUID) -> Set<UUID> {
        var tree: Set<UUID> = [id]
        var frontier = [id]
        while let next = frontier.popLast() {
            for child in subprojects(of: next) where tree.insert(child.id).inserted {
                frontier.append(child.id)
            }
        }
        return tree
    }

    /// "JetBrains / Security". Empty for an unknown id.
    func projectPath(_ id: UUID) -> String {
        var names: [String] = []
        var seen: Set<UUID> = []
        var current = project(id)
        while let p = current, seen.insert(p.id).inserted {
            names.insert(p.name, at: 0)
            current = parentID(of: p).flatMap(project)
        }
        return names.joined(separator: " / ")
    }

    /// Resolves a typed project reference: a full path ("JetBrains / Security", also with `>`
    /// or `›`), else a bare name. Case- and accent-insensitive; returns every match so callers
    /// can report ambiguity (two "Security" subprojects under different parents).
    func resolveProjects(_ query: String) -> [Project] {
        func normalized(_ path: String) -> String {
            path.components(separatedBy: CharacterSet(charactersIn: "/>›"))
                .map { TranscriptIndex.fold($0.trimmingCharacters(in: .whitespaces)) }
                .filter { !$0.isEmpty }
                .joined(separator: "/")
        }
        let wanted = normalized(query)
        guard !wanted.isEmpty else { return [] }
        let byPath = projects.filter { normalized(projectPath($0.id)) == wanted }
        if !byPath.isEmpty { return byPath }
        return projects.filter { normalized($0.name) == wanted }
    }
}

/// Owns the managed library: the `Library/` folder, its `library.json` index, and every
/// mutation. The library is the source of truth for transcripts — files are copied *in* on
/// ingest and only ever leave through `export`. Deliberately holds no reference to `AppState`
/// so the same store can be driven from tests and (later) the MCP process.
final class LibraryStore: ObservableObject {
    @Published private(set) var index = LibraryIndex()

    let root: URL

    /// - Parameter root: the `Library` directory. Tests pass a temp dir for isolation.
    init(root: URL = AppPaths.support.appendingPathComponent("Library", isDirectory: true)) {
        self.root = root
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        load()
    }

    var indexURL: URL { root.appendingPathComponent("library.json") }
    private func itemFolder(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }

    // MARK: - Convenience reads

    var projects: [Project] { index.projects.sorted { $0.created < $1.created } }
    var topLevelProjects: [Project] { index.topLevelProjects }
    var items: [LibraryItem] { index.items.sorted { $0.modified > $1.modified } }

    func subprojects(of id: UUID) -> [Project] { index.subprojects(of: id) }
    func projectPath(_ id: UUID) -> String { index.projectPath(id) }

    /// Items filed directly in `projectID` (nil == Unsorted).
    func items(in projectID: UUID?) -> [LibraryItem] {
        items.filter { $0.projectID == projectID }
    }

    /// Items in a project or any of its subprojects — what selecting a project shows.
    func items(inTree projectID: UUID) -> [LibraryItem] {
        let tree = index.projectTree(projectID)
        return items.filter { $0.projectID.map(tree.contains) ?? false }
    }

    func transcriptURL(for item: LibraryItem) -> URL {
        itemFolder(item.id).appendingPathComponent(item.transcriptFile)
    }

    func audioURL(for item: LibraryItem) -> URL? {
        item.audioFile.map { itemFolder(item.id).appendingPathComponent($0) }
    }

    // MARK: - Projects

    @discardableResult
    func createProject(name: String, notes: String = "", parentID: UUID? = nil) -> Project {
        let parent = parentID.flatMap { index.project($0) }?.id
        let project = Project(name: name.trimmingCharacters(in: .whitespaces), notes: notes, parentID: parent)
        index.projects.append(project)
        save()
        return project
    }

    func renameProject(_ id: UUID, to name: String) {
        guard let i = index.projects.firstIndex(where: { $0.id == id }) else { return }
        index.projects[i].name = name.trimmingCharacters(in: .whitespaces)
        save()
    }

    func setNotes(_ id: UUID, notes: String) {
        guard let i = index.projects.firstIndex(where: { $0.id == id }) else { return }
        index.projects[i].notes = notes
        save()
    }

    /// Nests `id` under `parentID` (nil == top level). Refuses to nest a project inside itself
    /// or one of its own subprojects.
    func setParent(_ id: UUID, to parentID: UUID?) {
        guard let i = index.projects.firstIndex(where: { $0.id == id }) else { return }
        if let parentID {
            guard index.project(parentID) != nil, !index.projectTree(id).contains(parentID) else { return }
        }
        index.projects[i].parentID = parentID
        save()
    }

    /// Deleting a project never loses anything: its transcripts and subprojects move up one
    /// level — into its parent, or to Unsorted / the top level when it has none.
    func deleteProject(_ id: UUID) {
        let parent = index.project(id).flatMap(index.parentID(of:))
        for i in index.items.indices where index.items[i].projectID == id {
            index.items[i].projectID = parent
        }
        for i in index.projects.indices where index.projects[i].parentID == id {
            index.projects[i].parentID = parent
        }
        index.projects.removeAll { $0.id == id }
        save()
    }

    // MARK: - Items

    /// Copies a transcript (and optionally its audio) into the library and records it.
    /// The originals are never modified.
    @discardableResult
    func ingest(
        transcriptURL: URL,
        audioURL: URL? = nil,
        projectID: UUID? = nil,
        title: String? = nil,
        copyAudio: Bool = true
    ) throws -> LibraryItem {
        let id = UUID()
        let folder = itemFolder(id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let displayTitle = title ?? transcriptURL.deletingPathExtension().lastPathComponent
        let mdName = Self.sanitize(displayTitle) + ".md"
        let mdDestination = folder.appendingPathComponent(mdName)
        try FileManager.default.copyItem(at: transcriptURL, to: mdDestination)

        var audioName: String?
        if copyAudio, let audioURL, FileManager.default.fileExists(atPath: audioURL.path) {
            let name = Self.sanitize(displayTitle) + "." + audioURL.pathExtension
            let destination = folder.appendingPathComponent(name)
            try? FileManager.default.copyItem(at: audioURL, to: destination)
            if FileManager.default.fileExists(atPath: destination.path) { audioName = name }
        }

        var item = LibraryItem(
            id: id,                       // must match the folder created above
            projectID: projectID,
            title: displayTitle,
            transcriptFile: mdName,
            audioFile: audioName,
            sourceName: audioURL?.lastPathComponent
        )
        applyMetadata(to: &item, from: mdDestination)

        index.items.append(item)
        save()
        return item
    }

    /// Refreshes the denormalised fields from the transcript on disk (call after editing the .md).
    func refreshMetadata(_ id: UUID) {
        guard let i = index.items.firstIndex(where: { $0.id == id }) else { return }
        applyMetadata(to: &index.items[i], from: transcriptURL(for: index.items[i]))
        index.items[i].modified = Date()
        save()
    }

    func move(_ id: UUID, to projectID: UUID?) {
        guard let i = index.items.firstIndex(where: { $0.id == id }) else { return }
        index.items[i].projectID = projectID
        index.items[i].modified = Date()
        save()
    }

    /// Renames the item: moves the transcript `.md` (and its sibling audio) on disk, rewrites the
    /// `# heading` inside the transcript, and updates the record. Renaming the *file* is what keeps
    /// search and the MCP server consistent, since both title a transcript by its filename.
    @discardableResult
    func rename(_ id: UUID, to newTitle: String) -> Bool {
        guard let i = index.items.firstIndex(where: { $0.id == id }) else { return false }
        let clean = newTitle.trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty else { return false }

        let folder = itemFolder(id)
        let currentMD = index.items[i].transcriptFile
        let base = uniqueBase(Self.sanitize(clean), in: folder, keeping: currentMD)

        // Move the transcript. If this fails we abort without touching the record.
        let oldMD = folder.appendingPathComponent(currentMD)
        let newMDName = base + ".md"
        let newMD = folder.appendingPathComponent(newMDName)
        if newMD != oldMD {
            do {
                try FileManager.default.moveItem(at: oldMD, to: newMD)
            } catch {
                Log.recording.error("rename: could not move transcript: \(error.localizedDescription, privacy: .public)")
                return false
            }
            index.items[i].transcriptFile = newMDName
        }

        // Move the sibling audio to match, keeping its extension. Best-effort.
        if let audio = index.items[i].audioFile {
            let oldAudio = folder.appendingPathComponent(audio)
            let ext = (audio as NSString).pathExtension
            let newAudioName = base + (ext.isEmpty ? "" : "." + ext)
            let newAudio = folder.appendingPathComponent(newAudioName)
            if newAudio != oldAudio, FileManager.default.fileExists(atPath: oldAudio.path) {
                try? FileManager.default.moveItem(at: oldAudio, to: newAudio)
                if FileManager.default.fileExists(atPath: newAudio.path) {
                    index.items[i].audioFile = newAudioName
                }
            }
        }

        // Keep the in-file H1 in sync so the transcript reads right when opened directly.
        rewriteHeading(at: newMD, to: clean)

        index.items[i].title = clean
        index.items[i].modified = Date()
        save()
        return true
    }

    /// Picks a filename base that doesn't collide with another file in `folder`, ignoring the
    /// item's own current transcript. Appends " 2", " 3", … on collision.
    private func uniqueBase(_ base: String, in folder: URL, keeping currentMD: String) -> String {
        let fm = FileManager.default
        var candidate = base
        var n = 2
        while candidate + ".md" != currentMD,
              fm.fileExists(atPath: folder.appendingPathComponent(candidate + ".md").path) {
            candidate = "\(base) \(n)"
            n += 1
        }
        return candidate
    }

    /// Replaces the first Markdown H1 (`# …`) in the transcript with `title`. No-op if absent.
    private func rewriteHeading(at url: URL, to title: String) {
        guard var content = try? String(contentsOf: url, encoding: .utf8) else { return }
        var lines = content.components(separatedBy: "\n")
        guard let idx = lines.firstIndex(where: { $0.hasPrefix("# ") }) else { return }
        lines[idx] = "# " + title
        content = lines.joined(separator: "\n")
        try? content.write(to: url, atomically: true, encoding: .utf8)
    }

    /// Permanently removes the library's copy (transcript + audio). Never touches anything the
    /// user has elsewhere on disk.
    func deleteItem(_ id: UUID) {
        try? FileManager.default.removeItem(at: itemFolder(id))
        index.items.removeAll { $0.id == id }
        save()
    }

    enum ExportKind { case transcript, audio }

    /// Copies the stored transcript or audio out to a user-chosen location and name.
    /// Returns the written URL. Duplicates are expected and fine.
    @discardableResult
    func export(_ id: UUID, kind: ExportKind, to destination: URL) throws -> URL {
        guard let item = index.items.first(where: { $0.id == id }) else {
            throw LibraryError.notFound
        }
        let source: URL?
        switch kind {
        case .transcript: source = transcriptURL(for: item)
        case .audio: source = audioURL(for: item)
        }
        guard let source, FileManager.default.fileExists(atPath: source.path) else {
            throw LibraryError.missingFile
        }
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.copyItem(at: source, to: destination)
        return destination
    }

    // MARK: - Migration

    private var migrationMarker: URL { root.appendingPathComponent(".migrated") }

    /// One-time import of transcripts produced before the library existed. Copies each `.md`
    /// (and its sibling audio if still present) into an "Unsorted" item. Idempotent: a marker
    /// file ensures it runs once, and it never moves or deletes the originals.
    func migrateIfNeeded(transcriptPaths: [URL], audioResolver: (URL) -> URL? = { _ in nil }) {
        guard !FileManager.default.fileExists(atPath: migrationMarker.path) else { return }

        for md in transcriptPaths where FileManager.default.fileExists(atPath: md.path) {
            let audio = audioResolver(md)
            _ = try? ingest(transcriptURL: md, audioURL: audio, projectID: nil)
        }
        FileManager.default.createFile(atPath: migrationMarker.path, contents: nil)
        save()
    }

    // MARK: - Persistence

    private func load() {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601   // must match save()'s encoder
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? decoder.decode(LibraryIndex.self, from: data) else { return }
        index = decoded
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(index) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }

    // MARK: - Helpers

    private func applyMetadata(to item: inout LibraryItem, from md: URL) {
        guard let entry = TranscriptIndex.load(md) else { return }
        item.language = entry.languages.joined(separator: ", ").ifEmptyNil
        item.speakers = entry.speakers
        item.hasSummary = entry.hasSummary
        item.durationSeconds = Self.seconds(from: entry.duration)
        item.recordingWarning = entry.recordingWarningText
        if item.sourceName == nil { item.sourceName = entry.sourceName }
        item.modified = entry.modified ?? item.modified
    }

    /// "44:42" / "1:07:06" -> seconds.
    static func seconds(from label: String?) -> Double? {
        guard let label else { return nil }
        let parts = label.split(separator: ":").map { Double($0) ?? 0 }
        switch parts.count {
        case 3: return parts[0] * 3600 + parts[1] * 60 + parts[2]
        case 2: return parts[0] * 60 + parts[1]
        case 1: return parts[0]
        default: return nil
        }
    }

    /// Filesystem-safe filename component (mirrors FileRenamer's rules).
    static func sanitize(_ name: String) -> String {
        let cleaned = name.components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|"))
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? "transcript" : cleaned
    }

    enum LibraryError: Error { case notFound, missingFile }
}

// MARK: - Search

/// Title + full-text search over library items, for the list's search field. Parsed transcripts
/// are cached by file and modification date, so typing doesn't re-read every file per keystroke.
final class LibrarySearch: @unchecked Sendable {
    static let shared = LibrarySearch()

    struct Hit: Sendable {
        /// The first matching speaker turn, when the text (not just the title) matched.
        var snippet: String?
        var time: String?
    }

    private struct Cached {
        let modified: Date?
        let entry: TranscriptEntry
        let foldedBody: String
    }

    private let lock = NSLock()
    private var cache: [String: Cached] = [:]

    func search(_ query: String, in targets: [(id: UUID, title: String, url: URL)]) -> [UUID: Hit] {
        let needle = TranscriptIndex.fold(query)
        guard !needle.isEmpty else { return [:] }
        var hits: [UUID: Hit] = [:]
        for target in targets {
            if let cached = parsed(target.url), cached.foldedBody.contains(needle),
               let match = TranscriptIndex.search(
                   query: query, limit: 1, matchesPerTranscript: 1, entries: [cached.entry]
               ).first {
                hits[target.id] = Hit(snippet: match.snippet, time: match.time)
            } else if TranscriptIndex.fold(target.title).contains(needle) {
                hits[target.id] = Hit()
            }
        }
        return hits
    }

    private func parsed(_ url: URL) -> Cached? {
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        lock.lock()
        if let hit = cache[url.path], hit.modified == modified {
            lock.unlock()
            return hit
        }
        lock.unlock()
        guard let entry = TranscriptIndex.load(url) else { return nil }
        let fresh = Cached(modified: modified, entry: entry, foldedBody: TranscriptIndex.fold(entry.body))
        lock.lock()
        cache[url.path] = fresh
        lock.unlock()
        return fresh
    }
}

private extension String {
    var ifEmptyNil: String? { isEmpty ? nil : self }
}

private extension TranscriptEntry {
    /// The library stores `recording_warning:` as plain metadata; TranscriptEntry doesn't parse
    /// it, so pull it straight from the frontmatter when present.
    var recordingWarningText: String? {
        guard let data = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return TranscriptIndex.frontmatter(data)["recording_warning"]
    }
}

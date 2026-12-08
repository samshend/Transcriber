import AppKit
import AVFoundation
import SwiftUI

// MARK: - Audio playback

/// The playhead, published separately from `AudioPlayerModel` so the 5 Hz tick redraws only the
/// scrubber — not the whole detail pane (and every transcript turn) observing the player.
@MainActor
final class PlaybackClock: ObservableObject {
    @Published var time: Double = 0
}

/// Player for a transcript's stored audio: play/pause, scrub, skip, speed, and play-from-a-turn.
/// One instance lives in the detail pane and is re-pointed whenever the selected transcript changes.
@MainActor
final class AudioPlayerModel: NSObject, ObservableObject, AVAudioPlayerDelegate {
    /// AVAudioPlayer caps `rate` at 2×.
    static let rates: [Float] = [1, 1.25, 1.5, 1.75, 2]
    private static let rateKey = "playbackRate"

    @Published var isPlaying = false
    @Published var duration: Double = 0
    @Published var loadedURL: URL?
    @Published private(set) var rate: Float
    /// Index of the transcript block under the playhead (see `blockStarts`). Changes once per
    /// turn rather than every tick, so the transcript only redraws when the highlight moves.
    @Published private(set) var activeBlock: Int?
    let clock = PlaybackClock()

    /// Start times of the transcript's timestamped blocks as (block index, seconds), ascending.
    var blockStarts: [(index: Int, start: Double)] = [] {
        didSet { updateActiveBlock() }
    }

    private var player: AVAudioPlayer?
    private var ticker: Timer?
    /// A `play(from:)` that arrived while the player was still being built off the main thread.
    private var pendingStart: Double?

    override init() {
        let saved = UserDefaults.standard.float(forKey: Self.rateKey)
        rate = Self.rates.contains(saved) ? saved : 1
        super.init()
    }

    /// Points the player at `url`. `knownDuration` (from the transcript's metadata) fills the
    /// scrubber instantly; the AVAudioPlayer itself is built off the main thread because
    /// `AVAudioPlayer(contentsOf:)` + `prepareToPlay()` on a large recording blocks the UI while
    /// the transcript is trying to appear.
    func load(_ url: URL?, knownDuration: Double = 0) {
        guard loadedURL != url else { return }
        stop()
        loadedURL = url
        duration = knownDuration
        clock.time = 0
        pendingStart = nil
        player = nil
        updateActiveBlock()
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return }
        Task.detached(priority: .userInitiated) {
            let built = try? AVAudioPlayer(contentsOf: url)
            built?.enableRate = true  // must be set before prepareToPlay()
            built?.prepareToPlay()
            await MainActor.run {
                // The selection may have moved on while we were decoding — only keep the
                // player if it still matches what's on screen.
                guard self.loadedURL == url, let built else { return }
                built.delegate = self
                built.rate = self.rate
                self.player = built
                if self.duration <= 0 { self.duration = built.duration }
                if let start = self.pendingStart {
                    self.pendingStart = nil
                    self.play(from: start)
                }
            }
        }
    }

    func togglePlay() {
        guard let player else { return }
        if player.isPlaying {
            player.pause()
            isPlaying = false
            ticker?.invalidate()
        } else {
            player.play()
            startTicking()
        }
    }

    /// Jumps to `time` and plays from there — what clicking a transcript timestamp does.
    func play(from time: Double) {
        guard loadedURL != nil else { return }
        guard let player else { pendingStart = time; return }
        seek(to: time)
        if !player.isPlaying {
            player.play()
            startTicking()
        }
    }

    func seek(to time: Double) {
        let clamped = min(max(time, 0), max(duration, 0))
        player?.currentTime = clamped
        clock.time = clamped
        updateActiveBlock()
    }

    func skip(by seconds: Double) {
        seek(to: clock.time + seconds)
    }

    func setRate(_ newRate: Float) {
        rate = newRate
        player?.rate = newRate
        UserDefaults.standard.set(newRate, forKey: Self.rateKey)
    }

    func stop() {
        player?.stop()
        isPlaying = false
        ticker?.invalidate()
        ticker = nil
    }

    private func startTicking() {
        isPlaying = true
        ticker?.invalidate()
        ticker = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let p = self.player else { return }
                self.clock.time = p.currentTime
                self.updateActiveBlock()
            }
        }
    }

    private func updateActiveBlock() {
        let t = clock.time
        // Nothing is "current" until playback has started somewhere. The small slack keeps a
        // seek to a block's own start from momentarily reading as the previous block.
        let index = (isPlaying || t > 0) ? blockStarts.last(where: { $0.start <= t + 0.5 })?.index : nil
        if index != activeBlock { activeBlock = index }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            self.isPlaying = false
            self.clock.time = 0
            self.ticker?.invalidate()
            self.updateActiveBlock()
        }
    }
}

// MARK: - Sidebar

/// Projects list: All / Unsorted / each project, with its subprojects folded under it.
/// Selection drives the middle column and where new transcripts are filed. Projects (and
/// Unsorted) accept dragged transcripts.
struct ProjectsSidebar: View {
    @EnvironmentObject private var app: AppState
    @Binding var selection: LibrarySelection?
    /// A "new project" sheet in flight; `parentID` set means "new subproject of…".
    @State private var creating: ProjectDraft?
    @State private var editing: Project?
    /// Projects whose subprojects are folded away, as comma-separated UUIDs. Stored as the
    /// collapsed set so a freshly created subproject is visible by default.
    @AppStorage("collapsedProjects") private var collapsedRaw = ""

    private struct ProjectDraft: Identifiable {
        let id = UUID()
        var parentID: UUID?
    }

    var body: some View {
        List(selection: $selection) {
            Label("All", systemImage: "tray.full").tag(LibrarySelection.all)

            Label("Unsorted", systemImage: "tray")
                .tag(LibrarySelection.unsorted)
                .dropDestination(for: String.self) { ids, _ in moveDropped(ids, to: nil) }

            Section("Projects") {
                ForEach(app.library.topLevelProjects) { project in
                    let children = app.library.subprojects(of: project.id)
                    if children.isEmpty {
                        row(project)
                    } else {
                        DisclosureGroup(isExpanded: expanded(project.id)) {
                            ForEach(children) { row($0) }
                        } label: {
                            row(project)
                        }
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            HStack {
                Button { creating = ProjectDraft() } label: {
                    Label("New Project", systemImage: "plus")
                }
                Spacer()
                // A direct route besides the context menu: subproject of the selected top-level project.
                if let parent = selectedTopLevelProject {
                    Button { creating = ProjectDraft(parentID: parent.id) } label: {
                        Label("Subproject", systemImage: "folder.badge.plus")
                    }
                    .help("New subproject in “\(parent.name)”")
                }
            }
            .buttonStyle(.borderless)
            .padding(8)
        }
        .sheet(item: $creating) { draft in
            ProjectSheet(
                title: draft.parentID == nil ? "New Project" : "New Subproject",
                name: "", notes: "", parentID: draft.parentID,
                parentChoices: app.library.topLevelProjects
            ) { name, notes, parentID in
                app.createProject(name: name, notes: notes, parentID: parentID)
                if let parentID { setExpanded(parentID, true) }
            }
        }
        .sheet(item: $editing) { project in
            // Only a project without subprojects can be nested, which keeps the tree two levels deep.
            let nestable = app.library.subprojects(of: project.id).isEmpty
            ProjectSheet(
                title: "Edit Project", name: project.name, notes: project.notes, parentID: project.parentID,
                parentChoices: nestable ? app.library.topLevelProjects.filter { $0.id != project.id } : []
            ) { name, notes, parentID in
                app.renameProject(project.id, to: name)
                app.setProjectNotes(project.id, notes: notes)
                if nestable { app.setProjectParent(project.id, to: parentID) }
            }
        }
    }

    private var selectedTopLevelProject: Project? {
        guard case .project(let id) = selection, let project = app.library.index.project(id),
              app.library.index.parentID(of: project) == nil else { return nil }
        return project
    }

    /// Context-menu actions that open a sheet are deferred a runloop turn: presenting while the
    /// menu is still dismissing can be silently dropped on macOS.
    private func afterMenuCloses(_ action: @escaping () -> Void) {
        DispatchQueue.main.async(execute: action)
    }

    private func row(_ project: Project) -> some View {
        let isSubproject = app.library.index.parentID(of: project) != nil
        return Label(project.name, systemImage: "folder")
            .tag(LibrarySelection.project(project.id))
            .dropDestination(for: String.self) { ids, _ in moveDropped(ids, to: project.id) }
            .contextMenu {
                if !isSubproject {
                    Button("New Subproject…") { afterMenuCloses { creating = ProjectDraft(parentID: project.id) } }
                }
                Button("Edit…") { afterMenuCloses { editing = project } }
                Button(isSubproject ? "Delete Subproject" : "Delete Project", role: .destructive) {
                    app.deleteProject(project.id)
                }
            }
    }

    private var collapsed: Set<String> {
        Set(collapsedRaw.split(separator: ",").map(String.init))
    }

    private func expanded(_ id: UUID) -> Binding<Bool> {
        Binding(get: { !collapsed.contains(id.uuidString) }, set: { setExpanded(id, $0) })
    }

    private func setExpanded(_ id: UUID, _ isExpanded: Bool) {
        var set = collapsed
        if isExpanded { set.remove(id.uuidString) } else { set.insert(id.uuidString) }
        collapsedRaw = set.sorted().joined(separator: ",")
    }

    private func moveDropped(_ ids: [String], to projectID: UUID?) -> Bool {
        let uuids = ids.compactMap(UUID.init)
        for id in uuids { app.moveItem(id, to: projectID) }
        return !uuids.isEmpty
    }
}

// MARK: - Middle column: the transcript list

/// How the transcript list is ordered. Persisted, and applies to every selection.
enum TranscriptSort: String, CaseIterable, Identifiable {
    case created, modified, title, duration

    var id: String { rawValue }

    var label: String {
        switch self {
        case .created: return "Date Created"
        case .modified: return "Date Modified"
        case .title: return "Title"
        case .duration: return "Duration"
        }
    }

    /// Direction a sort starts in when first picked: newest / longest first, titles A→Z.
    var defaultAscending: Bool { self == .title }

    func ordered(_ items: [LibraryItem], ascending: Bool) -> [LibraryItem] {
        let sorted: [LibraryItem]
        switch self {
        case .created: sorted = items.sorted { $0.created < $1.created }
        case .modified: sorted = items.sorted { $0.modified < $1.modified }
        case .title: sorted = items.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .duration: sorted = items.sorted { ($0.durationSeconds ?? 0) < ($1.durationSeconds ?? 0) }
        }
        return ascending ? sorted : sorted.reversed()
    }
}

struct TranscriptListColumn: View {
    @EnvironmentObject private var app: AppState
    let selection: LibrarySelection
    @AppStorage("transcriptSort") private var sortRaw = TranscriptSort.created.rawValue
    @AppStorage("transcriptSortAscending") private var sortAscending = false
    @State private var query = ""
    /// Hits for `query` within the current selection; nil when not searching. Kept while a
    /// newer search runs so the list doesn't flash empty on every keystroke.
    @State private var hits: [UUID: LibrarySearch.Hit]?

    private struct SearchKey: Hashable {
        var query: String
        var selection: LibrarySelection
        var itemCount: Int
    }

    /// Everything the selection covers: a project includes its subprojects' transcripts.
    private var scopeItems: [LibraryItem] {
        switch selection {
        case .all: return app.library.items
        case .unsorted: return app.library.items(in: nil)
        case .project(let id): return app.library.items(inTree: id)
        }
    }

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespaces) }
    private var isSearching: Bool { !trimmedQuery.isEmpty }

    private var sort: TranscriptSort { TranscriptSort(rawValue: sortRaw) ?? .created }

    private var items: [LibraryItem] {
        var result = scopeItems
        if isSearching {
            guard let hits else { return [] }
            result = result.filter { hits[$0.id] != nil }
        }
        return sort.ordered(result, ascending: sortAscending)
    }

    private var projectNotes: String? {
        if case .project(let id) = selection {
            return app.library.projects.first { $0.id == id }?.notes.nonEmpty
        }
        return nil
    }

    var body: some View {
        List(selection: $app.selectedItemID) {
            if let projectNotes, !isSearching {
                Text(projectNotes).font(.callout).foregroundStyle(.secondary)
                    .listRowSeparator(.hidden)
            }
            if !app.jobs.isEmpty && !isSearching {
                Section("Processing") {
                    ForEach(app.jobs) { job in ProcessingRow(job: job).tag(job.id) }
                }
            }
            if items.isEmpty && (app.jobs.isEmpty || isSearching) {
                (isSearching ? AnyView(noMatches) : AnyView(emptyState)).listRowSeparator(.hidden)
            } else {
                ForEach(items) { item in
                    ItemRow(item: item, badge: badge(for: item), hit: isSearching ? hits?[item.id] : nil)
                        .tag(item.id)
                        .draggable(item.id.uuidString)
                        .contextMenu { ItemMenu(item: item) }
                }
            }
        }
        .listStyle(.inset)
        .navigationTitle(title)
        .searchable(text: $query, prompt: "Search transcripts")
        .toolbar {
            ToolbarItem {
                Menu {
                    Picker("Sort By", selection: Binding(
                        get: { sort },
                        set: { new in
                            if new != sort { sortAscending = new.defaultAscending }
                            sortRaw = new.rawValue
                        }
                    )) {
                        ForEach(TranscriptSort.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.inline)
                    Divider()
                    Picker("Order", selection: $sortAscending) {
                        Text("Ascending").tag(true)
                        Text("Descending").tag(false)
                    }
                    .pickerStyle(.inline)
                } label: {
                    Label("Sort", systemImage: "arrow.up.arrow.down")
                }
                .help("Sort transcripts")
            }
        }
        .task(id: SearchKey(query: trimmedQuery, selection: selection, itemCount: app.library.index.items.count)) {
            await runSearch()
        }
    }

    /// Debounced title + full-text search over the current selection, run off the main thread.
    private func runSearch() async {
        guard isSearching else { hits = nil; return }
        try? await Task.sleep(nanoseconds: 200_000_000)
        guard !Task.isCancelled else { return }
        let needle = trimmedQuery
        let targets = scopeItems.map { (id: $0.id, title: $0.title, url: app.library.transcriptURL(for: $0)) }
        let result = await Task.detached(priority: .userInitiated) {
            LibrarySearch.shared.search(needle, in: targets)
        }.value
        guard !Task.isCancelled else { return }
        hits = result
    }

    /// Where an item sits, when that isn't obvious from the selection: the full project path in
    /// "All", the subproject's name inside its parent, nothing inside the project itself.
    private func badge(for item: LibraryItem) -> String? {
        guard let projectID = item.projectID else { return nil }
        switch selection {
        case .all:
            return app.library.projectPath(projectID).nonEmpty
        case .project(let selected) where selected != projectID:
            let prefix = app.library.projectPath(selected) + " / "
            let path = app.library.projectPath(projectID)
            return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path.nonEmpty
        default:
            return nil
        }
    }

    private var title: String {
        switch selection {
        case .all: return "All Transcripts"
        case .unsorted: return "Unsorted"
        case .project(let id): return app.library.projectPath(id).nonEmpty ?? "Project"
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "waveform.badge.mic").font(.system(size: 40)).foregroundStyle(.secondary)
            Text("No transcripts yet").font(.title3)
            Text("Record a call, or drop an audio or video file onto the window.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 40)
    }

    private var noMatches: some View {
        VStack(spacing: 8) {
            if hits == nil {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "magnifyingglass").font(.system(size: 28)).foregroundStyle(.secondary)
                Text("No matches for “\(trimmedQuery)”").font(.callout).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity).padding(.vertical, 40)
    }
}

private struct ItemRow: View {
    let item: LibraryItem
    /// Project (or subproject) label to show; nil when the selection already says where it is.
    var badge: String?
    /// The search hit that put this row in the list, to show *why* it matched.
    var hit: LibrarySearch.Hit?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.text").foregroundStyle(.secondary).frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).lineLimit(1).truncationMode(.middle)
                HStack(spacing: 8) {
                    Text(item.created, format: .dateTime.day().month(.abbreviated).year().hour().minute())
                        .font(.caption).foregroundStyle(.secondary)
                    if let d = item.durationSeconds {
                        Text(MarkdownWriter.formatDuration(d)).font(.caption).foregroundStyle(.secondary)
                    }
                    if let lang = item.language {
                        Text(lang.uppercased()).font(.caption2).foregroundStyle(.secondary)
                    }
                    if item.hasSummary {
                        Image(systemName: "sparkles").font(.caption2).foregroundStyle(.secondary)
                    }
                    if item.recordingWarning != nil {
                        Image(systemName: "exclamationmark.triangle.fill").font(.caption2).foregroundStyle(.orange)
                    }
                    if let badge {
                        ProjectBadge(name: badge)
                    }
                }
                if let snippet = hit?.snippet {
                    Text([hit?.time, snippet].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer()
        }
        .padding(.vertical, 3)
    }
}

/// Small pill showing which project a transcript is filed under — so it's clear at a glance,
/// in the "All" view, which transcripts are already categorised.
private struct ProjectBadge: View {
    let name: String

    var body: some View {
        Label(name, systemImage: "folder.fill")
            .labelStyle(.titleAndIcon)
            .font(.caption2)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.accentColor.opacity(0.15), in: Capsule())
            .foregroundStyle(Color.accentColor)
    }
}

// MARK: - Detail column: preview + audio

struct TranscriptDetailColumn: View {
    @EnvironmentObject private var app: AppState
    @StateObject private var audio = AudioPlayerModel()
    @AppStorage("followPlayback") private var followPlayback = true
    /// The transcript split into blocks (speaker turns, the summary). Each renders as its own row
    /// inside a `LazyVStack` so only on-screen turns lay out — a single `Text` over the whole
    /// transcript with `.textSelection` costs seconds to lay out on selection.
    @State private var blocks: [TranscriptBlockRef] = []
    /// Set when a timestamp click moves the highlight, so follow-playback doesn't immediately
    /// scroll the row the user just clicked away from under the cursor.
    @State private var skipNextFollow = false
    @State private var renaming = false
    @State private var renamingSpeakers = false
    @State private var confirmingDelete = false

    var body: some View {
        Group {
            if let job = app.jobs.first(where: { $0.id == app.selectedItemID }) {
                JobProgressView(job: job)
            } else if let item = app.selectedItem {
                content(for: item)
            } else {
                placeholder
            }
        }
        .onChange(of: app.selectedItemID) { load(app.selectedItem) }
        .onAppear { load(app.selectedItem) }
    }

    private var placeholder: some View {
        VStack(spacing: 10) {
            Image(systemName: "doc.text.magnifyingglass").font(.system(size: 44)).foregroundStyle(.secondary)
            Text("Select a transcript").foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func content(for item: LibraryItem) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            VStack(alignment: .leading, spacing: 6) {
                Text(item.title).font(.title2).fontWeight(.semibold)
                    .lineLimit(2).textSelection(.enabled)
                HStack(spacing: 10) {
                    if let d = item.durationSeconds { metaLabel(MarkdownWriter.formatDuration(d), "clock") }
                    if let lang = item.language { metaLabel(lang.uppercased(), "globe") }
                    if !item.speakers.isEmpty { metaLabel("\(item.speakers.count)", "person.2") }
                    if item.hasSummary { metaLabel("Summary", "sparkles") }
                }
                .font(.caption).foregroundStyle(.secondary)
                if let warning = item.recordingWarning {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.orange).lineLimit(3).textSelection(.enabled)
                }
            }
            .padding()

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    if blocks.isEmpty {
                        Text("…").font(.body).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading).padding()
                    } else {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                                TranscriptBlockRow(
                                    block: block,
                                    isActive: audio.activeBlock == index,
                                    canSeek: item.audioFile != nil
                                ) { seconds in
                                    if index != audio.activeBlock { skipNextFollow = true }
                                    audio.play(from: seconds)
                                }
                                .id(index)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical)
                    }
                }
                .onChange(of: audio.activeBlock) { _, index in
                    if skipNextFollow { skipNextFollow = false; return }
                    guard followPlayback, audio.isPlaying, let index else { return }
                    withAnimation(.easeInOut(duration: 0.3)) { proxy.scrollTo(index, anchor: .center) }
                }
            }

            if item.audioFile != nil {
                Divider()
                AudioControls(audio: audio, clock: audio.clock, followPlayback: $followPlayback)
                    .padding(.horizontal)
                    .padding(.vertical, 8)
            }
        }
        .toolbar { detailToolbar(item) }
        .sheet(isPresented: $renaming) {
            RenameFileSheet(currentName: item.title) { app.renameItem(item, to: $0) }
        }
        .sheet(isPresented: $renamingSpeakers, onDismiss: { app.refreshItem(item); load(item) }) {
            RenameSpeakersSheet(fileURL: app.library.transcriptURL(for: item))
        }
        .confirmationDialog(
            "Delete “\(item.title)” permanently? The transcript and its audio copy are removed. Your original file is not affected.",
            isPresented: $confirmingDelete, titleVisibility: .visible
        ) {
            Button("Delete Permanently", role: .destructive) {
                app.deleteItem(item)
                app.selectedItemID = nil
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func metaLabel(_ text: String, _ icon: String) -> some View {
        Label(text, systemImage: icon)
    }

    @ToolbarContentBuilder
    private func detailToolbar(_ item: LibraryItem) -> some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button { ItemMenu.copyTranscript(app.library.transcriptURL(for: item)) } label: {
                Image(systemName: "doc.on.doc")
            }
            .help("Copy the transcript text")

            Button { NSWorkspace.shared.open(app.library.transcriptURL(for: item)) } label: {
                Image(systemName: "doc.text")
            }
            .help("Open transcript in the default app")

            Button { NSWorkspace.shared.activateFileViewerSelecting([app.library.transcriptURL(for: item)]) } label: {
                Image(systemName: "folder")
            }
            .help("Reveal the transcript file in Finder")

            Menu {
                ItemMenu(item: item, renaming: $renaming, renamingSpeakers: $renamingSpeakers, confirmingDelete: $confirmingDelete)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
        }
    }

    private func load(_ item: LibraryItem?) {
        guard let item else { audio.load(nil); blocks = []; audio.blockStarts = []; return }
        audio.load(app.library.audioURL(for: item), knownDuration: item.durationSeconds ?? 0)
        let url = app.library.transcriptURL(for: item)
        if let content = try? String(contentsOf: url, encoding: .utf8) {
            blocks = Self.blocks(from: MarkdownWriter.contentWithoutFrontmatter(content))
        } else {
            blocks = []
        }
        audio.blockStarts = blocks.enumerated().compactMap { index, block in
            block.time.flatMap(TranscriptIndex.seconds(fromTimeLabel:)).map { (index, $0) }
        }
    }

    /// Speaker turns as parsed by the shared reader (the `# Title` is dropped — it's in the header),
    /// with the summary's HTML comment markers removed from display.
    private static func blocks(from body: String) -> [TranscriptBlockRef] {
        let markers: Set<String> = [MarkdownWriter.summaryStart, MarkdownWriter.summaryEnd]
        return TranscriptIndex.blocks(in: body).compactMap { block in
            var block = block
            block.text = block.text
                .components(separatedBy: "\n")
                .filter { !markers.contains($0.trimmingCharacters(in: .whitespaces)) }
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return block.text.isEmpty && block.time == nil ? nil : block
        }
    }
}

/// One transcript block: a timecode gutter (click to play from there), then speaker and text.
private struct TranscriptBlockRow: View {
    let block: TranscriptBlockRef
    let isActive: Bool
    let canSeek: Bool
    let play: (Double) -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            timecode
                .font(.callout.monospacedDigit())
                .frame(width: 58, alignment: .trailing)
            VStack(alignment: .leading, spacing: 3) {
                if let speaker = block.speaker {
                    Text(speaker).font(.callout).fontWeight(.semibold)
                }
                Text(block.text).font(.body).textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .background(isActive ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 6))
    }

    @ViewBuilder
    private var timecode: some View {
        if let time = block.time {
            if canSeek, let seconds = TranscriptIndex.seconds(fromTimeLabel: time) {
                Button(time) { play(seconds) }
                    .buttonStyle(.link)
                    .help("Play from \(time)")
            } else {
                Text(time).foregroundStyle(.secondary)
            }
        } else {
            Color.clear.frame(height: 1)
        }
    }
}

/// Transport bar docked under the transcript: skip/play, scrubber, speed, follow-playback.
private struct AudioControls: View {
    @ObservedObject var audio: AudioPlayerModel
    @ObservedObject var clock: PlaybackClock
    @Binding var followPlayback: Bool

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                Button { audio.skip(by: -5) } label: { Image(systemName: "gobackward.5") }
                    .help("Back 5 seconds")
                Button { audio.togglePlay() } label: {
                    Image(systemName: audio.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 28))
                }
                Button { audio.skip(by: 5) } label: { Image(systemName: "goforward.5") }
                    .help("Forward 5 seconds")

                Text(time(clock.time)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                Slider(
                    value: Binding(get: { clock.time }, set: { audio.seek(to: $0) }),
                    in: 0...max(audio.duration, 0.1)
                )
                Text(time(audio.duration)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)

            HStack {
                Picker("Speed", selection: Binding(get: { audio.rate }, set: { audio.setRate($0) })) {
                    ForEach(AudioPlayerModel.rates, id: \.self) { rate in
                        Text(Self.rateLabel(rate)).tag(rate)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .help("Playback speed")

                Spacer()

                Toggle("Follow playback", isOn: $followPlayback)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                    .help("Keep the turn that's playing scrolled into view")
            }
        }
        .disabled(audio.loadedURL == nil)
    }

    private func time(_ seconds: Double) -> String {
        let total = Int(seconds)
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    /// "1×", "1.25×", "1.5×"…
    static func rateLabel(_ rate: Float) -> String {
        let text = String(format: "%.2f", rate)
            .replacingOccurrences(of: #"\.?0+$"#, with: "", options: .regularExpression)
        return text + "×"
    }
}

// MARK: - Shared item menu

/// The per-transcript actions, shared by the list's context menu and the detail toolbar. The
/// sheet/dialog bindings are optional so the context-menu use (which has no local sheet state)
/// can still trigger rename/delete via a lightweight fallback.
struct ItemMenu: View {
    @EnvironmentObject private var app: AppState
    let item: LibraryItem
    var renaming: Binding<Bool>? = nil
    var renamingSpeakers: Binding<Bool>? = nil
    var confirmingDelete: Binding<Bool>? = nil

    var body: some View {
        Button { Self.copyTranscript(app.library.transcriptURL(for: item)) } label: {
            Label("Copy Transcript", systemImage: "doc.on.doc")
        }
        Button { NSWorkspace.shared.open(app.library.transcriptURL(for: item)) } label: {
            Label("Open Transcript", systemImage: "doc.text")
        }
        Button { NSWorkspace.shared.activateFileViewerSelecting([app.library.transcriptURL(for: item)]) } label: {
            Label("Reveal in Finder", systemImage: "folder")
        }
        Menu {
            Button("Save to Downloads") { exportToDownloads(.transcript) }
            Button("Save As…") { exportWithPanel(.transcript) }
            if item.audioFile != nil {
                Divider()
                Button("Save Audio to Downloads") { exportToDownloads(.audio) }
                Button("Save Audio As…") { exportWithPanel(.audio) }
            }
        } label: {
            Label("Export", systemImage: "square.and.arrow.up")
        }
        Menu {
            Button("Unsorted") { app.move(item, to: nil) }
            if !app.library.topLevelProjects.isEmpty { Divider() }
            ForEach(app.library.topLevelProjects) { project in
                let children = app.library.subprojects(of: project.id)
                if children.isEmpty {
                    Button(project.name) { app.move(item, to: project.id) }
                } else {
                    // The parent itself stays a target (filed directly in it), above its subprojects.
                    Menu(project.name) {
                        Button(project.name) { app.move(item, to: project.id) }
                        Divider()
                        ForEach(children) { child in
                            Button(child.name) { app.move(item, to: child.id) }
                        }
                    }
                }
            }
        } label: {
            Label("Move to", systemImage: "folder")
        }
        if let renaming {
            Button { renaming.wrappedValue = true } label: { Label("Rename", systemImage: "pencil") }
        }
        if !item.speakers.isEmpty, let renamingSpeakers {
            Button { renamingSpeakers.wrappedValue = true } label: { Label("Rename Speakers", systemImage: "person.2") }
        }
        if !item.hasSummary {
            Button { app.summarize(item: item) } label: { Label("Summarize", systemImage: "sparkles") }
        }
        // Mixed-language repair (variant B) is shelved: on real audio it over-triggers and
        // corrupts more spans than it fixes with the local model. The implementation and its
        // --selftest-mixrepair harness are kept for a future revisit with a stronger model, but
        // the button is not exposed. See MixedLanguageRepair.swift.
        Button { app.ask(item: item, target: .claude) } label: { Label("Ask Claude", systemImage: "terminal") }
        Button { app.ask(item: item, target: .chatGPT) } label: {
            Label("Ask ChatGPT", systemImage: "bubble.left.and.text.bubble.right")
        }
        Divider()
        if let confirmingDelete {
            Button(role: .destructive) { confirmingDelete.wrappedValue = true } label: {
                Label("Delete Permanently", systemImage: "trash")
            }
        } else {
            Button(role: .destructive) {
                app.deleteItem(item)
                if app.selectedItemID == item.id { app.selectedItemID = nil }
            } label: {
                Label("Delete Permanently", systemImage: "trash")
            }
        }
    }

    /// Puts the transcript on the clipboard without its YAML frontmatter (summary, speakers and
    /// timestamps kept) — ready to paste into a chat or a note.
    static func copyTranscript(_ url: URL) {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(MarkdownWriter.contentWithoutFrontmatter(content), forType: .string)
    }

    private func exportToDownloads(_ kind: LibraryStore.ExportKind) {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        app.export(item, kind: kind, to: downloads.appendingPathComponent(app.exportName(for: item, kind: kind)))
    }

    private func exportWithPanel(_ kind: LibraryStore.ExportKind) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = app.exportName(for: item, kind: kind)
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url { app.export(item, kind: kind, to: url) }
    }
}

// MARK: - Pipeline stage bookkeeping (shared by the row and the progress detail view)

/// Which named stages a job passes through, in real execution order, and which one is active.
/// Order matters because it differs by path: the multilingual/auto-language path diarizes
/// *before* transcribing (so each speaker turn gets its own language detection), while the
/// fixed-language diarize path transcribes first and clusters speakers afterward. Getting this
/// right is what makes "step 2 of 3" honest instead of a guess.
private enum JobStages {
    static func labels(diarize: Bool, diarizeFirst: Bool) -> [String] {
        guard diarize else { return ["Prepare", "Transcribe"] }
        return diarizeFirst ? ["Prepare", "Speakers", "Transcribe"] : ["Prepare", "Transcribe", "Speakers"]
    }

    static func currentIndex(status: JobStatus, in labels: [String]) -> Int? {
        let label: String?
        switch status {
        case .converting: label = "Prepare"
        case .transcribing: label = "Transcribe"
        case .diarizing: label = "Speakers"
        default: label = nil
        }
        return label.flatMap { labels.firstIndex(of: $0) }
    }
}

// MARK: - Processing row (transient jobs)

/// Deliberately minimal: a title and one bar. The full step-by-step breakdown lives in the
/// detail panel (`JobProgressView`), which opens automatically when a job starts — this row's
/// only job is to stay legible and not visibly break down when the sidebar column is narrow.
private struct ProcessingRow: View {
    @EnvironmentObject private var app: AppState
    let job: TranscriptionJob

    private var isStopping: Bool { app.stoppingJobIDs.contains(job.id) }

    private var barLabel: String {
        if isStopping { return "Stopping…" }
        if let fraction = job.status.fraction { return "\(Int(fraction * 100))%" }
        return job.status.caption
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: job.isVideo ? "film" : "waveform").foregroundStyle(.secondary).frame(width: 20).padding(.top, 2)
            VStack(alignment: .leading, spacing: 6) {
                Text(job.sourceURL.lastPathComponent).lineLimit(1).truncationMode(.middle)
                if job.status.isRunning {
                    ProcessBar(fraction: job.status.fraction, label: barLabel)
                } else {
                    status
                }
            }
            Spacer()
            trailingControl.padding(.top, 2)
        }
        .padding(.vertical, 6)
    }

    // MARK: Not running — plain status text

    @ViewBuilder
    private var status: some View {
        switch job.status {
        case .awaitingParticipantCount: Text("Waiting for your answer…").font(.caption).foregroundStyle(.secondary)
        case .queued: Text("Queued").font(.caption).foregroundStyle(.secondary)
        case .failed(let message): Text(message).font(.caption).foregroundStyle(.red).lineLimit(2)
        case .cancelled: Text("Stopped").font(.caption).foregroundStyle(.secondary)
        default: EmptyView()
        }
    }

    @ViewBuilder
    private var trailingControl: some View {
        if job.status.isRunning {
            Button { app.cancel(job) } label: {
                Image(systemName: "stop.circle.fill")
                    .foregroundStyle(isStopping ? .tertiary : .secondary)
            }
            .buttonStyle(.borderless)
            .disabled(isStopping)
            .help("Stop this transcription")
        } else {
            Button { app.remove(job) } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
            }
            .buttonStyle(.borderless)
        }
    }
}

/// A compact capsule bar with its own label drawn on top — determinate (whisper's percentage)
/// or an animated indeterminate sweep for the stages that have no measurable progress.
private struct ProcessBar: View {
    let fraction: Double?
    let label: String

    @State private var sweep = false

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.2))
                Capsule()
                    .fill(Color.accentColor)
                    .frame(width: fillWidth(in: geo.size.width))
                    .offset(x: fraction == nil && sweep ? geo.size.width * 0.6 : 0)
                Text(label)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .padding(.horizontal, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(height: 18)
        .clipShape(Capsule())
        .animation(.easeInOut(duration: 0.2), value: fraction)
        .onAppear {
            guard fraction == nil else { return }
            withAnimation(.easeInOut(duration: 1.0).repeatForever(autoreverses: true)) {
                sweep = true
            }
        }
    }

    private func fillWidth(in totalWidth: CGFloat) -> CGFloat {
        if let fraction { return max(30, totalWidth * CGFloat(fraction)) }
        return totalWidth * 0.35
    }
}

// MARK: - Job progress (detail column while a transcript is still processing)

private struct JobProgressView: View {
    @EnvironmentObject private var app: AppState
    let job: TranscriptionJob

    private enum StepState { case done, active, pending }

    private var isStopping: Bool { app.stoppingJobIDs.contains(job.id) }
    private var diarizeFirst: Bool { app.multilingualMode && app.language == "auto" }
    private var stageLabels: [String] { JobStages.labels(diarize: job.diarize, diarizeFirst: diarizeFirst) }
    private var currentIndex: Int? { JobStages.currentIndex(status: job.status, in: stageLabels) }

    /// The step's plain label expanded into something a non-technical reader can follow.
    private func title(for label: String) -> String {
        switch label {
        case "Prepare": return "Preparing audio"
        case "Transcribe": return "Transcribing speech"
        case "Speakers": return "Detecting speakers"
        default: return label
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    stepList
                    trailingBanner
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .animation(.easeInOut(duration: 0.35), value: currentIndex)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(job.sourceURL.deletingPathExtension().lastPathComponent)
                .font(.title2).fontWeight(.semibold)
                .lineLimit(2).textSelection(.enabled)
            HStack(spacing: 10) {
                Label(job.isVideo ? "Video" : "Audio", systemImage: job.isVideo ? "film" : "waveform")
                if let d = job.durationSeconds {
                    Label(MarkdownWriter.formatDuration(d), systemImage: "clock")
                }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .padding()
    }

    private var stepList: some View {
        VStack(alignment: .leading, spacing: 18) {
            ForEach(Array(stageLabels.enumerated()), id: \.offset) { index, label in
                stepRow(index: index, label: label)
            }
        }
    }

    private func state(for index: Int) -> StepState {
        guard let currentIndex else { return .pending }
        if index < currentIndex { return .done }
        if index == currentIndex { return .active }
        return .pending
    }

    private func stepRow(index: Int, label: String) -> some View {
        let state = state(for: index)
        return HStack(alignment: .top, spacing: 12) {
            stepIcon(state)
            VStack(alignment: .leading, spacing: 6) {
                Text(title(for: label))
                    .font(.body)
                    .fontWeight(state == .active ? .semibold : .regular)
                    .foregroundStyle(state == .pending ? .secondary : .primary)
                if state == .active {
                    activeStepDetail
                }
            }
        }
    }

    @ViewBuilder
    private func stepIcon(_ state: StepState) -> some View {
        ZStack {
            switch state {
            case .done:
                Circle().fill(Color.accentColor)
                Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
            case .active:
                PulsingDot()
            case .pending:
                Circle().strokeBorder(Color.secondary.opacity(0.35), lineWidth: 1.5)
            }
        }
        .frame(width: 22, height: 22)
        .transition(.scale.combined(with: .opacity))
    }

    @ViewBuilder
    private var activeStepDetail: some View {
        if isStopping {
            Text("Stopping…").font(.caption).foregroundStyle(.secondary)
        } else if let fraction = job.status.fraction {
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: fraction).frame(maxWidth: 260)
                Text("\(Int(fraction * 100))%")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.primary)
                    .animation(.easeInOut(duration: 0.2), value: fraction)
            }
        } else {
            ProgressView().progressViewStyle(.linear).frame(maxWidth: 260)
        }
    }

    @ViewBuilder
    private var trailingBanner: some View {
        switch job.status {
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.red)
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        case .cancelled:
            Label("Stopped before finishing", systemImage: "stop.circle")
                .font(.callout)
                .foregroundStyle(.secondary)
        default:
            VStack(alignment: .leading, spacing: 10) {
                Text("TRANSCRIPT")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .tracking(0.5)
                SkeletonLines()
            }
        }
    }
}

/// A small pulsing dot marking the currently-active step.
private struct PulsingDot: View {
    @State private var pulsing = false

    var body: some View {
        ZStack {
            Circle()
                .fill(Color.accentColor.opacity(0.3))
                .scaleEffect(pulsing ? 1.8 : 1.0)
                .opacity(pulsing ? 0 : 1)
            Circle()
                .fill(Color.accentColor)
                .frame(width: 9, height: 9)
        }
        .onAppear {
            withAnimation(.easeOut(duration: 1.2).repeatForever(autoreverses: false)) {
                pulsing = true
            }
        }
    }
}

/// Shimmering placeholder lines standing in for the transcript that's on its way — a visible
/// promise that content is coming, not just a spinner with nothing to anchor it to.
private struct SkeletonLines: View {
    @State private var shimmer = false
    private let widths: [CGFloat] = [0.92, 1.0, 0.68, 0.85, 0.55, 0.9, 0.74]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(widths.enumerated()), id: \.offset) { _, width in
                RoundedRectangle(cornerRadius: 5)
                    .fill(shimmerGradient)
                    .frame(height: 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .scaleEffect(x: width, y: 1, anchor: .leading)
            }
        }
        .onAppear {
            withAnimation(.linear(duration: 1.3).repeatForever(autoreverses: false)) {
                shimmer.toggle()
            }
        }
    }

    private var shimmerGradient: LinearGradient {
        LinearGradient(
            colors: [Color.secondary.opacity(0.1), Color.secondary.opacity(0.22), Color.secondary.opacity(0.1)],
            startPoint: shimmer ? .leading : .trailing,
            endPoint: shimmer ? .trailing : .leading
        )
    }
}

// MARK: - Project sheet

private struct ProjectSheet: View {
    let title: String
    @State var name: String
    @State var notes: String
    /// Where the project sits: nil == top level, else the parent it's a subproject of.
    @State var parentID: UUID?
    /// Projects it may be nested under; empty hides the picker.
    var parentChoices: [Project] = []
    let onSave: (String, String, UUID?) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.headline)
            TextField("Project name", text: $name).textFieldStyle(.roundedBorder)
            if !parentChoices.isEmpty {
                Picker("Inside", selection: $parentID) {
                    Text("None — top-level project").tag(UUID?.none)
                    Divider()
                    ForEach(parentChoices) { Text($0.name).tag(UUID?.some($0.id)) }
                }
            }
            Text("Notes (optional)").font(.caption).foregroundStyle(.secondary)
            TextEditor(text: $notes).font(.body).frame(minHeight: 80)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    let trimmed = name.trimmingCharacters(in: .whitespaces)
                    guard !trimmed.isEmpty else { return }
                    onSave(trimmed, notes, parentID)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20).frame(width: 420)
    }
}

private extension String {
    var nonEmpty: String? { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : self }
}

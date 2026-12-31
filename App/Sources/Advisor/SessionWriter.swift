import Foundation

/// Writes each session to an app-managed markdown file (transcripts + cards).
/// The Obsidian vault is never written.
@MainActor
final class SessionWriter {
    /// Resolves the storage folder, called at each `start()` (not cached at
    /// init), so a Preferences change to the session folder (issue #16) reaches
    /// the next session without an app relaunch. Injectable for tests.
    private let resolveDirectory: () -> URL
    private let store: TranscriptStore
    private var fileURL: URL?
    /// A failed first write must still create exclusively on retry.
    private var created = false
    private var started: Date?
    private var ended: Date?
    private var context = ""
    private var name = ""
    private var tags: [String] = []
    /// True between `start()` and `end()`. Gates `updateContext` so a context
    /// change arriving after stop (the toolbar clears the prompt, but
    /// `store.listening` flips asynchronously) can't blank the saved title; late
    /// post-stop rewrites for finishing cards keep the retained context.
    private var sessionActive = false
    private var pendingWrite: DispatchWorkItem?
    /// Decides how long a change waits before the write (2 s quiet, 10 s at most).
    private var debounce = WriteDebounce()
    /// Set when a live name edit (`updateName`) is staged but not yet on disk, so
    /// the next `write()` knows to refresh the Sessions browser. Cleared by that
    /// write — an ordinary content write doesn't set it, so the browser isn't
    /// reloaded on every debounced transcript flush.
    private var browserRefreshPending = false

    /// The note currently being written (set at session start). The history
    /// browser excludes this while listening so a follow-up append isn't
    /// clobbered by the live rewrite.
    var currentFileURL: URL? { fileURL }

    /// True from `start()` until `end()`: the session is still being recorded.
    var isSessionActive: Bool { sessionActive }

    init(
        store: TranscriptStore,
        resolveDirectory: @escaping () -> URL = { SessionArchive.directory }
    ) {
        self.store = store
        self.resolveDirectory = resolveDirectory
    }

    /// Start a session. `folder`, when set, files the note directly into that
    /// folder of the archive (issue #35: start a recording from a folder so it
    /// lands there) — `<root>/<folder>/…`, where `folder` can be a subfolder path
    /// such as `Work/Client A` (issue #155) — instead of the un-foldered root. An
    /// unusable path (`sanitiseFolderPath`) falls back to the root.
    func start(
        context: String = "", name: String = "", tags: [String] = [], folder: String? = nil,
        at start: Date = Date()
    ) {
        started = start
        ended = nil
        self.context = context
        self.name = name
        self.tags = tags
        sessionActive = true
        // Resolve (and create) the storage folder now rather than at init, so a
        // folder changed in Preferences since launch applies to this session. A
        // target sub-folder, when given, nests under it.
        let base = resolveDirectory()
        let directory = folder.flatMap(SessionArchive.sanitiseFolderPath)
            .map { base.appendingPathComponent($0, isDirectory: true) } ?? base
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        fileURL = directory.appendingPathComponent(SessionArchive.fileName(for: start))
        created = false
        write(choosingName: true)
        NotificationCenter.default.post(name: .advisorSessionsChanged, object: nil)
    }

    /// Update the session context mid-session (the prompt is editable while
    /// listening); persisted on the next write so the title stays current.
    /// Ignored once the session has ended — see `sessionActive`.
    func updateContext(_ text: String) {
        guard sessionActive else { return }
        context = text
    }

    /// Update the optional session name mid-session (the name field is editable
    /// while listening); persisted on the next write. Gated on `sessionActive`
    /// like `updateContext`, so the toolbar blanking the field on stop can't wipe
    /// the saved name. `inline` trims/collapses it, so the raw text is fine here.
    func updateName(_ text: String) {
        guard sessionActive else { return }
        // Flag a browser refresh so the next write tells the Sessions sidebar to
        // reload — without it the live note keeps its start-time title there.
        if text != name { browserRefreshPending = true }
        name = text
    }

    /// Rename the note this writer still owns (the live or just-finished session,
    /// whose `fileURL` it keeps until the next session starts) and write it out
    /// now. Used by the Sessions browser: a direct frontmatter write would be
    /// clobbered by a late rewrite when a research card finishes, so renaming the
    /// owned note must go through the writer. Not gated — it runs post-stop.
    func renameOwnedNote(_ text: String) {
        // As `updateName` does: when this flush fails, the next write that
        // succeeds (a late card's rewrite) tells the Sessions browser.
        if text != name { browserRefreshPending = true }
        name = text
        flush()
    }

    /// Set the tags on the note this writer owns (the live or just-finished
    /// session) and write it out now. Used by the recording toolbar and the
    /// Sessions browser: a direct frontmatter write would be clobbered by a late
    /// rewrite when a research card finishes, so tagging the owned note must go
    /// through the writer. Not gated — it also runs post-stop, like
    /// `renameOwnedNote`.
    func setOwnedNoteTags(_ tags: [String]) {
        self.tags = tags
        flush()
    }

    func end() {
        markEnded()
        write()
        NotificationCenter.default.post(name: .advisorSessionsChanged, object: nil)
        // fileURL stays set: cards finishing after stop still land in the file.
    }

    /// End the session without a write, for a caller that saves next
    /// (`AppServices.finishQuit`, through `saveFinal`).
    func markEnded() {
        ended = Date()
        sessionActive = false
    }

    /// Detach from the note this writer owns so no later `write()` can touch it.
    /// Used when the recording window closes and its shared store is cleared for
    /// reuse: the note is already flushed by `end()`, and zeroing `fileURL`/
    /// `started` makes `write()`'s guard no-op any stray rewrite — both the
    /// store-clear's change notification and the app-terminate flush — which would
    /// otherwise serialise the emptied store over the saved note. The next
    /// `start()` re-establishes them.
    func releaseNote() {
        pendingWrite?.cancel()
        debounce.written()
        fileURL = nil
        started = nil
        ended = nil
        sessionActive = false
    }

    /// True when there is something worth exporting — any transcript line, note,
    /// or card the note would hold (`Card.persisted`) — and a note file to export.
    /// Drives the toolbar's Export button enabled state.
    var hasExportContent: Bool {
        // Notes typed before Listen are content, but there's no file until the
        // session starts (issue #104).
        fileURL != nil
            && (!store.utterances.isEmpty
            || !store.notes.isEmpty
            || store.cards.contains { $0.persisted != nil })
    }

    /// Suggested save filename for an export: the on-disk note's name.
    func suggestedFilename() -> String {
        fileURL?.lastPathComponent
            ?? SessionArchive.fileName(for: started ?? store.utterances.first?.time ?? Date())
    }

    /// Copy the current session note to `dest`. Export is just sharing the
    /// transcript: the saved note and the export are byte-identical, so flush
    /// any pending debounced write first, then write atomically (read source,
    /// then replace). Issue #52: no pre-delete — a failed write leaves any
    /// existing file at `dest` intact (mirrors the Sessions browser's export).
    func export(to dest: URL) throws {
        if let error = flush() { throw error }
        guard let fileURL else { return }
        // Exporting onto the live note itself would needlessly churn a temp file.
        guard dest.standardizedFileURL != fileURL.standardizedFileURL else { return }
        let data = try Data(contentsOf: fileURL)
        try data.write(to: dest, options: .atomic)
    }

    /// Write the note now, cancelling any pending debounced write.
    @discardableResult func flush() -> Error? {
        pendingWrite?.cancel()
        return write()
    }

    /// Debounced rewrite (2 s after the last change, 10 s after the first one
    /// not yet written); call whenever utterances or cards change.
    func noteChanged() {
        pendingWrite?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.write() }
        pendingWrite = work
        let delay = debounce.delay(forChangeAt: .now)
        let seconds = Double(delay.components.seconds) + Double(delay.components.attoseconds) / 1e18
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    /// The last save before the writer lets go of its note (the close, ⌘Q).
    /// When the note cannot be written, the note goes into `recovery` under its
    /// own file name instead: the store is cleared next, so its content would
    /// be lost (code review 2026-11-29). Nil when the note was saved, or when
    /// there is no note.
    func saveFinal(recoveringInto recovery: URL) -> UnsavedNote? {
        pendingWrite?.cancel()
        guard let fileURL, let error = write(), let started, let markdown = render() else { return nil }
        let reason = error.localizedDescription
        let copy: URL
        do {
            try FileManager.default.createDirectory(at: recovery, withIntermediateDirectories: true)
            copy = try createNote(markdown, in: recovery, started: started)
        } catch {
            appLog.write("[advisor] session note recovery copy failed: \(error)")
            return UnsavedNote(note: fileURL, reason: reason, copy: nil)
        }
        appLog.write("[advisor] session note kept as a recovery copy: \(copy.path)")
        return UnsavedNote(note: fileURL, reason: reason, copy: copy)
    }

    /// The note with cards embedded inline in the conversation (the same
    /// format the window shows), or nil with no note. See `SessionMarkdown.inline`.
    private func render() -> String? {
        guard let started else { return nil }
        return SessionMarkdown.inline(
            utterances: store.utterances, cards: store.cards, notes: store.notes,
            started: started, ended: ended,
            context: context, name: name, tags: tags)
    }

    /// Claim the name in the write itself. Two sessions can have the same
    /// start second, and a recovery folder can hold notes from several folders.
    private func createNote(_ markdown: String, in directory: URL, started: Date) throws -> URL {
        let data = Data(markdown.utf8)
        var number = 1
        while true {
            let url = directory.appendingPathComponent(SessionArchive.fileName(for: started, number: number))
            do {
                try data.write(to: url, options: .withoutOverwriting)
                return url
            } catch CocoaError.fileWriteFileExists {
                number += 1
            }
        }
    }

    /// Once start publishes the live URL to the browser, retries must keep it.
    @discardableResult
    private func write(choosingName: Bool = false) -> Error? {
        debounce.written()
        guard let fileURL, let started, let md = render() else { return nil }
        do {
            if choosingName {
                self.fileURL = try createNote(md, in: fileURL.deletingLastPathComponent(), started: started)
            } else {
                try Data(md.utf8).write(to: fileURL, options: created ? .atomic : .withoutOverwriting)
            }
            created = true
        } catch {
            // Issue #51: a failed save was silently swallowed, so the live
            // transcript could stop persisting unnoticed. Surface it and bail
            // before posting .advisorSessionsChanged — posting would falsely imply
            // the on-disk note updated.
            store.status = "⚠️ session note not saved: \(error.localizedDescription)"
            appLog.write("[advisor] session note write failed: \(error)")
            return error
        }
        // A live rename only reaches the Sessions browser once the note it titles
        // is rewritten — post now that the new name is on disk, so its sidebar
        // drops the start-time title. Cleared so a later content write stays quiet.
        if browserRefreshPending {
            browserRefreshPending = false
            NotificationCenter.default.post(name: .advisorSessionsChanged, object: nil)
        }
        return nil
    }
}

/// A final save that failed: the note that it should have written, why, and
/// the recovery copy (nil when that write failed too).
struct UnsavedNote: Equatable {
    let note: URL
    let reason: String
    let copy: URL?
}

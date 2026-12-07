import Foundation
import Testing

@testable import Advisor

// Replays the traces of quint/SessionWriter.qnt on the real SessionWriter.
// The harness plays the recording window around it: the toolbar's fields and
// their handlers (TranscriptView), `startSession`, `endSession`, and the
// Sessions browser (`renameSession`, `applyTags`, and a reload at each
// `advisorSessionsChanged`). A write that the spec makes fail runs in a
// session folder without write permission. After each step, the test
// compares the writer's title, its refresh flag, the note on disk and the
// browser's name with the spec. `quint/generate-traces.sh` writes the traces
// (see quint/README.md).
//
// The test runs on the main actor with no `await`, so that no other test's
// main-thread post reaches the browser; posts from other threads are ignored.

private let traces = ItfTraces(spec: "SessionWriter")

@Test func theSessionWriterTracesExist() {
    #expect(!traces.files.isEmpty, "\(traces.noTraces)")
}

/// A title in the spec's values: 0 is the empty text, or no tags.
private struct Title: Equatable, CustomStringConvertible {
    var context = 0
    var name = 0
    var tags = 0

    var description: String { "{context: \(context), name: \(name), tags: \(tags)}" }

    var contextText: String { context == 0 ? "" : "Context \(context)" }
    var nameText: String { name == 0 ? "" : "Name \(name)" }
    var tagList: [String] { tags == 0 ? [] : ["tag\(tags)"] }

    init(context: Int = 0, name: Int = 0, tags: Int = 0) {
        (self.context, self.name, self.tags) = (context, name, tags)
    }

    /// A spec value `{ context, name, tags }`.
    init(itf value: Any) throws {
        self.init(
            context: try Itf.int(Itf.field(value, "context")),
            name: try Itf.int(Itf.field(value, "name")),
            tags: try Itf.int(Itf.field(value, "tags")))
    }

    /// The title of the texts, in the spec's values.
    init(context: String, name: String, tags: [String]) throws {
        func value(_ text: String, _ prefix: String) throws -> Int {
            if text.isEmpty { return 0 }
            guard text.hasPrefix(prefix), let n = Int(text.dropFirst(prefix.count)) else {
                throw ItfError("not a spec value: \(text)")
            }
            return n
        }
        guard tags.count <= 1 else { throw ItfError("not a spec value: \(tags)") }
        self.init(
            context: try value(context, "Context "),
            name: try value(name, "Name "),
            tags: try value(tags.first ?? "", "tag"))
    }

    /// The title in a note's frontmatter.
    init(note markdown: String) throws {
        let frontmatter = SessionArchive.frontmatter(markdown)
        try self.init(
            context: frontmatter["context"] ?? "", name: frontmatter["name"] ?? "",
            tags: SessionArchive.noteTags(markdown))
    }
}

/// The recording window around the writer, and the Sessions browser.
@MainActor
private final class Harness {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("advisor-session-writer-trace-\(UUID())")
    let store = TranscriptStore()
    /// The sessions so far; each one has its own folder.
    var sessions = 0
    private(set) var writer: SessionWriter!
    /// `sessionStart != nil`.
    var session = false
    /// The toolbar's fields.
    var fields = Title()
    /// The name that the browser shows for the live note; nil while the
    /// browser does not list it.
    var browser: Int?

    init() {
        writer = SessionWriter(store: store, resolveDirectory: { [unowned self] in folder })
    }

    /// The folder of the current session.
    var folder: URL { root.appendingPathComponent("session-\(sessions)") }

    /// The text of the live note, nil when it is not on disk.
    var note: String? {
        writer.currentFileURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    }

    /// Writes in the current session's folder succeed (`ok`) or fail.
    func allowWrites(_ ok: Bool) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.setAttributes(
            [.posixPermissions: ok ? 0o755 : 0o555], ofItemAtPath: folder.path)
    }

    /// The browser reloads from disk: it lists the live note if it is on disk.
    func reload() {
        guard let note else { return }
        browser = (try? Title(note: note))?.name
    }

    /// TranscriptView's handlers of the toolbar's fields, after a change.
    func fieldsChanged(from old: Title) {
        guard session else { return }
        if fields.context != old.context {
            writer.updateContext(fields.contextText)
            writer.noteChanged()
        }
        if fields.name != old.name {
            writer.updateName(fields.nameText)
            writer.noteChanged()
        }
        if fields.tags != old.tags {
            writer.setOwnedNoteTags(fields.tagList)
        }
    }

    /// `startSession`: a new note with the toolbar's title.
    func listen() {
        browser = nil
        writer.start(context: fields.contextText, name: fields.nameText, tags: fields.tagList)
        session = true
    }

    /// The user edits the toolbar's fields.
    func edit(_ title: Title) {
        let old = fields
        fields = title
        fieldsChanged(from: old)
    }

    /// `endSession`: `sessionStart` clears, then the fields reset.
    func endSession() {
        session = false
        edit(Title())
    }

    /// `renameSession` of the live note: the writer renames it, and the
    /// browser reloads.
    func browserRename(_ name: Int) {
        writer.renameOwnedNote(Title(name: name).nameText)
        reload()
    }

    /// `applyTags` of the live note: the writer tags it, the toolbar takes
    /// the tags (`advisorLiveTagsChanged`), and the browser reloads.
    func browserTags(_ tags: Int) {
        writer.setOwnedNoteTags(Title(tags: tags).tagList)
        if tags != fields.tags {
            var title = fields
            title.tags = tags
            edit(title)
        }
        reload()
    }

    func removeFiles() {
        for n in 0...sessions {
            let folder = root.appendingPathComponent("session-\(n)")
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        }
        try? FileManager.default.removeItem(at: root)
    }
}

/// Calls `reload` at each `advisorSessionsChanged` that the main thread posts.
@MainActor
private func observeBrowser(_ harness: Harness) -> NSObjectProtocol {
    NotificationCenter.default.addObserver(forName: .advisorSessionsChanged, object: nil, queue: nil) { _ in
        guard Thread.isMainThread else { return }
        MainActor.assumeIsolated { harness.reload() }
    }
}

@MainActor
private func expectAgrees(_ harness: Harness, _ state: ItfState, _ clue: Comment) throws {
    let writer = harness.writer!
    let w = try state.variable("w")
    #expect(writer.isSessionActive == (try Itf.bool(Itf.field(w, "active"))), clue)
    #expect((writer.currentFileURL != nil) == (try Itf.bool(Itf.field(w, "owns"))), clue)
    let held = try Title(
        context: storedProperty("context", of: writer, as: String.self),
        name: storedProperty("name", of: writer, as: String.self),
        tags: storedProperty("tags", of: writer, as: [String].self))
    #expect(held == (try Title(itf: Itf.field(w, "title"))), clue)
    #expect(
        (try storedProperty("browserRefreshPending", of: writer, as: Bool.self))
            == (try Itf.bool(Itf.field(w, "refresh"))), clue)

    let onDisk = try Itf.bool(state.variable("onDisk"))
    #expect((harness.note != nil) == onDisk, clue)
    if onDisk, let note = harness.note {
        #expect((try Title(note: note)) == (try Title(itf: state.variable("disk"))), clue)
    }
    let listed = try Itf.bool(state.variable("listed"))
    #expect((harness.browser != nil) == listed, clue)
    if listed {
        #expect(harness.browser == (try Itf.int(state.variable("browser"))), clue)
    }
}

@MainActor
@Test(arguments: traces.files)
func sessionWriterFollowsTheQuintTrace(_ file: String) throws {
    let states = try traces.states(of: file)
    let harness = Harness()
    defer { harness.removeFiles() }
    let observer = observeBrowser(harness)
    defer { NotificationCenter.default.removeObserver(observer) }
    try expectAgrees(harness, states[0], Comment(rawValue: "\(file), state 0"))

    for state in states.dropFirst() {
        let clue = Comment(rawValue: "\(file), state \(state.index), after \(state.action)")
        if state.action == "listen" { harness.sessions += 1 }
        try harness.allowWrites(try state.pickedSuccess())
        switch state.action {
        case "listen":
            harness.listen()
        case "edit":
            harness.edit(Title(
                context: try Itf.int(state.pick("c")), name: try Itf.int(state.pick("n")),
                tags: try Itf.int(state.pick("g"))))
        case "endSession":
            harness.endSession()
        case "writerEnd":
            harness.writer.end()
        case "debouncedWrite":
            harness.writer.flush()
        case "browserRename":
            harness.browserRename(try Itf.int(state.pick("n")))
        case "browserTags":
            harness.browserTags(try Itf.int(state.pick("g")))
        default:
            Issue.record("\(clue.rawValue): unknown action")
        }
        try harness.allowWrites(true)
        try expectAgrees(harness, state, clue)
    }
    try traces.recordReplay(of: file)
}

/// A rename of the live note whose write fails reaches the Sessions browser
/// with the next write that succeeds, such as a late card's rewrite
/// (quint/SessionWriter.qnt, `aFailedRenameReachesTheBrowserLaterTest`).
@MainActor
@Test func aFailedRenameReachesTheBrowserLater() throws {
    let harness = Harness()
    defer { harness.removeFiles() }
    let observer = observeBrowser(harness)
    defer { NotificationCenter.default.removeObserver(observer) }
    harness.sessions = 1
    harness.edit(Title(name: 1))
    harness.listen()
    harness.endSession()
    harness.writer.end()
    try harness.allowWrites(false)
    harness.browserRename(2)
    #expect(harness.browser == 1)
    try harness.allowWrites(true)
    harness.writer.flush()  // a late card's rewrite
    #expect(harness.browser == 2)
}

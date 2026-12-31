import Testing
import Foundation

@testable import Advisor

@Test func parsesSessionFilenameDate() {
    #expect(SessionArchive.date(from: "2026-06-18-163953.md") != nil)
    // Non-session names are rejected.
    #expect(SessionArchive.date(from: "notes.md") == nil)
    #expect(SessionArchive.date(from: "README.md") == nil)
    // Right shape, wrong extension.
    #expect(SessionArchive.date(from: "2026-06-18-163953.txt") == nil)
    // Impossible components are rejected (non-lenient parsing).
    #expect(SessionArchive.date(from: "2026-13-99-999999.md") == nil)
}

@Test func sessionFilenameKeepsLegacyLocalTimes() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .current
    let local = calendar.date(from: DateComponents(year: 2026, month: 6, day: 18, hour: 16, minute: 39, second: 53))
    let parsed = try #require(SessionArchive.date(from: "2026-06-18-163953.md"))
    #expect(parsed == local)
}

@Test func sessionFilenameUsesUTCThroughTheRepeatedHour() throws {
    let first = try #require(ISO8601DateFormatter().date(from: "2026-10-25T00:30:00Z"))
    for (date, name) in [(first, "2026-10-25-003000Z.md"), (first.addingTimeInterval(3600), "2026-10-25-013000Z.md")] {
        #expect(SessionArchive.fileName(for: date) == name)
        #expect(SessionArchive.date(from: name) == date)
    }
    for suffix in ["-1", "-02", "-copy", "-2-extra"] {
        #expect(SessionArchive.date(from: "2026-10-25-003000Z\(suffix).md") == nil)
    }
}

@MainActor
@Test func req_session_filename() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let date = try #require(ISO8601DateFormatter().date(from: "2026-10-25T00:30:00Z"))
    let writer = SessionWriter(store: TranscriptStore(), resolveDirectory: { dir })
    for name in ["First", "Second", "Third"] {
        writer.start(name: name, at: date)
        writer.end()
        writer.releaseNote()
    }
    let files = SessionArchive.list(in: dir)
    #expect(files.count == 3)
    #expect(files.allSatisfy { $0.date == date })
    for (suffix, title) in [("", "First"), ("-2", "Second"), ("-3", "Third")] {
        let url = dir.appendingPathComponent("2026-10-25-003000Z\(suffix).md")
        let note = try String(contentsOf: url, encoding: .utf8)
        #expect(SessionArchive.frontmatter(note)["name"] == title)
    }
}

@Test func listsValidSessionsNewestFirst() throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("advisor-archive-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    for name in ["2026-06-18-090000.md", "2026-06-18-170000.md", "notes.txt", "README.md"] {
        try "x".write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    let files = SessionArchive.list(in: dir)

    // Only the two well-formed session notes; notes.txt and README.md are skipped.
    #expect(files.count == 2)
    #expect(files.first?.url.lastPathComponent == "2026-06-18-170000.md") // newest first
    #expect(files.last?.url.lastPathComponent == "2026-06-18-090000.md")
}

@Test func stripsLeadingYamlFrontmatter() {
    let note = "---\nstarted: 2026-06-18T15:39:53Z\nended: 2026-06-18T15:42:24Z\n---\n\n"
        + "# Transcript\n\n- 16:40:05 hello\n"
    let body = SessionArchive.strippingFrontmatter(note)
    // The metadata block is gone (so markdown can't misread `key:`+`---` as a
    // giant setext heading) and the body starts at the transcript.
    #expect(!body.contains("started:"))
    #expect(!body.contains("ended:"))
    #expect(body.hasPrefix("# Transcript"))
    #expect(body.contains("- 16:40:05 hello"))
}

@Test func leavesContentWithoutFrontmatterUnchanged() {
    let note = "# Transcript\n\n- 16:40 hi\n"
    #expect(SessionArchive.strippingFrontmatter(note) == note)
}

@Test func settingNameInsertsAndPreservesEverythingElse() {
    let note = "---\nstarted: 2026-06-18T17:00:00Z\ncontext: Effects\n---\n\n"
        + "# Transcript\n\n- 17:00:00 hi\n\n# Follow-ups\n\n> **Q · x**\n"
    let out = SessionArchive.settingName("My talk", in: note)
    #expect(SessionArchive.frontmatter(out)["name"] == "My talk")
    #expect(SessionArchive.frontmatter(out)["context"] == "Effects") // other keys kept
    #expect(SessionArchive.strippingFrontmatter(out).hasPrefix("# Transcript"))
    #expect(out.contains("- 17:00:00 hi"))   // body kept
    #expect(out.contains("> **Q · x**"))     // follow-ups kept
}

@Test func settingNameReplacesExisting() {
    let note = "---\nname: Old\nstarted: 2026-06-18T17:00:00Z\n---\n\n# Transcript\n"
    let out = SessionArchive.settingName("New", in: note)
    #expect(SessionArchive.frontmatter(out)["name"] == "New")
    #expect(!out.contains("name: Old"))
}

@Test func settingBlankNameRemovesKey() {
    let note = "---\nname: Old\nstarted: 2026-06-18T17:00:00Z\n---\n\n# Transcript\n"
    let out = SessionArchive.settingName("   ", in: note)
    #expect(SessionArchive.frontmatter(out)["name"] == nil)
    #expect(SessionArchive.frontmatter(out)["started"] == "2026-06-18T17:00:00Z")
}

@Test func settingNameQuotesAValueThatHasAColon() {
    let note = "---\nname: Old\n---\n\n# Transcript\n"
    let out = SessionArchive.settingName("Q3: board review", in: note)
    #expect(out.contains("name: \"Q3: board review\"\n"))
    #expect(SessionArchive.frontmatter(out)["name"] == "Q3: board review")
}

@Test func settingNameAddsFrontmatterWhenAbsent() {
    let note = "# Transcript\n\n- 17:00 hi\n"
    let out = SessionArchive.settingName("Fresh", in: note)
    #expect(out.hasPrefix("---\nname: \"Fresh\"\n---\n\n"))
    #expect(SessionArchive.strippingFrontmatter(out) == note) // body untouched
}

@Test func setNameRoundTripsThroughDisk() throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("advisor-archive-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let url = dir.appendingPathComponent("2026-06-18-170000.md")
    try "---\ncontext: Effects\n---\n\n# Transcript\n\n- 17:00:00 hi\n"
        .write(to: url, atomically: true, encoding: .utf8)

    let file = try #require(SessionArchive.list(in: dir).first)
    #expect(SessionArchive.setName("Renamed", in: file))

    let parsed = SessionDetail.parse(
        contents: SessionArchive.contents(of: file), fallbackTitle: "x")
    #expect(parsed.name == "Renamed")
    #expect(parsed.title == "Renamed")
    #expect(parsed.context == "Effects") // untouched
}

@Test func deleteRemovesSessionFile() throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("advisor-archive-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let url = dir.appendingPathComponent("2026-06-18-170000.md")
    try "x".write(to: url, atomically: true, encoding: .utf8)
    let file = try #require(SessionArchive.list(in: dir).first)

    #expect(SessionArchive.delete(file))
    #expect(!FileManager.default.fileExists(atPath: url.path))
    // Deleting an already-gone file reports failure rather than throwing.
    #expect(!SessionArchive.delete(file))
}

@Test func readsContentsOfSessionFile() throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("advisor-archive-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let url = dir.appendingPathComponent("2026-06-18-170000.md")
    try "# Transcript\n\n- 17:00:00 hello\n".write(to: url, atomically: true, encoding: .utf8)

    let file = try #require(SessionArchive.list(in: dir).first)
    #expect(SessionArchive.contents(of: file).contains("hello"))
}

// MARK: - read/modify/write never resurrects a vanished note (issue #41)

@Test func readContentsReturnsNilForMissingFileButEmptyStringForRealEmpty() throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("advisor-archive-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let url = dir.appendingPathComponent("2026-06-18-170000.md")
    try "".write(to: url, atomically: true, encoding: .utf8)
    let file = try #require(SessionArchive.list(in: dir).first)

    // A genuinely empty note reads as "" — distinct from a read failure.
    #expect(SessionArchive.readContents(of: file) == "")
    #expect(SessionArchive.contents(of: file) == "")

    try FileManager.default.removeItem(at: url)
    // A missing file reads as nil, not "".
    #expect(SessionArchive.readContents(of: file) == nil)
    #expect(SessionArchive.contents(of: file) == "")
}

/// The four read-modify-write setters must abort — not recreate a stub — when
/// the note has vanished under them (issue #41: silent transcript loss).
@Test func settersDoNotResurrectADeletedNote() throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("advisor-archive-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let url = dir.appendingPathComponent("2026-06-18-170000.md")

    func withDeletedNote(_ body: (SessionFile) -> Bool) throws {
        try "---\ncontext: Effects\n---\n\n# Transcript\n\n- 17:00:00 hi\n"
            .write(to: url, atomically: true, encoding: .utf8)
        let file = try #require(SessionArchive.list(in: dir).first)
        try FileManager.default.removeItem(at: url) // vanishes before the write
        #expect(body(file) == false)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    try withDeletedNote { SessionArchive.setName("Renamed", in: $0) }
    try withDeletedNote { SessionArchive.setTags(["a", "b"], in: $0) }
    try withDeletedNote { SessionArchive.setTags([], in: $0) } // no zero-byte file
    try withDeletedNote { SessionArchive.upsertSummary("gist", to: $0) }
    try withDeletedNote {
        SessionArchive.appendFollowUp(question: "q", answer: "a", to: $0)
    }
}

// MARK: - folders (issue #25)

/// A throwaway archive holding `root`-level notes and `folders` (name → notes),
/// removed on teardown.
private func makeFolderedArchive(
    root: [String] = [], folders: [String: [String]] = [:]
) throws -> URL {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory
        .appendingPathComponent("advisor-folder-test-\(UUID().uuidString)")
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    for name in root {
        try "x".write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }
    for (folder, names) in folders {
        let sub = dir.appendingPathComponent(folder, isDirectory: true)
        try fm.createDirectory(at: sub, withIntermediateDirectories: true)
        for name in names {
            try "x".write(to: sub.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
    }
    return dir
}

@Test func listTagsEachSessionWithItsFolder() throws {
    let dir = try makeFolderedArchive(
        root: ["2026-06-18-090000.md"],
        folders: ["Work": ["2026-06-18-170000.md"]])
    defer { try? FileManager.default.removeItem(at: dir) }

    let files = SessionArchive.list(in: dir)
    #expect(files.count == 2)
    #expect(files.first { $0.url.lastPathComponent == "2026-06-18-090000.md" }?.folder == nil)
    #expect(files.first { $0.url.lastPathComponent == "2026-06-18-170000.md" }?.folder == "Work")
}

@Test func listIgnoresNonSessionFilesInsideFolders() throws {
    let dir = try makeFolderedArchive(
        folders: ["Work": ["2026-06-18-170000.md", "notes.txt", "README.md"]])
    defer { try? FileManager.default.removeItem(at: dir) }

    let files = SessionArchive.list(in: dir)
    #expect(files.count == 1)
    #expect(files.first?.folder == "Work")
}

@Test func foldersListsSubdirectoriesIncludingEmptyExcludingDotDirs() throws {
    let dir = try makeFolderedArchive(
        root: ["2026-06-18-090000.md"],
        folders: ["Work": ["2026-06-18-170000.md"], "Personal": [], ".hidden": []])
    defer { try? FileManager.default.removeItem(at: dir) }

    // Both real folders (including the empty "Personal"), case-insensitively
    // sorted; the dot-directory and the root note are excluded.
    #expect(SessionArchive.folders(in: dir) == ["Personal", "Work"])
}

@Test func sanitiseFolderNameTrimsAndRejectsUnsafe() {
    #expect(SessionArchive.sanitiseFolderName("  Work  ") == "Work")
    #expect(SessionArchive.sanitiseFolderName("") == nil)
    #expect(SessionArchive.sanitiseFolderName("   ") == nil)
    #expect(SessionArchive.sanitiseFolderName("a/b") == nil)
    #expect(SessionArchive.sanitiseFolderName("a:b") == nil)
    #expect(SessionArchive.sanitiseFolderName(".hidden") == nil)
    #expect(SessionArchive.sanitiseFolderName("..") == nil)
}

@Test func createFolderCreatesDirectoryAndIsIdempotent() throws {
    let dir = try makeFolderedArchive()
    defer { try? FileManager.default.removeItem(at: dir) }

    #expect(SessionArchive.createFolder("Work", in: dir))
    #expect(SessionArchive.folders(in: dir) == ["Work"])
    // Creating it again succeeds; an unusable name is rejected.
    #expect(SessionArchive.createFolder("Work", in: dir))
    #expect(!SessionArchive.createFolder("a/b", in: dir))
    #expect(SessionArchive.folders(in: dir) == ["Work"])
}

@Test func setFolderMovesNoteIntoSubdirAndBackToRoot() throws {
    let dir = try makeFolderedArchive(root: ["2026-06-18-170000.md"])
    defer { try? FileManager.default.removeItem(at: dir) }

    let file = try #require(SessionArchive.list(in: dir).first)
    let filed = try #require(SessionArchive.setFolder("Work", for: file, root: dir))
    #expect(filed.folder == "Work")
    #expect(SessionArchive.isSameNote(filed.url, dir.appendingPathComponent("Work/2026-06-18-170000.md")))
    // The URL as `list` names it, so the browser keeps the selection (issue #114).
    #expect(filed.url == SessionArchive.list(in: dir).first?.url)
    #expect(FileManager.default.fileExists(atPath: filed.url.path))
    #expect(!FileManager.default.fileExists(atPath: file.url.path)) // moved, not copied

    let unfiled = try #require(SessionArchive.setFolder(nil, for: filed, root: dir))
    #expect(unfiled.folder == nil)
    #expect(SessionArchive.isSameNote(unfiled.url, dir.appendingPathComponent("2026-06-18-170000.md")))
    #expect(unfiled.url == SessionArchive.list(in: dir).first?.url)
    #expect(SessionArchive.list(in: dir).first?.folder == nil)
}

@Test func setFolderNeverClobbersExistingNote() throws {
    let dir = try makeFolderedArchive(
        root: ["2026-06-18-170000.md"],
        folders: ["Work": ["2026-06-18-170000.md"]])
    defer { try? FileManager.default.removeItem(at: dir) }

    let rootFile = try #require(
        SessionArchive.list(in: dir).first { $0.folder == nil })
    // A same-named note already sits in Work → the move is refused, source kept.
    #expect(SessionArchive.setFolder("Work", for: rootFile, root: dir) == nil)
    #expect(FileManager.default.fileExists(atPath: rootFile.url.path))
}

@Test func setFolderRejectsInvalidName() throws {
    let dir = try makeFolderedArchive(root: ["2026-06-18-170000.md"])
    defer { try? FileManager.default.removeItem(at: dir) }

    let file = try #require(SessionArchive.list(in: dir).first)
    #expect(SessionArchive.setFolder("bad/../name", for: file, root: dir) == nil)
    #expect(FileManager.default.fileExists(atPath: file.url.path)) // untouched
}

@Test func renameFolderMovesDirectoryWithItsNotes() throws {
    let dir = try makeFolderedArchive(folders: ["Work": ["2026-06-18-170000.md"]])
    defer { try? FileManager.default.removeItem(at: dir) }

    #expect(SessionArchive.renameFolder(from: "Work", to: "Projects", in: dir))
    #expect(SessionArchive.folders(in: dir) == ["Projects"])
    #expect(SessionArchive.list(in: dir).first?.folder == "Projects")
}

@Test func renameFolderRejectsCollisionWithDifferentFolder() throws {
    let dir = try makeFolderedArchive(
        folders: ["Work": ["2026-06-18-170000.md"], "Personal": []])
    defer { try? FileManager.default.removeItem(at: dir) }

    #expect(!SessionArchive.renameFolder(from: "Work", to: "Personal", in: dir))
    #expect(SessionArchive.folders(in: dir) == ["Personal", "Work"]) // unchanged
}

@Test func deleteFolderUnfilesSessionsAndRemovesDirectory() throws {
    let dir = try makeFolderedArchive(folders: ["Work": ["2026-06-18-170000.md"]])
    defer { try? FileManager.default.removeItem(at: dir) }

    #expect(SessionArchive.deleteFolder("Work", in: dir))
    #expect(SessionArchive.folders(in: dir).isEmpty) // directory gone
    let files = SessionArchive.list(in: dir)
    #expect(files.count == 1) // session preserved, not deleted
    #expect(files.first?.folder == nil) // un-filed back to root
}

@Test func deleteFolderPreservesSessionThatCannotBeUnfiled() throws {
    // A same-named note already sits in root, so the folder's note can't move
    // back without clobbering it. The session must survive and the folder stay.
    let dir = try makeFolderedArchive(
        root: ["2026-06-18-170000.md"],
        folders: ["Work": ["2026-06-18-170000.md"]])
    defer { try? FileManager.default.removeItem(at: dir) }

    #expect(!SessionArchive.deleteFolder("Work", in: dir)) // not removed
    #expect(SessionArchive.folders(in: dir) == ["Work"])   // folder kept
    // Both notes still exist: the root original and the un-movable foldered one.
    let files = SessionArchive.list(in: dir)
    #expect(files.count == 2)
    #expect(files.contains { $0.folder == "Work" })
}

@Test func renameFolderRejectsUnsafeSourceName() throws {
    // Defence-in-depth (issue #62): a traversing `from` must be rejected, not
    // used to move a directory that lives outside the archive into it.
    let fm = FileManager.default
    let base = fm.temporaryDirectory
        .appendingPathComponent("advisor-folder-escape-\(UUID().uuidString)")
    let archive = base.appendingPathComponent("archive", isDirectory: true)
    let secret = base.appendingPathComponent("secret", isDirectory: true)
    try fm.createDirectory(at: archive, withIntermediateDirectories: true)
    try fm.createDirectory(at: secret, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: base) }

    #expect(!SessionArchive.renameFolder(from: "../secret", to: "Pulled", in: archive))
    #expect(fm.fileExists(atPath: secret.path))                                    // untouched
    #expect(!fm.fileExists(atPath: archive.appendingPathComponent("Pulled").path)) // nothing pulled in
}

@Test func deleteFolderRejectsUnsafeName() throws {
    // Defence-in-depth (issue #62): a traversing name must be rejected, not used
    // to un-file/remove a directory outside the archive.
    let fm = FileManager.default
    let base = fm.temporaryDirectory
        .appendingPathComponent("advisor-folder-escape-\(UUID().uuidString)")
    let archive = base.appendingPathComponent("archive", isDirectory: true)
    let secret = base.appendingPathComponent("secret", isDirectory: true)
    try fm.createDirectory(at: archive, withIntermediateDirectories: true)
    try fm.createDirectory(at: secret, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: base) }

    #expect(!SessionArchive.deleteFolder("../secret", in: archive))
    #expect(fm.fileExists(atPath: secret.path)) // external dir untouched
}

@Test func setFolderIntoCurrentFolderIsANoOp() throws {
    let dir = try makeFolderedArchive(folders: ["Work": ["2026-06-18-170000.md"]])
    defer { try? FileManager.default.removeItem(at: dir) }

    let file = try #require(SessionArchive.list(in: dir).first)
    let same = try #require(SessionArchive.setFolder("Work", for: file, root: dir))
    #expect(same.url == file.url)
    #expect(same.folder == "Work")
    #expect(FileManager.default.fileExists(atPath: file.url.path))
}

@Test func moveRelocationPreservesFolderStructure() throws {
    let source = try makeFolderedArchive(
        root: ["2026-06-18-090000.md"],
        folders: ["Work": ["2026-06-18-170000.md"]])
    let dest = FileManager.default.temporaryDirectory
        .appendingPathComponent("advisor-folder-dest-\(UUID().uuidString)")
    defer {
        try? FileManager.default.removeItem(at: source)
        try? FileManager.default.removeItem(at: dest)
    }

    let result = SessionArchive.move(from: source, to: dest)
    #expect(result == (moved: 2, skipped: 0))
    let moved = SessionArchive.list(in: dest)
    #expect(moved.first { $0.url.lastPathComponent == "2026-06-18-090000.md" }?.folder == nil)
    #expect(moved.first { $0.url.lastPathComponent == "2026-06-18-170000.md" }?.folder == "Work")
    #expect(SessionArchive.folders(in: dest) == ["Work"])
}

// MARK: - A session folder under a symlink (issue #114)

/// A throwaway archive at `<top>/real/sessions`, with a note in the root and
/// one in `Work`, and two symlinks to it: `<top>/link` to `<top>/real`, so
/// `<top>/link/sessions` goes through a symlink, and `<top>/leaf` to the
/// session folder itself. Remove `top` on teardown.
private func symlinkedArchive() throws -> (top: URL, viaParent: URL, viaLeaf: URL) {
    let fm = FileManager.default
    let top = fm.temporaryDirectory.appendingPathComponent("advisor-symlink-test-\(UUID().uuidString)")
    let real = top.appendingPathComponent("real/sessions", isDirectory: true)
    try fm.createDirectory(at: real.appendingPathComponent("Work"), withIntermediateDirectories: true)
    try "---\ntags: work\n---\n\n# Transcript\n"
        .write(to: real.appendingPathComponent("2026-06-18-090000.md"), atomically: true, encoding: .utf8)
    try "---\ntags: work\n---\n\n# Transcript\n"
        .write(to: real.appendingPathComponent("Work/2026-06-18-170000.md"), atomically: true, encoding: .utf8)
    try fm.createSymbolicLink(
        at: top.appendingPathComponent("link"), withDestinationURL: top.appendingPathComponent("real"))
    try fm.createSymbolicLink(at: top.appendingPathComponent("leaf"), withDestinationURL: real)
    return (top, top.appendingPathComponent("link/sessions", isDirectory: true),
        top.appendingPathComponent("leaf", isDirectory: true))
}

/// The writer names its note through `sessionDir`, but a row from `list` names
/// it by its resolved path. The raw and standardised URLs differ, so each
/// live-note check missed the live note; the shared comparison matches them.
@Test func aRowUnderASymlinkedSessionFolderIsTheSameNoteAsTheWritersURL() throws {
    let (top, sessions, _) = try symlinkedArchive()
    defer { try? FileManager.default.removeItem(at: top) }
    let writerURL = sessions.appendingPathComponent("Work/2026-06-18-170000.md")
    let rows = SessionArchive.list(in: sessions)
    let row = try #require(rows.first { $0.url.lastPathComponent == "2026-06-18-170000.md" })
    let other = try #require(rows.first { $0.url.lastPathComponent == "2026-06-18-090000.md" })

    #expect(row.url.standardizedFileURL != writerURL.standardizedFileURL)
    #expect(SessionArchive.isSameNote(row.url, writerURL))
    #expect(SessionArchive.isSameNote(writerURL, row.url))
    #expect(!SessionArchive.isSameNote(other.url, writerURL))
    #expect(!SessionArchive.isSameNote(row.url, nil))
    #expect(!SessionArchive.isSameNote(nil, nil))
    // A note that is not on disk yet: its folder is still resolved.
    #expect(SessionArchive.isSameNote(
        sessions.appendingPathComponent("2026-06-18-180000.md"),
        top.appendingPathComponent("real/sessions/2026-06-18-180000.md")))
}

/// A session folder that is itself a symlink lists its notes and folders.
/// `contentsOfDirectory` refuses such a folder with "Not a directory", so the
/// browser showed nothing.
@Test func listAndFoldersReadASessionFolderThatIsASymlink() throws {
    let (top, _, leaf) = try symlinkedArchive()
    defer { try? FileManager.default.removeItem(at: top) }

    let files = SessionArchive.list(in: leaf)
    #expect(files.map(\.url.lastPathComponent).sorted() == ["2026-06-18-090000.md", "2026-06-18-170000.md"])
    #expect(files.first { $0.url.lastPathComponent == "2026-06-18-170000.md" }?.folder == "Work")
    #expect(SessionArchive.folders(in: leaf) == ["Work"])
    let row = try #require(files.first { $0.folder == "Work" })
    #expect(SessionArchive.isSameNote(row.url, leaf.appendingPathComponent("Work/2026-06-18-170000.md")))
}

/// A tag rename and the storage move skip the live note under a symlinked
/// session folder too, and still change every other note.
@Test func renameTagAndMoveSkipTheLiveNoteUnderASymlinkedSessionFolder() throws {
    let (top, sessions, _) = try symlinkedArchive()
    defer { try? FileManager.default.removeItem(at: top) }
    let live = sessions.appendingPathComponent("Work/2026-06-18-170000.md")
    let other = sessions.appendingPathComponent("2026-06-18-090000.md")
    func tags(_ url: URL) throws -> [String] {
        SessionArchive.noteTags(try String(contentsOf: url, encoding: .utf8))
    }

    #expect(SessionArchive.renameTag(from: "work", to: "Project X", in: sessions, excluding: live) == 1)
    #expect(try tags(live) == ["work"])
    #expect(try tags(other) == ["Project X"])

    let dest = top.appendingPathComponent("moved", isDirectory: true)
    #expect(SessionArchive.move(from: sessions, to: dest, excluding: live) == (moved: 1, skipped: 0))
    #expect(FileManager.default.fileExists(atPath: live.path))
    #expect(SessionArchive.list(in: dest).map(\.url.lastPathComponent) == ["2026-06-18-090000.md"])
}

/// `sessionDir` is a symlink, and the open panel in Preferences gives the
/// folder it points to. That is the same folder, so there is nothing to move,
/// and Preferences switches the path. Before, the move found each note already
/// at its target, skipped them all, and kept the old path.
@Test func choosingTheTargetOfASymlinkedSessionFolderMovesNothing() throws {
    let (top, viaParent, leaf) = try symlinkedArchive()
    defer { try? FileManager.default.removeItem(at: top) }
    let real = top.appendingPathComponent("real/sessions", isDirectory: true)
    let oldDir = SessionArchive.directory(for: leaf.path)

    #expect(SessionArchive.isSameFolder(oldDir, real))
    #expect(SessionArchive.isSameFolder(viaParent, leaf))
    #expect(SessionArchive.notesToMove(from: oldDir, to: real).isEmpty)
    #expect(SessionArchive.notesToMove(from: viaParent, to: real).isEmpty)
    #expect(SessionArchive.move(from: oldDir, to: real) == (moved: 0, skipped: 0))
    #expect(SessionArchive.list(in: real).count == 2)

    // Another folder is not the same one, so both notes are offered.
    let other = top.appendingPathComponent("other", isDirectory: true)
    #expect(!SessionArchive.isSameFolder(oldDir, other))
    #expect(SessionArchive.notesToMove(from: oldDir, to: other).count == 2)
}

/// Move to Folder under a symlinked session folder returns the URL that `list`
/// gives after the move, so the browser keeps the note selected. A move into
/// the note's own folder changes nothing and does not fail.
@Test func filingANoteUnderASymlinkedSessionFolderKeepsItsListedURL() throws {
    let (top, viaParent, leaf) = try symlinkedArchive()
    defer { try? FileManager.default.removeItem(at: top) }

    for root in [viaParent, leaf] {
        let row = try #require(SessionArchive.list(in: root).first { $0.folder == nil })
        let moved = try #require(SessionArchive.setFolder("Work", for: row, root: root))
        let listed = try #require(
            SessionArchive.list(in: root).first { $0.url.lastPathComponent == row.url.lastPathComponent })
        #expect(listed.folder == "Work")
        #expect(moved.url == listed.url)

        let again = try #require(SessionArchive.setFolder("Work", for: listed, root: root))
        #expect(again.url == listed.url)
        #expect(FileManager.default.fileExists(atPath: listed.url.path))

        // A URL built from the session folder as `SessionArchive.directory`
        // resolves it, as the writer's note is, equals the listed URL.
        let built = SessionArchive.resolvedFolder(SessionArchive.directory(for: root.path))
            .appendingPathComponent("Work", isDirectory: true)
            .appendingPathComponent(row.url.lastPathComponent)
        #expect(built == listed.url)

        _ = try #require(SessionArchive.setFolder(nil, for: listed, root: root))
    }
}

/// A session folder that does not exist yet, under a symlinked parent. The
/// writer resolves it, as `SessionArchive.directory` does, before it creates
/// it. The live note's URL still equals the row that `list` gives once the
/// folder exists.
@MainActor
@Test func aSessionFolderNotYetCreatedUnderASymlinkGivesTheWriterTheListedURL() throws {
    let fm = FileManager.default
    let top = fm.temporaryDirectory.appendingPathComponent("advisor-symlink-new-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: top) }
    try fm.createDirectory(at: top.appendingPathComponent("real"), withIntermediateDirectories: true)
    try fm.createSymbolicLink(
        at: top.appendingPathComponent("link"), withDestinationURL: top.appendingPathComponent("real"))
    let sessionDir = top.appendingPathComponent("link/sessions").path
    try #require(!fm.fileExists(atPath: sessionDir))

    let writer = SessionWriter(store: TranscriptStore(), resolveDirectory: {
        SessionArchive.resolvedFolder(SessionArchive.directory(for: sessionDir))
    })
    writer.start()
    let live = try #require(writer.currentFileURL)
    let row = try #require(SessionArchive.list(in: SessionArchive.directory(for: sessionDir)).first)
    #expect(live == row.url)
    writer.releaseNote()
}

/// A folder that does not exist resolves the part of its path that does. Under
/// the `/var` symlink of the temporary folder it reads `/private/var/…`, as its
/// existing siblings do. So a note's resolved URL stays the same after its
/// folder is deleted.
@Test func aMissingFolderResolvesThePartOfItsPathThatExists() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("advisor-missing-folder-\(UUID().uuidString)")
    try fm.createDirectory(at: dir.appendingPathComponent("Work"), withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let resolvedDir = SessionArchive.resolvedFolder(dir)
    try #require(resolvedDir.path != dir.standardizedFileURL.path) // the temporary folder is under a symlink

    #expect(SessionArchive.resolvedFolder(dir.appendingPathComponent("Gone/Deeper")).path
        == resolvedDir.path + "/Gone/Deeper")

    let note = SessionArchive.resolvedFolder(dir.appendingPathComponent("Work"))
        .appendingPathComponent("2026-06-18-090000.md")
    try fm.removeItem(at: dir.appendingPathComponent("Work"))
    #expect(SessionArchive.resolvedNoteURL(note) == note)
    #expect(SessionArchive.isSameNote(note, dir.appendingPathComponent("Work/2026-06-18-090000.md")))
}

// MARK: - Folder context (issue #36)

@Test func folderContextRoundTripsAndIsInvisibleToListing() throws {
    let dir = try makeFolderedArchive(folders: ["Work": ["2026-06-18-170000.md"]])
    defer { try? FileManager.default.removeItem(at: dir) }

    #expect(SessionArchive.folderContext("Work", root: dir).isEmpty) // unset → ""
    #expect(SessionArchive.setFolderContext("  Quarterly review with Sam  ", for: "Work", root: dir))
    #expect(SessionArchive.folderContext("Work", root: dir) == "Quarterly review with Sam")
    // The hidden context file must not surface as a session or shift the folder list.
    #expect(SessionArchive.list(in: dir).count == 1)
    #expect(SessionArchive.folders(in: dir) == ["Work"])
}

@Test func setFolderContextCreatesFolderDirectory() throws {
    let dir = try makeFolderedArchive()
    defer { try? FileManager.default.removeItem(at: dir) }

    // Saving context for a folder with no directory yet creates it.
    #expect(SessionArchive.setFolderContext("Standup", for: "Daily", root: dir))
    #expect(SessionArchive.folders(in: dir) == ["Daily"])
    #expect(SessionArchive.folderContext("Daily", root: dir) == "Standup")
}

@Test func setFolderContextWithBlankRemovesFile() throws {
    let dir = try makeFolderedArchive(folders: ["Work": []])
    defer { try? FileManager.default.removeItem(at: dir) }

    #expect(SessionArchive.setFolderContext("temp", for: "Work", root: dir))
    #expect(SessionArchive.setFolderContext("   ", for: "Work", root: dir)) // clears
    #expect(SessionArchive.folderContext("Work", root: dir).isEmpty)
    let ctxURL = try #require(SessionArchive.folderContextURL("Work", root: dir))
    #expect(!FileManager.default.fileExists(atPath: ctxURL.path))
}

@Test func setFolderContextRejectsUnsafeName() throws {
    let dir = try makeFolderedArchive()
    defer { try? FileManager.default.removeItem(at: dir) }

    #expect(!SessionArchive.setFolderContext("x", for: "a/../b", root: dir))
    #expect(SessionArchive.folderContextURL("a/../b", root: dir) == nil)
    #expect(SessionArchive.folderContext("a/../b", root: dir).isEmpty)
}

@Test func renameFolderCarriesContext() throws {
    let dir = try makeFolderedArchive(folders: ["Work": []])
    defer { try? FileManager.default.removeItem(at: dir) }

    #expect(SessionArchive.setFolderContext("Roadmap chats", for: "Work", root: dir))
    #expect(SessionArchive.renameFolder(from: "Work", to: "Projects", in: dir))
    #expect(SessionArchive.folderContext("Projects", root: dir) == "Roadmap chats")
    #expect(SessionArchive.folderContext("Work", root: dir).isEmpty)
}

@Test func deleteFolderRemovesContextFileAndDirectory() throws {
    let dir = try makeFolderedArchive(folders: ["Work": ["2026-06-18-170000.md"]])
    defer { try? FileManager.default.removeItem(at: dir) }

    #expect(SessionArchive.setFolderContext("Notes", for: "Work", root: dir))
    // The lingering hidden context file must not block the empty-folder removal.
    #expect(SessionArchive.deleteFolder("Work", in: dir))
    #expect(SessionArchive.folders(in: dir).isEmpty)
    #expect(SessionArchive.list(in: dir).first?.folder == nil) // session un-filed, kept
}

@Test func deleteFolderPreservesContextWhenDeletionAborts() throws {
    // A same-named note in root blocks un-filing, so the folder is kept; its
    // context must survive too rather than being destroyed by a no-op delete.
    let dir = try makeFolderedArchive(
        root: ["2026-06-18-170000.md"],
        folders: ["Work": ["2026-06-18-170000.md"]])
    defer { try? FileManager.default.removeItem(at: dir) }
    #expect(SessionArchive.setFolderContext("Keep me", for: "Work", root: dir))

    #expect(!SessionArchive.deleteFolder("Work", in: dir)) // aborted, folder kept
    #expect(SessionArchive.folders(in: dir) == ["Work"])
    #expect(SessionArchive.folderContext("Work", root: dir) == "Keep me") // not destroyed
}

@Test func moveCarriesFolderContext() throws {
    let source = try makeFolderedArchive(folders: ["Work": ["2026-06-18-170000.md"]])
    let dest = FileManager.default.temporaryDirectory
        .appendingPathComponent("advisor-folder-ctx-dest-\(UUID().uuidString)")
    defer {
        try? FileManager.default.removeItem(at: source)
        try? FileManager.default.removeItem(at: dest)
    }
    #expect(SessionArchive.setFolderContext("Carried over", for: "Work", root: source))

    _ = SessionArchive.move(from: source, to: dest)
    #expect(SessionArchive.folderContext("Work", root: dest) == "Carried over")
}

// MARK: - Folder tags (issue #76)

@Test func folderTagsRoundTripAndAreInvisibleToListing() throws {
    let dir = try makeFolderedArchive(folders: ["Work": ["2026-06-18-170000.md"]])
    defer { try? FileManager.default.removeItem(at: dir) }

    #expect(SessionArchive.folderTags("Work", root: dir).isEmpty)
    #expect(SessionArchive.setFolderTags(
        [" Work ", "urgent", "work", "a,b\nc"], for: "Work", root: dir))
    #expect(SessionArchive.folderTags("Work", root: dir) == ["Work", "urgent", "a b c"])
    #expect(SessionArchive.list(in: dir).count == 1)
    #expect(SessionArchive.folders(in: dir) == ["Work"])
}

@Test func setFolderTagsWithEmptyListRemovesFile() throws {
    let dir = try makeFolderedArchive(folders: ["Work": []])
    defer { try? FileManager.default.removeItem(at: dir) }

    #expect(SessionArchive.setFolderTags(["work"], for: "Work", root: dir))
    #expect(SessionArchive.setFolderTags([], for: "Work", root: dir))
    #expect(SessionArchive.folderTags("Work", root: dir).isEmpty)
    let tagsURL = try #require(SessionArchive.folderTagsURL("Work", root: dir))
    #expect(!FileManager.default.fileExists(atPath: tagsURL.path))
}

@Test func setFolderTagsRejectsUnsafeName() throws {
    let dir = try makeFolderedArchive()
    defer { try? FileManager.default.removeItem(at: dir) }

    #expect(!SessionArchive.setFolderTags(["work"], for: "a/../b", root: dir))
    #expect(SessionArchive.folderTagsURL("a/../b", root: dir) == nil)
    #expect(SessionArchive.folderTags("a/../b", root: dir).isEmpty)
}

@Test func setFolderTagsReportsWriteFailure() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("advisor-folder-tags-blocked-\(UUID().uuidString)")
    try "not a directory".write(to: root, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: root) }

    #expect(!SessionArchive.setFolderTags(["work"], for: "Team", root: root))
}

@Test func renameFolderCarriesTags() throws {
    let dir = try makeFolderedArchive(folders: ["Work": []])
    defer { try? FileManager.default.removeItem(at: dir) }

    #expect(SessionArchive.setFolderTags(["work", "urgent"], for: "Work", root: dir))
    #expect(SessionArchive.renameFolder(from: "Work", to: "Projects", in: dir))
    #expect(SessionArchive.folderTags("Projects", root: dir) == ["work", "urgent"])
    #expect(SessionArchive.folderTags("Work", root: dir).isEmpty)
}

@Test func deleteFolderRemovesTagsFileAndDirectory() throws {
    let dir = try makeFolderedArchive(folders: ["Work": ["2026-06-18-170000.md"]])
    defer { try? FileManager.default.removeItem(at: dir) }

    #expect(SessionArchive.setFolderTags(["work"], for: "Work", root: dir))
    #expect(SessionArchive.deleteFolder("Work", in: dir))
    #expect(SessionArchive.folders(in: dir).isEmpty)
    #expect(SessionArchive.list(in: dir).first?.folder == nil)
}

@Test func deleteFolderPreservesTagsWhenDeletionAborts() throws {
    let dir = try makeFolderedArchive(
        root: ["2026-06-18-170000.md"],
        folders: ["Work": ["2026-06-18-170000.md"]])
    defer { try? FileManager.default.removeItem(at: dir) }
    #expect(SessionArchive.setFolderTags(["keep-me"], for: "Work", root: dir))

    #expect(!SessionArchive.deleteFolder("Work", in: dir))
    #expect(SessionArchive.folderTags("Work", root: dir) == ["keep-me"])
}

@Test func moveCarriesFolderTags() throws {
    let source = try makeFolderedArchive(folders: ["Work": ["2026-06-18-170000.md"]])
    let dest = FileManager.default.temporaryDirectory
        .appendingPathComponent("advisor-folder-tags-dest-\(UUID().uuidString)")
    defer {
        try? FileManager.default.removeItem(at: source)
        try? FileManager.default.removeItem(at: dest)
    }
    #expect(SessionArchive.setFolderTags(["work", "urgent"], for: "Work", root: source))

    _ = SessionArchive.move(from: source, to: dest)
    #expect(SessionArchive.folderTags("Work", root: dest) == ["work", "urgent"])
}

@MainActor
@Test func folderRecordingDefaultsSeedTheWriterOnlyBeforeStart() throws {
    let dir = try makeFolderedArchive(folders: ["Work": []])
    defer { try? FileManager.default.removeItem(at: dir) }
    #expect(SessionArchive.setFolderContext("Team sync", for: "Work", root: dir))
    #expect(SessionArchive.setFolderTags(
        ["work", "deleted", "urgent"], for: "Work", root: dir))

    let library = [
        SavedTag(name: "work", colorHex: "0x000000"),
        SavedTag(name: "urgent", colorHex: "0x000000"),
    ]
    var draft = RecordingDraft(context: "manual", tags: ["manual"])
    let seeded = draft.seedFromFolder(
        pendingFolder: "Work", sessionActive: false,
        library: library, root: dir)
    #expect(seeded)
    #expect(draft == RecordingDraft(context: "Team sync", tags: ["work", "urgent"]))

    let writer = SessionWriter(store: TranscriptStore(), resolveDirectory: { dir })
    writer.start(context: draft.context, tags: draft.tags, folder: "Work")
    writer.flush()
    let note = try #require(SessionArchive.list(in: dir).first)
    let detail = SessionDetail.parse(
        contents: SessionArchive.contents(of: note), fallbackTitle: "x")
    #expect(detail.context == "Team sync")
    #expect(detail.tags == ["work", "urgent"])

    var unchanged = RecordingDraft(context: "manual", tags: ["manual"])
    let noFolder = unchanged.seedFromFolder(
        pendingFolder: nil, sessionActive: false, library: library, root: dir)
    let alreadyActive = unchanged.seedFromFolder(
        pendingFolder: "Work", sessionActive: true, library: library, root: dir)
    #expect(!noFolder)
    #expect(!alreadyActive)
    #expect(unchanged == RecordingDraft(context: "manual", tags: ["manual"]))
}

@Test func recordingDraftDropsDeletedTagsBeforeSessionStart() {
    var draft = RecordingDraft(context: "Team sync", tags: ["work", "deleted", "urgent"])
    draft.retainKnownTags(in: [
        SavedTag(name: "work", colorHex: "0x000000"),
        SavedTag(name: "urgent", colorHex: "0x000000"),
    ])

    #expect(draft == RecordingDraft(context: "Team sync", tags: ["work", "urgent"]))
}

@Test func aMovedNoteIsFoundAgainByItsFileName() throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("advisor-archive-test-\(UUID().uuidString)")
    let folder = dir.appendingPathComponent("Work")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let name = "2026-06-18-090000.md"
    let date = try #require(SessionArchive.date(from: name))
    let original = SessionFile(url: dir.appendingPathComponent(name), date: date, folder: nil)
    try "x".write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8)

    let moved = SessionArchive.relocated(original, in: dir)
    #expect(moved?.folder == "Work")
    #expect(moved?.url.lastPathComponent == name)
    try FileManager.default.removeItem(at: folder.appendingPathComponent(name))
    #expect(SessionArchive.relocated(original, in: dir) == nil)
}

/// An Ask answer or a Summary for a saved note still lands if the note is filed
/// into a folder while it is being produced (code review 2026-10-06): the save
/// follows the note to where it is now, and never recreates it at the old path.
@Test func req_saved_note_moved_save() throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("advisor-archive-test-\(UUID().uuidString)")
    let folder = dir.appendingPathComponent("Work")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let name = "2026-06-18-090000.md"
    let date = try #require(SessionArchive.date(from: name))
    let original = SessionFile(url: dir.appendingPathComponent(name), date: date, folder: nil)
    let moved = folder.appendingPathComponent(name)
    // Asked at the top level; filed into Work before the answer arrived.
    try "---\ncontext: Effects\n---\n\n# Transcript\n\n- 17:00:00 hi\n"
        .write(to: moved, atomically: true, encoding: .utf8)

    #expect(SessionArchive.save(to: original, in: dir) {
        SessionArchive.appendFollowUp(question: "Who owns it?", answer: "Priya.", to: $0)
    })
    #expect(SessionArchive.save(to: original, in: dir) { SessionArchive.upsertSummary("We agreed.", to: $0) })

    let saved = try String(contentsOf: moved, encoding: .utf8)
    #expect(saved.contains("Priya."))
    #expect(saved.contains("We agreed."))
    #expect(!FileManager.default.fileExists(atPath: original.url.path))

    // Deleted rather than moved: nothing to follow, and nothing recreated.
    try FileManager.default.removeItem(at: moved)
    #expect(!SessionArchive.save(to: original, in: dir) { SessionArchive.upsertSummary("x", to: $0) })
    #expect(!FileManager.default.fileExists(atPath: original.url.path))
    #expect(!FileManager.default.fileExists(atPath: moved.path))
}

/// A save the note itself declines (it is still there; the edit no longer
/// applies) fails once — it is not retried somewhere else.
@Test func aDeclinedSaveOnANoteThatIsStillThereIsNotRetried() throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("advisor-archive-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let name = "2026-06-18-090000.md"
    let file = SessionFile(url: dir.appendingPathComponent(name), date: try #require(SessionArchive.date(from: name)), folder: nil)
    try "x".write(to: file.url, atomically: true, encoding: .utf8)

    var attempts: [URL] = []
    #expect(!SessionArchive.save(to: file, in: dir) { attempts.append($0.url); return false })
    #expect(attempts == [file.url])
}

import Foundation
import Testing

@testable import Advisor

// A final save that fails at the close (code review 2026-11-29): the store is
// cleared next, so the content would be lost. The writer keeps a recovery copy,
// and a window close reports it; ⌘Q only logs it, as no alert can outlive the exit.

/// A session folder and a recovery folder under one temporary root.
private struct Folders {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("advisor-unsaved-\(UUID())")
    var sessions: URL { root.appendingPathComponent("sessions", isDirectory: true) }
    var recovery: URL { root.appendingPathComponent("Recovered", isDirectory: true) }

    /// Put a file where the session folder was, so that every save fails, as
    /// when the folder's volume goes away.
    func breakSessions() throws {
        try FileManager.default.removeItem(at: sessions)
        try Data().write(to: sessions)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

private let line = "Said before the volume went away"

@MainActor
private func say(_ store: TranscriptStore) {
    store.utterances = [Utterance(time: Date(), source: .them, text: line, latencyMs: 0)]
}

@MainActor
@Test func req_close_save_recovery() throws {
    let folders = Folders()
    defer { folders.remove() }
    let store = TranscriptStore()
    let writer = SessionWriter(store: store, resolveDirectory: { folders.sessions })
    writer.start()
    let note = try #require(writer.currentFileURL)
    say(store)
    try folders.breakSessions()

    let unsaved = try #require(writer.saveFinal(recoveringInto: folders.recovery))

    #expect(unsaved.note == note)
    #expect(!unsaved.reason.isEmpty)
    let copy = try #require(unsaved.copy)
    #expect(copy == folders.recovery.appendingPathComponent(note.lastPathComponent))
    #expect(try String(contentsOf: copy, encoding: .utf8).contains(line))
}

@MainActor
@Test func sessionNameCollisionAfterFailedStartKeepsBothNotesAndEarlierRecovery() throws {
    let folders = Folders()
    defer { folders.remove() }
    let fm = FileManager.default
    try fm.createDirectory(at: folders.recovery, withIntermediateDirectories: true)
    try Data().write(to: folders.sessions)
    let store = TranscriptStore()
    let writer = SessionWriter(store: store, resolveDirectory: { folders.sessions })
    writer.start()
    say(store)
    let note = try #require(writer.currentFileURL)
    try fm.removeItem(at: folders.sessions)
    try fm.createDirectory(at: folders.sessions, withIntermediateDirectories: true)
    let older = folders.recovery.appendingPathComponent(note.lastPathComponent)
    for url in [note, older] {
        try "Existing note".write(to: url, atomically: true, encoding: .utf8)
    }

    let export = folders.root.appendingPathComponent("export.md")
    #expect(throws: Error.self) { try writer.export(to: export) }
    #expect(!fm.fileExists(atPath: export.path))
    let copy = try #require(writer.saveFinal(recoveringInto: folders.recovery)?.copy)
    #expect(try String(contentsOf: copy, encoding: .utf8).contains(line))
    for url in [note, older] {
        #expect(try String(contentsOf: url, encoding: .utf8) == "Existing note")
    }
}

@MainActor
@Test func aSavedNoteKeepsNoRecoveryCopy() throws {
    let folders = Folders()
    defer { folders.remove() }
    let store = TranscriptStore()
    let writer = SessionWriter(store: store, resolveDirectory: { folders.sessions })
    writer.start()
    let note = try #require(writer.currentFileURL)
    say(store)

    #expect(writer.saveFinal(recoveringInto: folders.recovery) == nil)
    #expect(try String(contentsOf: note, encoding: .utf8).contains(line))
    #expect(!FileManager.default.fileExists(atPath: folders.recovery.path))
}

@MainActor
@Test func aRecoveryCopyThatFailsTooIsReported() throws {
    let folders = Folders()
    defer { folders.remove() }
    let store = TranscriptStore()
    let writer = SessionWriter(store: store, resolveDirectory: { folders.sessions })
    writer.start()
    say(store)
    try folders.breakSessions()

    // The recovery folder is under the broken session folder, so it fails too.
    let unsaved = try #require(writer.saveFinal(recoveringInto: folders.sessions.appendingPathComponent("Recovered")))

    #expect(unsaved.copy == nil)
}

@MainActor
@Test func req_close_save_recovery_report() async throws {
    let folders = Folders()
    defer { folders.remove() }
    var reported: [UnsavedNote] = []
    let services = AppServices(
        resolveDirectory: { folders.sessions }, recoveryDirectory: folders.recovery,
        reportUnsaved: { reported.append($0) })
    services.writer.start()
    say(services.store)
    try folders.breakSessions()

    await services.releaseRecording().value

    #expect(reported.count == 1)
    let copy = try #require(reported.first?.copy)
    #expect(try String(contentsOf: copy, encoding: .utf8).contains(line))
    #expect(services.store.utterances.isEmpty)
    #expect(services.writer.currentFileURL == nil)
}

/// ⌘Q: the close inside `shutdown` keeps the copy and reports nothing, and so
/// does `finishQuit` when `shutdown` was cut off at its deadline.
@MainActor
@Test func quitKeepsARecoveryCopyAndReportsNothing() async throws {
    for cutOff in [false, true] {
        let folders = Folders()
        defer { folders.remove() }
        var reported: [UnsavedNote] = []
        let services = AppServices(
            resolveDirectory: { folders.sessions }, recoveryDirectory: folders.recovery,
            reportUnsaved: { reported.append($0) })
        services.writer.start()
        let name = try #require(services.writer.currentFileURL?.lastPathComponent)
        say(services.store)
        try folders.breakSessions()

        if !cutOff { await services.shutdown()?.value }
        services.finishQuit()

        #expect(reported.isEmpty, "cut off: \(cutOff)")
        let copy = try String(contentsOf: folders.recovery.appendingPathComponent(name), encoding: .utf8)
        #expect(copy.contains(line), "cut off: \(cutOff)")
        // One save, after the session is marked ended, so the copy has the end time.
        #expect(copy.split(separator: "\n").contains { $0.hasPrefix("ended:") }, "cut off: \(cutOff)")
    }
}

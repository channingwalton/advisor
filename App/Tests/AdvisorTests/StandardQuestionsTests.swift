import Foundation
import Testing

@testable import Advisor

// The standard questions of the Ask popover (issue #173).

private func decode(_ json: String) throws -> AdvisorConfig {
    try JSONDecoder().decode(AdvisorConfig.self, from: Data(json.utf8))
}

@Test func aConfigWithNoStandardQuestionsKeyHasTheBuiltInOnes() throws {
    #expect(try decode("{}").standardQuestions == StandardQuestions.builtIn)
    #expect(
        StandardQuestions.builtIn.map(\.text) == [
            "What did I miss in the last 2 minutes?", "What question can I ask?",
        ])
}

/// A user who deletes every question must not get the built-in ones back.
@Test func anEmptyListOfStandardQuestionsStaysEmpty() throws {
    #expect(try decode(#"{"standardQuestions":[]}"#).standardQuestions.isEmpty)
}

/// A reader keeps the default for a value that does not decode, and drops only
/// the bad entry of a list.
@Test func aReaderToleratesBadStandardQuestions() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: file) }

    try Data(#"{"standardQuestions":"none"}"#.utf8).write(to: file)
    let notAList = AdvisorConfig.loadNamingSkipped(from: file)
    #expect(notAList.config.standardQuestions == StandardQuestions.builtIn)
    #expect(notAList.skipped == ["standardQuestions"])

    let good = StandardQuestion(text: "Who owns this?")
    try Data(#"{"standardQuestions":[{"text":5},{"id":"\#(good.id)","text":"Who owns this?"}]}"#.utf8).write(to: file)
    #expect(AdvisorConfig.load(from: file).standardQuestions == [good])
}

@Test func upsertingAStandardQuestionAddsOrEditsInPlace() {
    let first = StandardQuestion(text: "One?")
    let second = StandardQuestion(text: "Two?")
    let added = StandardQuestions.upserting([first], StandardQuestion(id: second.id, text: "  Two? \n"))
    #expect(added == [first, second])
    let edited = StandardQuestions.upserting(added, StandardQuestion(id: first.id, text: "Uno?"))
    #expect(edited == [StandardQuestion(id: first.id, text: "Uno?"), second])
}

@Test func upsertingABlankStandardQuestionChangesNothing() {
    let only = [StandardQuestion(text: "One?")]
    #expect(StandardQuestions.upserting(only, StandardQuestion(id: only[0].id, text: " \n")) == only)
}

@Test func removingAStandardQuestionDropsOnlyThatOne() {
    let keep = StandardQuestion(text: "Keep?")
    let drop = StandardQuestion(text: "Drop?")
    #expect(StandardQuestions.removing([keep, drop], id: drop.id) == [keep])
}

/// A long question, or one with several lines, still fits one menu line.
@Test func aMenuTitleIsOneShortLine() {
    #expect(StandardQuestion(text: "What question can I ask?").menuTitle == "What question can I ask?")
    #expect(StandardQuestion(text: "List:\n  the owners\nthe dates").menuTitle == "List: the owners the dates")
    let long = StandardQuestion(text: String(repeating: "word ", count: 40)).menuTitle
    #expect(long.count <= 60)
    #expect(long.hasSuffix("…"))
}

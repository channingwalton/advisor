import Foundation

/// A question that the Ask popover offers in its menu (issue #173). App-side
/// only data in config.json: the sidecar receives only the question asked.
struct StandardQuestion: Codable, Equatable, Identifiable {
    var id: UUID
    var text: String

    init(id: UUID = UUID(), text: String) {
        self.id = id
        self.text = text
    }

    /// The question as one menu line: a menu does not wrap or shorten a title.
    var menuTitle: String {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.count <= 60 ? line : line.prefix(59) + "…"
    }
}

/// The built-in questions, and pure operations over the user's list.
enum StandardQuestions {
    /// The list until the user changes it. Stored, so that each default config
    /// has the same ids and two of them are equal.
    static let builtIn = [
        StandardQuestion(text: "What did I miss in the last 2 minutes?"),
        StandardQuestion(text: "What question can I ask?"),
    ]

    /// Replace the question with the draft's id in place, or add the draft at
    /// the end. The text is trimmed; a blank one leaves the list unchanged.
    static func upserting(_ questions: [StandardQuestion], _ draft: StandardQuestion) -> [StandardQuestion] {
        let text = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return questions }
        let entry = StandardQuestion(id: draft.id, text: text)
        guard let i = questions.firstIndex(where: { $0.id == draft.id }) else { return questions + [entry] }
        var result = questions
        result[i] = entry
        return result
    }

    /// Remove the question with the given id (no-op if absent).
    static func removing(_ questions: [StandardQuestion], id: UUID) -> [StandardQuestion] {
        questions.filter { $0.id != id }
    }
}

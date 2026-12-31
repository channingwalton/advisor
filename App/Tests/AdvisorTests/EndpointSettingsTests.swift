import Foundation
import Testing
@testable import Advisor

@MainActor
@Test func req_generic_settings_aKeyFieldStoresChangesAndRemovesItsKey() {
    var item: String?
    var refuses = false
    let entry = KeyEntry(read: { item }, write: { value in
        if refuses { return false }
        item = value.isEmpty ? nil : value
        return true
    })
    entry.load()
    #expect(entry.editing)

    entry.draft = " key-one "
    #expect(entry.save())
    #expect(item == "key-one" && entry.stored == "key-one" && entry.draft.isEmpty && !entry.editing)

    // An empty text cancels the edit and keeps the key (issue #53).
    entry.edit()
    #expect(entry.save())
    #expect(item == "key-one" && !entry.editing)

    refuses = true
    entry.edit()
    entry.draft = "key-two"
    #expect(!entry.save())
    #expect(entry.failed && entry.draft == "key-two" && item == "key-one")

    refuses = false
    entry.remove()
    #expect(item == nil && entry.editing && !entry.failed)
}

@Test func req_generic_settings_theServerSettingsHaveNoDefaultAndRoundTrip() throws {
    let empty = try JSONDecoder().decode(AdvisorConfig.self, from: Data("{}".utf8))
    #expect(empty.endpointUrl.isEmpty && empty.endpointModel.isEmpty && !empty.webSearch)
    var c = AdvisorConfig()
    (c.provider, c.endpointUrl, c.endpointModel, c.webSearch) = (AgentProvider.openAICompatible, "http://a/v1", "m", true)
    #expect(try JSONDecoder().decode(AdvisorConfig.self, from: JSONEncoder().encode(c)) == c)
}

@Test func req_generic_settings_aTestWithNoReportIsAFailure() {
    #expect(!EndpointTest.report(from: Data()).ok)
    #expect(EndpointTest.report(from: Data(#"{"ok":true,"message":"m"}"#.utf8)) == EndpointReport(ok: true, message: "m"))
}

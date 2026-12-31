import Foundation
import Testing
@testable import Advisor

@MainActor
@Test func req_generic_settings_aKeyFieldStoresChangesAndRemovesItsKey() {
    var item: String?
    var refuses = false
    let entry = KeyEntry(.exa, read: { _ in item }, write: { _, value in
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

/// A key belongs to one server address: another address shows no key, and
/// takes no text that was typed for the old one.
@MainActor
@Test func req_generic_keys_aKeyFieldFollowsTheServerAddress() {
    let (a, b) = (Keychain.Key.endpoint(origin: "https://a.example"), Keychain.Key.endpoint(origin: "http://b.example:8080"))
    #expect(a.account != b.account)
    var items = [a: "key-a"]
    let entry = KeyEntry(read: { items[$0] }, write: { items[$0] = $1; return true })
    entry.use(a)
    #expect(entry.stored == "key-a")
    entry.edit()
    entry.draft = "typed for a"
    entry.use(b)
    #expect(entry.stored.isEmpty && entry.draft.isEmpty && entry.editing)
    entry.draft = "key-b"
    #expect(entry.save())
    #expect(items == [a: "key-a", b: "key-b"])
    entry.use(nil)
    entry.draft = "no address"
    #expect(!entry.save())
    #expect(items.count == 2)
}

@Test(arguments: [
    (" HTTPS://API.Example.com:443/v1 ", "https://api.example.com"),
    ("http://localhost:8080/v1", "http://localhost:8080"),
    ("http://localhost:80", "http://localhost"),
    ("https://a.example:80/v1", "https://a.example:80"),
    ("http://[::1]:8080/v1", "http://[::1]:8080"),
    ("https://a.example.evil/v1", "https://a.example.evil"),
    ("", nil), ("localhost:8080", nil), ("ftp://a.example", nil), ("http://", nil), ("https://me:pw@a.example/v1", nil),
] as [(String, String?)])
func req_generic_keys_anOriginIsSchemeHostAndPort(url: String, origin: String?) {
    #expect(EndpointOrigin.of(url) == origin)
}

/// A result that comes after a change of the settings or of a key is not shown.
@MainActor
@Test func req_generic_settings_aLateResultIsDropped() async {
    let good = EndpointReport(ok: true, message: "m")
    let start = EndpointTester.Subject(settings: AdvisorConfig(), endpointKey: "one", exaKey: "x")
    for change in [{ $0.endpointKey = "two" }, { $0.exaKey = "" }, { $0.settings.endpointModel = "m" }]
        as [(inout EndpointTester.Subject) -> Void] {
        let tester = EndpointTester()
        var subject = start
        await tester.run({ subject }) { _ in
            change(&subject)
            tester.changed()
            return good
        }
        #expect(tester.report == nil && !tester.testing)
        await tester.run({ subject }) { _ in good }
        #expect(tester.report == good)
        tester.changed()
        #expect(tester.report == nil)
    }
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

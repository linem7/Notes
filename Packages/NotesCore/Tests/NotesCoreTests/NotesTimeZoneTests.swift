import Foundation
import Testing
@testable import NotesCore

struct NotesTimeZoneTests {
    @Test func defaultsToBeijingAndRestoresChosenRegion() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(NotesTimeZone.stored(in: defaults).identifier == "Asia/Shanghai")
        defaults.set("Invalid/City", forKey: NotesTimeZone.key)
        #expect(NotesTimeZone.stored(in: defaults).identifier == "Asia/Shanghai")
        NotesTimeZone.select(try #require(TimeZone(identifier: "America/Los_Angeles")), in: defaults)
        let reopened = try #require(UserDefaults(suiteName: suite))
        #expect(NotesTimeZone.stored(in: reopened).identifier == "America/Los_Angeles")
    }
}

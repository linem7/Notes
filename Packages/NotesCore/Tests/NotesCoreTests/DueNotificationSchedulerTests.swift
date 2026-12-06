import Foundation
import Testing
import UserNotifications
@testable import NotesCore

@MainActor
struct DueNotificationSchedulerTests {
    private let day = "2040-06-15"
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return calendar
    }()

    @Test func quickAddSavesTheDisplayedBeijingMinuteAndSchedulesThatInstant() async throws {
        let start = try Date("2040-12-10T06:26:23Z", strategy: .iso8601)
        let fixture = try StoreFixture(.inMemory)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let center = NotificationCenterStub()
        let scheduler = DueNotificationScheduler(
            center: center, calendar: NotesTimeZone.calendar(in: NotesTimeZone.beijing), now: { start }
        )
        scheduler.start(store: fixture.store)
        let model = StubModel(.fragments([#"{"notes":[{"title":"Call","relativeMinutes":1}]}"#]))
        let quickAdd = QuickAddStore(
            organizer: ModelDraftOrganizer(organizer: Organizer(client: model)) {
                OrganizeConfiguration(connection: .deepSeek(), modelID: "test", apiKey: "test")
            },
            saver: ResolvingQuickAddSaver(files: fixture.files) { fixture.store },
            makeIntake: { FakeIntake() }, timeZone: { NotesTimeZone.beijing }, now: { start }
        )
        quickAdd.inputText = "1 分钟后提醒我打电话"
        quickAdd.organize()
        try await waitUntil { quickAdd.phase == .drafts }
        #expect(model.calls.first?.system.contains("14:26, time zone Asia/Shanghai") == true)
        let due = DueDate(day: "2040-12-10", time: "14:27")
        #expect(quickAdd.drafts.first?.due == due)
        await quickAdd.save()
        #expect(try await fixture.store.allNotes().first?.note.due == due)
        try await waitUntil { center.pending.count == 1 }
        let expected = try Date("2040-12-10T06:27:00Z", strategy: .iso8601)
        #expect(fireDate(center.pending.values.first) == expected)
    }

    @Test func switchingRegionReplacesFutureRequestsAndRemovesPastOnes() async throws {
        let fixture = try StoreFixture(.inMemory)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let center = NotificationCenterStub()
        let beijing = NotesTimeZone.calendar(in: NotesTimeZone.beijing)
        var clock = try Date("2040-12-10T06:00:00Z", strategy: .iso8601)
        let scheduler = DueNotificationScheduler(center: center, calendar: beijing, now: { clock })
        let note = Note(title: "Call", due: DueDate(day: "2040-12-10", time: "15:00"))
        try await fixture.store.insert(notes: [note], materials: [])
        scheduler.start(store: fixture.store)
        let morning = try Date("2040-12-10T07:00:00Z", strategy: .iso8601)
        let evening = try Date("2040-12-10T23:00:00Z", strategy: .iso8601)
        try await waitUntil { fireDate(center.pending.values.first) == morning }
        let id = try #require(center.pending.keys.first)
        scheduler.refresh(calendar: calendar)
        try await waitUntil { fireDate(center.pending[id]) == evening }
        #expect(center.pending.count == 1)
        clock = morning
        scheduler.refresh(calendar: beijing)
        try await waitUntil { center.pending.isEmpty }
    }

    @Test func firstLaunchAfterUpgradeReplacesOldSystemZoneTrigger() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fixture = try StoreFixture(.grdb)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let center = NotificationCenterStub()
        let instant = try Date("2040-12-01T00:00:00Z", strategy: .iso8601)
        let note = Note(title: "Call", due: DueDate(day: "2040-12-10", time: "15:00"))
        var old: DueNotificationScheduler? = DueNotificationScheduler(center: center, calendar: calendar, now: { instant })
        try await fixture.store.insert(notes: [note], materials: [])
        old?.start(store: fixture.store)
        try await waitUntil { center.pending.count == 1 }
        let id = try #require(center.pending.keys.first)
        old = nil

        let upgraded = DueNotificationScheduler(center: center, calendar: NotesTimeZone.calendar(in: NotesTimeZone.stored(in: defaults)), now: { instant })
        upgraded.start(store: fixture.store)
        let expected = try Date("2040-12-10T07:00:00Z", strategy: .iso8601)
        try await waitUntil { fireDate(center.pending[id]) == expected }
        #expect(center.pending.count == 1)
        #expect(try await fixture.store.allNotes().first?.note.due == note.due)
    }

    @Test func daylightSavingGapIsSkippedAndRepeatedMinuteFiresOnce() async throws {
        let fixture = try StoreFixture(.inMemory)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let center = NotificationCenterStub()
        let instant = try Date("2040-01-01T00:00:00Z", strategy: .iso8601)
        let scheduler = DueNotificationScheduler(center: center, calendar: calendar, now: { instant })
        try await fixture.store.insert(notes: [
            Note(title: "Gap", due: DueDate(day: "2040-03-11", time: "02:30")),
            Note(title: "Repeat", due: DueDate(day: "2040-11-04", time: "01:30")),
        ], materials: [])
        scheduler.start(store: fixture.store)
        try await waitUntil { center.titles == ["Repeat"] }
        #expect(center.pending.count == 1)
        let fire = try #require(fireDate(center.pending.values.first))
        #expect(DueDate(date: fire, includesTime: true, calendar: calendar) == DueDate(day: "2040-11-04", time: "01:30"))
    }

    @Test(arguments: StoreKind.allCases)
    func committedBatchSchedulesOnlyEligibleNotes(kind: StoreKind) async throws {
        let fixture = try StoreFixture(kind)
        let center = NotificationCenterStub(status: .notDetermined)
        let scheduler = makeScheduler(center)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try await fixture.store.insert(notes: [Note(title: "Date only", due: due(nil))], materials: [])
        scheduler.start(store: fixture.store)
        try await waitUntil { center.pendingReads > 0 }
        #expect(center.authorizationRequests == 0)
        #expect(center.pending.isEmpty)

        let first = Note(title: "Submit", due: due("15:00"), detail: "Private detail")
        let second = Note(title: "Submit", due: due("15:00"))
        try await fixture.store.insert(notes: [
            first, second,
            Note(title: "Date only", due: due(nil)),
            Note(title: "Undated"),
            Note(title: "Past", due: due("09:59")),
            Note(title: "Current minute", due: due("10:00")),
            Note(title: "Done", due: due("15:00"), doneAt: now),
            Note(title: "Invalid time", due: due("26:00")),
            Note(title: "Invalid day", due: DueDate(day: "2040-06-31", time: "15:00")),
        ], materials: [])

        try await waitUntil { center.pending.count == 2 }
        #expect(center.authorizationRequests == 1)
        #expect(center.addAttempts == 2)
        // 15:00 PDT is 22:00 UTC.
        let expected = DateComponents(year: 2040, month: 6, day: 15, hour: 22)
        for request in center.pending.values {
            #expect(request.content.title == "Submit")
            #expect(request.content.body.isEmpty)
            let trigger = try #require(request.trigger as? UNCalendarNotificationTrigger)
            #expect(!trigger.repeats)
            #expect(trigger.nextTriggerDate() == utc.date(from: expected))
        }
    }

    @Test func rapidEditsAndFailedSaveLeaveLatestCommittedContent() async throws {
        let fixture = try StoreFixture(.inMemory)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let center = NotificationCenterStub()
        let scheduler = makeScheduler(center)
        var note = Note(title: "Original", due: due("15:00"))
        try await fixture.store.insert(notes: [note], materials: [])
        scheduler.start(store: fixture.store)
        try await waitUntil { center.pending.count == 1 }
        let id = try #require(center.pending.keys.first)

        // Keep the first replacement in flight while newer edits commit.
        center.pauseNextAdd = true
        note.due = due("16:00")
        try await fixture.store.update(note)
        try await waitUntil { center.pausedAdd != nil }
        defer { center.resumeAdd() }
        note.due = due("17:00")
        try await fixture.store.update(note)
        note.title = "Latest"
        try await fixture.store.update(note)
        var rejected = note
        rejected.title = "Rejected"
        await #expect(throws: NoteStoreError.duplicateID(note.id)) {
            try await fixture.store.insert(notes: [rejected], materials: [])
        }
        center.resumeAdd()
        try await waitUntil { center.pending[id]?.content.title == "Latest" }
        #expect(Set(center.pending.keys) == [id])
        #expect(fireDate(center.pending[id]) == due("17:00").date(calendar: calendar))
    }

    @Test func clearingCompletingAndDeletingCancelAndOnlyFutureUndoRestores() async throws {
        let fixture = try StoreFixture(.inMemory)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let center = NotificationCenterStub()
        let scheduler = makeScheduler(center)
        var clearedTime = Note(title: "Time", due: due("15:00"))
        var clearedDate = Note(title: "Date", due: due("15:00"))
        let done = Note(title: "Done", due: due("15:00"))
        let deleted = Note(title: "Deleted", due: due("15:00"))
        let past = Note(title: "Past", due: due("09:00"), doneAt: now)
        let kept = Note(title: "Kept", due: due("15:00"))
        try await fixture.store.insert(notes: [clearedTime, clearedDate, done, deleted, past, kept], materials: [])
        scheduler.start(store: fixture.store)
        try await waitUntil { center.pending.count == 5 }

        clearedTime.due?.time = nil
        clearedDate.due = nil
        try await fixture.store.update(clearedTime)
        try await fixture.store.update(clearedDate)
        try await fixture.store.setDone(id: done.id, at: now)
        try await fixture.store.delete(id: deleted.id)
        try await waitUntil { center.titles == ["Kept"] }

        try await fixture.store.setDone(id: done.id, at: nil)
        try await fixture.store.setDone(id: past.id, at: nil)
        try await waitUntil { center.titles == ["Done", "Kept"] }
        #expect(center.pending.count == 2)
    }

    @Test func restartReconcilesExistingNotesAndPendingRequestsWithoutDuplicates() async throws {
        let fixture = try StoreFixture(.grdb)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let center = NotificationCenterStub()
        var scheduler: DueNotificationScheduler? = makeScheduler(center)
        let deleted = Note(title: "Deleted", due: due("15:00"))
        let kept = Note(title: "Kept", due: due("15:00"))
        try await fixture.store.insert(notes: [deleted, kept], materials: [])
        scheduler?.start(store: fixture.store)
        try await waitUntil { center.pending.count == 2 }
        scheduler = nil

        try await fixture.store.delete(id: deleted.id)
        try await fixture.store.insert(notes: [
            Note(title: "Missing", due: due("16:00")),
            Note(title: "Past", due: due("09:00")),
        ], materials: [])
        let restarted = makeScheduler(center)
        restarted.start(store: fixture.store)
        try await waitUntil { center.titles == ["Kept", "Missing"] }
        #expect(center.addAttempts == 3)

        let reads = center.pendingReads
        restarted.start(store: fixture.store)
        try await waitUntil { center.pendingReads > reads }
        #expect(center.titles == ["Kept", "Missing"])
        #expect(center.pending.count == 2)
        #expect(center.addAttempts == 3)
    }

    @Test func deniedPermissionDoesNotPreventSavingAndRefreshRestoresFutureRequests() async throws {
        let fixture = try StoreFixture(.inMemory)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let center = NotificationCenterStub(status: .notDetermined)
        center.grantOnRequest = false
        let scheduler = makeScheduler(center)
        scheduler.start(store: fixture.store)
        let first = Note(title: "Future", due: due("15:00"))
        let past = Note(title: "Past", due: due("09:00"))
        try await fixture.store.insert(notes: [first, past], materials: [])
        try await waitUntil { center.status == .denied }

        let reads = center.pendingReads
        try await fixture.store.insert(notes: [Note(title: "Also future", due: due("16:00"))], materials: [])
        try await waitUntil { center.pendingReads > reads }
        #expect(center.authorizationRequests == 1)
        #expect(center.pending.isEmpty)
        #expect(try await fixture.store.allNotes().count == 3)

        center.status = .authorized
        scheduler.refresh()
        try await waitUntil { center.titles == ["Future", "Also future"] }
        #expect(center.authorizationRequests == 1)
    }

    @Test func failedReplacementCancelsOldRequestAndRetriesOnRefresh() async throws {
        let fixture = try StoreFixture(.inMemory)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let center = NotificationCenterStub()
        let scheduler = makeScheduler(center)
        var note = Note(title: "Rescheduled", due: due("15:00"))
        try await fixture.store.insert(notes: [note], materials: [])
        scheduler.start(store: fixture.store)
        try await waitUntil { center.pending.count == 1 }

        center.failNextAdd = true
        note.due = due("16:00")
        try await fixture.store.update(note)
        try await waitUntil { center.pending.isEmpty }
        #expect(center.addAttempts == 2)
        #expect(try await fixture.store.allNotes().first?.note.due == due("16:00"))

        scheduler.refresh()
        try await waitUntil { center.pending.count == 1 }
        #expect(fireDate(center.pending.values.first) == due("16:00").date(calendar: calendar))
    }

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }

    private var now: Date { due("10:00").date(calendar: calendar)! }
    private func due(_ time: String?) -> DueDate { DueDate(day: day, time: time) }

    private func makeScheduler(_ center: NotificationCenterStub) -> DueNotificationScheduler {
        let now = now
        return DueNotificationScheduler(center: center, calendar: calendar, now: { now })
    }

    private func fireDate(_ request: UNNotificationRequest?) -> Date? {
        (request?.trigger as? UNCalendarNotificationTrigger)?.nextTriggerDate()
    }

    private func waitUntil(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition(), sourceLocation: sourceLocation)
    }
}

@MainActor
private final class NotificationCenterStub: DueNotificationCenter {
    struct AddFailure: Error {}

    var status: UNAuthorizationStatus
    var grantOnRequest = true
    var failNextAdd = false
    var pauseNextAdd = false
    private(set) var pausedAdd: CheckedContinuation<Void, Never>?
    private(set) var pending: [String: UNNotificationRequest] = [:]
    private(set) var authorizationRequests = 0
    private(set) var pendingReads = 0
    private(set) var addAttempts = 0

    var titles: Set<String> { Set(pending.values.map(\.content.title)) }

    init(status: UNAuthorizationStatus = .authorized) {
        self.status = status
    }

    func authorizationStatus() async -> UNAuthorizationStatus { status }

    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool {
        authorizationRequests += 1
        status = grantOnRequest ? .authorized : .denied
        return grantOnRequest
    }

    func pendingNotificationRequests() async -> [UNNotificationRequest] {
        pendingReads += 1
        return Array(pending.values)
    }

    func add(_ request: UNNotificationRequest) async throws {
        addAttempts += 1
        if pauseNextAdd {
            pauseNextAdd = false
            await withCheckedContinuation { pausedAdd = $0 }
        }
        if failNextAdd {
            failNextAdd = false
            throw AddFailure()
        }
        pending[request.identifier] = request
    }

    func resumeAdd() {
        pausedAdd?.resume()
        pausedAdd = nil
    }

    func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {
        for id in identifiers { pending.removeValue(forKey: id) }
    }
}

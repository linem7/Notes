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

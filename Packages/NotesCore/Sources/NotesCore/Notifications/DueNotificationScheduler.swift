import Foundation
import UserNotifications
import os

/// 系统通知中心是调度器唯一的系统边界，测试仍构造真实的一次性通知请求。
@MainActor
public protocol DueNotificationCenter {
    func authorizationStatus() async -> UNAuthorizationStatus
    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool
    func pendingNotificationRequests() async -> [UNNotificationRequest]
    func add(_ request: UNNotificationRequest) async throws
    func removePendingNotificationRequests(withIdentifiers identifiers: [String])
}

extension UNUserNotificationCenter: DueNotificationCenter {
    public func authorizationStatus() async -> UNAuthorizationStatus {
        await notificationSettings().authorizationStatus
    }
}

/// 以已提交的 Note 快照为准，让系统的待发通知跟上保存、改期和 Done。
@MainActor
public final class DueNotificationScheduler {
    private static let identifierPrefix = "note-due."
    private let center: any DueNotificationCenter
    private var calendar: Calendar
    private let now: () -> Date
    private let logger = Logger(subsystem: "com.linem7.Notes", category: "DueNotifications")

    private var store: (any NoteStoring)?
    private var notes: [NoteWithMaterials]?
    private var observationTask: Task<Void, Never>?
    private var reconciliationTask: Task<Void, Never>?
    private var needsReconciliation = false

    public init(
        center: any DueNotificationCenter,
        calendar: Calendar = .autoupdatingCurrent,
        now: @escaping () -> Date = { Date() }
    ) {
        self.center = center
        self.calendar = calendar
        self.now = now
    }

    public func start(store: any NoteStoring) {
        observationTask?.cancel()
        self.store = store
        notes = nil
        observe(store)
    }

    /// 回前台、时区改变或唤醒时，重新核对权限和系统请求。
    public func refresh(calendar: Calendar? = nil) {
        if let calendar { self.calendar = calendar }
        if observationTask == nil, let store {
            observe(store)
            return
        }
        guard notes != nil else { return }
        needsReconciliation = true
        guard reconciliationTask == nil else { return }
        reconciliationTask = Task { [weak self] in
            await self?.reconcileLatest()
        }
    }

    private func observe(_ store: any NoteStoring) {
        let stream = store.observe()
        observationTask = Task { [weak self] in
            for await notes in stream {
                guard !Task.isCancelled, let self else { return }
                self.notes = notes
                self.refresh()
            }
            guard !Task.isCancelled else { return }
            // 读库失败会结束订阅。这时不能把未知的快照当成空库来取消通知。
            self?.notes = nil
            self?.observationTask = nil
        }
    }

    private func reconcileLatest() async {
        defer { reconciliationTask = nil }
        while needsReconciliation {
            needsReconciliation = false
            await reconcile()
        }
    }

    private var hasCurrentSnapshot: Bool { notes != nil && !needsReconciliation }

    private func reconcile() async {
        guard hasCurrentSnapshot else { return }
        let status = await center.authorizationStatus()
        let pending = await center.pendingNotificationRequests()
        guard hasCurrentSnapshot, let notes else { return }

        let currentTime = now()
        let desired = notes.compactMap { item -> ScheduledNotification? in
            let note = item.note
            guard note.doneAt == nil, let due = note.due, due.time != nil,
                  let date = due.date(calendar: calendar), date > currentTime,
                  DueDate(date: date, includesTime: true, calendar: calendar) == due else { return nil }
            return ScheduledNotification(id: Self.identifierPrefix + note.id.uuidString, title: note.title, date: date)
        }
        let existing = Dictionary(uniqueKeysWithValues: pending.lazy
            .filter { $0.identifier.hasPrefix(Self.identifierPrefix) }
            .map { ($0.identifier, $0) })
        let desiredIDs = Set(desired.map(\.id))
        remove(existing.keys.filter { !desiredIDs.contains($0) })

        var allowed = status == .authorized || status == .provisional
        if status == .notDetermined, !desired.isEmpty {
            do {
                allowed = try await center.requestAuthorization(options: [.alert])
            } catch {
                logger.error("Couldn't request notification authorization")
            }
        }

        for notification in desired {
            guard hasCurrentSnapshot else { return }
            let previous = existing[notification.id]
            if let previous, notification.matches(previous) { continue }
            if allowed, notification.date > now() {
                do {
                    // 相同的 ID 由系统替换，不会留下两条待发请求。
                    try await center.add(notification.request())
                    continue
                } catch {
                    logger.error("Couldn't schedule a due notification")
                }
            }
            // 替换失败或权限被撤销时，旧时刻或旧标题也不应再提醒。
            if previous != nil { remove([notification.id]) }
        }
    }

    private func remove(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        center.removePendingNotificationRequests(withIdentifiers: ids)
    }

    deinit {
        observationTask?.cancel()
        reconciliationTask?.cancel()
    }
}

private struct ScheduledNotification {
    let id: String
    let title: String
    let date: Date

    private static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()

    func matches(_ request: UNNotificationRequest) -> Bool {
        guard let trigger = request.trigger as? UNCalendarNotificationTrigger, !trigger.repeats else { return false }
        return request.content.title == title && trigger.nextTriggerDate() == date
    }

    func request() -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = title
        // 已按本地时区解析；用 UTC 表示这一刻，避免触发器再次解释夏令时重复的一小时。
        var components = Self.utc.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        components.timeZone = .gmt
        components.calendar = Self.utc
        let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
        return UNNotificationRequest(identifier: id, content: content, trigger: trigger)
    }
}

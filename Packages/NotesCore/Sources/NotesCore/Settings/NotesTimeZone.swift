import Foundation

public enum NotesTimeZone {
    static let key = "notesTimeZone"
    public static let beijing = TimeZone(identifier: "Asia/Shanghai")!

    public static func stored(in defaults: UserDefaults = .standard) -> TimeZone {
        defaults.string(forKey: key).flatMap(TimeZone.init(identifier:)) ?? beijing
    }

    public static func select(_ zone: TimeZone, in defaults: UserDefaults = .standard) {
        defaults.set(zone.identifier, forKey: key)
    }

    public static func calendar(in zone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = .current
        calendar.timeZone = zone
        return calendar
    }
}

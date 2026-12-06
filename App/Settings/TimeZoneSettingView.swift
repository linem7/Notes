import NotesCore
import SwiftUI

struct TimeZoneSettingView: View {
    let services: AppServices
    @State private var isChoosing = false

    var body: some View {
        LabeledContent("Time Zone") {
            Button {
                isChoosing.toggle()
            } label: {
                Text(verbatim: TimeZoneChoice.selectedName(for: services.timeZone, language: services.launchLanguage))
            }
            .popover(isPresented: $isChoosing) {
                TimeZoneChoices(language: services.launchLanguage, selected: services.timeZone) { zone in
                    services.selectTimeZone(zone)
                    isChoosing = false
                }
            }
        }
        Text("Due dates keep their dates and times. Notifications use the selected time zone.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }
}

private struct TimeZoneChoice: Identifiable {
    let zone: TimeZone
    let city: String
    let searchText: String
    var id: String { zone.identifier }

    static func selectedName(for zone: TimeZone, language: AppLanguage) -> String {
        zone == NotesTimeZone.beijing ? String(localized: "Beijing") : cityName(for: zone, formatter: formatter(for: language))
    }

    private static func formatter(for language: AppLanguage) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: language.rawValue)
        formatter.dateFormat = "VVV"
        return formatter
    }

    private static func cityName(for zone: TimeZone, formatter: DateFormatter) -> String {
        formatter.timeZone = zone
        return formatter.string(from: Date())
    }

    static func choices(language: AppLanguage) -> [Self] {
        let english = formatter(for: .english)
        let chinese = formatter(for: .simplifiedChinese)
        return TimeZone.knownTimeZoneIdentifiers.compactMap { identifier -> Self? in
            guard let zone = TimeZone(identifier: identifier) else { return nil }
            let englishCity = cityName(for: zone, formatter: english)
            let chineseCity = cityName(for: zone, formatter: chinese)
            let city = zone == NotesTimeZone.beijing ? String(localized: "Beijing")
                : (language == .english ? englishCity : chineseCity)
            let terms = [englishCity, chineseCity, identifier, identifier.replacingOccurrences(of: "_", with: " "),
                         zone == NotesTimeZone.beijing ? "北京 Beijing" : ""]
            return Self(zone: zone, city: city, searchText: terms.joined(separator: " "))
        }.sorted { $0.city.localizedStandardCompare($1.city) == .orderedAscending }
    }
}

private struct TimeZoneChoices: View {
    let choices: [TimeZoneChoice]
    let selected: TimeZone
    let select: (TimeZone) -> Void
    @State private var search = ""

    init(language: AppLanguage, selected: TimeZone, select: @escaping (TimeZone) -> Void) {
        self.selected = selected
        self.select = select
        choices = TimeZoneChoice.choices(language: language)
    }

    var body: some View {
        VStack {
            TextField("Search cities or regions", text: $search)
            List(choices.filter { search.isEmpty || $0.searchText.localizedStandardContains(search) }) { choice in
                Button {
                    select(choice.zone)
                } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(verbatim: choice.city)
                            Text(verbatim: choice.id).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if choice.zone == selected { Image(systemName: "checkmark") }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding()
        .frame(width: 320, height: 360)
    }
}

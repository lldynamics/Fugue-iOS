import EventKit
import Foundation

@MainActor
final class MeetingReminderStore {
    static let shared = MeetingReminderStore()
    private let store = EKEventStore()
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    static func receiptKey(for url: URL, item: MeetingActionItem) -> String {
        "meetingReminder." + url.absoluteString + "." + item.id
    }

    func contains(_ item: MeetingActionItem, source: URL) -> Bool {
        guard EKEventStore.authorizationStatus(for: .reminder) == .fullAccess,
              let id = defaults.string(forKey: Self.receiptKey(for: source, item: item)),
              let reminder = store.calendarItem(withIdentifier: id) as? EKReminder else { return false }
        return reminder.url == source
    }

    func save(_ items: [MeetingActionItem], source: URL, sourceAvailable: () -> Bool) async throws {
        guard items.contains(where: \.selected) else { return }
        guard try await store.requestFullAccessToReminders() else { throw Failure.permission }
        guard sourceAvailable() else { throw Failure.missingSource }
        let pending = items.filter { $0.selected && !contains($0, source: source) }
        guard !pending.isEmpty else { return }
        guard let list = store.defaultCalendarForNewReminders(), list.allowsContentModifications else { throw Failure.noList }
        var receipts: [(MeetingActionItem, EKReminder)] = []
        do {
            for item in pending {
                let reminder = EKReminder(eventStore: store)
                reminder.calendar = list
                reminder.title = item.title
                reminder.url = source
                // Reminders shows actionable links in notes even in lists that omit the URL field.
                reminder.notes = source.absoluteString
                if let due = item.due {
                    let fields: Set<Calendar.Component> = item.includesTime ? [.year, .month, .day, .hour, .minute] : [.year, .month, .day]
                    var components = MeetingActionItem.calendar.dateComponents(fields, from: due)
                    components.calendar = MeetingActionItem.calendar
                    if item.includesTime { components.timeZone = .current }
                    reminder.dueDateComponents = components
                    if item.includesTime { reminder.addAlarm(EKAlarm(absoluteDate: due)) }
                }
                try store.save(reminder, commit: false)
                receipts.append((item, reminder))
            }
            try store.commit()
        } catch {
            store.reset()
            throw error
        }
        for (item, reminder) in receipts {
            defaults.set(reminder.calendarItemIdentifier, forKey: Self.receiptKey(for: source, item: item))
        }
    }

    enum Failure: LocalizedError {
        case permission, noList, missingSource
        var errorDescription: String? {
            switch self {
            case .permission: String(localized: "请在系统设置中允许夜奔访问提醒事项，然后重试。")
            case .noList: String(localized: "请先在系统提醒事项中设置一个可写入的默认列表。")
            case .missingSource: String(localized: "原文或待办已变更，无法创建带来源的提醒。")
            }
        }
    }
}

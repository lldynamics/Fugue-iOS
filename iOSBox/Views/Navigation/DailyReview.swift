import SwiftData
import SwiftUI
import UserNotifications

/// Count cards, not attempts. A missed English card remains due until it is recalled.
struct ReviewDaySummary: Equatable {
    var remaining = 0
    var completed = 0
    var next: Date?

    init(reviews: [StudyReview], english: [CoachReviewCard], now: Date, calendar: Calendar) {
        func include(_ due: Date, last: Date?) {
            if due <= now {
                remaining += 1
            } else {
                if let last, last <= now, calendar.isDate(last, inSameDayAs: now) { completed += 1 }
                next = min(next ?? due, due)
            }
        }
        for item in reviews {
            guard let attempt = item.attempts.last else { continue }
            include(item.due, last: Date(timeIntervalSince1970: attempt.recordedAt))
        }
        var seen = Set<String>()
        for card in english where card.due != nil {
            guard let due = card.due, seen.insert(card.dedupeKey).inserted else { continue }
            include(due, last: card.successes > 0 ? card.updatedAt : nil)
        }
    }
}

struct DailyReview: View {
    @Query(filter: #Predicate<Conversation> { $0.modeRaw == "study" }) private var chats: [Conversation]
    @State private var coach = CoachRuntime.shared
    @State private var mode = 0
    @State private var reminder = Date()
    @State private var notice: String?
    @Environment(\.calendar) private var calendar
    @State private var now = Date.now
    private let reminderID = "fugue.daily.review"

    init(showReport: Bool = false) {
        _mode = State(initialValue: showReport ? 2 : 0)
    }

    var body: some View {
        let active = chats.filter { !$0.isDeleted && $0.assistanceSettings.studyCheckpoint?.activity == .active }
        let reviews = active.flatMap { $0.assistanceSettings.studyCheckpoint?.orderedReviews ?? [] }
        let english = AppPreferences.shared.showsEnglishCoach ? coach.reviewCards : []
        let day = ReviewDaySummary(reviews: reviews, english: english, now: now, calendar: calendar)
        List {
            Picker("练习与复习", selection: $mode) {
                Text("今天复习").tag(0)
                Text("错题本").tag(1)
                Text("学习周报").tag(2)
            }.pickerStyle(.segmented)
            if mode == 0 {
                daySummary(day)
            } else if mode == 1 && !reviews.contains(where: { $0.count(.missed) > 0 }) {
                ContentUnavailableView("还没有错题", systemImage: "checkmark.circle")
            } else if mode == 2 && active.isEmpty {
                ContentUnavailableView("还没有进行中的学习目标", systemImage: "graduationcap")
            }
            ForEach(active) { chat in
                if let plan = chat.assistanceSettings.studyCheckpoint {
                    let cards = plan.orderedReviews.filter { entry in
                        mode == 0 ? entry.due <= now : entry.count(.missed) > 0
                    }
                    if mode == 2 {
                        weeklyReport(plan)
                    } else if !cards.isEmpty {
                        Section {
                            ForEach(cards) { card in
                                NavigationLink { RecallExercise(chat: chat, plan: plan, card: card) }
                                    label: { Text(verbatim: card.question) }
                            }
                        } header: { Text(verbatim: plan.goal) }
                    }
                }
            }
            if mode == 0 && AppPreferences.shared.showsEnglishCoach {
                let due = coach.dueReviewCards(limit: 100, now: now)
                if !due.isEmpty {
                    Section("今日英语") {
                        ForEach(due) { card in
                            DisclosureGroup {
                                Text(verbatim: card.expression)
                                Text(verbatim: card.note)
                                HStack {
                                    Button("独立完成") { coach.rateReviewCard(cardID: card.id, recalled: true); now = .now }
                                    Button("再练一次") { coach.rateReviewCard(cardID: card.id, recalled: false); now = .now }
                                }.buttonStyle(.borderless)
                            } label: { Text(verbatim: card.quote.isEmpty ? card.expression : card.quote) }
                        }
                    }
                }
            }
            Section("复习提醒") {
                DatePicker("时间", selection: $reminder, displayedComponents: .hourAndMinute)
                Button("每天提醒") { Task { await schedule() } }
                Button("关闭提醒") {
                    UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [reminderID])
                    notice = String(localized: "已关闭")
                }
                if let notice { Text(notice).font(.footnote) }
            }
        }.navigationTitle("今日复习与错题本")
        .onAppear { now = .now }
        .onReceive(NotificationCenter.default.workspaceDateChanges) { _ in now = .now }
        .onChange(of: reviews) { now = .now }
        .onChange(of: english) { now = .now }
        .task {
            let pending = await UNUserNotificationCenter.current().pendingNotificationRequests()
            if let request = pending.first(where: { $0.identifier == reminderID }),
               let trigger = request.trigger as? UNCalendarNotificationTrigger,
               let date = trigger.nextTriggerDate(), !Task.isCancelled {
                reminder = date
                notice = String(localized: "每天提醒") + " · " + date.formatted(date: .omitted, time: .shortened)
            }
        }
    }

    private func daySummary(_ day: ReviewDaySummary) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            if day.remaining > 0 {
                ProgressView(value: Double(day.completed), total: Double(day.completed + day.remaining)) {
                    Text("今天已完成 \(day.completed) 题，还剩 \(day.remaining) 题")
                }
            } else {
                if day.completed > 0 {
                    Label("今日复习已完成，共 \(day.completed) 题", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(DS.StatusText.success)
                } else {
                    Label("今天没有待复习的题目", systemImage: "calendar.badge.checkmark")
                }
                if let next = day.next {
                    LabeledContent("下次复习") { Text(next, style: .date) }
                        .font(.subheadline).foregroundStyle(DS.Surface.inkSecondary)
                } else {
                    Text("在学习目标中完成练习，或将英语句子加入复习。")
                        .font(.subheadline).foregroundStyle(DS.Surface.inkSecondary)
                }
            }
        }
        .padding(.vertical, DS.Spacing.xs)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("study.today.summary")
    }

    private func weeklyReport(_ plan: StudyCheckpoint) -> some View {
        let start = Calendar.current.date(byAdding: .day, value: -7, to: .now) ?? .now
        let rows = plan.orderedReviews.flatMap(\.attempts).filter { $0.recordedAt >= start.timeIntervalSince1970 }
        return Section {
            LabeledContent("独立完成", value: rows.count { $0.result == .independent }.formatted())
            LabeledContent("需要提示", value: rows.count { $0.result == .withHint }.formatted())
            LabeledContent("答错", value: rows.count { $0.result == .missed }.formatted())
            ForEach(plan.orderedReviews.filter { $0.attempts.last?.result != .independent }.prefix(3)) { item in
                Text(verbatim: item.question).font(.callout)
            }
        } header: { Text(verbatim: plan.goal) }
    }

    private func schedule() async {
        do {
            let center = UNUserNotificationCenter.current()
            guard try await center.requestAuthorization(options: [.alert, .sound]) else {
                notice = String(localized: "请在系统设置中允许通知。")
                return
            }
            let content = UNMutableNotificationContent()
            content.title = String(localized: "今天复习")
            content.body = String(localized: "练习与复习")
            let components = Calendar.current.dateComponents([.hour, .minute], from: reminder)
            try await center.add(.init(identifier: reminderID, content: content,
                                       trigger: UNCalendarNotificationTrigger(dateMatching: components, repeats: true)))
            notice = String(localized: "已保存")
        } catch { notice = error.localizedDescription }
    }
}

private struct RecallExercise: View {
    let chat: Conversation
    let plan: StudyCheckpoint
    let card: StudyReview
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @State private var answer = ""
    @State private var explanation = ""
    @State private var revealed = false
    @State private var error: String?
    var body: some View {
        Form {
            Text(verbatim: card.question).font(.headline)
            TextField("我的回答", text: $answer, axis: .vertical)
            if revealed {
                if let material = plan.material { Text(verbatim: material).textSelection(.enabled) }
                ForEach(card.attempts.suffix(5).reversed()) { attempt in
                    if let answer = attempt.answer { Text(verbatim: answer) }
                    if let note = attempt.explanation { Text(verbatim: note).foregroundStyle(.secondary) }
                }
                TextField("提示与正确思路", text: $explanation, axis: .vertical)
                Section("记录本次结果") {
                    Button("独立完成") { rate(.independent) }
                    Button("需要提示") { rate(.withHint) }
                    Button("答错了，明天再练") { rate(.missed) }
                }
                if let error { Text(error).foregroundStyle(DS.StatusText.error) }
            } else {
                Button("查看材料和上次回答") { revealed = true }
            }
        }
    }

    private func rate(_ result: StudyReview.Result) {
        guard max(answer.count, explanation.count) <= 2000 else { error = String(localized: "每项最多可写 2,000 个字符。"); return }
        var next = plan
        next.record(result, for: card.question, key: card.stableKey,
                    answer: answer.isEmpty ? nil : answer, explanation: explanation.isEmpty ? nil : explanation)
        do { try next.save(to: chat, replacing: plan, in: context); dismiss() }
        catch { self.error = error.localizedDescription }
    }
}

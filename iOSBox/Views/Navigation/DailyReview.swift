import SwiftData
import SwiftUI
import UserNotifications

struct DailyReview: View {
    @Query(filter: #Predicate<Conversation> { $0.modeRaw == "study" }) private var chats: [Conversation]
    @State private var coach = CoachRuntime.shared
    @State private var mode = 0
    @State private var reminder = Date()
    @State private var notice: String?
    private let reminderID = "fugue.daily.review"

    var body: some View {
        let active = chats.filter { !$0.isDeleted && $0.assistanceSettings.studyCheckpoint?.activity == .active }
        List {
            Picker("练习与复习", selection: $mode) {
                Text("今天复习").tag(0)
                Text("错题本").tag(1)
                Text("学习周报").tag(2)
            }.pickerStyle(.segmented)
            ForEach(active) { chat in
                if let plan = chat.assistanceSettings.studyCheckpoint {
                    let cards = plan.orderedReviews.filter { entry in
                        mode == 0 ? entry.due <= .now : entry.count(.missed) > 0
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
                let due = coach.dueReviewCards(limit: 100)
                if !due.isEmpty {
                    Section("今日英语") {
                        ForEach(due) { card in
                            DisclosureGroup {
                                Text(verbatim: card.expression)
                                Text(verbatim: card.note)
                                HStack {
                                    Button("独立完成") { coach.rateReviewCard(cardID: card.id, recalled: true) }
                                    Button("答错了，明天再练") { coach.rateReviewCard(cardID: card.id, recalled: false) }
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

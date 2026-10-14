import MBookLibrary
import MBookReader
import SwiftUI
import UserNotifications

/// Повторение вопросов вне книги (ADR-110): из «Подборки дня». Вопрос, поле
/// ответа, оценка модели, а после ответа — абзац-источник: книгу открывать не нужно.
public struct ComprehensionReviewView: View {
    let store: LibraryStore
    @State private var items: [ComprehensionReview.DueItem] = []
    @State private var books: [UUID: BookRecord] = [:]
    @State private var loaded = false
    @State private var index = 0
    @State private var answer = ""
    @State private var result: (verdict: QuizVerdict, explanation: String)?
    @State private var needsSelfGrade = false
    @State private var isGrading = false
    @State private var voice = VoiceAnswerRecorder()
    @State private var byVoice = false
    @State private var showsSource = false

    public init(store: LibraryStore) {
        self.store = store
    }

    public var body: some View {
        List {
            if loaded, index >= items.count {
                ContentUnavailableView(
                    items.isEmpty ? String(localized: "Повторять нечего") : String(localized: "На сегодня всё"),
                    systemImage: "checkmark.seal",
                    description: Text("Сюда возвращаются вопросы активного чтения, на которые вы ответили неверно или частично.")
                )
                .listRowBackground(Color.clear)
            } else if index < items.count {
                current(items[index])
            }
        }
        .navigationTitle("Повторение вопросов")
        .inlineNavigationTitle()
        .task { await load() }
        .onDisappear { voice.cancel() }
    }

    private func load() async {
        let all = await store.activeReadingBooks()
        items = ComprehensionReview.due(all)
        let records = await store.books()
        books = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        loaded = true
    }

    @ViewBuilder
    private func current(_ item: ComprehensionReview.DueItem) -> some View {
        let question = item.record.question
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text(question.kind.title.uppercased())
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tint)
                Text(question.text).font(.headline)
                if let book = books[item.bookID] {
                    Text(book.title).font(.caption).foregroundStyle(.secondary)
                }
            }
            if let result {
                Text(answer).foregroundStyle(.secondary)
                Label(result.verdict.title, systemImage: result.verdict.symbol)
                    .foregroundStyle(result.verdict.color)
                    .font(.callout.weight(.semibold))
                if !result.explanation.isEmpty { Text(result.explanation).font(.callout) }
                labelled(String(localized: "По тексту"), question.answer)
                source(question.source)
                Button(index + 1 < items.count ? String(localized: "Дальше") : String(localized: "Готово")) { next() }
                    .keyboardShortcut(.defaultAction)
            } else if needsSelfGrade {
                Text(answer).foregroundStyle(.secondary)
                labelled(String(localized: "По тексту"), question.answer)
                source(question.source)
                HStack {
                    ForEach(QuizVerdict.allCases, id: \.self) { verdict in
                        Button(verdict.title) { Task { await save(item, verdict: verdict, explanation: "") } }
                            .buttonStyle(.bordered)
                            .tint(verdict.color)
                    }
                }
            } else if isGrading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Проверяю ответ…").foregroundStyle(.secondary)
                }
            } else {
                DisclosureGroup("Перечитать абзац", isExpanded: $showsSource) { source(question.source) }
                HStack(alignment: .bottom) {
                    TextField("Ваш ответ", text: Binding(get: { voice.isListening ? voice.text : answer }, set: { answer = $0 }),
                              axis: .vertical)
                        .lineLimit(2...6)
                        .disabled(voice.isListening)
                    Button {
                        Task {
                            if voice.isListening {
                                let heard = await voice.stop()
                                if !heard.isEmpty {
                                    answer = answer.isEmpty ? heard : answer + " " + heard
                                    byVoice = true
                                }
                            } else {
                                // Язык ответа — тот, на котором задан вопрос.
                                let state = await store.activeReading(for: item.bookID)
                                await voice.start(language: state.language)
                            }
                        }
                    } label: {
                        Image(systemName: voice.isListening ? "stop.circle.fill" : "mic")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(voice.isListening ? String(localized: "Остановить диктовку") : String(localized: "Ответить голосом"))
                }
                if case .failed(let message) = voice.phase {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button("Пропустить") { next() }
                        .buttonStyle(.borderless)
                    Spacer()
                    Button("Проверить") { Task { await grade(item) } }
                        .buttonStyle(.borderedProminent)
                        .disabled(answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || voice.isListening)
                }
            }
        } header: {
            Text("Вопрос \(index + 1) из \(items.count)")
        }
    }

    private func labelled(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text(text).font(.callout)
        }
    }

    private func source(_ text: String) -> some View {
        Text(text)
            .font(.system(.callout, design: .serif))
            .foregroundStyle(.primary.opacity(0.85))
            .textSelection(.enabled)
    }

    private func grade(_ item: ComprehensionReview.DueItem) async {
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        isGrading = true
        defer { isGrading = false }
        let state = await store.activeReading(for: item.bookID)
        var grade: ActiveReadingParser.Grade?
        if let trivial = ActiveReadingParser.trivialVerdict(text) {
            grade = trivial
        } else if RecapModels.systemAvailability.isAvailable, let model = RecapModels.system() {
            let language = state.language ?? Bundle.main.preferredLocalizations.first.map(RecapLanguages.code) ?? "en"
            grade = try? await ActiveReadingGrader.grade(item.record.question, answer: text, language: language, model: model)
        }
        if let grade {
            await save(item, verdict: grade.verdict, explanation: grade.explanation)
        } else {
            needsSelfGrade = true
        }
    }

    private func save(_ item: ComprehensionReview.DueItem, verdict: QuizVerdict, explanation: String) async {
        var state = await store.activeReading(for: item.bookID)
        state.recordAnswer(item.record.id, answer: answer.trimmingCharacters(in: .whitespacesAndNewlines),
                           verdict: verdict, explanation: explanation, at: Date(), byVoice: byVoice)
        await store.saveActiveReading(state, for: item.bookID)
        needsSelfGrade = false
        result = (verdict, explanation)
        await ComprehensionReminder.reschedule(store)
    }

    private func next() {
        voice.cancel()
        answer = ""
        result = nil
        needsSelfGrade = false
        byVoice = false
        showsSource = false
        index += 1
    }
}

/// Строка «Вопросы на повторение» в «Подборке дня»: видна, только когда есть что повторять.
public struct ComprehensionReviewLink: View {
    let store: LibraryStore
    @State private var count = 0

    public init(store: LibraryStore) {
        self.store = store
    }

    public var body: some View {
        Group {
            if count > 0 {
                Section {
                    NavigationLink {
                        ComprehensionReviewView(store: store)
                    } label: {
                        Label("Вопросы на повторение: \(count)", systemImage: "brain.head.profile")
                    }
                } footer: {
                    Text("Вопросы активного чтения, которые в прошлый раз не дались.")
                }
            }
        }
        .task { count = ComprehensionReview.due(await store.activeReadingBooks()).count }
    }
}

/// Уведомление о повторении: в день ближайшего срока, во время «Подборки дня».
/// Разрешение не спрашиваем — только если уведомления уже разрешены; нажатие
/// открывает подборку, где и лежит повторение.
public enum ComprehensionReminder {
    static let identifier = "comprehension-review"

    public static func reschedule(_ store: LibraryStore, now: Date = Date(), calendar: Calendar = .current) async {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        guard await center.notificationSettings().authorizationStatus == .authorized else { return }
        let books = await store.activeReadingBooks()
        let dueNow = ComprehensionReview.due(books, on: now, limit: .max)
        let minutes = await MainActor.run { QuoteDigestNotifier.minutes }
        let today = calendar.startOfDay(for: now)
        var day: Date?
        if !dueNow.isEmpty {
            day = today
        } else if let next = ComprehensionReview.nextDue(books, after: now, calendar: calendar) {
            day = calendar.startOfDay(for: next)
        }
        guard var day, var fire = calendar.date(byAdding: .minute, value: minutes, to: day) else { return }
        if fire <= now {
            // Сегодняшнее время прошло — напомнить завтра: срок у вопросов не сгорает.
            day = calendar.date(byAdding: .day, value: 1, to: day) ?? day
            fire = calendar.date(byAdding: .minute, value: minutes, to: day) ?? fire
        }
        let content = UNMutableNotificationContent()
        content.title = String(localized: "Пора повторить")
        content.body = String(localized: "Вопросы по прочитанному, которые в прошлый раз не дались.")
        content.userInfo = ["digest": true]
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: fire)
        let request = UNNotificationRequest(identifier: identifier, content: content,
                                            trigger: UNCalendarNotificationTrigger(dateMatching: parts, repeats: false))
        try? await center.add(request)
    }
}

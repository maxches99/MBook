import Charts
import ImageIO
import MBookDomain
import MBookLibrary
import MBookTypeset
import SwiftUI

/// Цель на год — книг.
public enum YearGoal {
    public static var books: Int {
        get { UserDefaults.standard.object(forKey: "goal.booksPerYear") as? Int ?? 24 }
        set { UserDefaults.standard.set(newValue, forKey: "goal.booksPerYear") }
    }
}

/// «Итоги года» и «Итоги месяца» (ADR-083): карточки, которые листаются, как сторис.
/// Считается в фоне по статистике, цитатам и `outline.json`; файл книги открывается
/// только ради отрывка в «где вы зависли» — и только когда до этой карточки долистали.
public struct YearRecapView: View {
    let store: LibraryStore
    @State private var period: RecapPeriod
    @State private var years: [Int] = []
    @State private var months: [Int] = []
    @State private var recap: YearRecap?
    @State private var current: YearRecap.Card?

    public init(store: LibraryStore, period: RecapPeriod = .year(Calendar.current.component(.year, from: Date()))) {
        self.store = store
        _period = State(initialValue: period)
    }

    public var body: some View {
        Group {
            if let recap, recap.period == period {
                if recap.cards.isEmpty {
                    ContentUnavailableView(
                        String(localized: "Пока нечего подводить"),
                        systemImage: "books.vertical",
                        description: Text("За этот период нет ни чтения, ни дочитанных книг, ни цитат.")
                    )
                } else {
                    stories(recap)
                }
            } else {
                ProgressView(String(localized: "Считаю итоги…")).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(Self.title(period))
        .inlineNavigationTitle()
        .toolbar {
            ToolbarItem(placement: .primaryAction) { periodMenu }
        }
        .task(id: period) { await load() }
    }

    // MARK: - Сторис

    private func stories(_ recap: YearRecap) -> some View {
        let cards = recap.cards
        return VStack(spacing: 0) {
            progress(cards)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            // Карточек не больше девяти — обычный стек: ленивый при переходе кнопкой
            // к ещё не созданной карточке успевает показать пустую страницу.
            ScrollView(.horizontal) {
                HStack(spacing: 0) {
                    ForEach(cards) { card in
                        RecapCardView(card: card, recap: recap, store: store)
                            .containerRelativeFrame(.horizontal)
                            .id(card)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: $current)
            .scrollIndicators(.hidden)
            pager(cards)
        }
        #if os(macOS)
        .focusable()
        .focusEffectDisabled()
        .onKeyPress(.leftArrow) { step(-1, in: cards); return .handled }
        .onKeyPress(.rightArrow) { step(1, in: cards); return .handled }
        #endif
    }

    /// Полоски сверху, как у сторис: пройденные залиты. Тап по полоске — к карточке.
    private func progress(_ cards: [YearRecap.Card]) -> some View {
        let index = cards.firstIndex(of: current ?? cards[0]) ?? 0
        return HStack(spacing: 4) {
            ForEach(Array(cards.enumerated()), id: \.element) { offset, card in
                Capsule()
                    .fill(offset <= index ? Color.accentColor : Color.secondary.opacity(0.25))
                    .frame(height: 4)
                    .contentShape(Rectangle().inset(by: -8))
                    .onTapGesture { withAnimation { current = card } }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(localized: "Карточка \(index + 1) из \(cards.count)"))
    }

    private func pager(_ cards: [YearRecap.Card]) -> some View {
        let index = cards.firstIndex(of: current ?? cards[0]) ?? 0
        return HStack {
            Button { step(-1, in: cards) } label: {
                Label("Назад", systemImage: "chevron.left").labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
            }
            .disabled(index == 0)
            Spacer()
            Text(RecapCardView.title(cards[index]))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Spacer()
            Button { step(1, in: cards) } label: {
                Label("Дальше", systemImage: "chevron.right").labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
            }
            .disabled(index == cards.count - 1)
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 12)
        .padding(.bottom, 4)
    }

    private func step(_ delta: Int, in cards: [YearRecap.Card]) {
        let index = cards.firstIndex(of: current ?? cards[0]) ?? 0
        let next = min(max(index + delta, 0), cards.count - 1)
        withAnimation { current = cards[next] }
    }

    // MARK: - Период

    private var periodMenu: some View {
        Menu {
            Section("Год") {
                ForEach(years.reversed(), id: \.self) { year in
                    Button(String(year)) { period = .year(year) }
                }
            }
            if !months.isEmpty {
                Section(String(localized: "Месяцы \(String(period.year))")) {
                    ForEach(months.reversed(), id: \.self) { month in
                        Button(Self.monthTitle(year: period.year, month: month)) {
                            period = .month(year: period.year, month: month)
                        }
                    }
                }
            }
        } label: {
            Label("Период", systemImage: "calendar")
        }
    }

    static func title(_ period: RecapPeriod) -> String {
        switch period {
        case .year(let year): String(localized: "Итоги \(String(year))")
        case .month(let year, let month): String(localized: "Итоги: \(monthTitle(year: year, month: month))")
        }
    }

    /// «сентябрь 2026» — именительный падеж, как в календаре.
    static func monthTitle(year: Int, month: Int) -> String {
        let date = Calendar.current.date(from: DateComponents(year: year, month: month, day: 15)) ?? Date()
        return date.formatted(.dateTime.month(.wide).year())
    }

    static func monthName(_ index: Int, prepositional: Bool) -> String {
        // Предложный падеж («в марте») есть только в русском — для остальных
        // языков хватает системных названий месяцев.
        guard Locale.preferredLanguages.first?.hasPrefix("ru") ?? true else {
            let formatter = DateFormatter()
            formatter.locale = .current
            return prepositional ? formatter.monthSymbols[index] : formatter.shortMonthSymbols[index]
        }
        let nominative = ["янв", "фев", "мар", "апр", "май", "июн", "июл", "авг", "сен", "окт", "ноя", "дек"]
        let inMonth = ["январе", "феврале", "марте", "апреле", "мае", "июне", "июле", "августе", "сентябре", "октябре", "ноябре", "декабре"]
        return prepositional ? inMonth[index] : nominative[index]
    }

    // MARK: - Расчёт

    /// Данные — с диска через хранилище, расчёт — вне главного потока.
    private func load() async {
        let period = period
        let books = await store.books()
        let sessions = await store.readingSessions()
        let history = await store.readingHistory()
        // Бумажные книги (ADR-119): их время и дочитанные — в итогах наравне с электронными.
        let paper = await store.paperBooks()
        let read = Set(sessions.map(\.bookID))
        var annotations: [UUID: BookAnnotations] = [:]
        var outlines: [UUID: BookOutline] = [:]
        for book in books {
            let list = await store.annotations(for: book.id)
            if !list.highlights.isEmpty || !list.words.isEmpty { annotations[book.id] = list }
            if read.contains(book.id), let outline = await store.outline(for: book.id) { outlines[book.id] = outline }
        }
        let goal = YearGoal.books
        let made = await Task.detached(priority: .userInitiated) {
            YearRecap.make(period: period, books: books, sessions: sessions, annotations: annotations,
                           outlines: outlines, history: history, paper: paper, goal: goal)
        }.value
        guard !Task.isCancelled else { return }
        years = YearRecap.years(sessions: sessions, history: history, paper: paper)
        months = YearRecap.months(year: period.year, books: books, sessions: sessions, history: history, paper: paper)
        recap = made
        current = made.cards.first
    }
}

// MARK: - Карточка

/// Одна карточка итогов. Всё, что на ней написано, VoiceOver читает одним элементом;
/// кнопки и переключатели — отдельно.
struct RecapCardView: View {
    let card: YearRecap.Card
    let recap: YearRecap
    let store: LibraryStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Label(Self.title(card), systemImage: Self.symbol(card))
                    .font(.headline)
                    .foregroundStyle(tint)
                content
            }
            .frame(maxWidth: 560, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(
            LinearGradient(colors: [tint.opacity(0.22), tint.opacity(0.04)], startPoint: .topLeading, endPoint: .bottomTrailing)
        )
        .clipShape(RoundedRectangle(cornerRadius: 24))
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    static func title(_ card: YearRecap.Card) -> String {
        switch card {
        case .time: String(localized: "Время")
        case .rhythm: String(localized: "Ритм")
        case .books: String(localized: "Книги")
        case .kinds: String(localized: "Что читали")
        case .pace: String(localized: "Темп")
        case .heatmap: String(localized: "Где вы зависли")
        case .quotes: String(localized: "Цитаты")
        case .words: String(localized: "Слова")
        case .summary: String(localized: "Поделиться")
        }
    }

    static func symbol(_ card: YearRecap.Card) -> String {
        switch card {
        case .time: "clock"
        case .rhythm: "calendar"
        case .books: "books.vertical"
        case .kinds: "square.grid.2x2"
        case .pace: "speedometer"
        case .heatmap: "flame"
        case .quotes: "quote.opening"
        case .words: "character.book.closed"
        case .summary: "square.and.arrow.up"
        }
    }

    private var tint: Color {
        switch card {
        case .time: .orange
        case .rhythm: .pink
        case .books: .indigo
        case .kinds: .teal
        case .pace: .green
        case .heatmap: .red
        case .quotes: .purple
        case .words: .blue
        case .summary: .orange
        }
    }

    @ViewBuilder
    private var content: some View {
        switch card {
        case .time: time
        case .rhythm: rhythm
        case .books: books
        case .kinds: kinds
        case .pace: pace
        case .heatmap: RecapHeatmapCard(recap: recap, store: store)
        case .quotes: quotes
        case .words: words
        case .summary: RecapShareSection(recap: recap)
        }
    }

    // MARK: Время

    private var time: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(ReadingStats.duration(recap.totalSeconds))
                    .font(.largeTitle.weight(.bold))
                Text(recap.period.isYear ? String(localized: "с книгой за год") : String(localized: "с книгой за месяц"))
                    .font(.title3)
                    .foregroundStyle(.secondary)
                if recap.readingSeconds > 0, recap.listeningSeconds > 0 {
                    Text("Чтение — \(ReadingStats.duration(recap.readingSeconds))")
                    Text("Прослушивание — \(ReadingStats.duration(recap.listeningSeconds))")
                } else if recap.listeningSeconds > 0 {
                    Text("Всё это время — аудиокниги")
                }
                if let month = recap.bestMonth {
                    Text("Больше всего — в \(YearRecapView.monthName(month, prepositional: true))")
                }
            }
            .accessibilityElement(children: .combine)
            if recap.period.isYear {
                Chart(Array(recap.monthlySeconds.enumerated()), id: \.offset) { month, seconds in
                    BarMark(x: .value("Месяц", YearRecapView.monthName(month, prepositional: false)),
                            y: .value("Часы", seconds / 3600))
                        .foregroundStyle(month == recap.bestMonth ? tint : tint.opacity(0.45))
                        .clipShape(UnevenRoundedRectangle(topLeadingRadius: 3, topTrailingRadius: 3))
                }
                .chartYAxisLabel(String(localized: "ч"))
                .frame(height: 160)
                .accessibilityHidden(true)
            }
        }
    }

    // MARK: Ритм

    private var rhythm: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("\(recap.daysRead) дней с книгой")
                .font(.largeTitle.weight(.bold))
            if recap.longestStreak > 1 {
                Text("Самая длинная серия — \(String(localized: "\(recap.longestStreak) дней подряд"))")
                    .font(.title3)
            }
            if let day = recap.longestDay, day.seconds > 0 {
                Text("Самый долгий день — \(day.date.formatted(.dateTime.day().month(.wide))), \(ReadingStats.duration(day.seconds))")
            }
            if let weekday = recap.busiestWeekday {
                Text("Самый читающий день недели — \(Self.weekdayName(weekday))")
            }
            if let time = recap.busiestTimeOfDay {
                Text(Self.timeOfDay(time))
            }
        }
        .accessibilityElement(children: .combine)
    }

    static func weekdayName(_ weekday: Int) -> String {
        let symbols = Calendar.current.standaloneWeekdaySymbols
        guard symbols.indices.contains(weekday - 1) else { return "" }
        return symbols[weekday - 1]
    }

    static func timeOfDay(_ time: YearRecap.TimeOfDay) -> String {
        switch time {
        case .morning: String(localized: "Больше всего — по утрам")
        case .day: String(localized: "Больше всего — днём")
        case .evening: String(localized: "Больше всего — по вечерам")
        case .night: String(localized: "Больше всего — по ночам")
        }
    }

    // MARK: Книги

    private var books: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !recap.finished.isEmpty {
                Text("\(recap.finished.count) книг дочитано")
                    .font(.largeTitle.weight(.bold))
            }
            if recap.started > 0 {
                Text("\(recap.started) книг начато").font(.title3)
            }
            if recap.pages > 0 {
                Text("\(recap.pages) условных страниц").font(.title3)
                Text("Страница — 1800 знаков: экранная зависит от кегля.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if recap.goal > 0 {
                Text("Цель на год: \(recap.finished.count) из \(recap.goal)")
                    .foregroundStyle(recap.goalFraction >= 1 ? Color.green : Color.primary)
            }
            if let longest = recap.longestBook {
                Text("Самая длинная — «\(longest.book.title)», \(String(localized: "\(longest.pages) условных страниц"))")
            }
            if let fastest = recap.fastestBook {
                Text("Быстрее всего — «\(fastest.book.title)», \(String(localized: "за \(fastest.days) дней"))")
            }
            if let top = recap.topBook {
                Text("Дольше всего читали «\(top.book.title)» — \(ReadingStats.duration(top.seconds))")
            }
            if recap.importedFinished > 0 {
                Label {
                    Text("Без файла, из \(recap.importedSources.joined(separator: ", ")): \(recap.importedFinished). Их время никто не мерил — в часы, страницы и темп они не входят.")
                } icon: {
                    Image(systemName: "clock.arrow.circlepath")
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Что читали

    private var kinds: some View {
        VStack(alignment: .leading, spacing: 16) {
            if recap.kinds.count > 1 || recap.kinds.first?.kind != .book {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(recap.kinds) { total in
                        LabeledContent {
                            Text(Self.kindValue(total)).monospacedDigit()
                        } label: {
                            Label(Self.kindTitle(total.kind), systemImage: Self.kindSymbol(total.kind))
                        }
                    }
                }
                .accessibilityElement(children: .combine)
            }
            if !recap.topAuthors.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Авторы года").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                    ForEach(recap.topAuthors, id: \.name) { author in
                        LabeledContent(author.name, value: String(localized: "дочитано: \(author.books)"))
                    }
                }
                .accessibilityElement(children: .combine)
            }
            if !recap.languages.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Языки").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                    ForEach(recap.languages, id: \.code) { language in
                        LabeledContent(Self.languageName(language.code), value: String(localized: "книг: \(language.books)"))
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    static func kindTitle(_ kind: YearRecap.Kind) -> String {
        switch kind {
        case .book: String(localized: "Книги")
        case .comic: String(localized: "Комиксы")
        case .audio: String(localized: "Аудиокниги")
        case .article: String(localized: "Статьи")
        case .fanfic: String(localized: "Фанфики")
        case .paper: String(localized: "На бумаге")
        }
    }

    static func kindSymbol(_ kind: YearRecap.Kind) -> String {
        switch kind {
        case .book: "book.closed"
        case .comic: "photo.on.rectangle"
        case .audio: "headphones"
        case .article: "doc.text"
        case .fanfic: "pencil.and.scribble"
        case .paper: "books.vertical"
        }
    }

    static func kindValue(_ total: YearRecap.KindTotal) -> String {
        let time = total.seconds > 0 ? ReadingStats.duration(total.seconds) : nil
        let finished = total.finished > 0 ? String(localized: "дочитано: \(total.finished)") : nil
        return [time, finished].compactMap { $0 }.joined(separator: " · ")
    }

    static func languageName(_ code: String) -> String {
        let name = Locale.current.localizedString(forLanguageCode: code) ?? code
        return name.prefix(1).uppercased() + name.dropFirst()
    }

    // MARK: Темп

    private var pace: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let pace = recap.pace {
                VStack(alignment: .leading, spacing: 6) {
                    Text(Self.perMinute(pace).formatted())
                        .font(.largeTitle.weight(.bold))
                    Text("знаков в минуту").font(.title3).foregroundStyle(.secondary)
                    Text("Около \(Int((pace * 3600 / Double(YearRecap.charactersPerPage)).rounded())) условных страниц в час")
                    // «Быстрее всего» — только если месяцы заметно разные, как ±8 % на карте книги.
                    if let fastest = recap.monthlyPace.max(by: { $0.pace < $1.pace }),
                       let slowest = recap.monthlyPace.min(by: { $0.pace < $1.pace }), fastest.pace >= slowest.pace * 1.08 {
                        Text("Быстрее всего — в \(YearRecapView.monthName(fastest.month - 1, prepositional: true))")
                    }
                }
                .accessibilityElement(children: .combine)
            }
            if recap.monthlyPace.count > 1 {
                Chart(recap.monthlyPace) { item in
                    LineMark(x: .value("Месяц", YearRecapView.monthName(item.month - 1, prepositional: false)),
                             y: .value("Знаков в минуту", Self.perMinute(item.pace)))
                        .foregroundStyle(tint)
                        .interpolationMethod(.monotone)
                    PointMark(x: .value("Месяц", YearRecapView.monthName(item.month - 1, prepositional: false)),
                              y: .value("Знаков в минуту", Self.perMinute(item.pace)))
                        .foregroundStyle(tint)
                }
                .frame(height: 160)
                .accessibilityHidden(true)
            }
        }
    }

    /// Знаков в минуту, до 50 — как в статистике.
    static func perMinute(_ pace: Double) -> Int { Int((pace * 60 / 50).rounded()) * 50 }

    // MARK: Цитаты и слова

    private var quotes: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("\(recap.quoteCount) цитат сохранено")
                .font(.largeTitle.weight(.bold))
            if let longest = recap.longestQuote {
                quote(longest, caption: String(localized: "Самая длинная"))
            }
            if let last = recap.lastQuote {
                quote(last, caption: String(localized: "Последняя"))
            }
            if !recap.randomQuotes.isEmpty {
                Text("Ещё из этого времени").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(recap.randomQuotes) { quote($0, caption: nil) }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func quote(_ quote: YearRecap.Quote, caption: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let caption {
                Text(caption).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            }
            Text("«\(quote.text)»")
                .font(.system(.body, design: .serif))
                .lineLimit(12)
            if !quote.book.isEmpty {
                Text(quote.book).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 10) {
            if recap.wordsAdded > 0 {
                Text("\(recap.wordsAdded) слов в словарике").font(.largeTitle.weight(.bold))
            }
            if recap.wordsLearned > 0 {
                Text("\(recap.wordsLearned) слов выучено").font(.title3)
                Text("Выучено — слово, которое при повторении помните три недели и дольше.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Где вы зависли

/// Карточка тепловой карты. Отрывок из книги берётся лениво — только когда карточку
/// показали: ради него открывается файл книги, а без него итоги считаются по статистике.
struct RecapHeatmapCard: View {
    let recap: YearRecap
    let store: LibraryStore
    @State private var excerpt: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            if let spot = recap.slowestSpot {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Медленнее всего шло здесь").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                    Text("«\(spot.book.title)»").font(.title2.weight(.bold))
                    Text(Self.place(spot))
                    if let pace = BookHeatmap.paceDescription(spot.relativePace) {
                        Text(pace)
                    }
                    if let excerpt {
                        Text("«\(excerpt)»")
                            .font(.system(.callout, design: .serif))
                            .padding(.top, 4)
                    }
                }
                .accessibilityElement(children: .combine)
                .task(id: spot.book.id) { excerpt = await Self.loadExcerpt(spot, store: store) }
            }
            if let spot = recap.returnSpot {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Куда возвращались").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                    Text("«\(spot.book.title)»").font(.title3.weight(.semibold))
                    Text(Self.place(spot))
                    if spot.returns > 0 {
                        Text("возвратов: \(spot.returns)")
                    }
                    if spot.rereadSeconds >= 60 {
                        Text("перечитывали \(ReadingStats.duration(spot.rereadSeconds))")
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    static func place(_ spot: YearRecap.Spot) -> String {
        let percent = Int((spot.start * 100).rounded())
        if let chapter = spot.chapter, !chapter.isEmpty {
            return String(localized: "\(chapter), \(percent) % книги")
        }
        return String(localized: "\(percent) % книги")
    }

    /// Отрывок с начала медленного участка: он прочитан, спойлеров нет. Аудиокниги,
    /// выгруженные в iCloud и книги без `outline.json` — без отрывка.
    static func loadExcerpt(_ spot: YearRecap.Spot, store: LibraryStore) async -> String? {
        guard let record = await store.book(id: spot.book.id), !record.format.isAudio, !record.isOffloaded,
              let outline = await store.outline(for: record.id),
              let document = try? await store.open(record) else { return nil }
        let locator = outline.locator(at: spot.start)
        let text = await BookSearchService(document: document, settings: ReaderSettings()).chapterText(at: locator.spineIndex)
        return YearRecap.excerpt(in: text, at: locator.characterOffset)
    }
}

// MARK: - Поделиться

/// Последняя карточка: сводка картинкой — сторис 1080×1920 или квадрат 1080×1080.
struct RecapShareSection: View {
    let recap: YearRecap
    @State private var shape = RecapShareCard.Shape.story
    @AppStorage("recap.hidesTitles") private var hidesTitles = false
    @State private var file: URL?

    private var card: RecapShareCard { RecapShareCard(recap: recap, shape: shape, hidesTitles: hidesTitles) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Сводка картинкой — для сторис или сообщения. Считается на устройстве, в сеть ничего не уходит.")
                .foregroundStyle(.secondary)
            let scale: CGFloat = shape == .story ? 0.5 : 0.75
            card
                .scaleEffect(scale)
                .frame(width: shape.size.width * scale, height: shape.size.height * scale)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .shadow(color: .black.opacity(0.15), radius: 8, y: 3)
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(card.spokenSummary)
            Picker("Форма", selection: $shape) {
                ForEach(RecapShareCard.Shape.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            Toggle("Скрыть названия книг", isOn: $hidesTitles)
            if let file {
                ShareLink(item: file) {
                    Label("Поделиться", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .task(id: "\(shape.rawValue)|\(hidesTitles)") { file = card.pngFile() }
    }
}

/// Сводка итогов картинкой. Цвета свои, не системные: картинка уходит из приложения,
/// и тёмная тема телефона на ней не нужна. Шрифт — без Dynamic Type по той же причине.
public struct RecapShareCard: View {
    public enum Shape: String, CaseIterable, Identifiable, Sendable {
        case story, square

        public var id: String { rawValue }
        public var title: String { self == .story ? String(localized: "Сторис") : String(localized: "Квадрат") }
        /// Размер в точках; картинка — втрое крупнее: 1080×1920 и 1080×1080.
        public var size: CGSize { self == .story ? CGSize(width: 360, height: 640) : CGSize(width: 360, height: 360) }
    }

    let recap: YearRecap
    let shape: Shape
    let hidesTitles: Bool

    public init(recap: YearRecap, shape: Shape, hidesTitles: Bool) {
        self.recap = recap
        self.shape = shape
        self.hidesTitles = hidesTitles
    }

    private let ink = Color.white
    private let accent = Color(red: 1.0, green: 0.74, blue: 0.38)

    private var heading: String {
        switch recap.period {
        case .year(let year): String(localized: "\(String(year)) в книгах")
        case .month(let year, let month): String(localized: "\(YearRecapView.monthTitle(year: year, month: month)) в книгах")
        }
    }

    private struct Stat: Identifiable {
        let value: String
        let label: String
        var id: String { label }
    }

    private var stats: [Stat] {
        var list: [Stat] = []
        if recap.totalSeconds > 0 {
            list.append(Stat(value: "\(Int((recap.totalSeconds / 3600).rounded()))", label: String(localized: "часов с книгой")))
        }
        if !recap.finished.isEmpty { list.append(Stat(value: "\(recap.finished.count)", label: String(localized: "дочитано книг"))) }
        if recap.pages > 0 { list.append(Stat(value: recap.pages.formatted(), label: String(localized: "условных страниц"))) }
        if recap.daysRead > 0 { list.append(Stat(value: "\(recap.daysRead)", label: String(localized: "дней с книгой"))) }
        if recap.longestStreak > 1 { list.append(Stat(value: "\(recap.longestStreak)", label: String(localized: "дней подряд — рекорд"))) }
        if recap.quoteCount > 0 { list.append(Stat(value: "\(recap.quoteCount)", label: String(localized: "цитат"))) }
        return Array(list.prefix(shape == .story ? 6 : 4))
    }

    private var lines: [String] {
        var lines: [String] = []
        if let author = recap.topAuthors.first, author.books > 1 { lines.append(String(localized: "Автор года — \(author.name)")) }
        if !hidesTitles, let top = recap.topBook { lines.append(String(localized: "Книга года — «\(top.book.title)»")) }
        if let time = recap.busiestTimeOfDay { lines.append(RecapCardView.timeOfDay(time)) }
        return lines
    }

    /// Цитата на сторис — последняя, если она не длинная: место внизу пустует.
    private var storyQuote: YearRecap.Quote? {
        [recap.lastQuote, recap.longestQuote].compactMap { $0 }.first { $0.text.count <= 220 }
    }

    /// То же, что на картинке, — текстом для VoiceOver.
    var spokenSummary: String {
        ([heading] + stats.map { "\($0.value) \($0.label)" } + lines + [(shape == .story ? storyQuote : nil).map { "«\($0.text)»" }].compactMap { $0 }).joined(separator: ". ")
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: shape == .story ? 22 : 14) {
            Text(heading)
                .font(.system(size: shape == .story ? 34 : 26, weight: .heavy, design: .rounded))
                .foregroundStyle(accent)
                .lineLimit(2)
                .minimumScaleFactor(0.6)
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: shape == .story ? 18 : 10) {
                ForEach(0..<((stats.count + 1) / 2), id: \.self) { row in
                    GridRow {
                        ForEach(stats[(row * 2)..<min(row * 2 + 2, stats.count)]) { stat in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(stat.value)
                                    .font(.system(size: shape == .story ? 40 : 30, weight: .bold, design: .rounded))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.5)
                                Text(stat.label)
                                    .font(.system(size: 12, weight: .medium))
                                    .opacity(0.75)
                                    .lineLimit(2)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
            if shape == .story {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(lines, id: \.self) { line in
                        Text(line).font(.system(size: 15, weight: .medium)).lineLimit(2)
                    }
                }
                if let quote = storyQuote, shape == .story {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("«\(quote.text)»")
                            .font(.system(size: 17, design: .serif))
                            .lineLimit(7)
                        if !hidesTitles, !quote.book.isEmpty {
                            Text(quote.book).font(.system(size: 12)).opacity(0.7)
                        }
                    }
                    .padding(.top, 6)
                }
                Spacer(minLength: 0)
            }
            if shape == .square { Spacer(minLength: 0) }
            HStack(spacing: 6) {
                Image(systemName: "book.closed.fill")
                Text("MBook")
            }
            .font(.system(size: 12, weight: .semibold))
            .opacity(0.6)
        }
        .foregroundStyle(ink)
        .padding(shape == .story ? 30 : 24)
        .frame(width: shape.size.width, height: shape.size.height, alignment: .topLeading)
        .background(
            LinearGradient(colors: [Color(red: 0.16, green: 0.12, blue: 0.30), Color(red: 0.42, green: 0.16, blue: 0.32)],
                           startPoint: .top, endPoint: .bottom)
        )
        .environment(\.dynamicTypeSize, .large)
        .environment(\.colorScheme, .dark)
    }

    @MainActor
    func cgImage() -> CGImage? {
        let renderer = ImageRenderer(content: self)
        renderer.scale = 3
        renderer.proposedSize = ProposedViewSize(shape.size)
        return renderer.cgImage
    }

    /// PNG во временной папке: так картинку примут и «Сохранить изображение», и мессенджеры.
    @MainActor
    func pngFile() -> URL? {
        guard let image = cgImage() else { return nil }
        let name = String(localized: "Итоги \(heading).png").replacingOccurrences(of: "/", with: "-")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? url : nil
    }
}

// MARK: - Плашка на полке

/// Ненавязчивая плашка на полке в декабре и январе: «Итоги 2026 готовы». Закрытая
/// за этот год больше не показывается; если за год нечего показать — её нет.
public struct YearRecapBanner: View {
    let store: LibraryStore
    let insets: EdgeInsets
    @AppStorage("recap.bannerDismissedYear") private var dismissedYear = 0
    @State private var year: Int?
    @State private var showsRecap = false

    /// Отступы — внутри: пустая плашка места на полке не занимает.
    public init(store: LibraryStore, insets: EdgeInsets = EdgeInsets()) {
        self.store = store
        self.insets = insets
    }

    public var body: some View {
        // Стек есть всегда, даже пустой: у пустого `Group` задача проверки не запустилась бы.
        VStack(spacing: 0) {
            if let year, year != dismissedYear {
                HStack(spacing: 12) {
                    Image(systemName: "sparkles")
                        .font(.title3)
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Итоги \(String(year)) готовы").font(.subheadline.weight(.semibold))
                        Text("Часы, книги, темп и цитаты года").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Button("Смотреть") { showsRecap = true }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                    Button {
                        withAnimation { dismissedYear = year }
                    } label: {
                        Image(systemName: "xmark").font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Скрыть итоги года")
                }
                .padding(12)
                .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
                .padding(insets)
                .sheet(isPresented: $showsRecap) {
                    NavigationStack {
                        YearRecapView(store: store, period: .year(year))
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) { Button("Готово") { showsRecap = false } }
                            }
                    }
                    #if os(macOS)
                    .frame(minWidth: 520, minHeight: 720)
                    #endif
                }
            }
        }
        .task { await check() }
    }

    private func check() async {
        guard let candidate = YearRecap.bannerYear(now: Date()), candidate != dismissedYear else { return }
        let sessions = await store.readingSessions()
        let history = await store.readingHistory()
        let calendar = Calendar.current
        let paper = await store.paperBooks()
        let hasData = sessions.contains { calendar.component(.year, from: $0.startedAt) == candidate }
            || history.contains { $0.finishedAt.map { calendar.component(.year, from: $0) == candidate } ?? false }
            || paper.contains { $0.finishedAt.map { calendar.component(.year, from: $0) == candidate } ?? false }
        year = hasData ? candidate : nil
    }
}

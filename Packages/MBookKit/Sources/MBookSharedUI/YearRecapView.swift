import Charts
import ImageIO
import MBookLibrary
import SwiftUI

/// Цель на год — книг.
public enum YearGoal {
    public static var books: Int {
        get { UserDefaults.standard.object(forKey: "goal.booksPerYear") as? Int ?? 24 }
        set { UserDefaults.standard.set(newValue, forKey: "goal.booksPerYear") }
    }
}

/// «Итоги года»: что прочитано, сколько времени, лучшее.
public struct YearRecapView: View {
    let store: LibraryStore
    @State private var year = Calendar.current.component(.year, from: Date())
    @State private var years: [Int] = []
    @State private var recap: YearRecap?
    @State private var shareFile: URL?

    public init(store: LibraryStore) {
        self.store = store
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if years.count > 1 {
                    Picker("Год", selection: $year) {
                        ForEach(years, id: \.self) { Text(String($0)).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
                if let recap {
                    content(recap)
                } else {
                    ProgressView().frame(maxWidth: .infinity)
                }
            }
            .padding(16)
        }
        .navigationTitle("Итоги \(String(year))")
        .toolbar {
            if let shareFile {
                ToolbarItem(placement: .primaryAction) {
                    ShareLink(item: shareFile) { Image(systemName: "square.and.arrow.up") }
                        .accessibilityLabel("Поделиться итогами")
                }
            }
        }
        .task(id: year) { await load() }
    }

    @ViewBuilder
    private func content(_ recap: YearRecap) -> some View {
        RecapSummaryCard(recap: recap)

        tile(String(localized: "Время")) {
            Text(ReadingStats.duration(recap.totalSeconds)).font(.title2.weight(.semibold))
            if let month = recap.bestMonth {
                Text("Больше всего — в \(Self.monthName(month, prepositional: true))").foregroundStyle(.secondary)
            }
            Chart(Array(recap.monthlySeconds.enumerated()), id: \.offset) { month, seconds in
                BarMark(x: .value("Месяц", Self.monthName(month, prepositional: false)), y: .value("Минуты", seconds / 60))
                    .foregroundStyle(month == recap.bestMonth ? Color.orange : Color.accentColor.opacity(0.6))
            }
            .chartYAxisLabel(String(localized: "мин"))
            .frame(height: 150)
        }

        HStack(spacing: 12) {
            tile(String(localized: "Самый длинный день")) {
                if let day = recap.longestDay {
                    Text(ReadingStats.duration(day.seconds)).font(.title3.weight(.semibold))
                    Text(day.date.formatted(.dateTime.day().month(.wide))).foregroundStyle(.secondary)
                } else {
                    Text("—")
                }
            }
            tile(String(localized: "Серия")) {
                Text("\(recap.longestStreak) дн.").font(.title3.weight(.semibold))
                Text("подряд с книгой").foregroundStyle(.secondary)
            }
        }

        if let top = recap.topBook {
            tile(String(localized: "Дольше всего читали")) {
                Text(top.book.title).font(.headline)
                Text("\(top.book.authorLine) · \(ReadingStats.duration(top.seconds))").foregroundStyle(.secondary)
            }
        }

        if !recap.finished.isEmpty {
            tile(String(localized: "Дочитано: \(recap.finished.count)")) {
                ForEach(recap.finished) { item in
                    HStack {
                        Text(item.book.title).lineLimit(1)
                        if item.withoutFile {
                            Image(systemName: "clock.arrow.circlepath").font(.caption).foregroundStyle(.secondary)
                                .accessibilityLabel("Прочитана без файла")
                                .help("Из истории другого сервиса — без файла")
                        }
                        Spacer()
                        if let rating = item.book.rating {
                            Text(String(repeating: "★", count: rating)).foregroundStyle(.orange).font(.caption)
                        }
                        Text(item.finishedAt.formatted(.dateTime.day().month(.abbreviated))).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }

        if !recap.topAuthors.isEmpty {
            tile(String(localized: "Авторы года")) {
                ForEach(recap.topAuthors, id: \.name) { author in
                    LabeledContent(author.name, value: "\(author.books)")
                }
            }
        }

        if !recap.quotes.isEmpty {
            tile(String(localized: "Цитаты года")) {
                ForEach(Array(recap.quotes.enumerated()), id: \.offset) { _, quote in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("«\(quote.text)»").font(.system(.callout, design: .serif))
                        Text(quote.book).font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }

    private func tile<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color.platformSecondaryBackground, in: RoundedRectangle(cornerRadius: 14))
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

    private func load() async {
        let books = await store.books()
        let sessions = await store.readingSessions()
        let history = await store.readingHistory()
        years = YearRecap.years(sessions: sessions, history: history)
        var highlights: [UUID: [Highlight]] = [:]
        for book in books {
            let list = await store.annotations(for: book.id).highlights
            if !list.isEmpty { highlights[book.id] = list }
        }
        let made = YearRecap.make(year: year, books: books, sessions: sessions, highlights: highlights, goal: YearGoal.books,
                                  history: history)
        recap = made
        shareFile = Self.renderShareCard(made)
    }

    /// Карточка итогов картинкой — поделиться.
    static func renderShareCard(_ recap: YearRecap) -> URL? {
        let renderer = ImageRenderer(content: RecapSummaryCard(recap: recap).frame(width: 360).padding(20).background(Color.white))
        renderer.scale = 3
        guard let image = renderer.cgImage else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(String(localized: "Итоги \(recap.year).png"))
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? url : nil
    }
}

/// Главная карточка: книг против цели, часы, страницы.
struct RecapSummaryCard: View {
    let recap: YearRecap

    var body: some View {
        HStack(spacing: 18) {
            ZStack {
                Circle().stroke(Color.orange.opacity(0.2), lineWidth: 10)
                Circle().trim(from: 0, to: recap.goalFraction)
                    .stroke(Color.orange, style: StrokeStyle(lineWidth: 10, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                VStack(spacing: 0) {
                    Text("\(recap.finished.count)").font(.title.weight(.bold))
                    Text("из \(recap.goal)").font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(width: 96, height: 96)
            VStack(alignment: .leading, spacing: 4) {
                Text("\(String(recap.year)) в книгах").font(.headline)
                Text("\(Int(recap.totalSeconds / 3600)) ч чтения").font(.subheadline)
                Text("\(recap.pages) страниц").font(.subheadline).foregroundStyle(.secondary)
                if recap.goalFraction >= 1 {
                    Label("Цель выполнена", systemImage: "checkmark.seal.fill").font(.caption).foregroundStyle(.green)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .background(
            LinearGradient(colors: [Color.orange.opacity(0.12), Color.pink.opacity(0.08)], startPoint: .topLeading, endPoint: .bottomTrailing),
            in: RoundedRectangle(cornerRadius: 16)
        )
    }
}

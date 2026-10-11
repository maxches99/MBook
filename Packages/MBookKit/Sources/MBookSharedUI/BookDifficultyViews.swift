import Charts
import MBookDomain
import MBookLibrary
import MBookReader
import SwiftUI

// MARK: - Сложность книги в карточке (ADR-087)

/// Разделы карточки книги «Сложность для меня»: итог, уровень текста, кривая по главам
/// и незнакомые слова с «В словарик» и «Знаю». Книга на родном языке, без текста или
/// на языке без частотного списка — разделов нет совсем.
public struct BookDifficultySection: View {
    let record: BookRecord
    let store: LibraryStore
    @State private var center = BookDifficultyCenter.shared
    @State private var showsAllWords = false
    @State private var adding: Set<String> = []

    public init(record: BookRecord, store: LibraryStore) {
        self.record = record
        self.store = store
    }

    public var body: some View {
        Group {
            switch center.state(for: record) {
            case .unavailable:
                EmptyView()
            case .pending:
                Section("Сложность для меня") {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(center.working == record.id
                             ? String(localized: "Считаю слова книги…") : String(localized: "Сложность посчитается в фоне"))
                            .foregroundStyle(.secondary)
                    }
                }
            case .ready(let difficulty):
                summary(difficulty)
                if difficulty.chapters.compactMap({ $0 }).count >= 2 { curve(difficulty) }
                if !difficulty.topUnknown.isEmpty { words(difficulty) }
            }
        }
        .task(id: record.id) { center.prioritize(record, store: store) }
    }

    private func summary(_ difficulty: BookDifficulty) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text(difficulty.summary).font(.headline)
                Text(verdictLine(difficulty)).font(.callout).foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)
            LabeledContent("Незнакомых слов") {
                Text(difficulty.unknownShare.formatted(.percent.precision(.fractionLength(1)))).monospacedDigit()
            }
            LabeledContent("Разных незнакомых") { Text("\(difficulty.distinctUnknown)").monospacedDigit() }
            LabeledContent("Уровень текста") { Text(difficulty.textLevel.title) }
            LabeledContent("Слов в предложении") {
                Text(difficulty.averageSentenceLength.formatted(.number.precision(.fractionLength(0)))).monospacedDigit()
            }
            Picker("Мой уровень", selection: Binding(get: { center.level }, set: { center.setLevel($0) })) {
                ForEach(WordWiseLevel.allCases, id: \.self) { Text($0.title).tag($0) }
            }
        } header: {
            Text("Сложность для меня")
        } footer: {
            Text("По частотному словарю языка, вашему уровню, словам «Знаю» и выученным словам словарика. Страница — 2 000 знаков.")
        }
    }

    private func verdictLine(_ difficulty: BookDifficulty) -> String {
        switch difficulty.verdict {
        case .easy: String(localized: "Легко: можно читать без словаря")
        case .fit: String(localized: "В самый раз: со словарём, но связно")
        case .hard: String(localized: "Трудно: незнакомых слов больше 5 %")
        }
    }

    private struct ChapterPoint: Identifiable {
        let chapter: Int
        let share: Double
        var id: Int { chapter }
    }

    private func curve(_ difficulty: BookDifficulty) -> some View {
        let points = difficulty.chapters.enumerated().compactMap { index, share in
            share.map { ChapterPoint(chapter: index + 1, share: $0) }
        }
        return Section("По главам") {
            Chart(points) { point in
                BarMark(x: .value("Глава", point.chapter), y: .value("Незнакомых", point.share * 100))
                    .foregroundStyle(point.share > 0.05 ? Color.orange : Color.accentColor)
            }
            .chartYAxisLabel("%")
            .chartXAxisLabel("Глава")
            .frame(height: 140)
            .padding(.vertical, 6)
            .accessibilityLabel("Доля незнакомых слов по главам")
        }
    }

    private func words(_ difficulty: BookDifficulty) -> some View {
        let list = showsAllWords ? difficulty.topUnknown : Array(difficulty.topUnknown.prefix(8))
        return Section {
            ForEach(list) { word in
                wordRow(word, language: difficulty.language)
            }
            if difficulty.topUnknown.count > 8 {
                Button(showsAllWords ? String(localized: "Свернуть") : String(localized: "Ещё слова")) {
                    withAnimation { showsAllWords.toggle() }
                }
            }
        } header: {
            Text("Чаще всего встретятся")
        } footer: {
            Text("«Знаю» — слово перестанет считаться новым во всех книгах этого языка.")
        }
    }

    private func wordRow(_ word: BookDifficulty.Word, language: String) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(word.lemma).font(.body)
                if WordWiseKey.make(word.surface) != word.id {
                    Text(word.surface).font(.caption).foregroundStyle(.secondary)
                }
            }
            Text("×\(word.count)").font(.caption).foregroundStyle(.secondary).monospacedDigit()
            Spacer()
            if center.isInVocabulary(word, language: language) {
                Label("В словарике", systemImage: "checkmark").labelStyle(.iconOnly).foregroundStyle(.green)
                    .accessibilityLabel("В словарике")
            } else {
                Button {
                    adding.insert(word.id)
                    Task {
                        await center.addToVocabulary(word, record: record, language: language)
                        adding.remove(word.id)
                    }
                } label: {
                    Label("В словарик", systemImage: "plus.circle")
                }
                .labelStyle(.iconOnly)
                .disabled(adding.contains(word.id))
                .help("Добавить в словарик")
            }
            Button("Знаю") { center.markKnown(word, language: language) }
        }
        .buttonStyle(.borderless)
    }
}

/// Отдельный лист со сложностью — на Mac, где у книги нет своей карточки.
public struct BookDifficultySheet: View {
    let record: BookRecord
    let store: LibraryStore
    @Environment(\.dismiss) private var dismiss

    public init(record: BookRecord, store: LibraryStore) {
        self.record = record
        self.store = store
    }

    public var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(record.title).font(.headline)
                        Text(record.authorLine).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                BookDifficultySection(record: record, store: store)
            }
            .navigationTitle("Сложность для меня")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 520)
        #endif
    }
}

/// Метка на обложке полки: «B2 · 6» — уровень текста и новых слов на страницу.
/// Видна, только если включена в настройках, и только у посчитанных книг.
public struct BookDifficultyBadge: View {
    let record: BookRecord
    @AppStorage(BookDifficultyCenter.shelfBadgeKey) private var isOn = false
    @State private var center = BookDifficultyCenter.shared

    public init(record: BookRecord) {
        self.record = record
    }

    public var body: some View {
        if isOn, case .ready(let difficulty) = center.state(for: record) {
            Text(difficulty.badge)
                .font(.caption2.weight(.bold))
                .monospacedDigit()
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(color(difficulty.verdict).opacity(0.85), in: Capsule())
                .padding(6)
                .accessibilityLabel(difficulty.summary)
                .help(difficulty.summary)
        }
    }

    private func color(_ verdict: ReadingDifficulty) -> Color {
        switch verdict {
        case .easy: .green
        case .fit: .blue
        case .hard: .orange
        }
    }
}

/// Тумблер метки — в настройках приложения.
public struct BookDifficultyBadgeToggle: View {
    @AppStorage(BookDifficultyCenter.shelfBadgeKey) private var isOn = false

    public init() {}

    public var body: some View {
        Toggle("Сложность на обложках", isOn: $isOn)
            .help("Уровень текста и новых слов на страницу у книг на иностранном языке")
    }
}

// MARK: - Словарный запас в статистике (ADR-087)

/// График «Словарный запас»: сколько слов знакомо к концу каждого месяца — выученные
/// слова словарика и отметки «Знаю». Слов нет — раздела нет.
struct VocabularyGrowthSection: View {
    let store: LibraryStore
    let books: [BookRecord]
    @State private var growth: (initial: Int, months: [VocabularyGrowth.Month]) = (0, [])

    var body: some View {
        Group {
            if let last = growth.months.last {
                Section {
                    Chart(growth.months.suffix(12)) { month in
                        BarMark(x: .value("Месяц", month.start, unit: .month), y: .value("Слов", month.total))
                            .foregroundStyle(Color.accentColor.gradient)
                    }
                    .frame(height: 160)
                    .padding(.vertical, 6)
                    LabeledContent("Знакомых слов") { Text("\(last.total)").monospacedDigit() }
                    LabeledContent("За этот месяц") { Text("+\(last.added)").monospacedDigit() }
                } header: {
                    Text("Словарный запас")
                } footer: {
                    Text("Выученные слова словарика и слова, отмеченные «Знаю» в подсказках над строкой.")
                }
            }
        }
        .task(id: books.count) { growth = await Self.load(store: store, books: books) }
    }

    static func load(store: LibraryStore, books: [BookRecord]) async -> (initial: Int, months: [VocabularyGrowth.Month]) {
        var words: [(word: VocabularyWord, bookLanguage: String?)] = []
        for book in books where !book.format.isAudio {
            for word in await store.annotations(for: book.id).words { words.append((word, book.language)) }
        }
        let known = WordWiseKnown()
        var marks = VocabularyGrowth.learnedMarks(words)
        for language in WordFrequency.supportedLanguages {
            let dates = known.dates(language: language)
            for key in known.words(language: language) {
                marks.append(.init(language: language, key: key, date: dates[key]))
            }
        }
        return VocabularyGrowth.months(marks)
    }
}

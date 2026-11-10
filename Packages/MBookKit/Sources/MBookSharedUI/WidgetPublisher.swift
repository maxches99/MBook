import Foundation
import ImageIO
import MBookLibrary
import UniformTypeIdentifiers
#if canImport(WidgetKit)
import WidgetKit
#endif

/// Приложение → виджеты: собрать снимок, положить обложку, попросить систему
/// перерисовать. Зовётся, когда сдвинули место, закрыли книгу, ушли с экрана.
@MainActor
public enum WidgetPublisher {
    public static var goalMinutes: Int {
        get { UserDefaults.standard.object(forKey: "goal.minutes") as? Int ?? 20 }
        set { UserDefaults.standard.set(newValue, forKey: "goal.minutes") }
    }

    /// Снимок собран — его же берёт мост к часам (ADR-093): книга, цель, серия,
    /// цитаты и слова дня у часов те же, что у виджетов.
    public static var didPublish: (@MainActor (WidgetSnapshot) -> Void)?

    public static func publish(_ store: LibraryStore) async {
        // Подборка дня: сегодняшняя и неделя вперёд — для «Цитаты дня» и уведомлений
        // (они нужны и там, где виджетов нет, — на Mac).
        let digest = await QuoteDigestService.refresh(store)
        // Сроки «дочитать к» (ADR-088): напоминания — и на Mac, план на сегодня — виджетам.
        let deadlines = await DeadlineReminders.refresh(store)
        // Книги в реальном времени (ADR-102): окно уведомлений сдвигается — и на Mac.
        await RealTimeReminders.refresh(store)
        // Кому дали почитать (ADR-119): выдачи синхронизируются — напоминания ставит каждое устройство.
        await PaperLoanReminders.refresh(store)
        guard let directory = WidgetSnapshot.directory else { return }
        let books = await store.books()
        let sessions = await store.readingSessions()
        var highlights: [UUID: [Highlight]] = [:]
        var words: [WordOfTheDay.Candidate] = []
        for book in books {
            let annotations = await store.annotations(for: book.id)
            if !annotations.highlights.isEmpty { highlights[book.id] = annotations.highlights }
            words += annotations.words.map { WordOfTheDay.Candidate($0, title: book.title, bookID: book.id) }
        }
        var snapshot = WidgetSnapshot.make(books: books, sessions: sessions, highlights: highlights, goalMinutes: goalMinutes)
        var daily: [String: WidgetSnapshot.Quote] = [:]
        for day in digest {
            guard let first = day.items.first else { continue }
            daily[day.key] = WidgetSnapshot.Quote(text: first.highlight.text, note: first.highlight.note, title: first.book.title,
                                                  author: first.book.authorLine, bookID: first.book.id)
        }
        snapshot.daily = daily.isEmpty ? nil : daily
        let plan = WordOfTheDay.plan(words, from: Date())
        snapshot.dailyWords = plan.isEmpty ? nil : plan
        let plans = Dictionary(uniqueKeysWithValues: deadlines.items.map { ($0.book.id, $0.plan) })
        func withDeadline(_ book: WidgetSnapshot.Book) -> WidgetSnapshot.Book {
            var book = book
            book.deadline = plans[book.id].flatMap { WidgetSnapshot.Book.Deadline($0) }
            return book
        }
        snapshot.current = snapshot.current.map(withDeadline)
        snapshot.recent = snapshot.recent?.map(withDeadline)
        // Обложки — у текущей и у недавних: их показывает виджет, если текущую скрыл фокус.
        for book in [snapshot.current].compactMap({ $0 }) + (snapshot.recent ?? []) {
            guard let file = book.coverFile, !FileManager.default.fileExists(atPath: directory.appendingPathComponent(file).path),
                  let record = books.first(where: { $0.id == book.id }), let data = await store.coverData(for: record) else { continue }
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? thumbnail(data)?.write(to: directory.appendingPathComponent(file))
        }
        let old = WidgetSnapshot.load(from: directory)
        didPublish?(snapshot)
        guard (try? snapshot.save(to: directory)) == true else { return }
        reload(WidgetSnapshot.changedKinds(from: old, to: snapshot))
    }

    /// Цель дня сменили в настройках: поправить снимок сразу, не собирая его заново,
    /// и перерисовать только виджеты чтения. Степпер шагает по 5 минут — перезагрузка
    /// одна, через секунду после последнего шага.
    public static func updateGoal(_ minutes: Int) {
        goalMinutes = minutes
        pendingGoal?.cancel()
        pendingGoal = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let directory = WidgetSnapshot.directory else { return }
            var snapshot = WidgetSnapshot.load(from: directory)
            guard snapshot.updatedAt != .distantPast, snapshot.goalMinutes != minutes else { return }
            let old = snapshot
            snapshot.goalMinutes = minutes
            snapshot.updatedAt = Date()
            didPublish?(snapshot)
            guard (try? snapshot.save(to: directory)) == true else { return }
            reload(WidgetSnapshot.changedKinds(from: old, to: snapshot))
        }
    }

    private static var pendingGoal: Task<Void, Never>?

    /// Сменился фильтр фокусировки (ADR-066): виджеты чтения сами выбирают книгу
    /// под фильтр — перерисовать их, если поменялось то, что их касается.
    public static func focusDidChange(from old: FocusFilter?, to new: FocusFilter?) {
        guard FocusFilter.widgetsDiffer(old, new) else { return }
        reload([.continueReading])
    }

    static func reload(_ kinds: Set<WidgetKind>) {
        #if canImport(WidgetKit)
        for kind in WidgetKind.allCases where kinds.contains(kind) {
            WidgetCenter.shared.reloadTimelines(ofKind: kind.rawValue)
        }
        #endif
    }

    /// Виджету хватает обложки в 400 точек: больше — лишняя память у расширения.
    nonisolated static func thumbnail(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return thumbnail(from: source)
    }

    /// То же прямо из файла: ImageIO читает только нужное, без чтения всей обложки в память.
    nonisolated static func thumbnail(at url: URL) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return thumbnail(from: source)
    }

    private nonisolated static func thumbnail(from source: CGImageSource) -> Data? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 400,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }
}

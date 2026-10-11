import Foundation
import MBookLibrary
import MBookOPDS
import MBookSync
import Observation

/// Прочитанные главы потоковых комиксов для экранов (ADR-075): отметки в
/// списке глав серии и «Продолжить». Пишет читалка страниц при перелистывании,
/// хранит `ChapterReadStore` — отдельный файл, место чтения страницы
/// (`PageStreamModel`) не трогается.
@MainActor
@Observable
public final class ChapterReadCenter {
    public static let shared = ChapterReadCenter(store: ChapterReadStore(root: LibraryStore.defaultRoot()))

    /// Отметки по источнику и каноническому адресу главы — то, что уже загружено.
    private(set) var marks: [String: [String: ChapterReadMark]] = [:]
    /// Тот же экземпляр отдаётся синхронизации профиля (ADR-074).
    let store: ChapterReadStore
    @ObservationIgnored private var observer: NSObjectProtocol?

    init(store: ChapterReadStore) {
        self.store = store
        // Отметки пришли с другого устройства или из файла профиля — загруженное перечитать.
        observer = NotificationCenter.default.addObserver(forName: .profileDidSync, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                Task { for source in self.marks.keys { await self.load(source: source) } }
            }
        }
    }

    /// Отметки источника; первый раз — с диска.
    func load(source: String) async {
        marks[source] = await store.marks(source: source)
    }

    func marks(source: String) -> [String: ChapterReadMark] { marks[source] ?? [:] }

    func mark(source: String, chapter: String) -> ChapterReadMark? {
        marks[source]?[ChapterReadMarks.canonical(chapter)]
    }

    /// Читалка перелистнула страницу.
    func record(source: String, chapter: String, page: Int, pageCount: Int) {
        let key = ChapterReadMarks.canonical(chapter)
        let mark = ChapterReadMarks.mark(marks[source]?[key], source: source, chapter: key, page: page, pageCount: pageCount)
        marks[source, default: [:]][key] = mark
        Task { await store.record(source: source, chapter: key, page: page, pageCount: pageCount, at: mark.modifiedAt) }
    }

    func setFinished(_ finished: Bool, source: String, chapter: String) async {
        let key = ChapterReadMarks.canonical(chapter)
        marks[source, default: [:]][key] = await store.setFinished(finished, source: source, chapter: key)
    }

    /// С какой главы продолжать серию: индекс в `chapters` и страница.
    func continuation(source: String, chapters: [String]) -> (index: Int, page: Int)? {
        ChapterReadMarks.continuation(chapters: chapters.map(ChapterReadMarks.canonical), marks: marks(source: source))
    }
}

/// Куда читалка страниц записывает прочитанное: источник и глава.
struct ChapterReadKey {
    let source: String
    let chapter: String
}

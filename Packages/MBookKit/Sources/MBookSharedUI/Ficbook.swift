import Foundation
import MBookLibrary
import MBookOPDS
import Observation
import WebKit

/// Фанфики с «Книги фанфиков» (ficbook.net). Скачивание там — только для вошедших
/// пользователей, поэтому всё идёт через вашу сессию во встроенном браузере:
/// вы входите сами, приложение пароль не видит. Работа скачивается официальной
/// кнопкой сайта — со страницы скачивания берётся ссылка на EPUB (или FB2).
public enum Ficbook {
    public static let home = URL(string: "https://ficbook.net/")!

    public static func isFicbook(_ url: URL?) -> Bool {
        url?.host()?.lowercased().hasSuffix("ficbook.net") ?? false
    }

    /// id работы из адреса: `/readfic/12345` или `/readfic/0183…-…` (UUID).
    public static func workID(_ url: URL) -> String? {
        guard isFicbook(url) else { return nil }
        let parts = url.pathComponents
        guard let index = parts.firstIndex(of: "readfic"), index + 1 < parts.count else { return nil }
        let id = parts[index + 1]
        return id.isEmpty ? nil : id
    }

    /// Страница скачивания работы — она же источник для проверки обновлений.
    public static func downloadPage(_ workID: String) -> URL {
        URL(string: "https://ficbook.net/readfic/\(workID)/download")!
    }

    /// Работы по ссылкам на странице — без дублей, по порядку.
    public static func works(in links: [String]) -> [String] {
        var seen = Set<String>()
        return links.compactMap { URL(string: $0).flatMap(workID) }.filter { seen.insert($0).inserted }
    }

    /// Куки сессии из браузера — в общее хранилище URLSession: тогда скачивание
    /// и проверка обновлений идут от вашего имени.
    @MainActor
    public static func shareCookies(from store: WKHTTPCookieStore = WKWebsiteDataStore.default().httpCookieStore) async {
        let cookies = await store.allCookies()
        for cookie in cookies where cookie.domain.lowercased().hasSuffix("ficbook.net") {
            HTTPCookieStorage.shared.setCookie(cookie)
        }
    }
}

/// Очередь скачивания работ: по одной, с паузой — сайту не нужна нагрузка,
/// а у вашего аккаунта не должно быть поводов для капчи.
@MainActor
@Observable
public final class FicbookImporter {
    public struct Failure: Identifiable, Hashable {
        public let id = UUID()
        public let work: String
        public let message: String
    }

    public private(set) var queue: [String] = []
    public private(set) var done = 0
    public private(set) var total = 0
    public private(set) var added: [String] = []
    public private(set) var skipped = 0
    public private(set) var failures: [Failure] = []
    public private(set) var isRunning = false
    public private(set) var needsLogin = false

    private let store: LibraryStore
    private var task: Task<Void, Never>?
    /// Пауза между работами, секунды.
    let pause: Double

    public init(store: LibraryStore, pause: Double = 4) {
        self.store = store
        self.pause = pause
    }

    public func enqueue(_ works: [String]) {
        let fresh = works.filter { !queue.contains($0) }
        queue += fresh
        total += fresh.count
        needsLogin = false
        start()
    }

    public func cancel() {
        task?.cancel()
        task = nil
        queue = []
        isRunning = false
    }

    private func start() {
        guard task == nil, !queue.isEmpty else { return }
        isRunning = true
        task = Task { [weak self] in
            await Ficbook.shareCookies()
            let known = Set(await self?.store.books().compactMap(\.sourceURL) ?? [])
            while let self, !Task.isCancelled, let work = self.queue.first {
                self.queue.removeFirst()
                let page = Ficbook.downloadPage(work)
                if known.contains(page) {
                    self.skipped += 1
                } else {
                    await self.download(work, page: page)
                }
                self.done += 1
                if !self.queue.isEmpty { try? await Task.sleep(for: .seconds(self.pause)) }
            }
            self?.isRunning = false
            self?.task = nil
        }
    }

    private func download(_ work: String, page: URL) async {
        do {
            switch try await LinkImporter().resolve(page, prefer: .epub) {
            case .file(let file, _):
                defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
                switch try await store.importBook(from: file) {
                case .imported(let record):
                    await store.setSource(bookID: record.id, url: page)
                    added.append(record.title)
                case .duplicate(let record):
                    if record.sourceURL == nil { await store.setSource(bookID: record.id, url: page) }
                    skipped += 1
                }
            case .choices:
                failures.append(Failure(work: work, message: String(localized: "не нашлось файла на странице скачивания")))
            }
        } catch LinkImporter.LinkError.notABook {
            // Страница скачивания без ссылок на файлы — так она выглядит без входа.
            needsLogin = true
            failures.append(Failure(work: work, message: String(localized: "нужно войти в аккаунт фикбука")))
            cancel()
        } catch {
            failures.append(Failure(work: work, message: error.localizedDescription))
        }
    }
}

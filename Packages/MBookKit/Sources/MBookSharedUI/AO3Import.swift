import Foundation
import MBookLibrary
import MBookOPDS
import SwiftUI
import WebKit

/// Вход на AO3. Большинство работ открыты всем, но автор может закрыть работу
/// для незарегистрированных. Пароль приложение не видит: вы входите сами во
/// встроенном браузере, а куки сессии переходят к обычным запросам — как у фикбука.
public enum AO3Session {
    @MainActor
    public static func shareCookies(from store: WKHTTPCookieStore = WKWebsiteDataStore.default().httpCookieStore) async {
        for cookie in await store.allCookies() where cookie.domain.lowercased().hasSuffix("archiveofourown.org") {
            HTTPCookieStorage.shared.setCookie(cookie)
        }
    }
}

/// Работы и серии AO3 на полку. Работа — одна книга; серия — все её работы по
/// порядку, с названием серии и номером в метаданных. Уже добавленные (по адресу
/// работы) пропускаются без запросов, между работами — пауза: сайт держат
/// волонтёры, и частые запросы он встречает ответом 429.
@MainActor
public final class AO3Importer {
    public struct Report: Sendable {
        public var added: [String] = []
        public var skipped = 0
        public var failures: [String] = []
        /// Какие-то работы закрыты для незарегистрированных.
        public var needsLogin = false
    }

    private let store: LibraryStore
    private let client: AO3Client
    /// Пауза между работами серии, секунды.
    let pause: Double

    public init(store: LibraryStore, client: AO3Client = AO3Client(), pause: Double = 5) {
        self.store = store
        self.client = client
        self.pause = pause
    }

    public enum Result: Sendable {
        case added(String)
        case duplicate(String)
        /// Уже на полке по адресу работы — сайт даже не спрашивали.
        case known(String)
    }

    /// Одна работа. Серия (название и номер) — если качаем серией; иначе берём
    /// первую серию со страницы работы.
    public func importWork(_ id: String, series: (title: String, index: Int)? = nil) async throws -> Result {
        let source = AO3.workURL(id)
        if let known = await store.books().first(where: { $0.sourceURL == source }) { return .known(known.title) }
        let work = try await client.work(id)
        let file = try await client.download(work)
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        switch try await store.importBook(from: file) {
        case .imported(var record):
            await store.setSource(bookID: record.id, url: source)
            await store.setSourceChapters(bookID: record.id, count: work.chapters?.published)
            let seriesInfo = series ?? work.series.first.map { ($0.title, $0.position) }
            if let seriesInfo, !seriesInfo.title.isEmpty {
                record.series = seriesInfo.title
                record.seriesIndex = Double(seriesInfo.index)
                try? await store.update(record)
            }
            return .added(record.title)
        case .duplicate(let record):
            if record.sourceURL == nil {
                await store.setSource(bookID: record.id, url: source)
                await store.setSourceChapters(bookID: record.id, count: work.chapters?.published)
            }
            return .duplicate(record.title)
        }
    }

    /// Серия целиком. `progress` — сколько сделано из скольких и что сейчас.
    public func importSeries(_ id: String, progress: (Int, Int, String) -> Void) async throws -> (title: String, report: Report) {
        let series = try await client.series(id)
        guard !series.works.isEmpty else { throw AO3Client.Failure.noDownload }
        var report = Report()
        works: for (offset, work) in series.works.enumerated() {
            try Task.checkCancellation()
            progress(offset, series.works.count, work.title)
            do {
                switch try await importWork(work.id, series: (series.title, offset + 1)) {
                case .added(let title): report.added.append(title)
                case .duplicate: report.skipped += 1
                case .known: report.skipped += 1; continue works
                }
            } catch AO3Client.Failure.restricted {
                report.needsLogin = true
                report.failures.append("«\(work.title)»: \(AO3Client.Failure.restricted.localizedDescription)")
            } catch let failure as AO3Client.Failure {
                if case .rateLimited = failure {
                    // Сайт просит передышку — остальные работы подождут следующего раза.
                    report.failures.append(failure.localizedDescription)
                    break works
                }
                report.failures.append("«\(work.title)»: \(failure.localizedDescription)")
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                report.failures.append("«\(work.title)»: \(error.localizedDescription)")
            }
            if offset + 1 < series.works.count { try await Task.sleep(for: .seconds(pause)) }
        }
        progress(series.works.count, series.works.count, "")
        return (series.title, report)
    }
}

#if os(iOS)
private typealias LoginWebRepresentable = UIViewRepresentable
#else
private typealias LoginWebRepresentable = NSViewRepresentable
#endif

private struct LoginWebView: LoginWebRepresentable {
    let webView: WKWebView
    #if os(iOS)
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ view: WKWebView, context: Context) {}
    #else
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ view: WKWebView, context: Context) {}
    #endif
}

/// Страница входа AO3 во встроенном браузере: войти, нажать «Готово».
public struct AO3LoginView: View {
    @State private var webView: WKWebView = {
        let configuration = WKWebViewConfiguration()
        // Хранилище по умолчанию: вход сохраняется между запусками.
        configuration.websiteDataStore = .default()
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.load(URLRequest(url: AO3.login))
        return view
    }()
    let onDone: () -> Void
    @Environment(\.dismiss) private var dismiss

    public init(onDone: @escaping () -> Void) {
        self.onDone = onDone
    }

    public var body: some View {
        NavigationStack {
            LoginWebView(webView: webView)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle("Вход на AO3")
                .inlineNavigationTitle()
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Отмена") { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Готово") {
                            Task {
                                await AO3Session.shareCookies()
                                onDone()
                                dismiss()
                            }
                        }
                    }
                }
        }
        #if os(macOS)
        .frame(minWidth: 700, minHeight: 600)
        #endif
    }
}

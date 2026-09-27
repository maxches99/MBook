import MBookLibrary
import MBookOPDS
import SwiftUI
import WebKit

/// Фикбук поверх общего браузера источника: какие работы на странице, какая открыта.
@MainActor
@Observable
final class FicbookBrowserModel {
    let browser = SourceBrowserModel(
        home: Ficbook.home,
        fileTypes: ["application/epub+zip", "application/x-fictionbook+xml", "application/zip", "application/octet-stream",
                    "application/x-zip-compressed", "text/fb2+xml"],
        folderPrefix: "ficbook"
    )
    /// Работы, на которые ссылается открытая страница, — «Забрать все».
    var worksOnPage: [String] = []

    init() {
        browser.onPageLoaded = { [weak self] in await self?.collectWorks() }
    }

    var currentWork: String? { browser.url.flatMap(Ficbook.workID) }

    func collectWorks() async {
        let webView = browser.webView
        // User-Agent браузера — для проверки обновлений обычными запросами:
        // с «чужим» User-Agent сайт может принять запрос за робота.
        if let agent = try? await webView.evaluateJavaScript("navigator.userAgent") as? String {
            UserDefaults.standard.set(agent, forKey: LinkImporter.ficbookUserAgentKey)
        }
        let script = "Array.from(document.querySelectorAll('a[href*=\"/readfic/\"]')).map(a => a.href)"
        let links = (try? await webView.evaluateJavaScript(script)) as? [String] ?? []
        var works = Ficbook.works(in: links)
        // Сама открытая работа — не «ещё одна на странице».
        if let current = currentWork { works.removeAll { $0 == current } }
        worksOnPage = works
    }
}

/// «С фикбука»: сайт как есть, плюс «В MBook» для работы и «Забрать все»
/// для списка — понравившиеся, сборники, подборки.
public struct FicbookBrowser: View {
    @State private var browser = FicbookBrowserModel()
    @State private var importer: FicbookImporter
    @State private var confirmsAll = false
    let onChange: () -> Void
    @Environment(\.dismiss) private var dismiss

    public init(store: LibraryStore, onChange: @escaping () -> Void) {
        _importer = State(wrappedValue: FicbookImporter(store: store))
        self.onChange = onChange
    }

    public var body: some View {
        NavigationStack {
            SourceBrowserScaffold(
                browser: browser.browser,
                fallbackTitle: String(localized: "Книга фанфиков"),
                errorTitle: String(localized: "Фикбук не открылся"),
                errorHint: String(localized: "Если сайт недоступен из вашей сети, откройте его так же, как в браузере, — например, через VPN."),
                onDone: {
                    Task { await Ficbook.shareCookies() }
                    onChange()
                    dismiss()
                },
                tools: { EmptyView() },
                bottom: { bottomBar }
            )
            .confirmationDialog(
                String(localized: "Забрать \(browser.worksOnPage.count) работ в MBook?"),
                isPresented: $confirmsAll, titleVisibility: .visible
            ) {
                Button("Забрать все") { importer.enqueue(browser.worksOnPage) }
            } message: {
                Text("Работы скачаются по одной, раз в несколько секунд. Уже добавленные пропускаются.")
            }
            .onChange(of: importer.added.count) { onChange() }
            .onAppear {
                browser.browser.onFile = { file, page in
                    Task { await importer.importDownloaded(file, work: page.flatMap(Ficbook.workID)) }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 900, minHeight: 700)
        #endif
    }

    @ViewBuilder
    private var bottomBar: some View {
        VStack(spacing: 8) {
            if importer.isRunning || importer.total > 0 || !importer.added.isEmpty || browser.browser.isDownloading {
                progress
            }
            HStack(spacing: 10) {
                if let work = browser.currentWork {
                    Button {
                        importer.enqueue([work])
                    } label: {
                        Label("В MBook", systemImage: "arrow.down.to.line")
                    }
                    .buttonStyle(.borderedProminent)
                }
                if browser.worksOnPage.count > 1 {
                    Button {
                        confirmsAll = true
                    } label: {
                        Label("Забрать все (\(browser.worksOnPage.count))", systemImage: "square.and.arrow.down.on.square")
                    }
                    .buttonStyle(.bordered)
                }
                Spacer(minLength: 0)
            }
        }
    }

    private var progress: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                if importer.isRunning {
                    ProgressView(value: Double(importer.done), total: Double(max(importer.total, 1)))
                    Text("\(importer.done) из \(importer.total)").font(.caption.monospacedDigit())
                    Button("Стоп") { importer.cancel() }.buttonStyle(.borderless).font(.caption)
                } else {
                    Text("Добавлено: \(importer.added.count)" + (importer.skipped > 0 ? String(localized: ", уже были: \(importer.skipped)") : ""))
                        .font(.caption)
                }
            }
            if let last = importer.added.last {
                Text("«\(last)» — на полке").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            if browser.browser.isDownloading {
                HStack { ProgressView().controlSize(.small); Text("Скачиваю…").font(.caption) }
            }
            if importer.restricted {
                Label("Фикбук не даёт скачивать работы на сайте с этим аккаунтом — только в своём приложении или с улучшенным аккаунтом. Скачайте работу в приложении «Книга фанфиков» и отправьте файл в MBook через «Поделиться»: книга сразу ляжет на полку.",
                      systemImage: "lock")
                    .font(.caption).foregroundStyle(.orange)
            } else if let work = importer.needsManualDownload {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Ссылку на файл не нашло. Откройте страницу скачивания и нажмите кнопку EPUB или FB2 на самом сайте — книга ляжет на полку.")
                        .font(.caption).foregroundStyle(.orange)
                    Button("Открыть страницу скачивания") { browser.browser.open(Ficbook.downloadPage(work)) }
                        .font(.caption.weight(.semibold))
                }
            } else if let failure = importer.failures.last {
                Text("Не вышло: \(failure.message)").font(.caption).foregroundStyle(.orange).lineLimit(3)
            }
        }
    }
}

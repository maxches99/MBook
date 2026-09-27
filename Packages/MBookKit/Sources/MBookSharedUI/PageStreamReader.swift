import ImageIO
import MBookOPDS
import SwiftUI

/// Комикс из каталога без скачивания (OPDS-PSE): страницы по одной с сервера,
/// кэш на диске, соседние — заранее. Место чтения — номер страницы; помним его
/// сами, а при первом открытии начинаем с того, что сообщил сервер (`pse:lastRead`).
@MainActor
@Observable
final class PageStreamModel {
    let stream: OPDSPageStream
    let cache: PageStreamCache
    /// Текущая страница — она же позиция прокрутки.
    var position: Int?
    private let bookmarkKey: String

    init(stream: OPDSPageStream, client: OPDSClient) {
        self.stream = stream
        cache = PageStreamCache(stream: stream, client: client)
        bookmarkKey = "opds-pse." + cache.directory.lastPathComponent
        position = stream.startPage(local: Self.bookmark(bookmarkKey))
    }

    var current: Int { position ?? 0 }
    var count: Int { stream.count }

    func open() async {
        await cache.prepare()
        await cache.prefetch(around: current)
    }

    func step(_ delta: Int) {
        let target = min(max(current + delta, 0), count - 1)
        guard target != current else { return }
        withAnimation(.easeOut(duration: 0.25)) { position = target }
    }

    func pageChanged() {
        let page = current
        UserDefaults.standard.set(["page": page, "date": Date().timeIntervalSince1970], forKey: bookmarkKey)
        Task { await cache.prefetch(around: page) }
    }

    private static func bookmark(_ key: String) -> (page: Int, date: Date)? {
        guard let saved = UserDefaults.standard.dictionary(forKey: key),
              let page = saved["page"] as? Int, let date = saved["date"] as? Double else { return nil }
        return (page, Date(timeIntervalSince1970: date))
    }
}

struct PageStreamReader: View {
    let entry: OPDSEntry
    let session: CatalogSession
    let downloads: DownloadCenter
    let isInLibrary: Bool

    @State private var model: PageStreamModel
    @FocusState private var isFocused: Bool
    @Environment(\.dismiss) private var dismiss

    init(entry: OPDSEntry, stream: OPDSPageStream, session: CatalogSession, downloads: DownloadCenter, isInLibrary: Bool) {
        self.entry = entry
        self.session = session
        self.downloads = downloads
        self.isInLibrary = isInLibrary
        _model = State(wrappedValue: PageStreamModel(stream: stream, client: session.client))
    }

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 0) {
                        ForEach(0..<model.count, id: \.self) { index in
                            StreamPage(index: index, cache: model.cache, size: geometry.size)
                                .frame(width: geometry.size.width, height: geometry.size.height)
                                // Тап у левого или правого края листает, как в читалке.
                                .contentShape(Rectangle())
                                .onTapGesture { location in
                                    if location.x < geometry.size.width / 3 {
                                        model.step(-1)
                                    } else if location.x > geometry.size.width * 2 / 3 {
                                        model.step(1)
                                    }
                                }
                        }
                    }
                    .scrollTargetLayout()
                }
                .scrollTargetBehavior(.paging)
                .scrollPosition(id: $model.position)
                .scrollIndicators(.hidden)
                // Иначе прокрутка добавляет отступ под строку навигации и
                // страница высотой в экран съезжает вниз.
                .ignoresSafeArea()
            }
            // Страница — на весь экран, строка навигации поверх неё.
            .ignoresSafeArea()
            .background(Color.black)
            .overlay(alignment: .bottom) {
                Text("\(model.current + 1) / \(model.count)")
                    .font(.caption.monospacedDigit())
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(.regularMaterial, in: Capsule())
                    .padding(10)
            }
            // Стрелки и пробел на Mac и с клавиатурой iPad.
            .focusable()
            .focusEffectDisabled()
            .focused($isFocused)
            .onKeyPress(.leftArrow) { model.step(-1); return .handled }
            .onKeyPress(.rightArrow) { model.step(1); return .handled }
            .onKeyPress(.space) { model.step(1); return .handled }
            .navigationTitle(entry.title)
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { dismiss() }
                }
                if entry.preferredAcquisition != nil {
                    // «Скачать на полку» — обычная загрузка файла, как из карточки.
                    ToolbarItem(placement: .primaryAction) {
                        DownloadButton(entry: entry, catalog: session.catalog, downloads: downloads, isInLibrary: isInLibrary)
                            .help("Скачать на полку")
                    }
                }
            }
        }
        .onChange(of: model.position) { model.pageChanged() }
        .task {
            isFocused = true
            await model.open()
        }
    }
}

/// Одна страница: картинка из кэша или сети, уменьшенная до размера экрана.
private struct StreamPage: View {
    let index: Int
    let cache: PageStreamCache
    let size: CGSize

    @State private var image: CGImage?
    @State private var error: String?
    @State private var attempt = 0
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        ZStack {
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .accessibilityLabel("Страница \(index + 1)")
            } else if let error {
                VStack(spacing: 12) {
                    Label("Страница \(index + 1) не загрузилась", systemImage: "exclamationmark.triangle")
                        .font(.headline)
                    Text(error).font(.footnote).multilineTextAlignment(.center)
                    Button("Повторить") { attempt += 1 }
                        .buttonStyle(.bordered)
                }
                .foregroundStyle(.white)
                .padding(24)
            } else {
                ProgressView().tint(.white)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: attempt) {
            error = nil
            do {
                let data = try await cache.page(index)
                let pixels = max(size.width, size.height) * displayScale
                image = await Task.detached(priority: .userInitiated) { Self.decode(data, maxPixels: pixels) }.value
                if image == nil { error = String(localized: "Сервер прислал не картинку.") }
            } catch is CancellationError {
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    /// Картинка через ImageIO сразу нужного размера: оригиналы страниц бывают
    /// по несколько тысяч точек, а в памяти держим пару соседних.
    nonisolated static func decode(_ data: Data, maxPixels: CGFloat) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(Int(maxPixels), 512),
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

extension View {
    /// Комикс — на весь экран iPhone; на Mac — лист размером с разворот.
    func comicReader<Content: View>(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Content) -> some View {
        #if os(iOS)
        fullScreenCover(isPresented: isPresented, content: content)
        #else
        sheet(isPresented: isPresented) {
            content().frame(minWidth: 640, idealWidth: 900, minHeight: 700, idealHeight: 1000)
        }
        #endif
    }
}

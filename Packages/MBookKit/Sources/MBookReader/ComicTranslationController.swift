import CoreGraphics
import Foundation
import Observation

/// Перевод комикса в открытой читалке (ADR-091): включён ли, на какой язык, что уже
/// распознано и переведено на страницах у экрана, что сейчас происходит.
///
/// Порядок работы: сначала страницы на экране, потом следующая, предыдущая и через
/// одну. Сменилась страница — недоделанное бросается и начинается с новой (готовое
/// уже в кэше на диске). В памяти — только страницы рядом с экраном.
@MainActor
@Observable
public final class ComicTranslationController {
    public enum Status: Equatable, Sendable {
        case off
        /// Нет системного перевода на устройстве (iOS до 18, macOS до 15).
        case unsupportedSystem
        case reading
        case translating
        case ready
        /// На странице не нашлось текста.
        case noText
        /// Комикс уже на языке перевода.
        case sameLanguage
        /// Языки для перевода не скачаны.
        case needsLanguages(source: String, target: String)
        /// Эту пару языков системный перевод не знает.
        case unsupportedPair(source: String, target: String)
        case failed(String)
    }

    public enum Availability: Sendable, Equatable {
        case installed, downloadable, unsupported
    }

    /// Страница у экрана: реплики и перевод, если он уже есть.
    public struct Page: Equatable, Sendable {
        public var text: ComicPageText
        public var translation: ComicPageTranslation?
    }

    /// Реплика на показ: что написать и оригинал ли это.
    public struct Shown: Identifiable, Equatable, Sendable {
        public var block: ComicTextBlock
        public var text: String
        public var isOriginal: Bool
        public var id: Int { block.id }
    }

    /// Реплика, открытая долгим нажатием: оригинал и перевод.
    public struct Inspection: Identifiable, Equatable, Sendable {
        public var page: Int
        public var block: Int
        public var original: String
        public var translation: String?
        public var source: String?
        public var id: String { "\(page)-\(block)" }
    }

    public private(set) var isEnabled: Bool
    public private(set) var targetLanguage: String
    public private(set) var status: Status = .off
    public private(set) var pages: [Int: Page] = [:]
    /// Реплики, у которых читатель тапом вернул оригинал: «страница-реплика».
    public private(set) var originals: Set<String> = []
    /// Открытая долгим нажатием реплика — для листа «Оригинал и перевод».
    public var inspected: Inspection?
    public var rightToLeft: Bool {
        didSet {
            guard rightToLeft != oldValue else { return }
            // Порядок реплик хранится с распознанным: другой порядок — другая папка кэша.
            pages.removeAll()
            refocus()
        }
    }

    public let broker: InterlinearBroker
    public let bookKey: String
    /// Язык комикса из ComicInfo или каталога (BCP 47); nil — по тексту страницы.
    public let bookLanguage: String?
    /// Проверка, скачаны ли языки, — даёт экран (`Translation` есть только у SwiftUI-слоя).
    public var checkAvailability: (@MainActor (String, String) async -> Availability?)?

    /// Есть ли на устройстве системный перевод с сессией.
    public static var isSupported: Bool { InterlinearController.isSupported }

    private let pageCount: Int
    private let load: @Sendable (Int) async -> Data?
    private let cache: ComicTranslationCache
    private let defaults: UserDefaults
    private var translate: ComicTranslationCache.Translate
    private var visible: [Int] = []
    private var worker: Task<Void, Never>?
    private var waitingForLanguages: Task<Void, Never>?
    private var availability: [String: Availability] = [:]
    /// Насколько далеко от экрана держать страницы в памяти.
    static let keep = 3

    public init(bookKey: String, bookLanguage: String?, pageCount: Int, rightToLeft: Bool,
                load: @escaping @Sendable (Int) async -> Data?, cache: ComicTranslationCache = .shared,
                broker: InterlinearBroker = InterlinearBroker(), defaults: UserDefaults = .standard,
                translate: ComicTranslationCache.Translate? = nil) {
        self.bookKey = bookKey
        self.bookLanguage = ComicTranslationLanguages.source(of: bookLanguage)
        self.pageCount = pageCount
        self.rightToLeft = rightToLeft
        self.load = load
        self.cache = cache
        self.broker = broker
        self.defaults = defaults
        self.translate = translate ?? { [broker] texts, source, target in
            try await broker.translate(texts, from: source, to: target)
        }
        isEnabled = defaults.bool(forKey: Self.enabledKey(bookKey))
        targetLanguage = defaults.string(forKey: Self.targetKey) ?? InterlinearSettings.readerLanguage
    }

    nonisolated static func enabledKey(_ book: String) -> String { "comic.translate.book.\(book)" }
    nonisolated static let targetKey = "comic.translate.target"

    // MARK: - Включение и язык

    public func setEnabled(_ value: Bool) {
        guard value != isEnabled else { return }
        isEnabled = value
        defaults.set(value, forKey: Self.enabledKey(bookKey))
        if value {
            refocus()
        } else {
            stop()
            status = .off
        }
    }

    public func setTarget(_ language: String) {
        guard language != targetLanguage else { return }
        targetLanguage = language
        defaults.set(language, forKey: Self.targetKey)
        for key in pages.keys { pages[key]?.translation = nil }
        originals.removeAll()
        refocus()
    }

    /// Скачать языки: система сама покажет запрос; дождаться установки и продолжить.
    public func downloadLanguages() {
        guard case .needsLanguages(let source, let target) = status else { return }
        broker.prepare(from: source, to: target)
        waitingForLanguages?.cancel()
        waitingForLanguages = Task { [weak self] in
            // Проверка раз в две секунды, не дольше пяти минут.
            for _ in 0..<150 {
                try? await Task.sleep(for: .seconds(2))
                guard let self, !Task.isCancelled else { return }
                if await self.checkAvailability?(source, target) == .installed {
                    self.availability["\(source)>\(target)"] = .installed
                    self.refocus()
                    return
                }
            }
        }
    }

    // MARK: - Страницы

    /// На экране эти страницы (разворот — две, первая — главная). Работа с прежних
    /// страниц бросается.
    public func focus(_ pages: [Int]) {
        let pages = pages.filter { (0..<pageCount).contains($0) }
        guard !pages.isEmpty, pages != visible || worker == nil else { return }
        visible = pages
        refocus()
    }

    public func focus(_ page: Int) { focus([page]) }

    /// Порядок работы: страницы экрана, следующая, предыдущая, через одну.
    public nonisolated static func order(visible: [Int], pageCount: Int) -> [Int] {
        guard let first = visible.first, let last = visible.max() else { return [] }
        var result: [Int] = []
        for page in visible + [last + 1, first - 1, last + 2] where (0..<pageCount).contains(page) && !result.contains(page) {
            result.append(page)
        }
        return result
    }

    private func refocus() {
        stop()
        guard isEnabled, !visible.isEmpty else { return }
        guard Self.isSupported else {
            status = .unsupportedSystem
            return
        }
        prune()
        let order = Self.order(visible: visible, pageCount: pageCount)
        worker = Task { [weak self] in
            for (index, page) in order.enumerated() {
                guard !Task.isCancelled, let self else { return }
                // Не текущая страница не трогает статус: он про экран.
                let keepGoing = await self.process(page, current: index == 0)
                if !keepGoing { return }
            }
        }
    }

    private func stop() {
        worker?.cancel()
        worker = nil
    }

    /// Забыть страницы далеко от экрана.
    private func prune() {
        guard let first = visible.min(), let last = visible.max() else { return }
        let range = (first - Self.keep)...(last + Self.keep)
        for key in pages.keys where !range.contains(key) { pages[key] = nil }
        originals = originals.filter { key in
            guard let page = Int(key.split(separator: "-").first ?? "") else { return false }
            return range.contains(page)
        }
    }

    /// Одна страница: распознать (или взять из кэша), перевести. false — дальше не идти
    /// (языки не скачаны, пара не поддерживается).
    private func process(_ page: Int, current: Bool) async -> Bool {
        let load = load
        let rightToLeft = rightToLeft
        if pages[page] == nil, current { status = .reading }
        let text: ComicPageText?
        if let known = pages[page]?.text {
            text = known
        } else {
            text = await cache.text(book: bookKey, page: page, source: bookLanguage, rightToLeft: rightToLeft) { await load(page) }
        }
        guard !Task.isCancelled else { return false }
        guard let text else {
            if current { status = .failed(String(localized: "Страницу не удалось распознать: картинки нет или мало памяти.")) }
            return true
        }
        if pages[page] == nil { pages[page] = Page(text: text) }
        guard !text.blocks.isEmpty else {
            if current { status = .noText }
            return true
        }
        let source = bookLanguage ?? text.language
        let target = targetLanguage
        if InterlinearSettings.sameLanguage(source, target) {
            if current { status = .sameLanguage }
            return true
        }
        if let ready = pages[page]?.translation, ready.target == target {
            if current { status = .ready }
            return true
        }
        if let cached = await cache.cachedTranslation(book: bookKey, page: page, source: source, target: target),
           cached.texts.count >= text.blocks.count {
            pages[page]?.translation = cached
            if current { status = .ready }
            return true
        }
        if let source, let check = checkAvailability {
            let key = "\(source)>\(target)"
            let state: Availability?
            if let known = availability[key] {
                state = known
            } else {
                state = await check(source, target)
                if let state { availability[key] = state }
            }
            guard !Task.isCancelled else { return false }
            switch state {
            case .downloadable?:
                status = .needsLanguages(source: source, target: target)
                return false
            case .unsupported?:
                status = .unsupportedPair(source: source, target: target)
                return false
            default:
                break
            }
        }
        if current { status = .translating }
        do {
            let result = try await cache.translation(book: bookKey, page: page, text: text, source: source, target: target,
                                                     translate: translate)
            guard !Task.isCancelled else { return false }
            pages[page]?.translation = result
            if current { status = .ready }
            return true
        } catch {
            guard !Task.isCancelled else { return false }
            if current { status = .failed(error.localizedDescription) }
            return true
        }
    }

    // MARK: - Показ и касания

    /// Реплики страницы на показ: перевод, а где его нет или читатель вернул оригинал —
    /// ничего (страница видна как есть). Выключено — пусто.
    public func shown(page: Int) -> [Shown] {
        guard isEnabled, let entry = pages[page], let translation = entry.translation else { return [] }
        return entry.text.blocks.compactMap { block in
            guard let text = translation.texts[block.id] else { return nil }
            let original = originals.contains("\(page)-\(block.id)")
            return Shown(block: block, text: original ? block.text : text, isOriginal: original)
        }
    }

    /// Пропорция распознанной страницы (ширина к высоте) — для рамок реплик.
    public func aspect(page: Int) -> Double { pages[page]?.text.aspect ?? 0.7 }

    /// Реплика под точкой (доли страницы) — по рамке, в которую встаёт перевод.
    public func block(at point: CGPoint, page: Int) -> ComicTextBlock? {
        let aspect = aspect(page: page)
        return shown(page: page).first { $0.block.textBox(aspect: aspect).contains(point) }?.block
    }

    /// Тап по реплике — оригинал ↔ перевод. false — в точке реплики нет.
    @discardableResult
    public func tap(at point: CGPoint, page: Int) -> Bool {
        guard let block = block(at: point, page: page) else { return false }
        toggle(page: page, block: block.id)
        return true
    }

    public func toggle(page: Int, block: Int) {
        let key = "\(page)-\(block)"
        if originals.contains(key) { originals.remove(key) } else { originals.insert(key) }
    }

    /// Долгое нажатие — открыть оригинал и перевод. false — в точке реплики нет.
    @discardableResult
    public func inspect(at point: CGPoint, page: Int) -> Bool {
        guard let block = block(at: point, page: page) else { return false }
        inspect(page: page, block: block.id)
        return true
    }

    public func inspect(page: Int, block: Int) {
        guard let entry = pages[page], let found = entry.text.blocks.first(where: { $0.id == block }) else { return }
        inspected = Inspection(page: page, block: block, original: found.text, translation: entry.translation?.texts[block],
                               source: bookLanguage ?? entry.text.language)
    }
}

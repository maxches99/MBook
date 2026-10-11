import MBookDomain
import MBookLibrary
import MBookReader
import SwiftUI
#if canImport(Translation)
@preconcurrency import Translation
#endif
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Перевод манги и комиксов на лету (ADR-091)
//
// Поверх страницы — реплики с переводом: заливка цветом фона облачка и текст,
// подогнанный по рамке. Один и тот же SwiftUI-слой у листания на iPhone и iPad
// (через `ComicTranslationOverlayView`), на Mac, в ленте и в комиксах из каталога.

/// Реплики страницы поверх картинки. Слой — размером с показанную часть страницы
/// `source` (обрезка полей, половина разворота); реплики за её пределами не рисуются.
/// `interactive` — тап и долгое нажатие ловит сам слой (SwiftUI-экраны); в UIKit- и
/// AppKit-экранах касания разбирает экран и спрашивает контроллер.
public struct ComicTranslationOverlay: View {
    let controller: ComicTranslationController
    let page: Int
    var source = CGRect(x: 0, y: 0, width: 1, height: 1)
    var interactive = true

    public init(controller: ComicTranslationController, page: Int, source: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
                interactive: Bool = true) {
        self.controller = controller
        self.page = page
        self.source = source
        self.interactive = interactive
    }

    public var body: some View {
        GeometryReader { geometry in
            let shown = controller.shown(page: page)
            let aspect = controller.aspect(page: page)
            ZStack(alignment: .topLeading) {
                ForEach(shown) { item in
                    if let frame = Self.frame(of: item.block.textBox(aspect: aspect), source: source, in: geometry.size) {
                        let pageHeight = geometry.size.height / max(source.height, 0.01)
                        bubble(item, size: frame.size, glyph: item.block.glyphSize * pageHeight)
                            .frame(width: frame.width, height: frame.height)
                            .position(x: frame.midX, y: frame.midY)
                    }
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
        }
        .allowsHitTesting(interactive)
    }

    /// Рамка реплики в точках слоя; nil — реплика почти целиком вне показанной части.
    static func frame(of box: CGRect, source: CGRect, in size: CGSize) -> CGRect? {
        let visible = box.intersection(source)
        guard !visible.isNull, visible.width * visible.height >= box.width * box.height * 0.4 else { return nil }
        let local = ComicCrop.map(box, into: source)
        return CGRect(x: local.minX * size.width, y: local.minY * size.height,
                      width: local.width * size.width, height: local.height * size.height)
    }

    @ViewBuilder
    private func bubble(_ item: ComicTranslationController.Shown, size: CGSize, glyph: CGFloat) -> some View {
        let label = Group {
            if item.isOriginal {
                // Оригинал — просто картинка; прозрачная рамка ловит тап обратно к переводу.
                Color.clear.contentShape(Rectangle())
            } else {
                filled(item, size: size, glyph: glyph)
            }
        }
        if interactive {
            label
                .onTapGesture { controller.toggle(page: page, block: item.block.id) }
                .onLongPressGesture { controller.inspect(page: page, block: item.block.id) }
                #if os(macOS)
                .contextMenu {
                    Button("Оригинал и перевод") { controller.inspect(page: page, block: item.block.id) }
                    Button(item.isOriginal ? "Показать перевод" : "Показать оригинал") {
                        controller.toggle(page: page, block: item.block.id)
                    }
                }
                #endif
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(item.text)
                .accessibilityHint("Тап — оригинал или перевод, долгое нажатие — оба текста")
                .accessibilityAddTraits(.isButton)
        } else {
            label
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(item.text)
        }
    }

    private func filled(_ item: ComicTranslationController.Shown, size: CGSize, glyph: CGFloat) -> some View {
        let color = item.block.background
        let fill = Color(red: color.red, green: color.green, blue: color.blue)
        let ink = color.ink
        let inset = max(min(size.width, size.height) * 0.08, 1.5)
        let room = CGSize(width: max(size.width - inset * 2, 1), height: max(size.height - inset * 2, 1))
        let fit = ComicTextFitter.fit(item.text, in: room, maxFont: max(glyph * 1.05, 7), minFont: 5)
        return ZStack {
            // Нутро облачка найдено — заливка почти прямоугольная (она внутри контура),
            // иначе скруглённая плашка.
            RoundedRectangle(cornerRadius: min(size.width, size.height) * (item.block.area == nil ? 0.3 : 0.06), style: .continuous)
                .fill(fill)
                // Надпись по рисунку: край мягкий, чтобы заплатка не резала картинку.
                .blur(radius: item.block.uniform ? 0 : min(size.width, size.height) * 0.05)
            Text(item.text)
                .font(.system(size: fit.fontSize, weight: .bold))
                .multilineTextAlignment(.center)
                .foregroundStyle(Color(red: ink.red, green: ink.green, blue: ink.blue))
                .minimumScaleFactor(0.6)
                .lineLimit(nil)
                .truncationMode(.tail)
                .frame(width: room.width, height: room.height)
        }
    }
}

// MARK: - Слой для UIKit и AppKit

#if canImport(UIKit)
/// Тот же слой для экранов на UIKit (листание полки, лента): касания разбирает экран.
public final class ComicTranslationOverlayView: UIView {
    private let host: UIHostingController<ComicTranslationOverlay>

    public init(controller: ComicTranslationController, page: Int) {
        host = UIHostingController(rootView: ComicTranslationOverlay(controller: controller, page: page, interactive: false))
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        host.view.backgroundColor = .clear
        if #available(iOS 16.4, *) { host.safeAreaRegions = [] }
        host.view.frame = bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(host.view)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) не используется") }

    /// Показанная часть страницы сменилась (нашлись поля).
    public func show(page: Int, source: CGRect) {
        let root = host.rootView
        guard root.page != page || root.source != source else { return }
        host.rootView = ComicTranslationOverlay(controller: root.controller, page: page, source: source, interactive: false)
    }
}
#elseif canImport(AppKit)
public final class ComicTranslationOverlayView: NSView {
    private let host: NSHostingView<ComicTranslationOverlay>

    public init(controller: ComicTranslationController, page: Int) {
        host = NSHostingView(rootView: ComicTranslationOverlay(controller: controller, page: page, interactive: false))
        super.init(frame: .zero)
        if #available(macOS 13.3, *) { host.safeAreaRegions = [] }
        host.frame = bounds
        host.autoresizingMask = [.width, .height]
        addSubview(host)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) не используется") }

    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    public func show(page: Int, source: CGRect) {
        let root = host.rootView
        guard root.page != page || root.source != source else { return }
        host.rootView = ComicTranslationOverlay(controller: root.controller, page: page, source: source, interactive: false)
    }
}
#endif

// MARK: - Переключатель, язык, состояние

/// «Перевести» и язык перевода — в меню просмотра комикса.
public struct ComicTranslationToggle: View {
    let controller: ComicTranslationController

    public init(controller: ComicTranslationController) {
        self.controller = controller
    }

    /// Языки, которые системный перевод знает на iOS 18 и macOS 15 (основные).
    static let languages = [
        "ru", "en", "uk", "de", "fr", "es", "it", "pt", "pl", "nl", "tr", "ar", "hi", "id", "th", "vi", "ja", "ko", "zh-Hans", "zh-Hant",
    ]

    public var body: some View {
        Toggle(isOn: Binding(get: { controller.isEnabled }, set: { controller.setEnabled($0) })) {
            Label("Перевести", systemImage: "translate")
        }
        if controller.isEnabled {
            Picker(selection: Binding(get: { controller.targetLanguage }, set: { controller.setTarget($0) })) {
                ForEach(choices, id: \.self) { code in
                    Text(InterlinearSettingsView.name(of: code) ?? code).tag(code)
                }
            } label: {
                Label("Язык перевода", systemImage: "globe")
            }
            .pickerStyle(.menu)
        }
    }

    private var choices: [String] {
        var codes = Self.languages
        if !codes.contains(controller.targetLanguage) { codes.insert(controller.targetLanguage, at: 0) }
        return codes
    }
}

/// Строка состояния перевода над страницей: идёт работа, нет текста, языки не скачаны.
/// Готово — ничего не показывает.
public struct ComicTranslationStatus: View {
    let controller: ComicTranslationController

    public init(controller: ComicTranslationController) {
        self.controller = controller
    }

    public var body: some View {
        if controller.isEnabled, let content = content {
            HStack(spacing: 10) {
                content
            }
            .font(.footnote)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: Capsule())
            .padding(8)
            .transition(.opacity)
        }
    }

    private var content: AnyView? {
        switch controller.status {
        case .off, .ready:
            return nil
        case .reading:
            return AnyView(Group { ProgressView().controlSize(.small); Text("Распознаю текст страницы…") })
        case .translating:
            return AnyView(Group { ProgressView().controlSize(.small); Text("Перевожу страницу…") })
        case .noText:
            return AnyView(Label("На странице не нашлось текста", systemImage: "text.magnifyingglass"))
        case .sameLanguage:
            return AnyView(Label("Комикс уже на языке перевода", systemImage: "equal.circle"))
        case .unsupportedSystem:
            return AnyView(Label("Перевод страниц работает с iOS 18 и macOS 15: в них есть системный перевод на устройстве.",
                                 systemImage: "exclamationmark.triangle"))
        case .needsLanguages(let source, let target):
            let pair = "\(Self.name(source)) → \(Self.name(target))"
            return AnyView(Group {
                Label("Языки не скачаны: \(pair)", systemImage: "arrow.down.circle")
                Button("Скачать") { controller.downloadLanguages() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            })
        case .unsupportedPair(let source, let target):
            return AnyView(Label("Системный перевод не знает пару \(Self.name(source)) → \(Self.name(target))",
                                 systemImage: "exclamationmark.triangle"))
        case .failed(let message):
            return AnyView(Label(message, systemImage: "exclamationmark.triangle"))
        }
    }

    static func name(_ code: String) -> String {
        InterlinearSettingsView.name(of: code) ?? code
    }
}

// MARK: - Хост: сессия перевода, проверка языков, лист реплики

/// Вешается на экран комикса: системная сессия перевода, проверка скачанных языков и
/// лист «Оригинал и перевод» по долгому нажатию. `onAddWord` — «В словарик» (только у
/// комикса с полки: у слова должна быть книга); возвращает строку для подтверждения.
public struct ComicTranslationHost: ViewModifier {
    let broker: InterlinearBroker
    let controller: ComicTranslationController?
    var onAddWord: ((ComicTranslationController.Inspection) async -> String?)?

    /// `broker` — общий на экран: контроллер может смениться (следующая глава), а
    /// сессия перевода остаётся та же.
    public init(broker: InterlinearBroker, controller: ComicTranslationController?,
                onAddWord: ((ComicTranslationController.Inspection) async -> String?)? = nil) {
        self.broker = broker
        self.controller = controller
        self.onAddWord = onAddWord
    }

    public init(controller: ComicTranslationController,
                onAddWord: ((ComicTranslationController.Inspection) async -> String?)? = nil) {
        self.init(broker: controller.broker, controller: controller, onAddWord: onAddWord)
    }

    public func body(content: Content) -> some View {
        content
            .modifier(TranslationSessionHost(broker: broker))
            .sheet(item: Binding(get: { controller?.inspected }, set: { controller?.inspected = $0 })) { inspection in
                ComicTextBlockSheet(inspection: inspection, onAddWord: onAddWord)
            }
            .task(id: controller.map(ObjectIdentifier.init)) {
                if let controller, controller.checkAvailability == nil { controller.checkAvailability = Self.availability }
            }
    }

    /// Скачаны ли языки пары — системным `LanguageAvailability`; nil — не знаем.
    @MainActor
    public static func availability(_ source: String, _ target: String) async -> ComicTranslationController.Availability? {
        #if canImport(Translation)
        if #available(iOS 18.0, macOS 15.0, *) {
            return await status(source, target)
        }
        #endif
        return nil
    }

    #if canImport(Translation)
    @available(iOS 18.0, macOS 15.0, *)
    private nonisolated static func status(_ source: String, _ target: String) async -> ComicTranslationController.Availability? {
        let status = await LanguageAvailability().status(from: Locale.Language(identifier: source), to: Locale.Language(identifier: target))
        switch status {
        case .installed: return .installed
        case .supported: return .downloadable
        case .unsupported: return .unsupported
        @unknown default: return nil
        }
    }
    #endif
}

/// «В словарик» из реплики комикса с полки: реплика — слово карточки, она же — контекст,
/// перевод — её перевод; место — страница.
public enum ComicTranslationVocabulary {
    public static func add(_ inspection: ComicTranslationController.Inspection, record: BookRecord,
                           store: LibraryStore) async -> String? {
        let term = String(inspection.original.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
        guard !term.isEmpty else { return nil }
        var annotations = await store.annotations(for: record.id)
        let word = VocabularyWord(term: term, context: inspection.original, contextOffset: 0, spineIndex: inspection.page,
                                  characterOffset: 0, language: inspection.source ?? record.language,
                                  translation: inspection.translation)
        let added = annotations.addWord(word)
        try? await store.save(annotations, for: record.id)
        return added.isNew ? String(localized: "Реплика в словарике") : String(localized: "Эта реплика уже в словарике")
    }
}

/// Оригинал и перевод реплики: выделяются и копируются; «В словарик» — у комикса с полки.
struct ComicTextBlockSheet: View {
    let inspection: ComicTranslationController.Inspection
    var onAddWord: ((ComicTranslationController.Inspection) async -> String?)?
    @State private var notice: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(inspection.original)
                        .font(.title3)
                        .textSelection(.enabled)
                    Button("Скопировать оригинал", systemImage: "doc.on.doc") { Self.copy(inspection.original) }
                } header: {
                    Text(inspection.source.flatMap { InterlinearSettingsView.name(of: $0) } ?? String(localized: "Оригинал"))
                }
                if let translation = inspection.translation {
                    Section("Перевод") {
                        Text(translation)
                            .font(.title3)
                            .textSelection(.enabled)
                        Button("Скопировать перевод", systemImage: "doc.on.doc") { Self.copy(translation) }
                    }
                }
                if let onAddWord {
                    Section {
                        Button("В словарик", systemImage: "character.book.closed") {
                            Task { notice = await onAddWord(inspection) }
                        }
                        if let notice {
                            Text(notice).foregroundStyle(.secondary)
                        }
                    } footer: {
                        Text("В словарик попадает реплика целиком вместе с переводом. Чтобы взять одно слово, выделите его в оригинале и скопируйте.")
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Реплика")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 360)
        #else
        .presentationDetents([.medium, .large])
        #endif
    }

    static func copy(_ text: String) {
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}

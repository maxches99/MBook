import MBookReader
import MBookTypeset
import SwiftUI

// MARK: - Подсказки над строкой (ADR-065)

/// Настройки подсказок над словами: вкл/выкл (для книги), плотность и уровень
/// (для читателя вообще), состояние, «знаю».
public struct WordWiseSettingsView: View {
    let controller: WordWiseController

    public init(controller: WordWiseController) {
        self.controller = controller
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<WordWiseSettings, Value>) -> Binding<Value> {
        Binding(
            get: { controller.settings[keyPath: keyPath] },
            set: { value in
                var settings = controller.settings
                settings[keyPath: keyPath] = value
                Task { await controller.update(settings) }
            }
        )
    }

    public var body: some View {
        Form {
            Section {
                Toggle("Подсказки над словами", isOn: binding(\.isEnabled))
                LabeledContent(
                    "Язык книги",
                    value: InterlinearSettingsView.name(of: controller.language) ?? String(localized: "Определит приложение")
                )
                LabeledContent("Язык подсказок", value: InterlinearSettingsView.name(of: controller.targetLanguage) ?? controller.targetLanguage)
            } footer: {
                Text("Как Word Wise в Kindle: над трудным словом — его короткий перевод мелким шрифтом. Слова выбираются по частоте в языке и вашему уровню, переводит система на устройстве, по главам, в фоне. Между строками остаётся чуть больше места, пока режим включён.")
            }

            Section {
                Picker("Ваш уровень", selection: binding(\.level)) {
                    ForEach(WordWiseLevel.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                Text(controller.settings.level.summary).font(.footnote).foregroundStyle(.secondary)
                Picker("Плотность", selection: binding(\.density)) {
                    ForEach(WordWiseDensity.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
            } footer: {
                Text("Уровень и плотность общие для всех книг. Слова из словарика подсказываются, пока не выучены; выученные и отмеченные «знаю» — никогда.")
            }
            .disabled(!controller.settings.isEnabled && !controller.gloss.settings.isEnabled)

            // Подстрочник (ADR-107): та же вёрстка и уровень, глосса над каждым словом.
            GlossSettingsSection(controller: controller.gloss)

            if controller.settings.isEnabled {
                Section {
                    statusRow
                    if controller.isActive {
                        Button("Скачать языки") { controller.downloadLanguages() }
                    }
                    if controller.knownCount > 0 {
                        LabeledContent("Отмечено «знаю»", value: "\(controller.knownCount)")
                        Button("Забыть все «знаю»", role: .destructive) { controller.resetKnown() }
                    }
                } footer: {
                    Text("Тап по подсказке открывает карточку слова: там его можно добавить в словарик или отметить «знаю» — подсказка исчезнет навсегда. Поиск, цитаты и закладки работают по тексту книги.")
                }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private var statusRow: some View {
        switch controller.status {
        case .off:
            EmptyView()
        case .sameLanguage:
            Label("Книга уже на вашем языке", systemImage: "equal.circle")
        case .unsupportedLanguage:
            Label("Для этого языка пока нет частотного списка", systemImage: "questionmark.circle")
        case .unknownLanguage:
            Label("Не удалось определить язык книги", systemImage: "questionmark.circle")
        case .working(let done, let total):
            if total > 0 {
                ProgressView(value: Double(done), total: Double(total)) {
                    Text("Перевожу слова главы…")
                } currentValueLabel: {
                    Text("\(done) из \(total)")
                }
            } else {
                Label("Ищу трудные слова…", systemImage: "hourglass")
            }
        case .ready:
            Label("Подсказки главы готовы", systemImage: "checkmark.circle")
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle")
        }
    }
}

/// Карточка слова, на подсказку которого нажали: слово, перевод, предложение вокруг.
public struct WordHintCardView: View {
    let card: ReaderViewModel.WordHintCard
    let onAdd: () -> Void
    let onKnow: () -> Void
    let onDictionary: (() -> Void)?
    let onClose: () -> Void
    @State private var added = false
    @State private var showsDictionary = false

    public init(
        card: ReaderViewModel.WordHintCard,
        onAdd: @escaping () -> Void,
        onKnow: @escaping () -> Void,
        onDictionary: (() -> Void)? = nil,
        onClose: @escaping () -> Void
    ) {
        self.card = card
        self.onAdd = onAdd
        self.onKnow = onKnow
        self.onDictionary = onDictionary
        self.onClose = onClose
    }

    private var isInVocabulary: Bool { card.isInVocabulary || added }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(card.hint.surface).font(.title2.weight(.semibold))
                if WordWiseKey.make(card.hint.surface) != WordWiseKey.make(card.hint.lemma) {
                    Text("от «\(card.hint.lemma)»").font(.footnote).foregroundStyle(.secondary)
                }
                Text(card.hint.text).font(.title3).foregroundStyle(.tint)
            }
            if !card.context.isEmpty {
                Text(highlightedContext)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                Button {
                    onAdd()
                    added = true
                } label: {
                    Label(isInVocabulary ? "В словарике" : "В словарик", systemImage: isInVocabulary ? "checkmark" : "text.badge.plus")
                }
                .disabled(isInVocabulary)
                Button {
                    onKnow()
                    onClose()
                } label: {
                    Label("Знаю", systemImage: "checkmark.circle")
                }
                #if canImport(UIKit)
                Button { showsDictionary = true } label: { Label("Словарь", systemImage: "character.book.closed") }
                #else
                if let onDictionary {
                    Button(action: onDictionary) { Label("Словарь", systemImage: "character.book.closed") }
                }
                #endif
            }
            .buttonStyle(.bordered)
            .labelStyle(.titleAndIcon)
            Text("«Знаю» скрывает подсказку для этого слова навсегда, в любой книге.")
                .font(.caption).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        #if canImport(UIKit)
        .sheet(isPresented: $showsDictionary) { DictionarySheet(term: card.hint.surface) }
        #endif
    }

    /// Предложение с выделенным словом.
    private var highlightedContext: AttributedString {
        var text = AttributedString(card.context)
        if card.contextRange.length > 0, let range = Range(card.contextRange, in: text) {
            text[range].font = .callout.weight(.bold)
            text[range].foregroundColor = .primary
        }
        return text
    }
}

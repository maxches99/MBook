import MBookReader
import SwiftUI

// MARK: - Подстрочник (ADR-107)

/// Раздел настроек подсказок: подстрочник — вкл/выкл для книги и плотность.
public struct GlossSettingsSection: View {
    let controller: GlossController

    public init(controller: GlossController) {
        self.controller = controller
    }

    private var density: Binding<Double> {
        Binding(
            get: { Double(controller.settings.density.rawValue) },
            set: { value in
                var settings = controller.settings
                settings.density = GlossDensity(rawValue: Int(value.rounded())) ?? .everyWord
                Task { await controller.update(settings) }
            }
        )
    }

    private var isEnabled: Binding<Bool> {
        Binding(
            get: { controller.settings.isEnabled },
            set: { value in
                var settings = controller.settings
                settings.isEnabled = value
                Task { await controller.update(settings) }
            }
        )
    }

    public var body: some View {
        Section {
            Toggle("Подстрочник", isOn: isEnabled)
            VStack(alignment: .leading, spacing: 6) {
                Slider(value: density, in: 0...Double(GlossDensity.allCases.count - 1), step: 1) {
                    Text("Плотность подстрочника")
                } minimumValueLabel: {
                    Image(systemName: "text.word.spacing").imageScale(.small)
                } maximumValueLabel: {
                    Image(systemName: "text.justify").imageScale(.small)
                }
                Text(controller.settings.density.title).font(.footnote).foregroundStyle(.secondary)
            }
            .disabled(!controller.settings.isEnabled)
            if controller.settings.isEnabled { statusRow }
        } header: {
            Text("Подстрочник")
        } footer: {
            Text("Перевод под каждым словом, мелко, прямо над строкой — для чтения в оригинале. Предложение переводится целиком, и слово подписывается так, как оно переведено в этом предложении; фразовые глаголы и устойчивые выражения — одной подписью. Пока подстрочник включён, он заменяет подсказки над словами.")
        }
    }

    @ViewBuilder
    private var statusRow: some View {
        switch controller.status {
        case .off:
            EmptyView()
        case .sameLanguage:
            Label("Книга уже на вашем языке", systemImage: "equal.circle")
        case .unknownLanguage:
            Label("Не удалось определить язык книги", systemImage: "questionmark.circle")
        case .working(let done, let total):
            if total > 0 {
                ProgressView(value: Double(done), total: Double(total)) {
                    Text("Перевожу предложения главы…")
                } currentValueLabel: {
                    Text("\(done) из \(total)")
                }
            } else {
                Label("Разбираю главу…", systemImage: "hourglass")
            }
        case .ready:
            VStack(alignment: .leading, spacing: 4) {
                Label("Подстрочник главы готов", systemImage: "checkmark.circle")
                modelNote
            }
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle")
        }
    }

    @ViewBuilder
    private var modelNote: some View {
        if controller.modelAvailability.isAvailable {
            if controller.refinedCount > 0 {
                Text("Модель на устройстве уточнила предложений: \(controller.refinedCount)").font(.footnote).foregroundStyle(.secondary)
            }
        } else if !controller.modelAvailability.isHidden {
            Text(controller.modelAvailability.message).font(.footnote).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Разбор предложения

/// Лист «Разбор»: перевод, слова с леммой, частью речи и формой, грамматика на уровне
/// читателя, выражения; «В словарик» у слова и выражения.
public struct SentenceAnalysisView: View {
    let session: SentenceAnalysisSession

    public init(session: SentenceAnalysisSession) {
        self.session = session
    }

    public var body: some View {
        List {
            Section {
                Text(session.sentence).font(.body).textSelection(.enabled)
                if let translation = session.translation {
                    Text(translation).foregroundStyle(.secondary).textSelection(.enabled)
                } else if let failure = session.translationFailed {
                    Label(failure, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.secondary)
                } else if session.modelPhase == .working {
                    ProgressView().controlSize(.small)
                }
            }

            modelSection

            if !session.grammar.isEmpty {
                Section("Грамматика") {
                    ForEach(session.grammar, id: \.self) { note in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(note.title).font(.subheadline.weight(.semibold))
                            Text(note.text).font(.callout).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }

            if !session.phrases.isEmpty {
                Section("Выражения") {
                    ForEach(session.phrases) { phrase in
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(phrase.text).font(.body.weight(.medium))
                                if let meaning = phrase.meaning { Text(meaning).font(.callout).foregroundStyle(.tint) }
                                Text(phrase.kind).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if session.canAddToVocabulary, phrase.plainRange != nil {
                                addButton(isAdded: session.isAdded(phrase)) { session.add(phrase) }
                            }
                        }
                    }
                }
            }

            Section("Слова") {
                ForEach(session.words) { word in
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(word.surface).font(.body.weight(.medium))
                                if let lemma = word.lemma, lemma.lowercased() != word.surface.lowercased() {
                                    Text("← \(lemma)").font(.callout).foregroundStyle(.secondary)
                                }
                                if let gloss = word.gloss { Text(gloss).font(.callout).foregroundStyle(.tint) }
                            }
                            Text(details(word)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if session.canAddToVocabulary, word.wordClass != .determiner {
                            addButton(isAdded: session.isAdded(word)) { session.add(word) }
                        }
                    }
                }
            }
        }
        .task { await session.start() }
    }

    @ViewBuilder
    private var modelSection: some View {
        switch session.modelPhase {
        case .idle, .done:
            EmptyView()
        case .working:
            Section {
                Label("Модель на устройстве разбирает предложение…", systemImage: "sparkles")
                    .foregroundStyle(.secondary)
            }
        case .unavailable(let message):
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Объяснения грамматики не будет: \(message)")
                    Text("Ниже — только то, что система знает сама: словарная форма и часть речи. Форм слов (время, падеж) без модели нет.")
                        .foregroundStyle(.secondary)
                }
                .font(.footnote)
            }
        case .failed(let message):
            Section {
                Label(message, systemImage: "exclamationmark.triangle").font(.footnote)
            }
        }
    }

    private func details(_ word: SentenceAnalysisSession.Word) -> String {
        var parts: [String] = [word.partOfSpeech ?? word.wordClass.title]
        if let form = word.form, !form.isEmpty { parts.append(form) }
        return parts.joined(separator: " · ")
    }

    private func addButton(isAdded: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: isAdded ? "checkmark" : "text.badge.plus")
        }
        .buttonStyle(.borderless)
        .disabled(isAdded)
        .help(isAdded ? String(localized: "В словарике") : String(localized: "В словарик"))
        .accessibilityLabel(isAdded ? String(localized: "В словарике") : String(localized: "В словарик"))
    }
}

// MARK: - «Упростить абзац»

/// Абзац проще: оригинал и под ним пересказ на уровне читателя.
public struct SimplifiedParagraphView: View {
    let session: ParagraphSimplifySession

    public init(session: ParagraphSimplifySession) {
        self.session = session
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(session.paragraph)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if session.isTruncated {
                    Text("Абзац длинный — упрощено начало.").font(.caption).foregroundStyle(.tertiary)
                }
                Divider()
                Label("Проще, уровень \(session.level.title)", systemImage: "text.badge.checkmark")
                    .font(.subheadline.weight(.semibold))
                content
                Text("Модель видит только этот абзац и конец предыдущего — дальше по тексту она не заглядывает.")
                    .font(.caption).foregroundStyle(.tertiary)
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task { await session.start() }
    }

    @ViewBuilder
    private var content: some View {
        switch session.phase {
        case .idle:
            ProgressView()
        case .working(let partial):
            if partial.isEmpty {
                ProgressView()
            } else {
                Text(partial).font(.body).fixedSize(horizontal: false, vertical: true)
            }
        case .done(let text):
            Text(text).font(.body).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        case .unavailable(let message):
            Label(message, systemImage: "sparkles").foregroundStyle(.secondary)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
        }
    }
}

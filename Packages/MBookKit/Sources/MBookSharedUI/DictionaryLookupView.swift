import MBookDictionary
import SwiftUI

/// Лист «Словарь» (ADR-086): статьи всех включённых словарей по порядку,
/// ссылки внутри статей ведут к другим словам здесь же (с «Назад»), внизу —
/// системный словарь. «В словарик» кладёт выделенное слово с текстом статьи
/// переводом.
public struct DictionaryLookupView: View {
    let term: String
    let language: String?
    /// «В словарик»: перевод (сводка статьи) и сама статья. nil — кнопки нет.
    let onAddWord: (@MainActor (String, DictionaryArticle) -> Void)?
    /// Системный словарь; nil — свой: лист на iOS, приложение «Словарь» на Mac.
    let onSystemDictionary: (@MainActor (String) -> Void)?
    /// «Готово» для листа, показанного из UIKit; у листа SwiftUI — свой `dismiss`.
    let onDone: (@MainActor () -> Void)?
    let center: DictionaryCenter

    @State private var trail: [String] = []
    @State private var lookup: DictionaryLookup?
    @State private var added: String?
    @State private var systemTerm: SystemTerm?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.isPresented) private var isPresented

    struct SystemTerm: Identifiable {
        let term: String
        var id: String { term }
    }

    public init(
        term: String, language: String?, center: DictionaryCenter = .shared,
        onAddWord: (@MainActor (String, DictionaryArticle) -> Void)? = nil,
        onSystemDictionary: (@MainActor (String) -> Void)? = nil,
        onDone: (@MainActor () -> Void)? = nil
    ) {
        self.onDone = onDone
        self.term = term
        self.language = language
        self.center = center
        self.onAddWord = onAddWord
        self.onSystemDictionary = onSystemDictionary
    }

    private var current: String { trail.last ?? term }

    public var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                content
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
            .environment(\.openURL, OpenURLAction { url in
                guard let word = DictionaryLinks.word(from: url) else { return .systemAction }
                trail.append(word)
                return .handled
            })
        }
        .task(id: current) {
            lookup = nil
            lookup = await center.lookup(current, language: language)
        }
        #if canImport(UIKit)
        .sheet(item: $systemTerm) { item in DictionarySheet(term: item.term) }
        #endif
    }

    private var header: some View {
        HStack(spacing: 12) {
            if !trail.isEmpty {
                Button {
                    trail.removeLast()
                } label: {
                    Label("Назад", systemImage: "chevron.backward")
                }
                .labelStyle(.iconOnly)
                .help("Назад")
            }
            Text(current)
                .font(.headline)
                .lineLimit(1)
            Spacer()
            Button {
                openSystem(current)
            } label: {
                Label("Системный словарь", systemImage: "character.book.closed")
            }
            .labelStyle(.iconOnly)
            .help("Системный словарь")
            .accessibilityLabel("Системный словарь")
            if onDone != nil || isPresented {
                Button("Готово") {
                    if let onDone { onDone() } else { dismiss() }
                }
                .fontWeight(.semibold)
            }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var content: some View {
        if let lookup {
            if lookup.articles.isEmpty {
                notFound(lookup)
            } else {
                VStack(alignment: .leading, spacing: 18) {
                    if let form = lookup.form {
                        Text("Нашлось по форме «\(form)»")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(lookup.articles) { article in
                        articleView(article)
                        if article.id != lookup.articles.last?.id { Divider() }
                    }
                }
            }
        } else {
            ProgressView().frame(maxWidth: .infinity).padding(.top, 30)
        }
    }

    private func articleView(_ article: DictionaryArticle) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(article.dictionaryName)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(article.headword)
                .font(.title3.bold())
                .textSelection(.enabled)
            ArticleTextView(text: article.text)
            if let onAddWord, trail.isEmpty {
                let summary = article.text.summary()
                Button {
                    onAddWord(summary, article)
                    added = article.id
                } label: {
                    if added == article.id {
                        Label("В словарике", systemImage: "checkmark")
                    } else {
                        Label("В словарик", systemImage: "text.badge.plus")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(summary.isEmpty)
                .padding(.top, 4)
            }
        }
    }

    private func notFound(_ lookup: DictionaryLookup) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(center.hasEnabled ? "В словарях нет «\(current)»" : "Словари не установлены или выключены")
                .font(.headline)
            if !lookup.suggestions.isEmpty {
                Text("Похожие слова").font(.subheadline).foregroundStyle(.secondary)
                FlowLinks(words: lookup.suggestions) { trail.append($0) }
            }
            Button {
                openSystem(current)
            } label: {
                Label("Открыть в системном словаре", systemImage: "character.book.closed")
            }
            .buttonStyle(.bordered)
            Text("Свои словари StarDict и Lingvo DSL добавляются в настройках, в разделе «Словари».")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private func openSystem(_ word: String) {
        if let onSystemDictionary {
            onSystemDictionary(word)
            return
        }
        #if os(macOS)
        SystemDictionary.open(word)
        #else
        systemTerm = SystemTerm(term: word)
        #endif
    }
}

/// Похожие слова — кнопками в строку с переносом.
private struct FlowLinks: View {
    let words: [String]
    let open: (String) -> Void

    var body: some View {
        // Слова короткие и их немного: вертикальный список читается не хуже «облака».
        VStack(alignment: .leading, spacing: 6) {
            ForEach(words, id: \.self) { word in
                Button(word) { open(word) }
                    .buttonStyle(.borderless)
            }
        }
    }
}

/// Ссылки статей — свой адрес `mbook-dict:слово`, перехватывается листом.
enum DictionaryLinks {
    static let scheme = "mbook-dict"

    static func url(for word: String) -> URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.path = word
        return components.url
    }

    static func word(from url: URL) -> String? {
        guard url.scheme == scheme else { return nil }
        let word = URLComponents(url: url, resolvingAgainstBaseURL: false)?.path ?? ""
        return word.isEmpty ? nil : word
    }
}

/// Текст статьи: абзацы с отступом, роли — цветом и начертанием.
public struct ArticleTextView: View {
    let text: ArticleText

    public init(text: ArticleText) {
        self.text = text
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(text.paragraphs.enumerated()), id: \.offset) { _, paragraph in
                Text(Self.attributed(paragraph))
                    .padding(.leading, CGFloat(min(paragraph.indent, 6)) * 14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .textSelection(.enabled)
    }

    static func attributed(_ paragraph: ArticleText.Paragraph) -> AttributedString {
        var result = AttributedString()
        for span in paragraph.spans {
            var piece = AttributedString(span.text)
            var intent: InlinePresentationIntent = []
            if span.style.contains(.bold) { intent.insert(.stronglyEmphasized) }
            if span.style.contains(.italic) || span.role == .label || span.role == .comment { intent.insert(.emphasized) }
            if !intent.isEmpty { piece.inlinePresentationIntent = intent }
            if span.style.contains(.underline), span.link == nil { piece.underlineStyle = .single }
            if span.style.contains(.superscript) {
                piece.baselineOffset = 5
                piece.font = .caption2
            } else if span.style.contains(.subscript) {
                piece.baselineOffset = -3
                piece.font = .caption2
            }
            switch span.role {
            case .label: piece.foregroundColor = .green
            case .example, .comment, .transcription: piece.foregroundColor = .secondary
            case .plain, .translation: break
            }
            if let link = span.link, let url = DictionaryLinks.url(for: link) { piece.link = url }
            result += piece
        }
        return result
    }
}

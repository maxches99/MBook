import MBookDomain
import MBookLibrary
import MBookOCR
import MBookSpeech
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Текст страницы скана (ADR-062). Скан показывает картинку, а цитаты, словарь, перевод и
/// чтение вслух работают с текстом: он берётся из распознанного (или из скрытого
/// текстового слоя, если у страницы он есть). Место цитаты — страница и смещение в этом тексте,
/// как у поиска по библиотеке.
@MainActor
@Observable
final class RecognizedTextModel {
    let record: BookRecord
    let store: LibraryStore
    private(set) var page: Int
    let pageCount: Int
    private(set) var content: OCRPage?
    /// Диапазоны цитат этой страницы.
    private(set) var saved: [NSRange] = []
    /// Предложение, которое читается вслух.
    private(set) var speaking: NSRange?
    private(set) var isSpeaking = false
    private(set) var notice: String?

    /// Текст страницы: распознанный или свой.
    private let provider: @MainActor (Int) -> OCRPage?
    /// Сообщить просмотрщику, какую страницу показать.
    var onPage: ((Int) -> Void)?
    @ObservationIgnored private let speaker = Speaker()

    init(record: BookRecord, store: LibraryStore, page: Int, pageCount: Int, provider: @escaping @MainActor (Int) -> OCRPage?) {
        self.record = record
        self.store = store
        self.page = page
        self.pageCount = pageCount
        self.provider = provider
        speaker.onSentence = { [weak self] sentence in self?.speaking = sentence.range }
        speaker.onFinished = { [weak self] in self?.continueToNextPage() }
    }

    func load() async {
        content = provider(page)
        notice = nil
        let annotations = await store.annotations(for: record.id)
        saved = annotations.highlights.filter { $0.spineIndex == page }.map { NSRange(location: $0.startOffset, length: $0.endOffset - $0.startOffset) }
    }

    func go(to index: Int) async {
        guard index >= 0, index < pageCount, index != page else { return }
        stopSpeaking()
        page = index
        onPage?(index)
        await load()
    }

    var text: String { content?.text ?? "" }

    // MARK: - Цитата и словарик

    func quote(_ range: NSRange) async {
        let string = text as NSString
        guard range.length > 0, NSMaxRange(range) <= string.length else { return }
        var annotations = await store.annotations(for: record.id)
        if annotations.highlights.contains(where: { $0.overlaps(spineIndex: page, start: range.location, end: NSMaxRange(range)) }) {
            notice = String(localized: "Это место уже в цитатах")
            return
        }
        let piece = string.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
        annotations.highlights.append(Highlight(spineIndex: page, startOffset: range.location, endOffset: NSMaxRange(range), text: piece))
        try? await store.save(annotations, for: record.id)
        saved.append(range)
        notice = String(localized: "Цитата сохранена")
    }

    func addWord(_ range: NSRange) async {
        let string = text as NSString
        guard range.length > 0, range.length <= 60, NSMaxRange(range) <= string.length else { return }
        let term = string.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        guard !term.isEmpty else { return }
        let sentence = VocabularyContext.sentence(in: text, around: range)
        var annotations = await store.annotations(for: record.id)
        let word = VocabularyWord(term: term, context: sentence.text, contextOffset: sentence.termRange.location, spineIndex: page,
                                  characterOffset: range.location, language: record.language)
        let added = annotations.addWord(word)
        try? await store.save(annotations, for: record.id)
        notice = added.isNew ? String(localized: "Слово в словарике") : String(localized: "Это слово уже в словарике")
    }

    // MARK: - Чтение вслух

    func speak(from location: Int = 0) {
        let sentences = SentenceSplitter.ranges(in: text, from: location).map { range in
            SpokenSentence(range: range, text: (text as NSString).substring(with: range))
        }
        guard !sentences.isEmpty else { return }
        isSpeaking = true
        speaker.speak(sentences, language: record.language)
    }

    func stopSpeaking() {
        speaker.stop()
        isSpeaking = false
        speaking = nil
    }

    /// Страница дочитана: следующая с текстом — дальше, скан листается сам.
    private func continueToNextPage() {
        speaking = nil
        guard isSpeaking else { return }
        var next = page + 1
        while next < pageCount, provider(next)?.isEmpty ?? true { next += 1 }
        guard next < pageCount else {
            isSpeaking = false
            return
        }
        page = next
        onPage?(next)
        Task {
            await load()
            speak()
        }
    }
}

/// Лист «Текст страницы»: выделение, цитата, слово в словарик, системные «Найти» и
/// «Перевести», чтение вслух с перелистыванием скана.
struct RecognizedTextView: View {
    @State var model: RecognizedTextModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if model.content?.isEmpty == false {
                    ScrollView {
                        pageText
                            .padding(16)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else {
                    ContentUnavailableView(
                        "На странице нет текста", systemImage: "text.viewfinder",
                        description: Text("Распознавание сюда ещё не дошло или на странице только картинка.")
                    )
                }
            }
            .navigationTitle("Страница \(model.page + 1)")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Готово") { model.stopSpeaking(); dismiss() } }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button("Предыдущая", systemImage: "chevron.up") { Task { await model.go(to: model.page - 1) } }
                        .disabled(model.page == 0)
                    Button("Следующая", systemImage: "chevron.down") { Task { await model.go(to: model.page + 1) } }
                        .disabled(model.page + 1 >= model.pageCount)
                    Button(model.isSpeaking ? "Остановить чтение" : "Читать вслух",
                           systemImage: model.isSpeaking ? "stop.fill" : "speaker.wave.2") {
                        if model.isSpeaking { model.stopSpeaking() } else { model.speak() }
                    }
                    .disabled(model.content?.isEmpty != false)
                }
            }
            .safeAreaInset(edge: .bottom) {
                if let notice = model.notice {
                    Text(notice)
                        .font(.footnote)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(.regularMaterial, in: Capsule())
                        .padding(8)
                        .transition(.opacity)
                }
            }
            .task { await model.load() }
            .onDisappear { model.stopSpeaking() }
        }
    }

    @ViewBuilder
    private var pageText: some View {
        #if os(iOS)
        SelectableText(
            text: model.text, saved: model.saved, speaking: model.speaking,
            onQuote: { range in Task { await model.quote(range) } },
            onWord: { range in Task { await model.addWord(range) } },
            onSpeak: { location in model.speak(from: location) }
        )
        #else
        // Mac: абзацы с меню — выделение системное, цитата и чтение — по абзацу.
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(paragraphs.enumerated()), id: \.offset) { _, paragraph in
                Text(paragraph.text)
                    .textSelection(.enabled)
                    .background(model.speaking.map { NSIntersectionRange($0, paragraph.range).length > 0 } == true ? Color.accentColor.opacity(0.2) : .clear)
                    .contextMenu {
                        Button("Цитата", systemImage: "highlighter") { Task { await model.quote(paragraph.range) } }
                        Button("Читать отсюда", systemImage: "speaker.wave.2") { model.speak(from: paragraph.range.location) }
                    }
            }
        }
        #endif
    }

    #if os(macOS)
    private var paragraphs: [(text: String, range: NSRange)] {
        var result: [(String, NSRange)] = []
        var location = 0
        for piece in model.text.components(separatedBy: "\n") {
            let length = (piece as NSString).length
            if !piece.trimmingCharacters(in: .whitespaces).isEmpty { result.append((piece, NSRange(location: location, length: length))) }
            location += length + 1
        }
        return result
    }
    #endif
}

#if os(iOS)
/// Текст страницы в `UITextView`: выделение любого куска, а в меню выделения — системные
/// «Найти» (словарь), «Перевести» и наши «Цитата», «В словарик», «Читать отсюда».
struct SelectableText: UIViewRepresentable {
    let text: String
    let saved: [NSRange]
    let speaking: NSRange?
    let onQuote: (NSRange) -> Void
    let onWord: (NSRange) -> Void
    let onSpeak: (Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.adjustsFontForContentSizeCategory = true
        view.delegate = context.coordinator
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        let key = Coordinator.Key(text: text, saved: saved, speaking: speaking)
        guard coordinator.key != key else { return }
        coordinator.key = key
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 4
        style.paragraphSpacing = 10
        let attributed = NSMutableAttributedString(string: text, attributes: [
            .font: UIFont.preferredFont(forTextStyle: .body), .foregroundColor: UIColor.label, .paragraphStyle: style,
        ])
        let length = attributed.length
        for range in saved where NSMaxRange(range) <= length {
            attributed.addAttribute(.backgroundColor, value: UIColor.systemYellow.withAlphaComponent(0.35), range: range)
        }
        if let speaking, NSMaxRange(speaking) <= length {
            attributed.addAttribute(.backgroundColor, value: UIColor.tintColor.withAlphaComponent(0.25), range: speaking)
        }
        view.attributedText = attributed
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        let width = proposal.width ?? 320
        let size = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: size.height)
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        struct Key: Equatable {
            let text: String
            let saved: [NSRange]
            let speaking: NSRange?
        }

        var parent: SelectableText?
        var key: Key?

        func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
            guard let parent, range.length > 0 else { return UIMenu(children: suggestedActions) }
            let quote = UIAction(title: String(localized: "Цитата"), image: UIImage(systemName: "highlighter")) { _ in parent.onQuote(range) }
            let word = UIAction(title: String(localized: "В словарик"), image: UIImage(systemName: "character.book.closed")) { _ in parent.onWord(range) }
            let speak = UIAction(title: String(localized: "Читать отсюда"), image: UIImage(systemName: "speaker.wave.2")) { _ in parent.onSpeak(range.location) }
            return UIMenu(children: [quote, word, speak] + suggestedActions)
        }
    }
}
#endif

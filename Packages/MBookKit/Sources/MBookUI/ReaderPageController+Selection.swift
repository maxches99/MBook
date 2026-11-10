#if canImport(UIKit)
import MBookDictionary
import MBookLibrary
import MBookSharedUI
import MBookTypeset
import SwiftUI
import UIKit

/// Ручка выделения: кружок на ножке, как у системного текста. Зона касания
/// заметно больше нарисованного — иначе в неё не попасть.
final class SelectionHandle: UIView {
    let isStart: Bool
    /// Высота строки, к которой прилепилась ручка.
    var lineHeight: CGFloat = 20 { didSet { setNeedsDisplay() } }

    init(isStart: Bool) {
        self.isStart = isStart
        super.init(frame: .zero)
        backgroundColor = .clear
        isOpaque = false
        isHidden = true
        isAccessibilityElement = true
        accessibilityLabel = isStart ? String(localized: "Начало выделения") : String(localized: "Конец выделения")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) не используется") }

    static let touchWidth: CGFloat = 36
    static let knob: CGFloat = 10

    override func draw(_ rect: CGRect) {
        UIColor.tintColor.setFill()
        let stemX = bounds.midX - 1
        // Ножка — по высоте строки, кружок — сверху у начала и снизу у конца.
        let stemTop = isStart ? SelectionHandle.knob : 0
        UIBezierPath(rect: CGRect(x: stemX, y: stemTop, width: 2, height: lineHeight)).fill()
        let knobY = isStart ? 0 : lineHeight
        UIBezierPath(ovalIn: CGRect(
            x: bounds.midX - SelectionHandle.knob / 2, y: knobY,
            width: SelectionHandle.knob, height: SelectionHandle.knob
        )).fill()
    }
}

extension ReaderPageController: UIGestureRecognizerDelegate, @preconcurrency UIEditMenuInteractionDelegate {
    func setUpSelection() {
        for handle in [startHandle, endHandle] {
            view.addSubview(handle)
            handle.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(dragHandle)))
        }
        let menu = UIEditMenuInteraction(delegate: self)
        view.addInteraction(menu)
        editMenu = menu
    }

    // MARK: - Жесты выделения

    /// Долгое нажатие выделяет слово, ведение пальцем — растягивает выделение.
    @objc func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        let point = gesture.location(in: page)
        switch gesture.state {
        case .began:
            editMenu?.dismissMenu()
            autoPage?.pause()
            guard let word = page.wordRange(at: point) else { return }
            selectionAnchor = word
            menuHighlight = nil
            setSelection(word)
            UISelectionFeedbackGenerator().selectionChanged()
        case .changed:
            guard let anchor = selectionAnchor, let index = page.stringIndex(at: point) else { return }
            let start = min(anchor.location, index)
            let end = max(anchor.location + anchor.length, index)
            setSelection(NSRange(location: start, length: end - start))
        case .ended:
            presentSelectionMenu()
        case .cancelled, .failed:
            clearSelection()
        default:
            break
        }
    }

    @objc func dragHandle(_ gesture: UIPanGestureRecognizer) {
        guard let handle = gesture.view as? SelectionHandle, let current = selection else { return }
        switch gesture.state {
        case .began:
            editMenu?.dismissMenu()
        case .changed:
            // Палец держит ручку за кружок; целимся в середину строки.
            var point = gesture.location(in: page)
            point.y += handle.isStart ? handle.lineHeight / 2 : -handle.lineHeight / 2
            guard let index = page.stringIndex(at: point) else { return }
            let end = current.location + current.length
            if handle.isStart {
                let start = min(index, end - 1)
                setSelection(NSRange(location: start, length: end - start))
            } else {
                let newEnd = max(index, current.location + 1)
                setSelection(NSRange(location: current.location, length: newEnd - current.location))
            }
        case .ended, .cancelled:
            presentSelectionMenu()
        default:
            break
        }
    }

    /// Нормализация — общая с Mac, в модели читалки.
    func setSelection(_ range: NSRange) {
        guard let range = model.normalizedSelection(range, within: page.visibleRange) else { return }
        selection = range
        refresh()
    }

    func clearSelection() {
        guard selection != nil || menuHighlight != nil else { return }
        selection = nil
        selectionAnchor = nil
        menuHighlight = nil
        editMenu?.dismissMenu()
        startHandle.isHidden = true
        endHandle.isHidden = true
        refresh()
    }

    func layoutSelectionHandles() {
        guard let selection, menuHighlight == nil else {
            startHandle.isHidden = true
            endHandle.isHidden = true
            return
        }
        let rects = page.rects(for: selection)
        guard let first = rects.first, let last = rects.last else { return }
        let width = SelectionHandle.touchWidth
        let knob = SelectionHandle.knob
        startHandle.lineHeight = first.height
        startHandle.frame = CGRect(x: first.minX - width / 2, y: first.minY - knob, width: width, height: first.height + knob)
        endHandle.lineHeight = last.height
        endHandle.frame = CGRect(x: last.maxX - width / 2, y: last.minY, width: width, height: last.height + knob)
        // Листание поднимает страницу наверх — ручки должны остаться над ней.
        view.bringSubviewToFront(startHandle)
        view.bringSubviewToFront(endHandle)
        startHandle.isHidden = false
        endHandle.isHidden = false
        startHandle.setNeedsDisplay()
        endHandle.setNeedsDisplay()
    }

    /// Листание пальцем начинается только горизонтальным движением и не во время
    /// выделения: вертикальный жест и растягивание выделения — не перелистывание.
    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if let curl = curlGestureShouldBegin(gestureRecognizer) { return curl }
        if let ruler = gestureRecognizer as? UIPanGestureRecognizer, ruler === rulerPan {
            let velocity = ruler.velocity(in: view)
            return selection == nil && !isTurning && abs(velocity.y) > abs(velocity.x)
        }
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer, pan === pagePan else { return true }
        guard selection == nil, !isTurning, presentedViewController == nil else { return false }
        // В первый момент жеста скорость бывает ещё нулевой — тогда направление
        // решает смещение пальца. Иначе такой жест тихо проваливался бы в тап.
        let velocity = pan.velocity(in: view)
        if velocity != .zero { return abs(velocity.x) > abs(velocity.y) }
        let translation = pan.translation(in: view)
        return abs(translation.x) >= abs(translation.y)
    }

    // MARK: - Меню

    func presentSelectionMenu() {
        guard let selection, let rect = page.rects(for: selection).first else { return }
        menuHighlight = nil
        let union = page.rects(for: selection).reduce(rect) { $0.union($1) }
        let configuration = UIEditMenuConfiguration(
            identifier: nil,
            sourcePoint: page.convert(CGPoint(x: union.midX, y: union.minY), to: view)
        )
        editMenu?.presentEditMenu(with: configuration)
    }

    func showMenu(for highlight: Highlight, range: NSRange) {
        guard let rect = page.rects(for: range).first else { return }
        menuHighlight = highlight
        selection = nil
        startHandle.isHidden = true
        endHandle.isHidden = true
        let configuration = UIEditMenuConfiguration(
            identifier: nil,
            sourcePoint: page.convert(CGPoint(x: rect.midX, y: rect.minY), to: view)
        )
        editMenu?.presentEditMenu(with: configuration)
    }

    public func editMenuInteraction(
        _ interaction: UIEditMenuInteraction,
        menuFor configuration: UIEditMenuConfiguration,
        suggestedActions: [UIMenuElement]
    ) -> UIMenu? {
        if let highlight = menuHighlight {
            return highlightMenu(highlight)
        }
        return selectionMenu()
    }

    public func editMenuInteraction(
        _ interaction: UIEditMenuInteraction,
        willDismissMenuFor configuration: UIEditMenuConfiguration,
        animator: any UIEditMenuInteractionAnimating
    ) {
        // Меню цитаты закрылось — снимать больше нечего. Выделение оставляем:
        // его могут подвинуть ручками и открыть меню заново.
        if menuHighlight != nil {
            animator.addCompletion { [weak self] in self?.menuHighlight = nil }
        }
    }

    private func selectionMenu() -> UIMenu {
        if let selection, model.isTranslation(selection) { return translationMenu(selection) }
        let color = model.lastHighlightColor
        let quote = UIAction(title: String(localized: "Цитата"), image: color.swatchImage) { [weak self] _ in
            self?.saveSelection(color: color)
        }
        let note = UIAction(title: String(localized: "Заметка"), image: UIImage(systemName: "square.and.pencil")) { [weak self] _ in
            guard let self, let highlight = self.saveSelection(color: color) else { return }
            self.askNote(for: highlight)
        }
        let copy = UIAction(title: String(localized: "Копировать"), image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
            guard let self, let text = self.selectedText else { return }
            UIPasteboard.general.string = text
            self.clearSelection()
        }
        let card = UIAction(title: String(localized: "Карточкой"), image: UIImage(systemName: "photo.on.rectangle")) { [weak self] _ in
            guard let self, let text = self.selectedText else { return }
            self.clearSelection()
            self.showQuoteCard(text)
        }
        let cite = citationMenu(text: selectedText, range: selection) { [weak self] in self?.clearSelection() }
        return UIMenu(children: [quote, note, copy, cite, card] + togetherActions() + lookupActions(for: selectedText, range: selection)
            + glossActions() + realiaActions() + chapterActions())
    }

    /// Выделение общего выделения сессии — его меню (ADR-100).
    func showTogetherMenu(range: NSRange) {
        setSelection(range)
        presentSelectionMenu()
    }

    /// «Читать вместе» (ADR-100): показать выделение всем, отметить «я здесь»,
    /// сохранить себе чужое общее выделение или убрать своё.
    private func togetherActions() -> [UIMenuElement] {
        guard let selection, model.together.isActive else { return [] }
        let marks = model.togetherHighlights(overlapping: selection)
        var actions: [UIMenuElement] = []
        let others = marks.filter { !$0.isMine }
        if !others.isEmpty {
            actions.append(UIAction(title: String(localized: "Сохранить себе"), image: UIImage(systemName: "square.and.arrow.down")) { [weak self] _ in
                guard let self else { return }
                for mark in others { self.model.saveTogetherHighlight(mark) }
                self.clearSelection()
            })
        }
        let mine = marks.filter(\.isMine)
        if !mine.isEmpty {
            actions.append(UIAction(title: String(localized: "Убрать у всех"), image: UIImage(systemName: "eye.slash")) { [weak self] _ in
                guard let self else { return }
                for mark in mine { self.model.together.actions?.unshare(mark.id) }
                self.clearSelection()
            })
        }
        if marks.isEmpty {
            actions.append(UIAction(title: String(localized: "Показать всем"), image: UIImage(systemName: "shareplay")) { [weak self] _ in
                guard let self else { return }
                self.model.shareSelection(selection)
                self.clearSelection()
            })
        }
        actions.append(UIAction(title: String(localized: "Я здесь"), image: UIImage(systemName: "hand.point.up.left")) { [weak self] _ in
            guard let self else { return }
            self.model.pointSelection(selection)
            self.clearSelection()
        })
        return actions
    }

    /// Разметка глав вручную (ADR-085): строка выделения — начало главы или нет.
    private func chapterActions() -> [UIMenuElement] {
        guard let selection, let isStart = model.chapterStart(at: selection) else { return [] }
        let title = isStart ? String(localized: "Убрать начало главы") : String(localized: "Начать здесь главу")
        return [UIAction(title: title, image: UIImage(systemName: "list.bullet.indent")) { [weak self] _ in
            guard let self else { return }
            self.clearSelection()
            self.menuHighlight = nil
            let model = self.model
            Task { try? await model.setChapterHeading(at: selection, isHeading: !isStart) }
        }]
    }

    var selectedText: String? { selection.flatMap(model.selectedText) }

    /// Выделение во вставленном переводе (ADR-050): только скопировать или скрыть
    /// перевод — цитаты, словарик и поиск живут в оригинале.
    private func translationMenu(_ selection: NSRange) -> UIMenu {
        let copy = UIAction(title: String(localized: "Копировать"), image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
            guard let self, let text = self.selectedText else { return }
            UIPasteboard.general.string = text
            self.clearSelection()
        }
        let hide = UIAction(title: String(localized: "Скрыть перевод"), image: UIImage(systemName: "eye.slash")) { [weak self] _ in
            guard let self else { return }
            self.clearSelection()
            Task {
                await self.model.toggleTranslation(atTypesetIndex: selection.location)
                self.refresh()
            }
        }
        return UIMenu(children: [copy, hide])
    }

    /// Тап по «⋯» — показать скрытый перевод.
    func showTranslation(_ source: String) {
        Task {
            await model.interlinear.toggleHidden(source, spine: model.position.spineIndex)
            refresh()
        }
    }

    /// Словарь, перевод и поиск по книге — для выделения и для цитаты.
    /// Словарь — только для слова или короткого оборота: фразу он не найдёт.
    /// Слово или оборот, который посмотрели в словаре или переводе, сам ложится
    /// в словарик (`range` — где он в строке вёрстки); есть и явный пункт.
    func lookupActions(for text: String?, range: NSRange?) -> [UIMenuElement] {
        guard let text else { return [] }
        var actions: [UIMenuElement] = []
        let words = text.split(whereSeparator: { $0.isWhitespace }).count
        let isTerm = words <= ReaderViewModel.vocabularyMaxWords
        if words <= 4 {
            actions.append(UIAction(title: String(localized: "Словарь"), image: UIImage(systemName: "character.book.closed")) { [weak self] _ in
                if isTerm, let range { self?.model.addWord(range: range) }
                // Свои словари (ADR-086), если включены; иначе — системный.
                if DictionaryCenter.shared.hasEnabled {
                    self?.showOfflineDictionary(for: text, range: isTerm ? range : nil)
                } else {
                    self?.showDictionary(for: text)
                }
            })
        }
        if onTranslate != nil {
            actions.append(UIAction(title: String(localized: "Перевести"), image: UIImage(systemName: "translate")) { [weak self] _ in
                if isTerm, let range { self?.model.addWord(range: range) }
                self?.menuHighlight = nil
                self?.onTranslate?(text)
            })
        }
        if isTerm, let range {
            actions.append(UIAction(title: String(localized: "В словарик"), image: UIImage(systemName: "text.badge.plus")) { [weak self] _ in
                guard let self else { return }
                self.model.addWord(range: range)
                self.clearSelection()
                self.menuHighlight = nil
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            })
        }
        if words <= 3 {
            actions.append(UIAction(title: String(localized: "Кто это?"), image: UIImage(systemName: "person.text.rectangle")) { [weak self] _ in
                self?.showMentions(of: text)
            })
        }
        if onAsk != nil, words <= 12 {
            actions.append(UIAction(title: String(localized: "Спросить о…"), image: UIImage(systemName: "questionmark.bubble")) { [weak self] _ in
                guard let self else { return }
                self.clearSelection()
                self.menuHighlight = nil
                self.onAsk?(text)
            })
        }
        if words <= 6 {
            actions.append(UIAction(title: String(localized: "Найти в книге"), image: UIImage(systemName: "magnifyingglass")) { [weak self] _ in
                guard let self else { return }
                self.clearSelection()
                self.menuHighlight = nil
                self.model.runSearch(text)
                self.onFind?()
            })
        }
        return actions
    }

    /// Карточка цитаты — картинкой, чтобы поделиться.
    func showQuoteCard(_ text: String) {
        guard presentedViewController == nil else { return }
        let sheet = UIHostingController(rootView: QuoteCardSheet(
            text: text, title: model.record.title, author: model.record.authors.joined(separator: ", "),
            fontFamily: model.settings.fontFamily
        ))
        if let presentation = sheet.sheetPresentationController { presentation.detents = [.large()] }
        present(sheet, animated: true)
    }

    /// «Кто это?»: первое упоминание имени — поповером у выделения.
    private func showMentions(of name: String) {
        let quote = menuHighlight.flatMap { highlight in model.chapterHighlights.first { $0.highlight.id == highlight.id }?.range }
        let rect = (selection ?? quote).flatMap { page.rects(for: $0).first }
            ?? CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        Task {
            let mentions = await model.mentions(of: name)
            guard presentedViewController == nil else { return }
            let card = MentionCard(
                name: name, first: mentions.first, count: mentions.count, isTruncated: mentions.isTruncated,
                chapterTitle: mentions.first.map { model.title(forSpineIndex: $0.spineIndex) },
                onGo: { [weak self] in
                    guard let self, let hit = mentions.first else { return }
                    self.dismiss(animated: true)
                    self.clearSelection()
                    Task {
                        await self.model.go(to: hit)
                        self.refresh()
                    }
                },
                onAll: { [weak self] in
                    guard let self else { return }
                    self.dismiss(animated: true)
                    self.clearSelection()
                    self.model.showAllMentions(mentions)
                    self.onFind?()
                }
            )
            let host = UIHostingController(rootView: card)
            host.modalPresentationStyle = .popover
            host.preferredContentSize = host.sizeThatFits(in: CGSize(width: 380, height: 400))
            if let popover = host.popoverPresentationController {
                popover.sourceView = page
                popover.sourceRect = rect
                popover.permittedArrowDirections = [.up, .down]
                popover.delegate = self
            }
            present(host, animated: true)
        }
    }

    /// Офлайн-словари: статьи всех включённых словарей, у выделения поповером на
    /// iPad и листом на iPhone. «В словарик» — слово с текстом статьи переводом.
    private func showOfflineDictionary(for term: String, range: NSRange?) {
        guard presentedViewController == nil else { return }
        let rect = selection.flatMap { page.rects(for: $0).first } ?? CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        var onAddWord: (@MainActor (String, DictionaryArticle) -> Void)?
        if let range {
            onAddWord = { [weak self] summary, _ in
                guard let self, let word = self.model.addWord(range: range) else { return }
                self.model.setTranslation(summary, forWord: word.id)
            }
        }
        let lookup = DictionaryLookupView(
            term: term, language: model.textLanguage, onAddWord: onAddWord,
            onDone: { [weak self] in self?.dismiss(animated: true) }
        )
        let host = UIHostingController(rootView: lookup)
        host.modalPresentationStyle = .popover
        host.preferredContentSize = CGSize(width: 420, height: 520)
        if let popover = host.popoverPresentationController {
            popover.sourceView = page
            popover.sourceRect = rect
            popover.permittedArrowDirections = [.up, .down]
            let sheet = popover.adaptiveSheetPresentationController
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
        }
        present(host, animated: true)
    }

    /// Системный словарь. Показывает и «Словарь не найден» с кнопкой загрузки —
    /// словари ставятся в настройках системы, а не приложением.
    private func showDictionary(for term: String) {
        guard presentedViewController == nil else { return }
        let rect = selection.flatMap { page.rects(for: $0).first } ?? CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        let dictionary = UIReferenceLibraryViewController(term: term)
        dictionary.modalPresentationStyle = .popover
        if let popover = dictionary.popoverPresentationController {
            popover.sourceView = page
            popover.sourceRect = rect
            popover.permittedArrowDirections = [.up, .down]
        }
        present(dictionary, animated: true)
    }

    private func highlightMenu(_ highlight: Highlight) -> UIMenu {
        // Цвета — кружками без подписей: иначе четыре слова занимают всю ленту меню,
        // и «Заметка» с «Удалить» уезжают на вторую страницу. Подпись — для VoiceOver.
        let colors = HighlightColor.allCases.map { color in
            UIAction(
                title: "",
                image: color.menuImage(selected: color == highlight.color)
            ) { [weak self] _ in
                self?.model.setColor(color, for: highlight.id)
                self?.menuHighlight = nil
                self?.refresh()
            }
        }
        let note = UIAction(
            title: highlight.note == nil ? String(localized: "Заметка") : String(localized: "Изменить заметку"),
            image: UIImage(systemName: "square.and.pencil")
        ) { [weak self] _ in
            self?.askNote(for: highlight)
        }
        let tags = UIAction(
            title: highlight.tags.isEmpty ? String(localized: "Теги") : String(localized: "Теги: \(highlight.tags.count)"),
            image: UIImage(systemName: "tag")
        ) { [weak self] _ in
            self?.editTags(for: highlight)
        }
        let copy = UIAction(title: String(localized: "Копировать"), image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
            UIPasteboard.general.string = highlight.text
            self?.menuHighlight = nil
        }
        let delete = UIAction(title: String(localized: "Удалить"), image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
            self?.model.deleteHighlight(highlight.id)
            self?.menuHighlight = nil
            self?.refresh()
        }
        let card = UIAction(title: String(localized: "Карточкой"), image: UIImage(systemName: "photo.on.rectangle")) { [weak self] _ in
            self?.menuHighlight = nil
            self?.showQuoteCard(highlight.text)
        }
        let range = model.chapterRange(of: highlight)
        let cite = citationMenu(text: highlight.text, range: range) { [weak self] in self?.menuHighlight = nil }
        return UIMenu(children: [
            UIMenu(options: .displayInline, children: colors),
            note, tags, copy, cite, card,
        ] + lookupActions(for: highlight.text, range: range) + [delete])
    }

    @discardableResult
    private func saveSelection(color: HighlightColor) -> Highlight? {
        guard let selection else { return nil }
        let highlight = model.addHighlight(range: selection, color: color)
        clearSelection()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        return highlight
    }

    /// Теги цитаты (ADR-072): лист с плашками тегов и подсказками из уже использованных.
    private func editTags(for highlight: Highlight) {
        menuHighlight = nil
        let current = model.annotations.highlights.first { $0.id == highlight.id } ?? highlight
        let sheet = UIHostingController(rootView: HighlightTagEditor(
            quote: current.text, tags: current.tags, store: model.store,
            onSave: { [weak self] tags in
                self?.model.setTags(tags, for: highlight.id)
                self?.refresh()
            },
            onClose: { [weak self] in self?.dismiss(animated: true) }
        ))
        if let presentation = sheet.sheetPresentationController {
            presentation.detents = [.medium(), .large()]
            presentation.prefersGrabberVisible = true
        }
        present(sheet, animated: true)
    }

    private func askNote(for highlight: Highlight) {
        let current = model.annotations.highlights.first { $0.id == highlight.id }?.note
        let alert = UIAlertController(title: String(localized: "Заметка к цитате"), message: String(highlight.text.prefix(140)), preferredStyle: .alert)
        alert.addTextField { field in
            field.text = current
            field.placeholder = String(localized: "Что пришло в голову")
            field.autocapitalizationType = .sentences
        }
        alert.addAction(UIAlertAction(title: String(localized: "Отмена"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Сохранить"), style: .default) { [weak self, weak alert] _ in
            self?.model.setNote(alert?.textFields?.first?.text, for: highlight.id)
            self?.menuHighlight = nil
            self?.refresh()
        })
        present(alert, animated: true)
    }
}
#endif

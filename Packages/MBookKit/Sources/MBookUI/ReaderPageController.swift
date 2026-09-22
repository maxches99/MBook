#if canImport(UIKit)
import MBookDomain
import MBookLibrary
import MBookTypeset
import SwiftUI
import UIKit

/// Страница книги на UIKit: жесты, листание, отрисовка. SwiftUI здесь только снаружи —
/// внутри нужен точный контроль над касаниями и анимацией (ARCHITECTURE §8).
@MainActor
public final class ReaderPageController: UIViewController {
    let model: ReaderViewModel
    var front = PageView()
    private var back = PageView()
    private var isTurning = false

    // Выделение текста: диапазон в строке вёрстки текущей главы.
    var selection: NSRange?
    /// Слово, с которого начали выделять: растягиваем от него в обе стороны.
    var selectionAnchor: NSRange?
    let startHandle = SelectionHandle(isStart: true)
    let endHandle = SelectionHandle(isStart: false)
    var editMenu: UIEditMenuInteraction?
    /// Для какой цитаты открыто меню (nil — меню нового выделения).
    var menuHighlight: Highlight?
    let bookmarkRibbon = UIImageView(image: UIImage(systemName: "bookmark.fill"))
    private var longPress: UILongPressGestureRecognizer?
    private var swipes: [UISwipeGestureRecognizer] = []

    /// Тап по центру — показать/скрыть панели.
    public var onToggleChrome: (() -> Void)?
    /// ⌘F с внешней клавиатуры.
    public var onFind: (() -> Void)?

    public init(model: ReaderViewModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) не используется") }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.clipsToBounds = true
        for page in [back, front] {
            page.frame = view.bounds
            page.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(page)
        }
        back.isHidden = true

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        view.addGestureRecognizer(tap)

        let left = UISwipeGestureRecognizer(target: self, action: #selector(handleSwipe))
        left.direction = .left
        let right = UISwipeGestureRecognizer(target: self, action: #selector(handleSwipe))
        right.direction = .right
        view.addGestureRecognizer(left)
        view.addGestureRecognizer(right)
        swipes = [left, right]

        let press = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress))
        press.minimumPressDuration = 0.35
        view.addGestureRecognizer(press)
        longPress = press
        for swipe in swipes { swipe.delegate = self }
        tap.require(toFail: press)

        setUpSelection()

        bookmarkRibbon.contentMode = .scaleAspectFit
        bookmarkRibbon.isHidden = true
        bookmarkRibbon.isAccessibilityElement = false
        view.addSubview(bookmarkRibbon)
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let size = columnSize
        Task { [model] in
            await model.prepare(columnSize: size)
            self.refresh()
        }
    }

    private var insets: UIEdgeInsets {
        let horizontal = model.settings.horizontalMargin
        let vertical = model.settings.verticalMargin
        let safe = view.safeAreaInsets
        return UIEdgeInsets(
            top: safe.top + vertical,
            left: max(safe.left, horizontal),
            bottom: safe.bottom + vertical,
            right: max(safe.right, horizontal)
        )
    }

    private var columnSize: CGSize {
        CGSize(
            width: max(1, view.bounds.width - insets.left - insets.right),
            height: max(1, view.bounds.height - insets.top - insets.bottom)
        )
    }

    /// Перерисовать текущую страницу без анимации.
    public func refresh() {
        guard let content = content() else { return }
        front.content = content
        view.backgroundColor = UIColor(cgColor: content.theme.background)
        updateFootnoteActions()
        updateBookmarkRibbon()
        layoutSelectionHandles()
    }

    func content() -> PageView.Content? {
        guard let chapter = model.chapter, let page = model.currentPage else { return nil }
        let theme = model.settings.theme
        var highlights: [PageHighlight] = model.chapterHighlights
            .filter { NSIntersectionRange($0.range, page.range).length > 0 }
            .map { PageHighlight(range: $0.range, color: $0.highlight.color.fill(in: theme)) }
        if let search = model.highlight {
            highlights.append(PageHighlight(range: search, color: theme.searchHighlight))
        }
        if let selection {
            highlights.append(PageHighlight(range: selection, color: UIColor.tintColor.withAlphaComponent(0.28).cgColor))
        }
        return PageView.Content(
            chapter: chapter.typeset,
            page: page,
            images: chapter.images,
            theme: theme,
            insets: insets,
            highlights: highlights
        )
    }

    /// Ленточка в правом верхнем углу — на странице есть закладка.
    private func updateBookmarkRibbon() {
        let marked = model.isCurrentPageBookmarked
        bookmarkRibbon.isHidden = !marked
        view.bringSubviewToFront(bookmarkRibbon)
        bookmarkRibbon.tintColor = UIColor(cgColor: model.settings.theme.link)
        let size = CGSize(width: 18, height: 26)
        bookmarkRibbon.frame = CGRect(
            x: view.bounds.width - insets.right - size.width + 4,
            y: view.safeAreaInsets.top,
            width: size.width,
            height: size.height
        )
        front.accessibilityCustomActions = (front.accessibilityCustomActions ?? [])
            .filter { !$0.name.contains("закладк") }
            + [UIAccessibilityCustomAction(name: marked ? "Убрать закладку" : "Добавить закладку") { [weak self] _ in
                self?.model.toggleBookmark()
                self?.refresh()
                return true
            }]
    }

    // MARK: - Жесты

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        // Пока есть выделение, тап его снимает, а не листает.
        if selection != nil {
            clearSelection()
            return
        }
        // Сноска важнее зон листания: маркер часто стоит у края строки.
        if let hit = front.footnote(at: gesture.location(in: front)) {
            showFootnote(hit)
            return
        }
        if let link = front.link(at: gesture.location(in: front)) {
            open(link)
            return
        }
        // Тап по цитате — её меню: цвет, заметка, удалить.
        if let index = front.stringIndex(at: gesture.location(in: front)),
           let hit = model.highlight(atTypesetIndex: index),
           front.rects(for: hit.range).contains(where: { $0.insetBy(dx: -2, dy: -2).contains(gesture.location(in: front)) }) {
            showMenu(for: hit.highlight, range: hit.range)
            return
        }
        let x = gesture.location(in: view).x
        if x < view.bounds.width * 0.3 {
            turn(forward: false)
        } else if x > view.bounds.width * 0.7 {
            turn(forward: true)
        } else {
            onToggleChrome?()
        }
    }

    @objc private func handleSwipe(_ gesture: UISwipeGestureRecognizer) {
        turn(forward: gesture.direction == .left)
    }

    public func turn(forward: Bool) {
        guard !isTurning else { return }
        clearSelection()
        isTurning = true
        Task {
            let moved = forward ? await model.goToNextPage() : await model.goToPreviousPage()
            if moved { animate(forward: forward) } else { isTurning = false }
        }
    }

    private func animate(forward: Bool) {
        guard let content = content() else {
            isTurning = false
            return
        }
        let animated = model.settings.transition == .slide && !UIAccessibility.isReduceMotionEnabled
        guard animated else {
            front.content = content
            isTurning = false
            return
        }

        // Новая страница въезжает, старая уезжает: два слоя, сдвиг трансформом.
        back.frame = view.bounds
        back.content = content
        back.isHidden = false
        let width = view.bounds.width
        back.transform = CGAffineTransform(translationX: forward ? width : -width, y: 0)
        view.bringSubviewToFront(back)

        UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut]) {
            self.back.transform = .identity
            self.front.transform = CGAffineTransform(translationX: forward ? -width * 0.3 : width * 0.3, y: 0)
        } completion: { _ in
            self.front.transform = .identity
            self.front.isHidden = true
            swap(&self.front, &self.back)
            self.front.isHidden = false
            self.back.isHidden = true
            self.isTurning = false
            self.updateFootnoteActions()
        }
    }

    // MARK: - Сноски

    private func showFootnote(_ hit: PageView.FootnoteHit) {
        guard presentedViewController == nil else { return }
        let settings = model.settings
        let label = hit.mark.label
        Task {
            let node = await model.footnote(hit.mark.id)
            let text = node.map { FootnoteText.build($0, label: label) }
            presentFootnote(text, label: label, settings: settings, sourceRect: hit.rect)
        }
    }

    private func presentFootnote(_ text: AttributedString?, label: String, settings: ReaderSettings, sourceRect: CGRect) {
        let host = UIHostingController(rootView: FootnoteView(label: label, content: text, settings: settings))
        host.view.backgroundColor = UIColor(cgColor: settings.theme.background)
        host.modalPresentationStyle = .popover
        host.preferredContentSize = footnoteSize(for: text, settings: settings)
        host.overrideUserInterfaceStyle = settings.theme.isDarkContent ? .dark : .light

        if let popover = host.popoverPresentationController {
            popover.sourceView = front
            popover.sourceRect = sourceRect.insetBy(dx: -4, dy: -2)
            popover.permittedArrowDirections = [.up, .down]
            popover.backgroundColor = UIColor(cgColor: settings.theme.background)
            popover.delegate = self
        }
        present(host, animated: !UIAccessibility.isReduceMotionEnabled)
    }

    /// Размер поповера по тексту: короткая сноска — маленький пузырь,
    /// длинная упирается в 45% экрана и прокручивается.
    private func footnoteSize(for text: AttributedString?, settings: ReaderSettings) -> CGSize {
        let width = min(view.bounds.width - 32, 380)
        let plain = text.map { String($0.characters) } ?? "Текст сноски в книге не найден."
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        let bounds = (plain as NSString).boundingRect(
            with: CGSize(width: width - 32, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: FootnoteView.uiFont(settings), .paragraphStyle: paragraph],
            context: nil
        )
        let header: CGFloat = 16 + 16 + 8 + UIFont.preferredFont(forTextStyle: .caption1).lineHeight
        let height = min(ceil(bounds.height) + header + 4, view.bounds.height * 0.45)
        return CGSize(width: width, height: max(height, 90))
    }

    /// VoiceOver читает страницу одним элементом, поэтому сноски на ней доступны
    /// через действия ротора: «Сноска 1», «Сноска 2».
    private func updateFootnoteActions() {
        front.accessibilityCustomActions = front.footnotes().map { hit in
            UIAccessibilityCustomAction(name: hit.mark.label.isEmpty ? "Сноска" : "Сноска \(hit.mark.label)") { [weak self] _ in
                self?.showFootnote(hit)
                return true
            }
        }
    }

    // MARK: - Ссылки

    private func open(_ link: LinkMark) {
        switch link.target {
        case .internalAnchor(let target):
            Task {
                let moved = await model.follow(link: target)
                if moved {
                    refresh()
                } else {
                    UINotificationFeedbackGenerator().notificationOccurred(.warning)
                }
            }
        case .external(let url):
            confirmExternal(url)
        }
    }

    /// Внешняя ссылка уводит из книги в браузер — спрашиваем, прежде чем уйти.
    private func confirmExternal(_ url: URL) {
        guard presentedViewController == nil else { return }
        let alert = UIAlertController(
            title: "Открыть ссылку в браузере?",
            message: url.absoluteString,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Отмена", style: .cancel))
        alert.addAction(UIAlertAction(title: "Открыть", style: .default) { _ in
            UIApplication.shared.open(url)
        })
        present(alert, animated: true)
    }

    // MARK: - Клавиатура (iPad и внешние клавиатуры)

    public override var canBecomeFirstResponder: Bool { true }

    public override var keyCommands: [UIKeyCommand]? {
        [
            UIKeyCommand(input: UIKeyCommand.inputRightArrow, modifierFlags: [], action: #selector(keyForward)),
            UIKeyCommand(input: UIKeyCommand.inputDownArrow, modifierFlags: [], action: #selector(keyForward)),
            UIKeyCommand(input: " ", modifierFlags: [], action: #selector(keyForward)),
            UIKeyCommand(input: UIKeyCommand.inputLeftArrow, modifierFlags: [], action: #selector(keyBack)),
            UIKeyCommand(input: UIKeyCommand.inputUpArrow, modifierFlags: [], action: #selector(keyBack)),
            UIKeyCommand(input: "f", modifierFlags: .command, action: #selector(keyFind), discoverabilityTitle: "Поиск"),
            UIKeyCommand(input: "[", modifierFlags: .command, action: #selector(keyBackLink), discoverabilityTitle: "Назад"),
            UIKeyCommand(input: "d", modifierFlags: .command, action: #selector(keyBookmark), discoverabilityTitle: "Закладка"),
        ]
    }

    @objc private func keyForward() { turn(forward: true) }
    @objc private func keyBack() { turn(forward: false) }
    @objc private func keyFind() { onFind?() }
    @objc private func keyBookmark() {
        model.toggleBookmark()
        refresh()
    }
    @objc private func keyBackLink() { Task { await model.goBack() } }

    /// VoiceOver листает страницы свайпом тремя пальцами.
    public override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        switch direction {
        case .right, .down: turn(forward: false)
        case .left, .up: turn(forward: true)
        default: return false
        }
        return true
    }
}
#endif

#if canImport(UIKit)
extension ReaderPageController: UIPopoverPresentationControllerDelegate {
    /// На iPhone поповер по умолчанию превращается в полноэкранный лист — для сноски
    /// в две строки это слишком. Оставляем пузырь со стрелкой.
    public func adaptivePresentationStyle(
        for controller: UIPresentationController, traitCollection: UITraitCollection
    ) -> UIModalPresentationStyle {
        .none
    }
}
#endif

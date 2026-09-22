#if canImport(UIKit)
import MBookTypeset
import UIKit

/// Страница книги на UIKit: жесты, листание, отрисовка. SwiftUI здесь только снаружи —
/// внутри нужен точный контроль над касаниями и анимацией (ARCHITECTURE §8).
@MainActor
public final class ReaderPageController: UIViewController {
    private let model: ReaderViewModel
    private var front = PageView()
    private var back = PageView()
    private var isTurning = false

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
    }

    private func content() -> PageView.Content? {
        guard let chapter = model.chapter, let page = model.currentPage else { return nil }
        return PageView.Content(
            chapter: chapter.typeset,
            page: page,
            images: chapter.images,
            theme: model.settings.theme,
            insets: insets,
            highlight: model.highlight
        )
    }

    // MARK: - Жесты

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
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
        }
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
        ]
    }

    @objc private func keyForward() { turn(forward: true) }
    @objc private func keyBack() { turn(forward: false) }
    @objc private func keyFind() { onFind?() }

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

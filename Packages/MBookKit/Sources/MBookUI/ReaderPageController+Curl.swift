#if canImport(UIKit)
import MBookTypeset
import UIKit

/// Страница внутри `UIPageViewController`. Фон непрозрачный: загнутый лист
/// просвечивает обратной стороной, и прозрачная страница выглядела бы дырой.
final class CurlPageController: UIViewController {
    let pageView = PageView()
    /// Оборот листа. Сторона у страницы одна, но двусторонний режим даёт
    /// нарисовать оборот самим — в цвет бумаги, а не белёсой калькой.
    private(set) lazy var backSide = CurlBackController(owner: self)

    init(content: PageView.Content?) {
        super.init(nibName: nil, bundle: nil)
        pageView.content = content
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) не используется") }

    override func loadView() { view = pageView }

    /// Обновить страницу вместе с оборотом: тема и подсветка меняются на обоих.
    func update(content: PageView.Content?) {
        if let old = pageView.content, let content, old.draws(like: content) { return }
        pageView.content = content
        backSide.render(content)
    }
}

/// Оборот листа, как в Apple Books: бумага в цвет темы, сквозь неё еле видно
/// лицевую сторону в зеркальном отражении.
final class CurlBackController: UIViewController {
    weak var owner: CurlPageController?
    private let bleed = PageView()

    init(owner: CurlPageController) {
        self.owner = owner
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) не используется") }

    override func viewDidLoad() {
        super.viewDidLoad()
        bleed.frame = view.bounds
        bleed.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        bleed.transform = CGAffineTransform(scaleX: -1, y: 1)
        bleed.alpha = 0.12
        bleed.isUserInteractionEnabled = false
        bleed.isAccessibilityElement = false
        view.addSubview(bleed)
        render(owner?.pageView.content)
    }

    func render(_ content: PageView.Content?) {
        guard isViewLoaded else { return }
        view.backgroundColor = UIColor(cgColor: content?.theme.background ?? UIColor.systemBackground.cgColor)
        bleed.content = content
        // Сквозь тёмную бумагу текст видно ещё слабее, чем сквозь светлую.
        bleed.alpha = (content?.theme.isDarkContent ?? false) ? 0.08 : 0.12
    }
}

/// Загиб за пальцем, как в Apple Books: лист гнётся под пальцем, просвечивает
/// обратной стороной и докручивается или возвращается по отпусканию. Это
/// системный `UIPageViewController` с `.pageCurl` — тот же механизм, что в Books;
/// своя отрисовка загнутого листа потребовала бы сетки на Metal.
extension ReaderPageController: @preconcurrency UIPageViewControllerDataSource,
                                @preconcurrency UIPageViewControllerDelegate {
    private var wantsCurl: Bool {
        model.settings.transition == .curl && !UIAccessibility.isReduceMotionEnabled
    }

    /// Включает и выключает режим загиба по настройке.
    func updateCurlMode() {
        if wantsCurl, curl == nil {
            enableCurl()
        } else if !wantsCurl, curl != nil {
            disableCurl()
        }
        guard let curl else { return }
        let swipes = model.settings.swipeToTurn
        for recognizer in curl.gestureRecognizers where recognizer is UIPanGestureRecognizer {
            recognizer.isEnabled = swipes
        }
    }

    private func enableCurl() {
        let controller = UIPageViewController(
            transitionStyle: .pageCurl,
            navigationOrientation: .horizontal,
            options: [.spineLocation: NSNumber(value: UIPageViewController.SpineLocation.min.rawValue)]
        )
        controller.isDoubleSided = true
        controller.dataSource = self
        controller.delegate = self

        let current = traced(CurlPageController(content: front.content))
        // При корешке слева передаётся только лицо листа, даже в двустороннем режиме:
        // оборот UIKit сам спросит у источника страниц (лицо → оборот).
        controller.setViewControllers([current], direction: .forward, animated: false)
        curlCurrent = current

        addChild(controller)
        controller.view.frame = view.bounds
        controller.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.insertSubview(controller.view, aboveSubview: front)
        controller.didMove(toParent: self)
        curl = controller

        // Свои тапы у UIPageViewController листают по краям — зоны тапов у нас
        // настраиваемые, поэтому их выключаем. Пан оставляем: это и есть загиб.
        for recognizer in controller.gestureRecognizers {
            if recognizer is UITapGestureRecognizer { recognizer.isEnabled = false }
            recognizer.delegate = self
        }
        front.isHidden = true
        back.isHidden = true
        view.bringSubviewToFront(startHandle)
        view.bringSubviewToFront(endHandle)
    }

    private func disableCurl() {
        guard let curl else { return }
        front.content = curlCurrent?.pageView.content
        curl.willMove(toParent: nil)
        curl.view.removeFromSuperview()
        curl.removeFromParent()
        self.curl = nil
        curlCurrent = nil
        curlKeepAlive.removeAll()
        front.isHidden = false
    }

    /// Лист загиба сообщает модели об отрисовке — для замера открытия книги.
    func traced(_ page: CurlPageController) -> CurlPageController {
        page.pageView.onDraw = { [weak model] in model?.pageDrawn() }
        return page
    }

    /// Загиб по тапу или с клавиатуры: та же анимация, что под пальцем.
    /// Возвращает false, если соседняя страница ещё не готова.
    func curlTurn(forward: Bool) -> Bool {
        guard let curl, let next = neighbours[forward] else { return false }
        ink?.suspend()
        isTurning = true
        let target = traced(CurlPageController(content: next))
        // Анимированный загиб двустороннего листа требует пару: лицо новой
        // страницы и её оборот. Первым UIKit показывает лицо.
        curl.setViewControllers(
            [target, target.backSide], direction: forward ? .forward : .reverse, animated: true
        ) { [weak self] _ in
            self?.completeCurl(to: target, forward: forward)
        }
        return true
    }

    /// Лист перевернулся: сначала страница на экране, потом позиция в модели.
    private func completeCurl(to target: CurlPageController, forward: Bool) {
        curlCurrent = target
        curlKeepAlive.removeAll()
        Task {
            if forward { await model.goToNextPage() } else { await model.goToPreviousPage() }
            isTurning = false
            refresh()
            onPageChange?()
        }
    }

    // MARK: - Источник страниц

    /// Порядок листов в двустороннем режиме: лицо → оборот → следующее лицо.
    public func pageViewController(
        _ pageViewController: UIPageViewController, viewControllerAfter viewController: UIViewController
    ) -> UIViewController? {
        if let front = viewController as? CurlPageController { return front.backSide }
        guard let back = viewController as? CurlBackController, back.owner === curlCurrent,
              let next = curlNeighbour(forward: true) else { return nil }
        return next
    }

    public func pageViewController(
        _ pageViewController: UIPageViewController, viewControllerBefore viewController: UIViewController
    ) -> UIViewController? {
        if let back = viewController as? CurlBackController { return back.owner }
        guard viewController === curlCurrent, let previous = curlNeighbour(forward: false) else { return nil }
        return previous.backSide
    }

    /// Соседи уже нарисованы заранее (`prepareNeighbours`). Пока модель догоняет
    /// прошлый переворот, соседей не отдаём: они ещё от старой страницы.
    private func curlNeighbour(forward: Bool) -> CurlPageController? {
        guard !isTurning, selection == nil, let content = neighbours[forward] else { return nil }
        let controller = traced(CurlPageController(content: content))
        controller.view.tag = forward ? 1 : -1
        // Назад UIKit сначала берёт оборот предыдущего листа, а лицо спрашивает
        // у оборота. Оборот держит лицо слабо — держим соседей сами, иначе лицо
        // освободится раньше, чем его спросят, и загиб назад не начнётся.
        curlKeepAlive[forward] = controller
        return controller
    }

    // MARK: - Ход загиба

    public func pageViewController(
        _ pageViewController: UIPageViewController, willTransitionTo pendingViewControllers: [UIViewController]
    ) {
        clearSelection()
        editMenu?.dismissMenu()
        // Лист тянут пальцем — это касание, автолистание ждёт.
        autoPage?.pause()
        ink?.suspend()
    }

    public func pageViewController(
        _ pageViewController: UIPageViewController,
        didFinishAnimating finished: Bool,
        previousViewControllers: [UIViewController],
        transitionCompleted completed: Bool
    ) {
        guard completed, let target = pageViewController.viewControllers?.first as? CurlPageController,
              target !== curlCurrent
        else { return }
        isTurning = true
        completeCurl(to: target, forward: target.view.tag >= 0)
    }

    /// Жесты загиба уступают выделению и открытым листам.
    func curlGestureShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool? {
        guard let curl, curl.gestureRecognizers.contains(recognizer) else { return nil }
        return selection == nil && !isTurning && presentedViewController == nil
    }
}
#endif

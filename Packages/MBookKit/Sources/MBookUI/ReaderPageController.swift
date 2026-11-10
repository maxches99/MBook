#if canImport(UIKit)
import MBookDomain
import MBookLibrary
import MBookReader
import MBookSharedUI
import MBookTypeset
import SwiftUI
import UIKit

/// Страница книги на UIKit: жесты, листание, отрисовка. SwiftUI здесь только снаружи —
/// внутри нужен точный контроль над касаниями и анимацией (ARCHITECTURE §8).
@MainActor
public final class ReaderPageController: UIViewController {
    let model: ReaderViewModel
    var front = PageView()
    /// Страница, которая сейчас на экране: в режиме загиба она живёт внутри
    /// `UIPageViewController`, в остальных — это `front`.
    var page: PageView { curlCurrent?.pageView ?? front }
    var back = PageView()
    var isTurning = false

    // Выделение текста: диапазон в строке вёрстки текущей главы.
    var selection: NSRange?
    /// Слово, с которого начали выделять: растягиваем от него в обе стороны.
    var selectionAnchor: NSRange?
    let startHandle = SelectionHandle(isStart: true)
    let endHandle = SelectionHandle(isStart: false)
    var editMenu: UIEditMenuInteraction?
    /// Для какой цитаты открыто меню (nil — меню нового выделения).
    var menuHighlight: Highlight?
    private var longPress: UILongPressGestureRecognizer?
    /// Жест листания «за пальцем».
    var pagePan: UIPanGestureRecognizer?
    var rulerPan: UIPanGestureRecognizer?
    /// Загиб страницы, как в Apple Books: системный `UIPageViewController`.
    var curl: UIPageViewController?
    var curlCurrent: CurlPageController?
    /// Соседние листы, отданные `UIPageViewController`, — до конца переворота.
    var curlKeepAlive: [Bool: CurlPageController] = [:]
    /// Идущее перелистывание пальцем.
    var interactive: InteractiveTurn?
    /// Готовые к показу соседние страницы: по жесту они нужны сразу, без ожидания.
    var neighbours: [Bool: PageView.Content] = [:]
    var neighboursKey: String?
    var neighboursTask: Task<Void, Never>?
    /// Холст Apple Pencil (iPad, ADR-054).
    var ink: InkCanvasController?
    private var benchmarkStarted = false
    /// Для каких размеров колонки уже готовили вёрстку: проход раскладки без
    /// смены размера ничего не пересобирает и не перерисовывает.
    private var preparedLayout: (size: CGSize, columns: Int)?

    /// Тап по центру — показать/скрыть панели.
    public var onToggleChrome: (() -> Void)?
    /// ⌘F с внешней клавиатуры.
    public var onFind: (() -> Void)?
    /// «Перевести» в меню выделения: системный лист перевода живёт в SwiftUI.
    public var onTranslate: ((String) -> Void)?
    /// «Спросить о…» в меню выделения: вопрос по книге модели на устройстве.
    public var onAsk: ((String) -> Void)?
    /// ⌘T — оглавление.
    public var onContents: (() -> Void)?
    /// Esc — закрыть книгу.
    public var onClose: (() -> Void)?
    /// «Читать и слушать» (ADR-049): тап по слову в середине страницы — перемотать
    /// аудиокнигу к его предложению. `true` — тап обработан.
    public var onTextTap: ((Int) -> Bool)?
    /// Тап по подсказке над словом (ADR-065): открыть карточку слова.
    public var onWordHint: ((WordHint) -> Void)?
    /// Страница сменилась (после анимации) — SwiftUI обновляет подвал.
    public var onPageChange: (() -> Void)?
    /// ⌘⇧A — включить или выключить автолистание.
    public var onAutoPage: (() -> Void)?
    /// Автолистание: касание страницы его приостанавливает, тап по центру — продолжает.
    public weak var autoPage: AutoPageController?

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
        for page in [back, front] {
            page.onDraw = { [weak model] in model?.pageDrawn() }
        }

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        view.addGestureRecognizer(tap)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePagePan))
        pan.maximumNumberOfTouches = 1
        view.addGestureRecognizer(pan)
        pagePan = pan

        // Линейка ведётся вертикальным свайпом: вверх — к следующей строке.
        let ruler = UIPanGestureRecognizer(target: self, action: #selector(handleRulerPan))
        ruler.maximumNumberOfTouches = 1
        ruler.delegate = self
        view.addGestureRecognizer(ruler)
        rulerPan = ruler

        let press = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress))
        press.minimumPressDuration = 0.35
        view.addGestureRecognizer(press)
        longPress = press
        pan.delegate = self
        tap.require(toFail: press)

        setUpSelection()
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updateWindowControlsInset()
        prepareIfNeeded()
    }

    /// Пересобрать вёрстку, если колонка стала другой: поворот, окно iPad,
    /// поля или кегль из настроек.
    private func prepareIfNeeded() {
        let size = columnSize
        let columns = columns
        if let prepared = preparedLayout, prepared.size == size, prepared.columns == columns { return }
        preparedLayout = (size, columns)
        Task { [model] in
            await model.prepare(columnSize: size, columns: columns)
            self.refresh()
        }
    }

    /// Окно iPadOS 26 рисует свои кнопки в левом верхнем углу, поверх шапки.
    /// Безопасная зона с подстройкой под углы говорит, сколько места они занимают.
    private func updateWindowControlsInset() {
        var inset: CGFloat = 0
        if #available(iOS 26.0, *) {
            inset = max(0, view.edgeInsets(for: .safeArea(cornerAdaptation: .horizontal)).left - view.safeAreaInsets.left)
        }
        if model.windowControlsInset != inset { model.windowControlsInset = inset }
    }

    /// Разворот из двух страниц — когда экран широкий и лежит на боку: iPad в
    /// альбомной ориентации или большое окно в Split View. Узкая колонка на
    /// широком экране читается хуже двух нормальных (ARCHITECTURE §9).
    var columns: Int {
        let size = view.bounds.size
        return size.width > size.height && size.width >= 900 ? 2 : 1
    }

    /// Промежуток между страницами разворота — там же проходит «корешок».
    var gutter: CGFloat { columns > 1 ? max(48, model.settings.horizontalMargin * 2) : 0 }

    /// Сверху и снизу — поля под шапку и подвал (ReaderLayout), сбоку — поля из настроек.
    var insets: UIEdgeInsets {
        let safe = view.safeAreaInsets
        var left = max(safe.left, model.settings.horizontalMargin)
        var right = max(safe.right, model.settings.horizontalMargin)
        // Строка длиннее ~75 знаков читается тяжело: на iPad в портрете колонку
        // не растягиваем на весь экран, а центрируем с широкими полями.
        let columns = CGFloat(columns)
        let measure = CGFloat(model.settings.fontSize) * ReaderLayout.maxMeasure
        let available = (view.bounds.width - left - right - gutter * (columns - 1)) / columns
        if available > measure {
            let extra = (available - measure) * columns / 2
            left += extra
            right += extra
        }
        return UIEdgeInsets(
            top: safe.top + ReaderLayout.headerHeight,
            left: left,
            bottom: safe.bottom + ReaderLayout.footerHeight,
            right: right
        )
    }

    private var columnSize: CGSize {
        let columns = CGFloat(columns)
        return CGSize(
            width: max(1, (view.bounds.width - insets.left - insets.right - gutter * (columns - 1)) / columns),
            height: max(1, view.bounds.height - insets.top - insets.bottom)
        )
    }

    /// Перерисовать текущую страницу без анимации.
    public func refresh() {
        if isViewLoaded, view.bounds.width > 1 { prepareIfNeeded() }
        updateCurlMode()
        pagePan?.isEnabled = model.settings.swipeToTurn && curl == nil
        rulerPan?.isEnabled = model.settings.readingRuler
        // Пока страницу тянут или она докручивается, её не перерисовываем: модель
        // уже на новой странице, и уходящий лист мигнул бы ею. После анимации
        // перелистывание само зовёт `refresh()`.
        guard interactive == nil, !isTurning, let content = content() else { return }
        let changed = !(page.content?.draws(like: content) ?? false)
        if let curlCurrent {
            curlCurrent.update(content: content)
        } else {
            front.content = content
        }
        updateInk()
        prepareNeighbours()
        view.backgroundColor = UIColor(cgColor: content.theme.background)
        if changed { updateFootnoteActions() }
        updateBookmarkAction()
        layoutSelectionHandles()
        startBenchmarkIfNeeded()
    }

    /// Режим замера: пролистать книгу вперёд с шагом, как читатель, листающий быстро.
    private func startBenchmarkIfNeeded() {
        guard Benchmark.isActive, !benchmarkStarted else { return }
        benchmarkStarted = true
        if let transition = Benchmark.transition { model.settings.transition = transition }
        Task {
            try? await Task.sleep(for: .seconds(2))
            for step in 1...Benchmark.turns {
                turn(forward: true)
                try? await Task.sleep(for: .milliseconds(350))
                if step % 20 == 0 { Trace.memory("каждые 20 страниц") }
            }
            Trace.memory("замер окончен")
            Trace.signposter.emitEvent("Замер окончен")
        }
    }

    func content() -> PageView.Content? {
        guard let chapter = model.chapter, model.currentPage != nil else { return nil }
        return content(chapter: chapter, pageIndex: model.spreadStart, isCurrent: true)
    }

    /// Содержимое любого экрана — страницы `pageIndex` и, в развороте, следующей
    /// за ней. Цитаты подсвечиваются только в текущей главе: у соседней главы
    /// они появятся, как только она станет текущей.
    func content(chapter: TypesetService.Chapter, pageIndex: Int, isCurrent: Bool) -> PageView.Content {
        let theme = model.settings.theme
        let pages = ReaderViewModel.spread(of: chapter, at: pageIndex, columns: model.columns)
        let range = NSRange(
            location: pages.first?.range.location ?? 0,
            length: (pages.last.map { $0.range.location + $0.range.length } ?? 0) - (pages.first?.range.location ?? 0)
        )
        var highlights: [PageHighlight] = []
        var marks: [MarginMark] = []
        var pastMarks: [PastMark] = []
        var changeBars: [ChangeBar] = []
        if chapter.typeset === model.chapter?.typeset {
            changeBars = model.versionChanges.bars
            // Прошлое прочтение (ADR-099) — снизу, бледно: нынешняя цитата на том же месте поверх.
            highlights = model.pastRanges
                .filter { NSIntersectionRange($0.range, range).length > 0 }
                .map { PageHighlight(range: $0.range, color: $0.highlight.color.fill(in: theme), style: .faded) }
            pastMarks = model.pastMarks
            highlights += model.chapterHighlights
                .filter { NSIntersectionRange($0.range, range).length > 0 }
                .map { PageHighlight(range: $0.range, color: $0.highlight.color.fill(in: theme)) }
            highlights += model.layerRanges
                .filter { NSIntersectionRange($0, range).length > 0 }
                .map { PageHighlight(range: $0, color: NotesLayer.underline(in: theme), style: .underline) }
            // Пометки друзей (ADR-098): подчёркивание их цветом и значок на полях.
            let club = model.clubMarks.filter { NSIntersectionRange($0.range, range).length > 0 || NSLocationInRange($0.range.location, range) }
            highlights += club.filter(\.mark.underline)
                .map { PageHighlight(range: $0.range, color: ClubPalette.color($0.mark.color, in: theme, alpha: 0.9), style: .underline) }
            marks = club.map {
                MarginMark(id: $0.mark.threadID, range: $0.range, label: $0.mark.label, color: ClubPalette.color($0.mark.color, in: theme),
                           replies: $0.mark.replies, underline: $0.mark.underline)
            }
            // «Читать вместе» (ADR-100): общие выделения, указка, строка ведущего.
            highlights += model.togetherHighlights(in: chapter.typeset, range: range, theme: theme)
        }
        // Реалии (ADR-120) — точками под словом, тихим цветом текста.
        highlights += model.realia.highlights(in: chapter.typeset, range: range,
                                              color: theme.foreground.copy(alpha: 0.55) ?? theme.foreground)
        // Читаемое вслух предложение — мягкой подложкой цвета ссылок.
        if let speech = model.speechRange, speech.spineIndex == chapter.typeset.spineIndex,
           chapter.typeset === model.chapter?.typeset {
            highlights.append(PageHighlight(range: speech.range, color: theme.link.copy(alpha: 0.16) ?? theme.link))
        }
        if isCurrent, let search = model.highlight {
            highlights.append(PageHighlight(range: search, color: theme.searchHighlight))
        }
        if isCurrent, let selection {
            highlights.append(PageHighlight(range: selection, color: UIColor.tintColor.withAlphaComponent(0.28).cgColor))
        }
        // Рукописные заметки главы; те, что сейчас на холсте, рисует холст.
        let onCanvas = isCurrent ? inksOnCanvas : []
        let inks = model.inks(inSpine: chapter.typeset.spineIndex).filter { !onCanvas.contains($0.id) }
        return PageView.Content(
            chapter: chapter.typeset,
            pages: pages,
            images: chapter.images,
            theme: theme,
            insets: insets,
            gutter: gutter,
            highlights: highlights,
            columns: model.columns,
            focusLine: model.settings.readingRuler ? (isCurrent ? model.currentRulerLine : 0) : nil,
            inks: inks,
            hints: model.wordHints(in: chapter.typeset, range: range),
            marks: marks,
            pastMarks: pastMarks,
            changeBars: changeBars,
            lineTint: model.settings.lineGradient
        )
    }

    /// Закладка для VoiceOver — действием ротора на странице.
    private func updateBookmarkAction() {
        let marked = model.isCurrentPageBookmarked
        page.accessibilityCustomActions = (page.accessibilityCustomActions ?? [])
            .filter { !$0.name.contains("закладк") }
            + [UIAccessibilityCustomAction(name: marked ? String(localized: "Убрать закладку") : String(localized: "Добавить закладку")) { [weak self] _ in
                self?.model.toggleBookmark()
                self?.refresh()
                return true
            }]
    }

    // MARK: - Жесты

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        model.noteActivity()
        // Пока есть выделение, тап его снимает, а не листает.
        if selection != nil {
            clearSelection()
            return
        }
        // Автолистание: первое касание — пауза, и больше ничего.
        if let autoPage, autoPage.state == .running {
            autoPage.pause()
            return
        }
        // Подсказка над словом — карточка слова; зона узкая и лежит в зазоре между строками.
        if let onWordHint, let hint = page.wordHint(at: gesture.location(in: page)) {
            onWordHint(hint)
            return
        }
        // Значок друга на полях или его подчёркнутая цитата — ветка с ответами (ADR-098).
        if let mark = page.marginMark(at: gesture.location(in: page)) {
            showClubThread(mark.id, rect: mark.rect)
            return
        }
        // Полоса изменения новой версии (ADR-111) — что было на этом месте.
        if let bar = page.changeBar(at: gesture.location(in: page)) {
            showVersionChange(bar.id, rect: bar.rect)
            return
        }
        // Отметка прошлого прочтения на поле (ADR-099) — что тогда было здесь.
        if let hit = page.pastMark(at: gesture.location(in: page)) {
            showPastMarks(hit)
            return
        }
        // Сноска важнее зон листания: маркер часто стоит у края строки.
        if let hit = page.footnote(at: gesture.location(in: page)) {
            showFootnote(hit)
            return
        }
        if let link = page.link(at: gesture.location(in: page)) {
            open(link)
            return
        }
        // Ссылка на список литературы «[12]», «(Иванов, 2019)» — записи поповером (ADR-118).
        if let hit = referenceHit(at: gesture.location(in: page)) {
            showReferences(hit)
            return
        }
        // Значок «⋯» на месте скрытого перевода — показать перевод снова.
        if let source = page.collapsedTranslation(at: gesture.location(in: page)) {
            showTranslation(source)
            return
        }
        // Слово с точками — реалия (ADR-120): карточка с пояснением и пересчётом.
        if realiaTap(at: gesture.location(in: page)) { return }
        // Тап по цитате — её меню: цвет, заметка, удалить.
        if let index = page.stringIndex(at: gesture.location(in: page)),
           let hit = model.highlight(atTypesetIndex: index),
           page.rects(for: hit.range).contains(where: { $0.insetBy(dx: -2, dy: -2).contains(gesture.location(in: page)) }) {
            showMenu(for: hit.highlight, range: hit.range)
            return
        }
        // Тап по общему выделению сессии (ADR-100) — меню: сохранить себе, убрать.
        if !model.together.isPointing, let index = page.stringIndex(at: gesture.location(in: page)),
           let hit = model.togetherHighlight(atTypesetIndex: index),
           page.rects(for: hit.range).contains(where: { $0.insetBy(dx: -2, dy: -2).contains(gesture.location(in: page)) }) {
            showTogetherMenu(range: hit.range)
            return
        }
        let x = gesture.location(in: view).x
        let isLeft = x < view.bounds.width * 0.3
        let isRight = x > view.bounds.width * 0.7
        // Сноска внизу страницы (ADR-084) — на всю ширину колонки: по краям тап
        // листает, как везде, посередине открывает сноску целиком.
        if !isLeft, !isRight, let hit = page.bottomFootnote(at: gesture.location(in: page)) {
            showFootnote(hit)
            return
        }
        // Края листают и при «читать и слушать»; середина — перемотка к предложению.
        if let onTextTap, !isLeft, !isRight {
            let point = gesture.location(in: page)
            if let word = page.wordRange(at: point),
               page.rects(for: word).contains(where: { $0.insetBy(dx: -4, dy: -4).contains(point) }),
               onTextTap(word.location) {
                return
            }
        }
        // Автолистание на паузе: тап по центру продолжает его, а не открывает панели.
        if !isLeft, !isRight, let autoPage, autoPage.state == .paused {
            autoPage.resume()
            return
        }
        switch model.settings.tapZones {
        case _ where !isLeft && !isRight:
            onToggleChrome?()
        case .leftBackRightForward:
            turn(forward: isRight)
        case .bothForward:
            turn(forward: true)
        case .off:
            onToggleChrome?()
        }
    }

    @objc private func handleRulerPan(_ gesture: UIPanGestureRecognizer) {
        guard gesture.state == .ended else { return }
        let dy = gesture.translation(in: view).y
        guard abs(dy) > 16 else { return }
        // Длинный свайп — несколько строк: примерно строка на 40 точек.
        let steps = max(1, Int(abs(dy) / 40))
        moveRuler(forward: dy < 0, steps: steps)
    }

    func moveRuler(forward: Bool, steps: Int = 1) {
        guard model.settings.readingRuler, !isTurning else { return }
        model.noteActivity()
        for _ in 0..<steps {
            if !model.stepRuler(forward: forward, lineCount: page.lineCount) {
                refresh()
                turn(forward: forward)
                return
            }
        }
        refresh()
    }

    public func turn(forward: Bool) {
        guard !isTurning else { return }
        clearSelection()
        ink?.suspend()
        // Работа до начала анимации: сдвинуть позицию и собрать новую страницу.
        // Бюджет — 16 мс (ARCHITECTURE §4.6); отрисовка меряется отдельно.
        let signposter = Trace.signposter
        let interval = signposter.beginInterval("Смена страницы", id: signposter.makeSignpostID())
        if curl != nil, curlTurn(forward: forward) {
            signposter.endInterval("Смена страницы", interval, "загиб")
            return
        }
        isTurning = true
        Task {
            let moved = forward ? await model.goToNextPage() : await model.goToPreviousPage()
            if moved {
                animate(forward: forward)
            } else {
                isTurning = false
                refresh()
            }
            signposter.endInterval("Смена страницы", interval)
        }
    }

    private func animate(forward: Bool) {
        guard let content = content() else {
            isTurning = false
            return
        }
        // В режиме загиба `front`/`back` скрыты: соседняя страница не успела
        // подготовиться — просто показываем новую страницу без анимации.
        if let curlCurrent {
            curlCurrent.update(content: content)
            finishAnimatedTurn(swapped: false)
            return
        }
        var transition = model.settings.transition
        // «Уменьшение движения»: вместо сдвигов и загиба — мягкое растворение.
        if UIAccessibility.isReduceMotionEnabled, transition != .none { transition = .fade }
        let duration = model.settings.transitionDuration
        let width = view.bounds.width

        place(back)
        back.content = content
        back.alpha = 1
        front.transform = .identity

        switch transition {
        case .none:
            front.content = content
            finishAnimatedTurn(swapped: false)

        case .slide:
            // Новая страница въезжает, старая уезжает следом, чуть медленнее.
            back.isHidden = false
            back.transform = CGAffineTransform(translationX: forward ? width : -width, y: 0)
            view.bringSubviewToFront(back)
            UIView.animate(withDuration: duration, delay: 0, options: [.curveEaseOut]) {
                self.back.transform = .identity
                self.front.transform = CGAffineTransform(translationX: forward ? -width * 0.3 : width * 0.3, y: 0)
            } completion: { _ in self.finishAnimatedTurn(swapped: true) }

        case .cover:
            // Как стопка листов: вперёд — новый лист наезжает сверху, назад —
            // верхний лист уезжает и открывает предыдущий. Тень выдаёт край листа.
            back.isHidden = false
            if forward {
                back.transform = CGAffineTransform(translationX: width, y: 0)
                view.bringSubviewToFront(back)
                setEdgeShadow(on: back, visible: true)
                UIView.animate(withDuration: duration, delay: 0, options: [.curveEaseOut]) {
                    self.back.transform = .identity
                } completion: { _ in
                    self.setEdgeShadow(on: self.back, visible: false)
                    self.finishAnimatedTurn(swapped: true)
                }
            } else {
                view.insertSubview(back, belowSubview: front)
                setEdgeShadow(on: front, visible: true)
                UIView.animate(withDuration: duration, delay: 0, options: [.curveEaseOut]) {
                    self.front.transform = CGAffineTransform(translationX: width, y: 0)
                } completion: { _ in
                    self.setEdgeShadow(on: self.front, visible: false)
                    self.finishAnimatedTurn(swapped: true)
                }
            }

        case .curl:
            back.isHidden = true
            view.bringSubviewToFront(back)
            UIView.transition(
                from: front, to: back,
                duration: max(duration, 0.35),
                options: [forward ? .transitionCurlUp : .transitionCurlDown, .showHideTransitionViews]
            ) { _ in self.finishAnimatedTurn(swapped: true) }

        case .fade:
            back.isHidden = false
            back.alpha = 0
            view.bringSubviewToFront(back)
            UIView.animate(withDuration: duration, delay: 0, options: [.curveEaseInOut]) {
                self.back.alpha = 1
            } completion: { _ in self.finishAnimatedTurn(swapped: true) }
        }
    }

    /// Конец перелистывания тапом: модель уже на новой странице, перерисовки,
    /// пропущенные во время анимации, догоняем здесь — соседи, заметки, подсветка.
    private func finishAnimatedTurn(swapped: Bool) {
        finishTurn(swapped: swapped)
        refresh()
    }

    func finishTurn(swapped: Bool) {
        if swapped {
            front.transform = .identity
            front.isHidden = true
            swap(&front, &back)
            front.isHidden = false
            front.alpha = 1
            back.isHidden = true
        }
        isTurning = false
        layoutSelectionHandles()
        updateFootnoteActions()
        ink?.scheduleSync()
        onPageChange?()
    }

    /// Лист — ровно на экран, без сдвига. Сначала снимаем сдвиг, потом ставим
    /// рамку: при сдвинутом `transform` рамка задаёт, где лист окажется вместе
    /// со сдвигом, и после его снятия лист уезжает за край — страница пустая.
    func place(_ page: PageView) {
        page.transform = .identity
        page.frame = view.bounds
    }

    func setEdgeShadow(on page: UIView, visible: Bool) {
        page.layer.shadowColor = UIColor.black.cgColor
        page.layer.shadowOpacity = visible ? 0.25 : 0
        page.layer.shadowRadius = 8
        page.layer.shadowOffset = CGSize(width: -3, height: 0)
        page.layer.shadowPath = visible ? UIBezierPath(rect: page.bounds).cgPath : nil
    }

    // MARK: - Что изменилось (ADR-111)

    private func showVersionChange(_ id: Int, rect: CGRect) {
        guard presentedViewController == nil else { return }
        let settings = model.settings
        let change = id >= 0 ? model.versionChange(id: id) : nil
        let host = UIHostingController(rootView: VersionChangePopover(change: change, onNext: { [weak self] in
            guard let self else { return }
            self.dismiss(animated: true)
            self.model.versionChanges.isNavigating = true
            Task { await self.model.goToAdjacentChange(forward: true) }
        }))
        host.modalPresentationStyle = .popover
        host.preferredContentSize = CGSize(width: min(view.bounds.width - 32, 380), height: min(CGFloat(140 + (change?.old?.count ?? 0) / 2), view.bounds.height * 0.5))
        host.overrideUserInterfaceStyle = settings.theme.isDarkContent ? .dark : .light
        if let popover = host.popoverPresentationController {
            popover.sourceView = page
            popover.sourceRect = rect.insetBy(dx: -4, dy: -2)
            popover.permittedArrowDirections = [.left, .up, .down]
            popover.delegate = self
        }
        present(host, animated: !UIAccessibility.isReduceMotionEnabled)
    }

    // MARK: - Прошлое прочтение (ADR-099)

    private func showPastMarks(_ hit: PageView.PastMarkHit) {
        guard presentedViewController == nil else { return }
        let settings = model.settings
        let marks = model.pastReadingMarks(hit.marks)
        guard !marks.isEmpty else { return }
        let host = UIHostingController(rootView: PastReadingMarksView(title: model.pastReadingTitle, marks: marks))
        host.view.backgroundColor = UIColor(cgColor: settings.theme.background)
        host.modalPresentationStyle = .popover
        host.preferredContentSize = CGSize(width: min(view.bounds.width - 32, 340), height: min(CGFloat(60 + marks.count * 64), view.bounds.height * 0.45))
        host.overrideUserInterfaceStyle = settings.theme.isDarkContent ? .dark : .light
        if let popover = host.popoverPresentationController {
            popover.sourceView = page
            popover.sourceRect = hit.rect.insetBy(dx: -4, dy: -2)
            popover.permittedArrowDirections = [.left, .up, .down]
            popover.backgroundColor = UIColor(cgColor: settings.theme.background)
            popover.delegate = self
        }
        present(host, animated: !UIAccessibility.isReduceMotionEnabled)
    }

    // MARK: - Сноски

    /// Ветка друзей поповером у значка: пометка, ответы, свой ответ и реакции.
    private func showClubThread(_ threadID: UUID, rect: CGRect) {
        guard presentedViewController == nil else { return }
        let settings = model.settings
        let host = UIHostingController(rootView: ClubThreadView(club: model.club, threadID: threadID))
        host.modalPresentationStyle = .popover
        host.preferredContentSize = CGSize(width: min(view.bounds.width - 32, 380), height: 360)
        host.overrideUserInterfaceStyle = settings.theme.isDarkContent ? .dark : .light
        if let popover = host.popoverPresentationController {
            popover.sourceView = page
            popover.sourceRect = rect.insetBy(dx: -4, dy: -2)
            popover.permittedArrowDirections = [.up, .down, .left, .right]
            popover.delegate = self
        }
        present(host, animated: !UIAccessibility.isReduceMotionEnabled)
    }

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
            popover.sourceView = page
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
        let plain = text.map { String($0.characters) } ?? String(localized: "Текст сноски в книге не найден.")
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
        page.accessibilityCustomActions = page.footnotes().map { hit in
            UIAccessibilityCustomAction(name: hit.mark.label.isEmpty ? String(localized: "Сноска") : String(localized: "Сноска \(hit.mark.label)")) { [weak self] _ in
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
            title: String(localized: "Открыть ссылку в браузере?"),
            message: url.absoluteString,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: String(localized: "Отмена"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Открыть"), style: .default) { _ in
            UIApplication.shared.open(url)
        })
        present(alert, animated: true)
    }

    // MARK: - Клавиатура (iPad и внешние клавиатуры)

    public override var canBecomeFirstResponder: Bool { true }

    public override var keyCommands: [UIKeyCommand]? {
        [
            UIKeyCommand(input: UIKeyCommand.inputRightArrow, modifierFlags: [], action: #selector(keyForward)),
            UIKeyCommand(input: UIKeyCommand.inputDownArrow, modifierFlags: [], action: #selector(keyDown)),
            UIKeyCommand(input: " ", modifierFlags: [], action: #selector(keyForward)),
            UIKeyCommand(input: UIKeyCommand.inputLeftArrow, modifierFlags: [], action: #selector(keyBack)),
            UIKeyCommand(input: UIKeyCommand.inputUpArrow, modifierFlags: [], action: #selector(keyUp)),
            UIKeyCommand(input: "f", modifierFlags: .command, action: #selector(keyFind), discoverabilityTitle: String(localized: "Поиск")),
            UIKeyCommand(input: "[", modifierFlags: .command, action: #selector(keyBackLink), discoverabilityTitle: String(localized: "Назад")),
            UIKeyCommand(input: "d", modifierFlags: .command, action: #selector(keyBookmark), discoverabilityTitle: String(localized: "Закладка")),
            UIKeyCommand(input: "t", modifierFlags: .command, action: #selector(keyContents), discoverabilityTitle: String(localized: "Оглавление")),
            UIKeyCommand(input: "a", modifierFlags: [.command, .shift], action: #selector(keyAutoPage), discoverabilityTitle: String(localized: "Автолистание")),
            UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(keyClose), discoverabilityTitle: String(localized: "Закрыть книгу")),
        ]
    }

    @objc private func keyForward() { turn(forward: true) }
    @objc private func keyBack() { turn(forward: false) }
    // С линейкой стрелки вверх и вниз ведут её, а не листают.
    @objc private func keyDown() { model.settings.readingRuler ? moveRuler(forward: true) : turn(forward: true) }
    @objc private func keyUp() { model.settings.readingRuler ? moveRuler(forward: false) : turn(forward: false) }
    @objc private func keyFind() { onFind?() }
    @objc private func keyContents() { onContents?() }
    @objc private func keyClose() {
        // Esc сначала снимает выделение, а книгу закрывает только следующим нажатием.
        if selection != nil { clearSelection() } else { onClose?() }
    }
    @objc private func keyBookmark() {
        model.toggleBookmark()
        refresh()
    }
    @objc private func keyBackLink() { Task { await model.goBack() } }
    @objc private func keyAutoPage() { onAutoPage?() }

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

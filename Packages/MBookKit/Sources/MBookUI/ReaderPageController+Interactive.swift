#if canImport(UIKit)
import MBookTypeset
import UIKit

/// Перелистывание за пальцем: страница едет вслед за жестом, а по отпусканию
/// докручивается или возвращается — в зависимости от того, сколько протянули
/// и с какой скоростью бросили.
struct InteractiveTurn {
    let forward: Bool
    let style: PageTransition
    /// Страница следует за пальцем. Для загиба, растворения и режима без анимации
    /// жест работает как свайп: решение — по отпусканию, дальше обычная анимация.
    let live: Bool
}

extension ReaderPageController {
    /// Стиль, которым страница может ехать за пальцем.
    private var followsFinger: Bool {
        guard !UIAccessibility.isReduceMotionEnabled else { return false }
        return model.settings.transition == .slide || model.settings.transition == .cover
    }

    @objc func handlePagePan(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: view).x
        let width = max(view.bounds.width, 1)

        switch gesture.state {
        case .began:
            clearSelection()
            autoPage?.pause()

        case .changed:
            if interactive == nil {
                guard translation != 0, !isTurning else { return }
                let forward = translation < 0
                if followsFinger, let next = neighbours[forward] {
                    beginLiveTurn(forward: forward, next: next)
                } else {
                    interactive = InteractiveTurn(forward: forward, style: model.settings.transition, live: false)
                }
            }
            guard let turn = interactive, turn.live else { return }
            // В обратную сторону дальше нуля не тянем: жест начался как «вперёд».
            let offset = turn.forward ? min(0, translation) : max(0, translation)
            apply(offset: offset, for: turn, width: width)

        case .ended, .cancelled, .failed:
            guard let turn = interactive else { return }
            interactive = nil
            let velocity = gesture.velocity(in: view).x
            let progress = abs(turn.forward ? min(0, translation) : max(0, translation)) / width
            // Листаем, если протянули четверть страницы или бросили в нужную сторону,
            // и не листаем, если в конце палец резко развернули обратно.
            let flung = turn.forward ? velocity < -450 : velocity > 450
            let reversed = turn.forward ? velocity > 250 : velocity < -250
            let commit = gesture.state == .ended && (progress > 0.25 || flung) && !reversed

            if turn.live {
                finishLiveTurn(turn, commit: commit, progress: progress, velocity: velocity, width: width)
            } else if commit {
                self.turn(forward: turn.forward)
            }

        default:
            break
        }
    }

    private func beginLiveTurn(forward: Bool, next: PageView.Content) {
        ink?.suspend()
        isTurning = true
        interactive = InteractiveTurn(forward: forward, style: model.settings.transition, live: true)
        place(back)
        back.content = next
        back.alpha = 1
        back.isHidden = false
        front.transform = .identity

        let width = view.bounds.width
        switch model.settings.transition {
        case .cover where !forward:
            // Назад в «наложении»: верхний лист уезжает вправо, под ним — предыдущий.
            view.insertSubview(back, belowSubview: front)
            setEdgeShadow(on: front, visible: true)
        case .cover:
            // Вперёд: новый лист выезжает справа поверх текущего.
            back.transform = CGAffineTransform(translationX: width, y: 0)
            view.bringSubviewToFront(back)
            setEdgeShadow(on: back, visible: true)
        default:
            back.transform = CGAffineTransform(translationX: forward ? width : -width, y: 0)
            view.bringSubviewToFront(back)
        }
        keepOverlaysOnTop()
    }

    private func apply(offset: CGFloat, for turn: InteractiveTurn, width: CGFloat) {
        switch turn.style {
        case .cover where turn.forward:
            back.transform = CGAffineTransform(translationX: width + offset, y: 0)
        case .cover:
            front.transform = CGAffineTransform(translationX: offset, y: 0)
        default:
            front.transform = CGAffineTransform(translationX: offset, y: 0)
            back.transform = CGAffineTransform(translationX: offset + (turn.forward ? width : -width), y: 0)
        }
    }

    private func finishLiveTurn(
        _ turn: InteractiveTurn, commit: Bool, progress: CGFloat, velocity: CGFloat, width: CGFloat
    ) {
        let remaining = commit ? 1 - progress : progress
        let duration = max(0.12, model.settings.transitionDuration * Double(max(remaining, 0.2)))
        // Скорость пальца передаём пружине — страница продолжает движение, а не
        // стартует заново с нуля.
        let distance = max(width * remaining, 1)
        let springVelocity = min(abs(velocity) / distance, 12)

        UIView.animate(
            withDuration: duration, delay: 0,
            usingSpringWithDamping: 1, initialSpringVelocity: springVelocity,
            options: [.allowUserInteraction, .beginFromCurrentState]
        ) {
            if commit {
                switch turn.style {
                case .cover where turn.forward:
                    self.back.transform = .identity
                case .cover:
                    self.front.transform = CGAffineTransform(translationX: width, y: 0)
                default:
                    self.front.transform = CGAffineTransform(translationX: turn.forward ? -width : width, y: 0)
                    self.back.transform = .identity
                }
            } else {
                self.apply(offset: 0, for: turn, width: width)
            }
        } completion: { _ in
            self.setEdgeShadow(on: self.front, visible: false)
            self.setEdgeShadow(on: self.back, visible: false)
            guard commit else {
                // Сдвиг снимаем с обоих листов: спрятанный лист со сдвигом встал бы
                // мимо экрана при следующем перелистывании.
                self.front.transform = .identity
                self.back.transform = .identity
                self.back.isHidden = true
                self.isTurning = false
                // Лист вернулся на место — заметки снова на холст.
                if self.ink != nil { self.refresh() }
                return
            }
            // Сначала подменяем страницу на экране, потом двигаем позицию: соседняя
            // страница уже нарисована, модель лишь догоняет то, что видно.
            self.finishTurn(swapped: true)
            self.isTurning = true
            Task {
                if turn.forward { await self.model.goToNextPage() } else { await self.model.goToPreviousPage() }
                self.isTurning = false
                self.refresh()
            }
        }
    }

    /// Ручки выделения и прочее, что живёт над страницей, не должны уехать под лист.
    private func keepOverlaysOnTop() {
        view.bringSubviewToFront(startHandle)
        view.bringSubviewToFront(endHandle)
    }

    // MARK: - Соседние страницы

    /// Держим соседей нарисованными заранее: жест начинается мгновенно, ждать
    /// загрузку главы под пальцем нельзя.
    func prepareNeighbours() {
        guard let chapter = model.chapter, let page = model.currentPage else { return }
        let key = [
            "\(ObjectIdentifier(chapter.typeset).hashValue)", "\(page.range.location)",
            model.settings.theme.rawValue, "\(model.chapterHighlights.count)", "\(model.layerRanges.count)", "\(model.clubMarks.count)", "\(model.pastRanges.count)", "\(model.pastMarks.count)", "\(model.versionChanges.bars.count)", "\(insets)", "\(model.columns)",
        ].joined(separator: "|")
        guard key != neighboursKey else { return }
        neighboursKey = key
        neighbours = [:]
        neighboursTask?.cancel()
        neighboursTask = Task { [weak self] in
            for forward in [true, false] {
                guard let self, let found = await self.model.neighbour(forward: forward) else { continue }
                guard !Task.isCancelled, self.neighboursKey == key else { return }
                self.neighbours[forward] = self.content(
                    chapter: found.chapter, pageIndex: found.pageIndex, isCurrent: false
                )
            }
        }
    }
}
#endif

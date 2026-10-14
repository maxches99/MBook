#if canImport(UIKit)
import MBookReader
import MBookTypeset
import SwiftUI
import UIKit

// «Читалка видит читателя» на странице iOS (ADR-103): строки экрана для взгляда,
// листание по взгляду, вспышка строки при возвращении, подсказка у перечитываемой строки.

extension PageView {
    /// Строки экрана в координатах вьюхи, сверху вниз и слева направо по колонкам.
    func gazeLineFrames() -> [(range: NSRange, rect: CGRect, column: Int)] {
        ensureLayouts().enumerated().flatMap { column, layout in
            layout.lineBoxes.map { (range: $0.range, rect: viewRect($0.rect, column: column), column: column) }
        }
    }
}

/// Мгновенная подсветка строки, на которой остановились.
final class GazeLineFlash: UIView {}

/// Тихая подсказка у строки, к которой возвращаются.
final class GazeRereadButton: UIButton {
    var range: NSRange?
}

extension ReaderPageController {
    /// Подключить взгляд к странице: листание, подсветка, подсказка, геометрия экрана.
    func attachGaze(_ gaze: GazeController) {
        gaze.turnPage = { [weak self] in self?.gazeTurn() }
        gaze.flashLine = { [weak self] in self?.flashGazeLine($0) }
        gaze.offerReread = { [weak self] in self?.offerReread(line: $0) }
        gaze.pageProvider = { [weak self] in self?.gazePage() }
        gaze.pageMoved = { [weak self] in self?.clearGazeMarks() }
        gaze.orientationProvider = { [weak self] in
            GazeScreenSpace.orientation(of: self?.view.window?.windowScene)
        }
    }

    /// Строки экрана в долях экрана (не окна: калибровка — по всему экрану).
    func gazePage() -> GazePage? {
        guard isViewLoaded, let window = view.window, page.content != nil else { return nil }
        let frames = page.gazeLineFrames()
        guard !frames.isEmpty else { return nil }
        let lines = frames.map { frame in
            let rect = GazeScreenSpace.normalized(page.convert(frame.rect, to: nil), in: window)
            return GazeLine(top: rect.minY, bottom: rect.maxY, left: rect.minX, right: rect.maxX,
                            column: frame.column, location: frame.range.location, length: frame.range.length)
        }
        var hasher = Hasher()
        hasher.combine(model.position.spineIndex)
        hasher.combine(model.position.pageIndex)
        hasher.combine(frames.first?.range.location)
        return GazePage(key: hasher.finalize(), lines: lines)
    }

    /// Листание по взгляду — только когда страница свободна: ничего не выделено, не
    /// листается, не рисуют, нет листа поверх и не идёт своё автолистание.
    func gazeTurn() {
        guard selection == nil, menuHighlight == nil, !isTurning, interactive == nil, presentedViewController == nil,
              !model.isInking, autoPage?.isActive != true else { return }
        turn(forward: true)
    }

    /// Подсветить строку экрана на мгновение: мягкая плашка проявляется и тает.
    func flashGazeLine(_ index: Int) {
        let frames = page.gazeLineFrames()
        guard frames.indices.contains(index), !isTurning else { return }
        view.subviews.filter { $0 is GazeLineFlash }.forEach { $0.removeFromSuperview() }
        let rect = page.convert(frames[index].rect, to: view).insetBy(dx: -6, dy: -3)
        let flash = GazeLineFlash(frame: rect)
        flash.isUserInteractionEnabled = false
        flash.layer.cornerRadius = 5
        flash.backgroundColor = UIColor(cgColor: model.settings.theme.foreground).withAlphaComponent(0.14)
        flash.alpha = 0
        flash.accessibilityElementsHidden = true
        view.addSubview(flash)
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        UIView.animate(withDuration: reduceMotion ? 0 : 0.18) {
            flash.alpha = 1
        } completion: { _ in
            UIView.animate(withDuration: 1.2, delay: 0.6, options: [.curveEaseOut]) {
                flash.alpha = 0
            } completion: { _ in
                flash.removeFromSuperview()
            }
        }
    }

    /// К строке трижды возвращались — у её края тихий значок «разобрать строку».
    /// Нажатие выделяет слово, о которое, скорее всего, споткнулись (имя — для «Кто это?»,
    /// иначе самое длинное), и открывает обычное меню выделения: словарь, перевод, «Кто это?».
    func offerReread(line index: Int) {
        let frames = page.gazeLineFrames()
        guard frames.indices.contains(index), selection == nil, presentedViewController == nil,
              let chapter = page.content?.chapter else { return }
        let frame = frames[index]
        let string = chapter.attributed.string as NSString
        guard NSMaxRange(frame.range) <= string.length else { return }
        let text = string.substring(with: frame.range)
        guard let word = RereadTarget.word(in: text) else { return }
        let local = NSRange(word, in: text)
        let range = NSRange(location: frame.range.location + local.location, length: local.length)

        view.subviews.filter { $0 is GazeRereadButton }.forEach { $0.removeFromSuperview() }
        let button = GazeRereadButton(type: .system)
        button.range = range
        var configuration = UIButton.Configuration.plain()
        configuration.image = UIImage(systemName: "text.magnifyingglass")
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 6, bottom: 6, trailing: 6)
        button.configuration = configuration
        button.tintColor = UIColor(cgColor: model.settings.theme.foreground).withAlphaComponent(0.55)
        button.accessibilityLabel = String(localized: "Разобрать строку")
        button.accessibilityHint = String(localized: "Выделяет трудное слово строки и открывает словарь, перевод и «Кто это?»")
        let rect = page.convert(frame.rect, to: view)
        let size: CGFloat = 30
        // В правом поле у строки; если поля нет — над концом строки.
        let x = min(rect.maxX + 6, view.bounds.width - size - 4)
        button.frame = CGRect(x: x, y: rect.midY - size / 2, width: size, height: size)
        button.addAction(UIAction { [weak self, weak button] _ in
            guard let self, let button, let range = button.range else { return }
            button.removeFromSuperview()
            self.setSelection(range)
            self.layoutSelectionHandles()
            self.presentSelectionMenu()
        }, for: .primaryActionTriggered)
        button.alpha = 0
        view.addSubview(button)
        UIView.animate(withDuration: 0.3) { button.alpha = 1 }
        // Не нажали — значок сам уходит: подсказка, а не требование.
        Task { [weak button] in
            try? await Task.sleep(for: .seconds(10))
            guard let button, button.superview != nil else { return }
            UIView.animate(withDuration: 0.4) { button.alpha = 0 } completion: { _ in button.removeFromSuperview() }
        }
    }

    /// Страница сменилась — значок перечитывания от прошлой страницы убрать.
    func clearGazeMarks() {
        view.subviews.filter { $0 is GazeRereadButton || $0 is GazeLineFlash }.forEach { $0.removeFromSuperview() }
    }
}

/// Взгляд в читалке iOS: камера — пока книга открыта и страница видна; кегль — с поправкой
/// на расстояние. Подключается к `ReaderScene` одной строкой.
struct GazeReaderModifier: ViewModifier {
    let gaze: GazeController
    let model: ReaderViewModel
    let settingsStore: ReaderSettingsStore
    let covered: Bool

    func body(content: Content) -> some View {
        content
            .onAppear {
                gaze.open()
                gaze.setCovered(covered)
            }
            .onDisappear { gaze.close() }
            .onChange(of: covered) { _, covered in gaze.setCovered(covered) }
            .onChange(of: model.position) { gaze.pageChanged() }
            // Новая ступень кегля по расстоянию — перевёрстка с сохранением места.
            .onChange(of: gaze.fontStep) { model.settings = gaze.adjusted(settingsStore.effective) }
    }
}
#endif

#if canImport(UIKit)
import MBookLibrary
import MBookReader
import MBookTypeset
import PencilKit
import UIKit

/// Холст Apple Pencil над страницей iPad (ADR-054). Рисует и стирает PencilKit с
/// системной палитрой; холст держит только заметки текущего экрана. Каждая
/// правка сразу разбирается на заметки: штрихи, сделанные подряд и рядом, — одна
/// заметка, она привязывается к строке под собой и сохраняется в аннотации книги.
/// Страница эти заметки в это время не рисует, остальные — рисует как обычно.
@MainActor
final class InkCanvasController: NSObject, PKCanvasViewDelegate {
    unowned let host: ReaderPageController
    let canvas = PKCanvasView()
    private let toolPicker = PKToolPicker()

    /// Заметки на холсте: страница их не рисует.
    private(set) var shown: Set<UUID> = []
    /// Заметка штриха — по дате создания его пути: дата переживает сдвиг,
    /// масштаб и частичное стирание, а сам `PKStroke` не сравнивается.
    private var owners: [Date: UUID] = [:]
    private var notes: [UUID: InkNote] = [:]
    /// Как заметка выглядела на холсте в последний раз: поменялась — сохраняем.
    private var signatures: [UUID: Data] = [:]
    /// Заметка, которую сейчас дописывают, и когда закончили последний штрих.
    private var group: (id: UUID, finished: Date)?
    private var screenKey: String?
    private var isLoading = false

    /// Штрих, начатый не позже этого после предыдущего и рядом с ним, — та же заметка.
    static let groupPause: TimeInterval = 2

    init(host: ReaderPageController) {
        self.host = host
        super.init()
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        canvas.isScrollEnabled = false
        canvas.minimumZoomScale = 1
        canvas.maximumZoomScale = 1
        canvas.contentInsetAdjustmentBehavior = .never
        canvas.delegate = self
        canvas.accessibilityLabel = String(localized: "Рукописные заметки")
        toolPicker.addObserver(canvas)
    }

    /// Система просит рисовать только карандашом (Настройки → Apple Pencil):
    /// тогда касание Pencil само начинает рисование, а палец листает и выделяет.
    static var pencilOnly: Bool { UIPencilInteraction.prefersPencilOnlyDrawing }

    // MARK: - Состояние

    /// Привести холст к модели: режим рисования, экран, тема. Зовётся из
    /// `refresh()` — после того как страница получила своё содержимое.
    func sync() {
        let editing = host.model.isInking
        canvas.frame = host.view.bounds
        // Над страницей (и над листом загиба), но под ручками выделения. Листание
        // поднимает страницы наверх — порядок восстанавливаем при каждой сверке.
        let subviews = host.view.subviews
        let pages = [host.front, host.back, host.curl?.view].compactMap { $0 }.compactMap { subviews.firstIndex(of: $0) }
        let position = subviews.firstIndex(of: canvas)
        if position == nil || position! < (pages.max() ?? 0)
            || subviews.firstIndex(of: host.startHandle).map({ $0 < position! }) == true {
            host.view.addSubview(canvas)
            host.view.bringSubviewToFront(host.startHandle)
            host.view.bringSubviewToFront(host.endHandle)
        }
        canvas.overrideUserInterfaceStyle = host.model.settings.theme.isDarkContent ? .dark : .light
        canvas.drawingPolicy = Self.pencilOnly ? .pencilOnly : .anyInput
        // Пока не рисуем, холст ловит только карандаш — и только если так
        // велела система; иначе он прозрачен для касаний.
        canvas.isUserInteractionEnabled = editing || Self.pencilOnly
        applyTouchPolicy(editing: editing)
        updateToolPicker(editing: editing)

        guard editing else {
            if !shown.isEmpty || !canvas.drawing.strokes.isEmpty { unload() }
            return
        }
        guard !host.isTurning, host.interactive == nil else { return }
        let key = currentKey()
        if key != screenKey { load(key: key) }
    }

    /// Страница уезжает: заметки возвращаются на неё, холст пустеет до конца листания.
    func suspend() {
        guard !shown.isEmpty || !canvas.drawing.strokes.isEmpty else { return }
        unload()
    }

    /// После анимации листания — вернуть заметки нового экрана на холст.
    func scheduleSync() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.host.model.isInking, !self.host.isTurning, self.host.interactive == nil else { return }
            self.host.refresh()
        }
    }

    private func currentKey() -> String {
        guard let content = host.page.content else { return "" }
        return [
            "\(ObjectIdentifier(content.chapter).hashValue)", "\(content.pages.map(\.range))",
            "\(host.page.bounds.size)", "\(content.insets)", "\(content.columns)", "\(host.model.inksRevision)",
        ].joined(separator: "|")
    }

    private func updateToolPicker(editing: Bool) {
        toolPicker.setVisible(editing, forFirstResponder: canvas)
        if editing, !canvas.isFirstResponder {
            canvas.becomeFirstResponder()
        } else if !editing, canvas.isFirstResponder {
            canvas.resignFirstResponder()
            // Клавиатурные команды читалки — снова у контроллера.
            host.becomeFirstResponder()
        }
    }

    /// Жесты страницы и холст не должны делить одно касание: карандаш рисует,
    /// палец листает. Если рисует и палец, жесты страницы молчат до «Готово».
    private func applyTouchPolicy(editing: Bool) {
        let all: [UITouch.TouchType] = [.direct, .indirect, .pencil, .indirectPointer]
        let types: [UITouch.TouchType]
        if canvas.isUserInteractionEnabled, Self.pencilOnly {
            types = [.direct, .indirect, .indirectPointer]
        } else if editing {
            types = []
        } else {
            types = all
        }
        let numbers = types.map { NSNumber(value: $0.rawValue) }
        let recognizers = (host.view.gestureRecognizers ?? []) + (host.curl?.gestureRecognizers ?? [])
        for recognizer in recognizers where recognizer.allowedTouchTypes != numbers {
            recognizer.allowedTouchTypes = numbers
        }
    }

    // MARK: - Загрузка экрана

    private func load(key: String) {
        isLoading = true
        defer { isLoading = false }
        owners = [:]
        notes = [:]
        signatures = [:]
        shown = []
        group = nil
        screenKey = key

        var drawing = PKDrawing()
        if let content = host.page.content {
            for placed in host.page.placedInks(host.model.inks(inSpine: content.chapter.spineIndex)) {
                guard let stored = try? PKDrawing(data: placed.note.drawing) else { continue }
                let moved = stored.transformed(using: CGAffineTransform(translationX: placed.rect.minX, y: placed.rect.minY)
                    .scaledBy(x: placed.scale, y: placed.scale))
                for stroke in moved.strokes { owners[stroke.path.creationDate] = placed.note.id }
                notes[placed.note.id] = placed.note
                signatures[placed.note.id] = moved.dataRepresentation()
                shown.insert(placed.note.id)
                drawing.append(moved)
            }
        }
        canvas.drawing = drawing
        // Отмена — в пределах экрана: после перевёрстки старые шаги указывали бы
        // на штрихи, которых на холсте уже нет.
        canvas.undoManager?.removeAllActions()
        host.showContentWithoutCanvasInks()
    }

    private func unload() {
        isLoading = true
        canvas.drawing = PKDrawing()
        isLoading = false
        canvas.undoManager?.removeAllActions()
        owners = [:]
        notes = [:]
        signatures = [:]
        shown = []
        group = nil
        screenKey = nil
        host.showContentWithoutCanvasInks()
    }

    // MARK: - Правки

    func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
        guard !isLoading else { return }
        // Карандаш коснулся страницы вне режима рисования: режим включается сам,
        // а нарисованное уже разбирается как заметка.
        if !host.model.isInking { host.model.isInking = true }
        process()
    }

    private func process() {
        var byNote: [UUID: [PKStroke]] = [:]
        var fresh: [PKStroke] = []
        for stroke in canvas.drawing.strokes {
            if let id = owners[stroke.path.creationDate] {
                byNote[id, default: []].append(stroke)
            } else {
                fresh.append(stroke)
            }
        }

        // Стёрли целиком — заметки нет.
        let gone = Set(notes.keys).subtracting(byNote.keys)
        if !gone.isEmpty {
            for id in gone {
                notes[id] = nil
                signatures[id] = nil
                shown.remove(id)
            }
            // Владельцев штрихов не забываем: отмена стирания вернёт штрихи, и
            // заметка вернётся с тем же id.
            if let group, gone.contains(group.id) { self.group = nil }
            host.model.deleteInks(gone)
        }

        var changed = Set(byNote.keys.filter { id in
            signatures[id] != PKDrawing(strokes: byNote[id] ?? []).dataRepresentation()
        })
        var marks: [PKStroke] = []
        let now = Date()
        for stroke in fresh.sorted(by: { $0.path.creationDate < $1.path.creationDate }) {
            let date = stroke.path.creationDate
            if let group, date.timeIntervalSince(group.finished) < Self.groupPause,
               let strokes = byNote[group.id], isNear(stroke, to: strokes, note: notes[group.id]) {
                owners[date] = group.id
                byNote[group.id, default: []].append(stroke)
                changed.insert(group.id)
                self.group = (group.id, now)
                continue
            }
            if convertToHighlight(stroke) {
                marks.append(stroke)
                continue
            }
            let id = UUID()
            owners[date] = id
            byNote[id] = [stroke]
            changed.insert(id)
            group = (id, now)
        }

        for id in changed {
            save(id, strokes: byNote[id] ?? [])
        }
        if !marks.isEmpty {
            let dates = Set(marks.map(\.path.creationDate))
            isLoading = true
            canvas.drawing = PKDrawing(strokes: canvas.drawing.strokes.filter { !dates.contains($0.path.creationDate) })
            isLoading = false
        }
    }

    /// Рядом — рамки ближе полутора строк друг к другу.
    private func isNear(_ stroke: PKStroke, to strokes: [PKStroke], note: InkNote?) -> Bool {
        let bounds = PKDrawing(strokes: strokes).bounds
        let lineHeight = note.map { CGFloat($0.placement.lineHeight) } ?? 24
        let reach = max(lineHeight * 1.5, 24)
        return bounds.insetBy(dx: -reach, dy: -reach).intersects(stroke.renderBounds)
    }

    /// Сохранить заметку: привязать рисунок к строке под ним и перевести штрихи
    /// в свои координаты (начало — левый верхний угол рамки).
    private func save(_ id: UUID, strokes: [PKStroke]) {
        let drawing = PKDrawing(strokes: strokes)
        let bounds = drawing.bounds
        guard !bounds.isEmpty, let found = host.page.inkAnchor(for: bounds) else { return }
        let chapter = found.chapter
        let range = found.anchor.range
        let start = chapter.plainOffset(for: range.location)
        let end = chapter.plainOffset(for: range.location + range.length)
        let text = chapter.plainText(in: range)
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\u{2028}", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let local = drawing.transformed(using: CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))

        var note: InkNote
        if var existing = notes[id] {
            existing.spineIndex = chapter.spineIndex
            existing.startOffset = start
            existing.endOffset = end
            existing.text = text
            existing.placement = found.anchor.placement
            existing.drawing = local.dataRepresentation()
            existing.modifiedAt = Date()
            note = existing
        } else {
            note = InkNote(
                id: id, spineIndex: chapter.spineIndex, startOffset: start, endOffset: end, text: text,
                placement: found.anchor.placement, drawing: local.dataRepresentation()
            )
        }
        notes[id] = note
        signatures[id] = drawing.dataRepresentation()
        shown.insert(id)
        host.model.saveInk(note)
    }

    // MARK: - Подчёркивание и обводка → цитата

    /// Одиночный штрих по тексту — подчёркивание, зачёркивание или обводка —
    /// становится обычной цитатой цвета чернил, а сам штрих убирается.
    private func convertToHighlight(_ stroke: PKStroke) -> Bool {
        guard let content = host.page.content, content.chapter === host.model.chapter?.typeset else { return false }
        let points = stroke.path.interpolatedPoints(by: .distance(4)).map { $0.location.applying(stroke.transform) }
        guard let range = host.page.inkMarkRange(points: points) else { return false }
        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        var alpha: CGFloat = 0
        stroke.ink.color.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light))
            .getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
        let color = HighlightColor.nearest(hue: Double(hue), saturation: Double(saturation), brightness: Double(brightness))
            ?? host.model.lastHighlightColor
        guard host.model.addHighlight(range: range, color: color) != nil else { return false }
        UISelectionFeedbackGenerator().selectionChanged()
        return true
    }
}

extension ReaderPageController {
    /// Холст есть только на iPad: на iPhone и Mac заметки только показываются.
    func updateInk() {
        guard UIDevice.current.userInterfaceIdiom == .pad else { return }
        if ink == nil, model.isInking || InkCanvasController.pencilOnly {
            ink = InkCanvasController(host: self)
        }
        ink?.sync()
    }

    /// Заметки, которые сейчас на холсте, страница не рисует.
    var inksOnCanvas: Set<UUID> { ink?.shown ?? [] }

    /// Холст взял или отдал заметки — перерисовать страницу без них или с ними.
    func showContentWithoutCanvasInks() {
        guard interactive == nil, let content = content() else { return }
        if let curlCurrent {
            curlCurrent.update(content: content)
        } else {
            front.content = content
        }
    }
}
#endif

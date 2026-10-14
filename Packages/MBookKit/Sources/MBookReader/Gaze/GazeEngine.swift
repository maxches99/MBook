import Foundation

/// Что читалке сделать по взгляду (ADR-103).
public enum GazeEvent: Equatable, Sendable {
    /// Дочитал страницу — листать.
    case turnPage
    /// Вернулся к экрану после отсутствия — на мгновение подсветить строку.
    case flashLine(Int)
    /// Трижды вернулся к строке — тихо предложить её разобрать.
    case reread(Int)
    /// Новая ступень кегля по расстоянию до лица.
    case fontStep(Int)
}

/// Какие возможности включены.
public struct GazeFeatures: Hashable, Sendable {
    public var autoTurn: Bool
    public var returnToLine: Bool
    public var rereadHints: Bool
    public var constantSize: Bool
    /// Сколько секунд смотреть мимо экрана, чтобы при возвращении подсветить строку.
    public var awaySeconds: Double

    public init(autoTurn: Bool = true, returnToLine: Bool = true, rereadHints: Bool = true, constantSize: Bool = false, awaySeconds: Double = 3) {
        self.autoTurn = autoTurn
        self.returnToLine = returnToLine
        self.rereadHints = rereadHints
        self.constantSize = constantSize
        self.awaySeconds = awaySeconds
    }

    /// Возможности, которым нужна точка взгляда на экране (а значит — калибровка).
    public var needsGaze: Bool { autoTurn || returnToLine || rereadHints }
    public var isEmpty: Bool { !needsGaze && !constantSize }
}

/// Вся логика взгляда без ARKit: кадр трекера → события читалки. Чистая и
/// проверяется синтетическими последовательностями (ADR-103).
public struct GazeEngine: Sendable {
    public var features: GazeFeatures
    public var calibration: GazeCalibration?
    public var orientation: GazeOrientation = .portrait

    private var filter = GazeFilter()
    public private(set) var presence = GazePresence()
    private var pageEnd = PageEndDetector()
    private var lines = StableLineTracker()
    private var reread = RereadDetector()
    public private(set) var font: FontDistanceScaler
    public private(set) var page: GazePage?
    /// Строка, на которой был взгляд, когда ушёл с экрана, и на какой странице.
    private var lineBeforeAway: (line: Int, page: Int)?
    /// Последняя отфильтрованная точка — для проверки калибровки на глаз.
    public private(set) var point: GazePoint?

    public init(features: GazeFeatures, calibration: GazeCalibration?) {
        self.features = features
        self.calibration = calibration
        font = FontDistanceScaler(reference: calibration?.referenceDistance)
    }

    /// Текущий экран. Смена ключа — новая страница: детекторы страницы начинают заново.
    public mutating func setPage(_ new: GazePage?, time: TimeInterval) {
        let changed = new?.key != page?.key
        page = new
        guard changed else { return }
        pageEnd.pageShown(at: time)
        lines.reset()
        reread.reset()
    }

    /// Страницу перелистнули (сами или по взгляду): удобный момент сменить кегль.
    public mutating func pageTurned() -> [GazeEvent] {
        guard features.constantSize, let step = font.pageTurned() else { return [] }
        return [.fontStep(step)]
    }

    public mutating func process(_ sample: GazeRawSample) -> [GazeEvent] {
        var events: [GazeEvent] = []
        if features.constantSize, sample.faceVisible, !sample.isBlink,
           let step = font.update(distance: sample.distance, time: sample.time) {
            events.append(.fontStep(step))
        }
        guard features.needsGaze, let calibration else { return events }

        var screen: GazePoint?
        if sample.faceVisible, !sample.isBlink, let plane = sample.plane {
            let raw = calibration.screenPoint(plane, orientation: orientation)
            screen = filter.filter(raw, at: sample.time)
            point = screen
        } else if !sample.faceVisible {
            filter.reset()
            point = nil
        }
        let blink = sample.faceVisible && sample.isBlink
        let transition = presence.update(point: blink ? point : screen, blink: blink, time: sample.time)
        switch transition {
        case .left:
            if let line = lines.stable, let key = page?.key { lineBeforeAway = (line, key) }
            lines.reset()
        case .returned(let away):
            if features.returnToLine, away >= features.awaySeconds, let before = lineBeforeAway, before.page == page?.key {
                events.append(.flashLine(before.line))
            }
            lineBeforeAway = nil
        case nil:
            break
        }
        guard let page, !blink else { return events }

        if presence.isLooking, let screen {
            if let change = lines.update(line: page.line(at: screen), time: sample.time),
               features.rereadHints,
               let line = reread.lineChanged(from: change.from, to: change.to, time: sample.time) {
                events.append(.reread(line))
            }
        }
        if features.autoTurn,
           pageEnd.update(point: screen, looking: presence.isLooking, page: page, time: sample.time) {
            events.append(.turnPage)
        }
        return events
    }

    /// Начать заново: книгу закрыли, приложение ушло в фон, сменилась калибровка.
    public mutating func reset(time: TimeInterval) {
        filter.reset()
        presence.reset()
        lines.reset()
        reread.reset()
        lineBeforeAway = nil
        point = nil
        pageEnd.pageShown(at: time)
    }
}

/// Какое слово строки предложить разобрать, когда к строке возвращаются (ADR-103).
/// Имя посреди предложения (с прописной не после точки) — для «Кто это?»; иначе —
/// самое длинное слово: по нему спотыкаются чаще, и для словаря и перевода оно годится.
public enum RereadTarget {
    public static func word(in line: String) -> Range<String.Index>? {
        var words: [(range: Range<String.Index>, afterStop: Bool)] = []
        var start: String.Index?
        var afterStop = true
        var index = line.startIndex
        var pendingStop = afterStop
        while index < line.endIndex {
            let character = line[index]
            let isWord = character.isLetter || character == "-" && start != nil || character == "\u{00AD}" && start != nil
            if isWord {
                if start == nil {
                    start = index
                    pendingStop = afterStop
                }
            } else {
                if let begin = start {
                    words.append((begin..<index, pendingStop))
                    start = nil
                    afterStop = false
                }
                if ".!?…«\"—".contains(character) { afterStop = true }
            }
            index = line.index(after: index)
        }
        if let begin = start { words.append((begin..<line.endIndex, pendingStop)) }
        let trimmed = words.map { word -> (range: Range<String.Index>, afterStop: Bool) in
            var end = word.range.upperBound
            while end > word.range.lowerBound, let last = line[word.range.lowerBound..<end].last, last == "-" || last == "\u{00AD}" {
                end = line.index(before: end)
            }
            return (word.range.lowerBound..<end, word.afterStop)
        }.filter { line[$0.range].count >= 2 }
        if let name = trimmed.first(where: { !$0.afterStop && line[$0.range].first?.isUppercase == true && line[$0.range].count >= 3 }) {
            return name.range
        }
        return trimmed.max { line[$0.range].count < line[$1.range].count }?.range
    }
}

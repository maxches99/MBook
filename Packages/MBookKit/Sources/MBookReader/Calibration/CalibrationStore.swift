import Foundation
import MBookDomain
import MBookTypeset
import Observation

/// Калибровка, которую начали и ещё не закончили: её можно прервать и продолжить.
public struct CalibrationSessionRecord: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var context: TypographyContext
    public var startedAt: Date
    public var grid: CalibrationGrid
    public var start: CalibrationVariant
    /// Отрывки в порядке показа; каждый показывается один раз — второй раз знакомый
    /// текст читается быстрее, и замер врал бы.
    public var passages: [CalibrationPassage]
    /// Откуда отрывки: «Встроенные тексты» или название книги.
    public var sourceTitle: String
    public var trials: [CalibrationTrial]

    public init(
        id: UUID = UUID(), context: TypographyContext, startedAt: Date = Date(), grid: CalibrationGrid,
        start: CalibrationVariant, passages: [CalibrationPassage], sourceTitle: String, trials: [CalibrationTrial] = []
    ) {
        self.id = id
        self.context = context
        self.startedAt = startedAt
        self.grid = grid
        self.start = start
        self.passages = passages
        self.sourceTitle = sourceTitle
        self.trials = trials
    }

    /// Планировщик этой сессии: потолок отрывков — не больше, чем есть текстов.
    public var planner: CalibrationPlanner {
        CalibrationPlanner(
            grid: grid, start: start,
            maxValidTrials: min(16, max(passages.count - 2, 1)), maxTrials: min(18, passages.count)
        )
    }

    /// Следующий непоказанный отрывок.
    public var nextPassage: CalibrationPassage? {
        let shown = Set(trials.map(\.passageID))
        return passages.first { !shown.contains($0.id) }
    }

    /// Секунд в среднем на отрывок с вопросами — для «осталось ~3 мин».
    public var averageTrialSeconds: Double {
        let done = trials.filter { !$0.interrupted }
        guard !done.isEmpty else { return 35 }
        // Вопросы и оценка — ещё ~10 секунд к чтению.
        return done.reduce(0) { $0 + $1.seconds } / Double(done.count) + 10
    }
}

/// Завершённая калибровка — в истории.
public struct CalibrationResult: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var date: Date
    public var context: TypographyContext
    public var sourceTitle: String
    public var report: CalibrationReport
    /// Сколько длилась (сумма отрывков), секунды.
    public var seconds: Double
    /// Набор применили.
    public var applied: Bool

    public init(id: UUID = UUID(), date: Date = Date(), context: TypographyContext, sourceTitle: String,
                report: CalibrationReport, seconds: Double, applied: Bool = false) {
        self.id = id
        self.date = date
        self.context = context
        self.sourceTitle = sourceTitle
        self.report = report
        self.seconds = seconds
        self.applied = applied
    }
}

/// Калибровки этого устройства: незаконченные сессии, история, наборы по контекстам,
/// ночной набор и лента настроек для пассивной подсказки (ADR-106). Файл —
/// `typography-calibration.json` рядом с данными приложения; не синхронизируется:
/// замер — про этот экран. На другие устройства набор попадает пресетом (ADR-074).
@MainActor
@Observable
public final class TypographyCalibration {
    public static let shared = TypographyCalibration(root: ProfileFiles.defaultRoot())

    struct File: Codable {
        var sessions: [CalibrationSessionRecord] = []
        var history: [CalibrationResult] = []
        /// Набор по контексту (`TypographyContext.rawValue`).
        var sets: [String: TypographySet] = [:]
        /// Ночью — ночной набор.
        var nightEnabled = false
        /// Подсказывать по обычному чтению.
        var passive = false
        var timeline: [TypographyTimelineEntry] = []
    }

    private let url: URL
    private var file: File

    /// Лента настроек хранит не больше стольких записей: на год чтения хватает.
    static let timelineLimit = 400

    public init(root: URL) {
        url = root.appendingPathComponent("typography-calibration.json")
        file = ProfileFiles.read(File.self, from: url) ?? File()
    }

    private func save() {
        try? ProfileFiles.write(file, to: url)
    }

    // MARK: - Сессии

    public func session(for context: TypographyContext) -> CalibrationSessionRecord? {
        file.sessions.first { $0.context == context }
    }

    public func store(_ session: CalibrationSessionRecord) {
        file.sessions.removeAll { $0.context == session.context }
        file.sessions.append(session)
        save()
    }

    public func discardSession(for context: TypographyContext) {
        file.sessions.removeAll { $0.context == context }
        save()
    }

    // MARK: - История и наборы

    /// Свежие первыми.
    public var history: [CalibrationResult] { file.history.sorted { $0.date > $1.date } }

    public func finish(_ session: CalibrationSessionRecord, result: CalibrationResult) {
        file.sessions.removeAll { $0.id == session.id }
        file.history.append(result)
        save()
    }

    public func set(for context: TypographyContext) -> TypographySet? { file.sets[context.rawValue] }

    /// Набор применён: запомнить его для контекста и отметить в истории.
    public func adopt(_ set: TypographySet, for context: TypographyContext, result: UUID?) {
        file.sets[context.rawValue] = set
        if let result, let index = file.history.firstIndex(where: { $0.id == result }) { file.history[index].applied = true }
        if context == .night { file.nightEnabled = true }
        save()
    }

    public func deleteHistory(_ id: UUID) {
        file.history.removeAll { $0.id == id }
        save()
    }

    // MARK: - Ночной набор

    public var nightEnabled: Bool {
        get { file.nightEnabled }
        set {
            file.nightEnabled = newValue
            save()
        }
    }

    /// Набор на ночь, если он есть и включён.
    public var nightSet: TypographySet? {
        file.nightEnabled ? file.sets[TypographyContext.night.rawValue] : nil
    }

    // MARK: - Пассивная подсказка

    public var passive: Bool {
        get { file.passive }
        set {
            file.passive = newValue
            if !newValue { file.timeline = [] }
            save()
        }
    }

    public var timeline: [TypographyTimelineEntry] { file.timeline }

    /// Настройки читалки сменились — записать в ленту, если подсказка включена и
    /// поменялось то, что подбирается.
    public func note(_ settings: ReaderSettings, at date: Date = Date()) {
        guard file.passive else { return }
        let entry = TypographyTimelineEntry(date: date, settings: settings, night: nightSet)
        if let last = file.timeline.last, last.sameTypography(as: entry) { return }
        file.timeline.append(entry)
        if file.timeline.count > Self.timelineLimit { file.timeline.removeFirst(file.timeline.count - Self.timelineLimit) }
        save()
    }
}

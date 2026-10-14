import Foundation
import MBookDomain
import Testing
@testable import MBookLibrary
@testable import MBookReader
@testable import MBookTypeset

/// Воспроизводимый генератор: у каждого прогона свой seed.
private struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    init(_ seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func uniform() -> Double { Double(next() >> 11) / Double(1 << 53) }
    mutating func gaussian() -> Double {
        let u = max(uniform(), 1e-12), v = uniform()
        return sqrt(-2 * log(u)) * cos(2 * .pi * v)
    }
}

/// Синтетический читатель с заданным оптимумом: темп падает квадратично с шагами
/// от оптимума, гарнитура не та — минус 12 %. Шум, привыкание к концу сессии,
/// отвлечения (отрывок втрое дольше) и прерывания — как у живого.
private struct SyntheticReader {
    var optimum: CalibrationVariant
    var baseSpeed = 18.0
    /// Потеря темпа (в логарифме) на квадрат шага от оптимума.
    var stepPenalty = 0.08
    var fontPenalty = 0.12
    var noise = 0.06
    /// Темп к концу сессии растёт на столько (привыкание).
    var learning = 0.05
    var distraction = 0.0
    var interruption = 0.0
    var accuracy = 0.9
    /// Мельче кегль — быстрее, но ответы хуже: «быстро, но с ошибками».
    var sloppyBelow: Int?

    func penalty(_ variant: CalibrationVariant) -> Double {
        var total = 0.0
        for axis in CalibrationAxis.allCases where axis.isOrdinal {
            total += stepPenalty * pow(Double(variant[axis] - optimum[axis]), 2)
        }
        if variant.font != optimum.font { total += fontPenalty }
        return total
    }

    func read(_ step: CalibrationPlanner.Step, index: Int, of planned: Int, rng: inout SplitMix) -> CalibrationTrial {
        var logSpeed = log(baseSpeed) - penalty(step.variant) + noise * rng.gaussian()
        logSpeed += learning * Double(index) / Double(max(planned - 1, 1))
        var correct = accuracy
        if let sloppyBelow, step.variant.fontSize < sloppyBelow {
            let steps = Double(sloppyBelow - step.variant.fontSize)
            logSpeed += 0.15 * steps
            correct -= 0.35 * steps
        }
        var seconds = 450 / exp(logSpeed)
        if rng.uniform() < distraction { seconds *= 3 }
        let answers = (0..<2).map { _ in rng.uniform() < correct }
        let p = penalty(step.variant)
        let comfort: CalibrationComfort = p < 0.05 ? .comfortable : (p < 0.25 ? .fine : .uncomfortable)
        return CalibrationTrial(
            variant: step.variant, passageID: "p\(index)", characters: 450, seconds: seconds,
            answers: answers, comfort: comfort, interrupted: rng.uniform() < interruption, warmup: step.isWarmup
        )
    }
}

@Suite("Подбор вёрстки по замеру")
struct TypographyCalibrationTests {
    private let grid = CalibrationGrid(
        fontSizes: [13, 15, 17, 19, 21, 23, 25],
        lineHeights: [1.1, 1.25, 1.4, 1.55, 1.7, 1.85],
        margins: [12, 20, 28, 40],
        fonts: ["Georgia", "Charter", "Palatino"]
    )
    private let start = CalibrationVariant(fontSize: 3, lineHeight: 2, margin: 1, font: 0)
    /// Кегль 21 (шаг вверх), интерлиньяж 1,7 (два шага), поля как есть, Charter.
    private let optimum = CalibrationVariant(fontSize: 4, lineHeight: 4, margin: 1, font: 1)

    private func run(_ reader: SyntheticReader, seed: UInt64, planner: CalibrationPlanner? = nil) -> (CalibrationPlanner, [CalibrationTrial]) {
        let planner = planner ?? CalibrationPlanner(grid: grid, start: start)
        var rng = SplitMix(seed)
        var trials: [CalibrationTrial] = []
        while let step = planner.next(after: trials) {
            trials.append(reader.read(step, index: trials.count, of: planner.maxValidTrials, rng: &rng))
            if trials.count > 100 { Issue.record("подбор не кончается"); break }
        }
        return (planner, trials)
    }

    // MARK: - Подбор

    @Test("Без шума подбор находит оптимум читателя, в том числе в двух шагах от начала")
    func noiselessFindsOptimum() {
        let reader = SyntheticReader(optimum: optimum, noise: 0, learning: 0, accuracy: 1)
        let (planner, trials) = run(reader, seed: 1)
        #expect(planner.recommendation(trials) == optimum)
        #expect(trials.count <= planner.maxTrials)
        #expect(trials.first?.warmup == true)
    }

    @Test("Явные предпочтения при шуме, отвлечениях и прерываниях находятся точно в большинстве сессий")
    func clearReaderFindsOptimum() {
        // 15 % темпа на шаг от оптимума, чужая гарнитура — минус 20 %, шум 5 %,
        // каждый десятый отрывок — отвлечение втрое дольше, каждый двадцатый прерван.
        let reader = SyntheticReader(optimum: optimum, stepPenalty: 0.15, fontPenalty: 0.2, noise: 0.05,
                                     distraction: 0.1, interruption: 0.05)
        var exact = 0, close = 0
        let runs = 60
        for seed in 0..<runs {
            let (planner, trials) = run(reader, seed: UInt64(seed))
            let result = planner.recommendation(trials)
            if result == optimum { exact += 1 }
            if CalibrationAxis.allCases.allSatisfy({ abs(result[$0] - optimum[$0]) <= 1 }) { close += 1 }
            #expect(trials.count <= planner.maxTrials)
            #expect(planner.valid(trials).count <= planner.maxValidTrials)
        }
        #expect(Double(exact) / Double(runs) >= 0.7, "точно: \(exact) из \(runs)")
        #expect(Double(close) / Double(runs) >= 0.95, "в шаге: \(close) из \(runs)")
    }

    @Test("Тонкие предпочтения в шуме: итог не дальше шага от оптимума")
    func noisyReaderLandsClose() {
        // 8 % на шаг при шуме 6 % и одном отрывке на уровень — на грани различимого:
        // точное попадание не обещается, но и уводить далеко подбор не должен.
        let reader = SyntheticReader(optimum: optimum, distraction: 0.1, interruption: 0.05)
        var close = 0
        let runs = 60
        for seed in 0..<runs {
            let (planner, trials) = run(reader, seed: UInt64(seed))
            let result = planner.recommendation(trials)
            if CalibrationAxis.allCases.allSatisfy({ abs(result[$0] - optimum[$0]) <= 1 }) { close += 1 }
        }
        #expect(Double(close) / Double(runs) >= 0.9, "в шаге: \(close) из \(runs)")
    }

    @Test("Если разницы нет, подбор оставляет привычное, а не выдумывает выигрыш")
    func flatReaderKeepsStart() {
        var reader = SyntheticReader(optimum: start, stepPenalty: 0, fontPenalty: 0, noise: 0.08)
        reader.distraction = 0.05
        var kept = 0
        let runs = 60
        for seed in 0..<runs {
            let (planner, trials) = run(reader, seed: UInt64(1000 + seed))
            if planner.recommendation(trials) == start { kept += 1 }
        }
        #expect(Double(kept) / Double(runs) >= 0.8, "оставлено: \(kept) из \(runs)")
    }

    @Test("Быстро, но с ошибками — не выигрыш: мелкий кегль с неверными ответами не выбирается")
    func sloppySpeedIsPenalized() {
        var reader = SyntheticReader(optimum: start, noise: 0.05, learning: 0)
        reader.sloppyBelow = start.fontSize
        var smaller = 0
        for seed in 0..<40 {
            let (planner, trials) = run(reader, seed: UInt64(2000 + seed))
            if planner.recommendation(trials).fontSize < start.fontSize { smaller += 1 }
        }
        #expect(smaller <= 2, "мелкий кегль выбран \(smaller) раз из 40")
    }

    @Test("Отвлёкся — отрывок отброшен как выброс, вариант покажется снова")
    func distractionIsRejected() {
        let planner = CalibrationPlanner(grid: grid, start: start)
        var trials = [CalibrationTrial(variant: start, passageID: "a", characters: 450, seconds: 25, warmup: true)]
        trials.append(CalibrationTrial(variant: start, passageID: "b", characters: 450, seconds: 25))
        guard let step = planner.next(after: trials) else { Issue.record("подбор кончился"); return }
        trials.append(CalibrationTrial(variant: step.variant, passageID: "c", characters: 450, seconds: 26))
        guard let following = planner.next(after: trials) else { Issue.record("подбор кончился"); return }
        // Следующий отрывок прочитан втрое дольше — отвлёкся.
        trials.append(CalibrationTrial(variant: following.variant, passageID: "d", characters: 450, seconds: 80))
        let rejected = planner.rejections(trials)
        #expect(rejected[trials[0].id] == .warmup)
        #expect(rejected[trials[3].id] == .outlier)
        #expect(planner.next(after: trials)?.variant == following.variant)
    }

    @Test("Прерванный отрывок не считается и просится снова; пролистанный — тоже")
    func interruptedRepeats() {
        let planner = CalibrationPlanner(grid: grid, start: start)
        var trials = [CalibrationTrial(variant: start, passageID: "a", characters: 450, seconds: 25, warmup: true)]
        #expect(planner.next(after: trials)?.variant == start)
        trials.append(CalibrationTrial(variant: start, passageID: "b", characters: 450, seconds: 9, interrupted: true))
        #expect(planner.next(after: trials)?.variant == start)
        trials.append(CalibrationTrial(variant: start, passageID: "c", characters: 450, seconds: 3))
        #expect(planner.rejections(trials)[trials[2].id] == .implausible)
        #expect(planner.next(after: trials)?.variant == start)
    }

    @Test("Сессия продолжается после перерыва с того же места: план выводится из отрывков")
    func resumeIsStateless() {
        let reader = SyntheticReader(optimum: optimum)
        let (planner, trials) = run(reader, seed: 7)
        let half = Array(trials.prefix(trials.count / 2))
        let restored = CalibrationPlanner(grid: grid, start: start)
        #expect(planner.next(after: half) == restored.next(after: half))
    }

    @Test("Потолок отрывков держится, даже если читателя отвлекают всё время")
    func budgetHolds() {
        let reader = SyntheticReader(optimum: optimum, interruption: 0.6)
        let (planner, trials) = run(reader, seed: 3)
        #expect(trials.count <= planner.maxTrials)
    }

    @Test("Привыкание к концу сессии не выдаётся за выигрыш позднего варианта")
    func learningIsNotAGain() {
        var reader = SyntheticReader(optimum: start, stepPenalty: 0.0, fontPenalty: 0, noise: 0.03)
        reader.learning = 0.25
        var kept = 0
        for seed in 0..<30 {
            let (planner, trials) = run(reader, seed: UInt64(3000 + seed))
            if planner.recommendation(trials) == start { kept += 1 }
        }
        #expect(kept >= 27, "оставлено: \(kept) из 30")
    }

    @Test("Отвлечение на быстром варианте ловится по модели, хотя от медианы оно недалеко")
    func distractionOnFastVariant() {
        let planner = CalibrationPlanner(grid: grid, start: start)
        let faster = start.with(.lineHeight, 3)
        var trials = [CalibrationTrial(variant: start, passageID: "w", characters: 450, seconds: 25, warmup: true)]
        for index in 0..<3 { trials.append(CalibrationTrial(variant: start, passageID: "s\(index)", characters: 450, seconds: 25)) }
        for index in 0..<2 { trials.append(CalibrationTrial(variant: faster, passageID: "f\(index)", characters: 450, seconds: 15)) }
        // Тот же быстрый вариант, но вдвое с лишним дольше: от медианы (18 знаков/с)
        // это всего полтора раза, а от ожидаемого для варианта (30) — больше двух.
        trials.append(CalibrationTrial(variant: faster, passageID: "f2", characters: 450, seconds: 37))
        let rejected = planner.rejections(trials)
        #expect(rejected[trials[6].id] == .outlier)
        #expect(rejected[trials[4].id] == nil)
        #expect(rejected[trials[5].id] == nil)
    }

    @Test("Понимание хуже обычного на четырёх вопросах — уровень не выбирается, как бы быстро ни читалось")
    func comprehensionGate() {
        let small = start.with(.fontSize, 2)
        var trials: [CalibrationTrial] = []
        for index in 0..<4 {
            trials.append(CalibrationTrial(variant: start, passageID: "s\(index)", characters: 450, seconds: 25, answers: [true, true]))
        }
        trials.append(CalibrationTrial(variant: small, passageID: "a", characters: 450, seconds: 20, answers: [false, true]))
        trials.append(CalibrationTrial(variant: small, passageID: "b", characters: 450, seconds: 20, answers: [false, false]))
        #expect(CalibrationScoring.poorlyUnderstood(trials, axis: .fontSize) == [2])
        #expect(CalibrationPlanner(grid: grid, start: start).recommendation(trials).fontSize == start.fontSize)
        // Одна случайная ошибка на двух вопросах — ещё не причина.
        trials.removeLast()
        #expect(CalibrationScoring.poorlyUnderstood(trials, axis: .fontSize).isEmpty)
    }

    // MARK: - Отрывки и вопросы

    @Test("Встроенные отрывки: по 18 на языке, нужной длины, по два вопроса с верным ответом")
    func builtInPassages() {
        for language in ["ru", "en"] {
            let passages = CalibrationLibrary.passages(language: language)
            #expect(passages.count == 18)
            #expect(Set(passages.map(\.id)).count == passages.count)
            for passage in passages {
                #expect(passage.language == language)
                #expect((200...650).contains(passage.characters), "\(passage.id): \(passage.characters)")
                #expect(passage.questions.count == 2, "\(passage.id)")
                #expect(passage.questions.allSatisfy { $0.isWellFormed }, "\(passage.id)")
            }
        }
        #expect(CalibrationLibrary.defaultLanguage(preferred: ["ru-RU", "en"]) == "ru")
        #expect(CalibrationLibrary.defaultLanguage(preferred: ["de-DE"]) == "en")
    }

    @Test("Вопросы от модели: формат разбирается, кривые вопросы отбрасываются")
    func quizParsing() {
        let response = """
        Q: Where did the friends meet?
        A) At a station
        B) In a tavern
        C) On a ship
        Correct: A

        **Q:** What did the thin man smell of?
        A) Sherry
        B) Ham and coffee grounds
        C) Tobacco
        Correct: B

        Q: Broken question
        A) One
        B) One
        C) Two
        Correct: A
        """
        let questions = CalibrationQuiz.parse(response)
        #expect(questions.count == 2)
        #expect(questions.first?.text == "Where did the friends meet?")
        #expect(questions.first?.correct == 0)
        #expect(questions.last?.options[1] == "Ham and coffee grounds")
        #expect(questions.last?.correct == 1)
        // По-русски, с кириллическими буквами.
        let russian = CalibrationQuiz.parse("""
        1. Как звали слугу?
        А) Пётр
        Б) Иван
        В) Аркадий
        Ответ: А
        """)
        #expect(russian.count == 1)
        #expect(russian.first?.correct == 0)
        #expect(CalibrationQuiz.parse("Sorry, I can't help with that.").isEmpty)
    }

    @Test("Отрывки из книги: подряд с места чтения, с начала абзаца, нужной длины")
    func bookPassages() {
        let sentence = "Он шёл по улице и думал о том, что завтра снова будет дождь. "
        let paragraph = String(repeating: sentence, count: 4)
        let text = "Середина прошлого абзаца.\n" + Array(repeating: paragraph, count: 12).joined(separator: "\n")
        let passages = CalibrationQuiz.passages(in: text, from: 5, count: 5, language: "ru", source: "Книга")
        #expect(passages.count == 5)
        #expect(passages.allSatisfy { (300...600).contains($0.characters) })
        #expect(passages.first?.text.hasPrefix("Он шёл") == true)
        #expect(!passages.contains { $0.text.contains("Середина") })
        #expect(Set(passages.map(\.id)).count == 5)
        #expect(CalibrationQuiz.sentences("Да. Нет! «Может?» — сказал он.").count == 3)
    }

    // MARK: - Пассивная донастройка

    private func session(book: UUID, at date: Date, minutes: Double, charactersPerSecond: Double) -> ReadingSession {
        ReadingSession(
            bookID: book, startedAt: date, endedAt: date.addingTimeInterval(minutes * 60), activeSeconds: minutes * 60,
            pagesForward: Int(minutes), charactersRead: Int(minutes * 60 * charactersPerSecond)
        )
    }

    @Test("Пассивная подсказка: с интерлиньяжем 1,5 читается быстрее — в той же книге, по многим сессиям")
    func passiveHint() {
        var narrow = ReaderSettings()
        narrow.lineHeightMultiple = 1.3
        var wide = narrow
        wide.lineHeightMultiple = 1.5
        let day: TimeInterval = 86_400
        let origin = Date(timeIntervalSince1970: 1_700_000_000)
        let timeline = [
            TypographyTimelineEntry(date: origin, settings: narrow, night: nil),
            TypographyTimelineEntry(date: origin.addingTimeInterval(10 * day), settings: wide, night: nil),
            TypographyTimelineEntry(date: origin.addingTimeInterval(20 * day), settings: narrow, night: nil),
        ]
        let book = UUID()
        let jitter = [0.98, 1.02, 1.0, 0.97, 1.03, 1.01, 0.99, 1.0]
        var sessions: [ReadingSession] = []
        for index in 0..<8 {
            sessions.append(session(book: book, at: origin.addingTimeInterval(Double(index) * day + 3600), minutes: 20, charactersPerSecond: 15 * jitter[index]))
            sessions.append(session(book: book, at: origin.addingTimeInterval(Double(10 + index) * day + 3600), minutes: 20, charactersPerSecond: 17 * jitter[index]))
        }
        // Сессия, во время которой настройки сменились, не считается.
        sessions.append(session(book: book, at: origin.addingTimeInterval(10 * day - 600), minutes: 30, charactersPerSecond: 40))
        let hint = PassiveTuning.hint(sessions: sessions, timeline: timeline, current: TypographySet(narrow))
        #expect(hint?.axis == .lineHeight)
        #expect(hint?.set.lineHeightMultiple == 1.5)
        #expect(hint?.sessions == 8)
        #expect(((hint?.gain ?? 0) * 100).rounded() == 13)
        // Мало сессий — подсказки нет.
        let few = sessions.enumerated().filter { $0.offset % 4 == 0 || $0.offset % 4 == 1 }.map(\.element)
        #expect(PassiveTuning.hint(sessions: few, timeline: timeline, current: TypographySet(narrow)) == nil)
        // Разницы нет — тоже.
        let flat = sessions.map { item -> ReadingSession in
            var copy = item
            copy.charactersRead = Int(item.pagedSeconds * 15)
            return copy
        }
        #expect(PassiveTuning.hint(sessions: flat, timeline: timeline, current: TypographySet(narrow)) == nil)
    }

    @Test("Ночной набор: ночью по расписанию — он, днём и без автосмены — дневные настройки")
    func nightTypography() {
        var settings = ReaderSettings()
        settings.autoTheme = .schedule
        settings.nightStart = 22 * 60
        settings.nightEnd = 7 * 60
        let night = TypographySet(fontFamily: "Charter", fontSize: 23, lineHeightMultiple: 1.6, horizontalMargin: 28)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let late = calendar.date(from: DateComponents(year: 2026, month: 10, day: 13, hour: 23))!
        let noon = calendar.date(from: DateComponents(year: 2026, month: 10, day: 13, hour: 12))!
        let entry = TypographyTimelineEntry(date: noon, settings: settings, night: night)
        #expect(entry.set(at: late, calendar: calendar) == night)
        #expect(entry.set(at: noon, calendar: calendar) == TypographySet(settings))
        var system = settings
        system.autoTheme = .system
        #expect(TypographyTimelineEntry(date: noon, settings: system, night: night).set(at: late, calendar: calendar) == nil)
        var off = settings
        off.autoTheme = .off
        #expect(off.withNightTypography(night, systemIsDark: true, now: late) == off)
        var dark = settings
        dark.autoTheme = .system
        #expect(dark.withNightTypography(night, systemIsDark: true).fontSize == 23)
        #expect(dark.withNightTypography(night, systemIsDark: false).fontSize == settings.fontSize)
    }

    @Test("Хранилище: сессия переживает перезапуск, итог уходит в историю, лента пишется только при подсказке")
    @MainActor
    func store() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let calibration = TypographyCalibration(root: root)
        let record = CalibrationSessionRecord(
            context: .phone, grid: grid, start: start, passages: CalibrationLibrary.passages(language: "ru"), sourceTitle: "Тексты"
        )
        calibration.store(record)
        #expect(TypographyCalibration(root: root).session(for: .phone)?.id == record.id)
        #expect(record.planner.maxTrials == 18)
        let report = CalibrationReport.make(planner: record.planner, trials: [])
        calibration.finish(record, result: CalibrationResult(context: .phone, sourceTitle: "Тексты", report: report, seconds: 300))
        let reloaded = TypographyCalibration(root: root)
        #expect(reloaded.session(for: .phone) == nil)
        #expect(reloaded.history.count == 1)

        reloaded.note(ReaderSettings())
        #expect(reloaded.timeline.isEmpty)
        reloaded.passive = true
        reloaded.note(ReaderSettings())
        reloaded.note(ReaderSettings())
        #expect(reloaded.timeline.count == 1)
        reloaded.adopt(TypographySet(ReaderSettings()), for: .night, result: reloaded.history.first?.id)
        #expect(reloaded.nightSet != nil)
        #expect(TypographyCalibration(root: root).history.first?.applied == true)
    }

    // MARK: - Итог словами

    @Test("Итог: «на кегле 21 вы читаете на N % быстрее без потерь в понимании»")
    func reportExplains() {
        let reader = SyntheticReader(optimum: optimum, noise: 0, learning: 0, accuracy: 1)
        let (planner, trials) = run(reader, seed: 1)
        let report = CalibrationReport.make(planner: planner, trials: trials)
        #expect(report.result.fontSize == 21)
        #expect(report.result.fontFamily == "Charter")
        #expect(report.changes.map(\.axis) == [.fontSize, .lineHeight, .font])
        #expect(report.speedGain > 0.2)
        let size = CalibrationReport.sentence(report.changes[0])
        #expect(size.contains("21"))
        #expect(size.contains("быстрее"))
        #expect(size.contains("без потерь в понимании"))
        #expect(report.headline.contains("быстрее"))
    }

    @Test("Ничего не поменялось — так и сказано")
    func reportUnchanged() {
        let reader = SyntheticReader(optimum: start, noise: 0, learning: 0, accuracy: 1)
        let (planner, trials) = run(reader, seed: 1)
        let report = CalibrationReport.make(planner: planner, trials: trials)
        #expect(report.isUnchanged)
        #expect(report.result == report.start)
        #expect(report.headline.contains("лучшие из проверенных"))
    }

    // MARK: - Сетка

    @Test("Сетка вокруг настроек: нынешние значения — на сетке, пределы соблюдены")
    func gridAroundSettings() {
        var settings = ReaderSettings()
        settings.fontSize = 13
        settings.lineHeightMultiple = 1.4
        settings.horizontalMargin = 22
        let grid = CalibrationGrid.around(settings, device: .phone, fonts: ["Charter", "Georgia", "Palatino", "Iowan Old Style"])
        #expect(grid.fontSizes.first == 12 || grid.fontSizes.first == 13)
        #expect(grid.fontSizes.allSatisfy { $0 >= 12 && $0 <= 34 })
        #expect(grid.lineHeights.contains(1.4))
        #expect(grid.margins.contains(22))
        #expect(grid.fonts == ["Georgia", "Charter", "Palatino"])
        let variant = grid.variant(nearest: TypographySet(settings))
        #expect(grid.set(for: variant) == TypographySet(settings))
    }

    @Test("Набор поверх настроек: сменилась гарнитура — шрифты книги её больше не перебивают")
    func applyingSet() {
        let settings = ReaderSettings()
        let same = settings.applying(TypographySet(fontFamily: settings.fontFamily, fontSize: 21, lineHeightMultiple: 1.5, horizontalMargin: 28))
        #expect(same.bookFonts == settings.bookFonts)
        #expect(same.fontSize == 21)
        let other = settings.applying(TypographySet(fontFamily: "Charter", fontSize: 21, lineHeightMultiple: 1.5, horizontalMargin: 28))
        #expect(other.bookFonts == false)
        #expect(other.fontFamily == "Charter")
        #expect(other.theme == settings.theme)
    }

    @Test("Обратная матрица модели")
    func matrixInverse() {
        var m = Matrix(size: 3)
        let values: [[Double]] = [[4, 1, 0], [1, 3, 1], [0, 1, 2]]
        for r in 0..<3 { for c in 0..<3 { m[r, c] = values[r][c] } }
        let inverse = m.inverse()!
        for r in 0..<3 {
            for c in 0..<3 {
                let product = (0..<3).reduce(0.0) { $0 + values[r][$1] * inverse[$1, c] }
                #expect(abs(product - (r == c ? 1 : 0)) < 1e-9)
            }
        }
    }
}

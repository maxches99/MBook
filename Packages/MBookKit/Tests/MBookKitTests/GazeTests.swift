import Foundation
import Testing
@testable import MBookReader

@Suite("Читалка видит читателя: фильтр, калибровка, детекторы, кегль (ADR-103)")
struct GazeTests {
    /// Калибровка «плоскость = доли экрана»: в тестах точку взгляда задаём сразу на экране.
    static let identity = GazeCalibration(coefficients: [1, 0, 0, 0, 1, 0], referenceDistance: 0.35, residual: 0, date: Date(timeIntervalSince1970: 0))

    /// Страница из `count` строк от 0,1 до 0,9 высоты экрана.
    static func page(key: Int = 1, count: Int = 20, columns: Int = 1) -> GazePage {
        var lines: [GazeLine] = []
        for column in 0..<columns {
            let width = 0.8 / Double(columns)
            let left = 0.1 + Double(column) * width
            let height = 0.8 / Double(count)
            for index in 0..<count {
                let top = 0.1 + Double(index) * height
                lines.append(GazeLine(top: top, bottom: top + height * 0.8, left: left, right: left + width * 0.95,
                                      column: column, location: (column * count + index) * 40, length: 40))
            }
        }
        return GazePage(key: key, lines: lines)
    }

    static func sample(_ t: Double, _ point: GazePoint?, face: Bool = true, distance: Double = 0.35, blink: Double = 0) -> GazeRawSample {
        GazeRawSample(time: t, faceVisible: face, plane: point, distance: distance, blink: blink)
    }

    /// Центр строки страницы.
    static func on(_ page: GazePage, line: Int, x: Double = 0.5) -> GazePoint {
        GazePoint(x: x, y: page.lines[line].center)
    }

    /// Прогнать кадры 30 раз в секунду, собрать события.
    static func feed(_ engine: inout GazeEngine, from start: Double, seconds: Double, point: (Double) -> GazePoint?,
                     face: Bool = true, blink: Double = 0) -> [GazeEvent] {
        var events: [GazeEvent] = []
        var t = start
        while t < start + seconds {
            events += engine.process(sample(t, point(t), face: face, blink: blink))
            t += 1.0 / 30
        }
        return events
    }

    // MARK: - Геометрия и ориентация

    @Test("Луч взгляда пересекает плоскость экрана; луч от экрана — нет")
    func intersection() {
        let hit = GazeGeometry.intersect(origin: SIMD3(0, 0, 0.3), target: SIMD3(0.01, -0.02, 0.2))
        #expect(abs(hit!.x - 0.03) < 1e-9)
        #expect(abs(hit!.y + 0.06) < 1e-9)
        #expect(GazeGeometry.intersect(origin: SIMD3(0, 0, 0.3), target: SIMD3(0, 0, 0.4)) == nil)
        #expect(GazeGeometry.intersect(origin: SIMD3(0, 0, 0.3), target: SIMD3(0.1, 0, 0.3)) == nil)
    }

    @Test("Ориентации: туда и обратно — та же точка; верх устройства в альбомной — у камеры")
    func orientations() {
        let p = GazePoint(x: 0.2, y: 0.7)
        for orientation in GazeOrientation.allCases {
            let back = orientation.toDevice(orientation.toInterface(p))
            #expect(abs(back.x - p.x) < 1e-12 && abs(back.y - p.y) < 1e-12)
        }
        // Камера справа (landscapeLeft): верхний край устройства — правый край экрана.
        #expect(GazeOrientation.landscapeLeft.toInterface(GazePoint(x: 0.5, y: 0)) == GazePoint(x: 1, y: 0.5))
        // Камера слева (landscapeRight): верхний край устройства — левый край экрана.
        #expect(GazeOrientation.landscapeRight.toInterface(GazePoint(x: 0.5, y: 0)) == GazePoint(x: 0, y: 0.5))
        #expect(GazeOrientation.portraitUpsideDown.toInterface(GazePoint(x: 0, y: 0)) == GazePoint(x: 1, y: 1))
    }

    // MARK: - Калибровка

    /// Выдуманное устройство: экран 7×15 см, камера над серединой верхнего края,
    /// фронтальная камера зеркалит x, `lookAtPoint` недобирает 20 % отклонения.
    static func plane(forDevice p: GazePoint) -> GazePoint {
        GazePoint(x: -(p.x - 0.5) * 0.07 * 0.8, y: -(p.y * 0.15 + 0.005) * 0.8)
    }

    @Test("Калибровка по пяти точкам восстанавливает зеркальное аффинное отображение")
    func calibrationFit() throws {
        var pairs: [GazeCalibration.Pair] = []
        for (index, target) in GazeCalibrationRun.defaultTargets.enumerated() {
            var plane = Self.plane(forDevice: target)
            plane.x += index.isMultiple(of: 2) ? 0.0004 : -0.0004   // шум полмиллиметра
            pairs.append(.init(target: target, plane: plane))
        }
        let calibration = try #require(GazeCalibration.fit(pairs, orientation: .portrait, distance: 0.33))
        #expect(calibration.residual < 0.02)
        #expect(calibration.referenceDistance == 0.33)
        let probe = GazePoint(x: 0.3, y: 0.62)
        #expect(calibration.screenPoint(Self.plane(forDevice: probe), orientation: .portrait).distance(to: probe) < 0.02)
    }

    @Test("Калибровка в альбомной ориентации работает и в портретной")
    func calibrationAcrossOrientations() throws {
        let orientation = GazeOrientation.landscapeRight
        let pairs = GazeCalibrationRun.defaultTargets.map { target in
            GazeCalibration.Pair(target: target, plane: Self.plane(forDevice: orientation.toDevice(target)))
        }
        let calibration = try #require(GazeCalibration.fit(pairs, orientation: orientation, distance: 0.4))
        let probe = GazePoint(x: 0.8, y: 0.3)   // в долях портретного экрана
        let seen = calibration.screenPoint(Self.plane(forDevice: probe), orientation: .portrait)
        #expect(seen.distance(to: probe) < 0.01)
        let landscape = calibration.screenPoint(Self.plane(forDevice: probe), orientation: .landscapeLeft)
        #expect(landscape.distance(to: GazeOrientation.landscapeLeft.toInterface(probe)) < 0.01)
    }

    @Test("Точки на одной прямой и несходящиеся точки калибровку не дают")
    func calibrationRejects() {
        let line = (0..<5).map { i in
            GazeCalibration.Pair(target: GazePoint(x: Double(i) / 4, y: 0.5), plane: GazePoint(x: Double(i) * 0.01, y: 0))
        }
        #expect(GazeCalibration.fit(line, orientation: .portrait, distance: 0.3) == nil)
        // Взгляд не следовал за точками: случайные числа.
        let random: [GazePoint] = [.init(x: 0.01, y: 0.03), .init(x: 0.02, y: -0.01), .init(x: -0.02, y: 0.0),
                                   .init(x: 0.0, y: 0.02), .init(x: 0.03, y: 0.03)]
        let pairs = zip(GazeCalibrationRun.defaultTargets, random).map { GazeCalibration.Pair(target: $0, plane: $1) }
        #expect(GazeCalibration.fit(pairs, orientation: .portrait, distance: 0.3) == nil)
        #expect(GazeCalibration.fit(Array(pairs.prefix(2)), orientation: .portrait, distance: 0.3) == nil)
    }

    @Test("Ход калибровки: медиана по точке, моргания и пропавшее лицо не мешают")
    func calibrationRun() throws {
        var run = GazeCalibrationRun()
        var t = 0.0
        while !run.isFinished, t < 30 {
            let target = run.current!
            let face = !(target == GazeCalibrationRun.defaultTargets[1] && t < 4)   // на второй точке лицо пропало
            var plane = Self.plane(forDevice: target)
            if Int(t * 30) % 10 == 0 { plane.y += 0.05 }   // выбросы
            run.add(Self.sample(t, plane, face: face, distance: 0.31, blink: Int(t * 30) % 17 == 0 ? 0.9 : 0))
            t += 1.0 / 30
        }
        #expect(run.isFinished)
        #expect(run.pairs.count == 5)
        let calibration = try #require(run.result(orientation: .portrait))
        #expect(calibration.residual < 0.02)
        #expect(abs(calibration.referenceDistance - 0.31) < 1e-9)
    }

    // MARK: - Фильтр

    @Test("Фильтр гасит дрожь на строке и быстро догоняет скачок")
    func filter() {
        var filter = OneEuroFilter()
        var outputs: [Double] = []
        for i in 0..<90 {
            let jitter = i.isMultiple(of: 2) ? 0.02 : -0.02
            outputs.append(filter.filter(0.5 + jitter, at: Double(i) / 30))
        }
        let tail = outputs.suffix(30)
        #expect((tail.max()! - tail.min()!) < 0.02)
        // Скачок на 0,4: через 0,3 секунды фильтр почти там.
        var last = 0.0
        for i in 90..<99 { last = filter.filter(0.9, at: Double(i) / 30) }
        #expect(last > 0.8)
    }

    // MARK: - На экране или нет

    @Test("Короткий взгляд за край — не уход; долгий — уход с моментом начала; моргание — ничего")
    func presence() {
        var presence = GazePresence()
        let on = GazePoint(x: 0.5, y: 0.5)
        let off = GazePoint(x: 0.5, y: 1.6)
        var t = 0.0
        func run(_ point: GazePoint?, _ seconds: Double, blink: Bool = false) -> [GazePresence.Transition] {
            var result: [GazePresence.Transition] = []
            let end = t + seconds
            while t < end {
                if let transition = presence.update(point: point, blink: blink, time: t) { result.append(transition) }
                t += 1.0 / 30
            }
            return result
        }
        #expect(run(on, 1).isEmpty)
        #expect(run(off, 0.3).isEmpty)
        #expect(run(on, 0.5).isEmpty)
        #expect(run(nil, 0.5, blink: true).isEmpty)
        let left = run(off, 1)
        #expect(left.count == 1)
        if case .left(let since) = left.first { #expect(abs(since - 2.3) < 0.1) }
        #expect(run(off, 3).isEmpty)
        // Чуть за краем (в запасе входа нет) — ещё не вернулся.
        #expect(run(GazePoint(x: 0.5, y: 1.15), 1).isEmpty)
        let back = run(on, 1)
        #expect(back.count == 1)
        if case .returned(let away) = back.first { #expect(away > 4.9 && away < 5.2) }
    }

    // MARK: - Страница и строки

    @Test("Строка под взглядом и зона последних строк — в развороте по правой колонке")
    func pageGeometry() throws {
        let page = Self.page(count: 10, columns: 2)
        #expect(page.line(at: GazePoint(x: 0.2, y: page.lines[3].center)) == 3)
        #expect(page.line(at: GazePoint(x: 0.7, y: page.lines[3].center)) == 13)
        #expect(page.line(at: GazePoint(x: 0.5, y: 1.4)) == nil)
        #expect(page.line(at: GazePoint(x: -0.4, y: 0.5)) == nil)
        let zone = try #require(page.endZone)
        #expect(zone.top == page.lines[18].top)
        #expect(zone.left > 0.45)
    }

    /// Чтение страницы сверху вниз: по 0,4 секунды на строку, взгляд идёт слева направо.
    static func reading(_ page: GazePage, lines: Range<Int>, start: Double) -> (Double) -> GazePoint {
        { t in
            let index = min(lines.lowerBound + Int((t - start) / 0.4), lines.upperBound - 1)
            let progress = ((t - start).truncatingRemainder(dividingBy: 0.4)) / 0.4
            return GazePoint(x: 0.15 + progress * 0.7, y: page.lines[index].center)
        }
    }

    @Test("Автолистание: дочитал до последних строк и задержался — листаем один раз")
    func autoTurn() {
        let page = Self.page()
        var engine = GazeEngine(features: GazeFeatures(), calibration: Self.identity)
        engine.setPage(page, time: 0)
        var events = Self.feed(&engine, from: 0, seconds: 6.8, point: Self.reading(page, lines: 0..<17, start: 0))
        #expect(!events.contains(.turnPage))
        events = Self.feed(&engine, from: 6.8, seconds: 0.6, point: { _ in Self.on(page, line: 19) })
        #expect(!events.contains(.turnPage))   // ещё не задержался
        events = Self.feed(&engine, from: 7.4, seconds: 1.2, point: { _ in Self.on(page, line: 19) })
        #expect(events.filter { $0 == .turnPage }.count == 1)
        // Глаза остались внизу — второй раз не листаем, пока страница та же.
        events = Self.feed(&engine, from: 8.6, seconds: 3, point: { _ in Self.on(page, line: 19) })
        #expect(!events.contains(.turnPage))
        // Новая страница, а глаза ещё внизу: без взгляда наверх не листаем.
        engine.setPage(Self.page(key: 2), time: 11.6)
        events = Self.feed(&engine, from: 11.6, seconds: 4, point: { _ in Self.on(page, line: 19) })
        #expect(!events.contains(.turnPage))
    }

    @Test("Автолистание: мимо экрана, мельком вниз и слишком рано — не листаем")
    func autoTurnGuards() {
        let page = Self.page()
        var engine = GazeEngine(features: GazeFeatures(), calibration: Self.identity)
        engine.setPage(page, time: 0)
        // Прочитал верх и сразу ушёл взглядом далеко вниз за экран (на колени, на стол).
        var events = Self.feed(&engine, from: 0, seconds: 2, point: Self.reading(page, lines: 0..<5, start: 0))
        events += Self.feed(&engine, from: 2, seconds: 4, point: { _ in GazePoint(x: 0.5, y: 1.8) })
        #expect(!events.contains(.turnPage))
        // Мельком на последнюю строку и обратно.
        events = Self.feed(&engine, from: 6, seconds: 1, point: { _ in Self.on(page, line: 6) })
        events += Self.feed(&engine, from: 7, seconds: 0.5, point: { _ in Self.on(page, line: 19) })
        events += Self.feed(&engine, from: 7.5, seconds: 1, point: { _ in Self.on(page, line: 7) })
        #expect(!events.contains(.turnPage))
        // Слишком рано после показа страницы.
        var quick = GazeEngine(features: GazeFeatures(), calibration: Self.identity)
        quick.setPage(page, time: 0)
        events = Self.feed(&quick, from: 0, seconds: 0.5, point: { _ in Self.on(page, line: 2) })
        events += Self.feed(&quick, from: 0.5, seconds: 1.2, point: { _ in Self.on(page, line: 19) })
        #expect(!events.contains(.turnPage))
        // Без калибровки — тоже ничего.
        var blind = GazeEngine(features: GazeFeatures(), calibration: nil)
        blind.setPage(page, time: 0)
        events = Self.feed(&blind, from: 0, seconds: 10, point: Self.reading(page, lines: 0..<20, start: 0))
        #expect(events.isEmpty)
    }

    @Test("Автолистание: моргание на последней строке задержку не сбрасывает")
    func autoTurnBlink() {
        let page = Self.page()
        var engine = GazeEngine(features: GazeFeatures(), calibration: Self.identity)
        engine.setPage(page, time: 0)
        var events = Self.feed(&engine, from: 0, seconds: 6.8, point: Self.reading(page, lines: 0..<17, start: 0))
        events += Self.feed(&engine, from: 6.8, seconds: 0.5, point: { _ in Self.on(page, line: 19) })
        events += Self.feed(&engine, from: 7.3, seconds: 0.2, point: { _ in GazePoint(x: 0.5, y: 0.1) }, blink: 0.9)
        events += Self.feed(&engine, from: 7.5, seconds: 0.6, point: { _ in Self.on(page, line: 19) })
        #expect(events.contains(.turnPage))
    }

    // MARK: - Возврат к строке

    @Test("Отвёл глаза дольше порога и вернулся — подсветить строку, где остановился")
    func returnToLine() {
        let page = Self.page()
        var engine = GazeEngine(features: GazeFeatures(awaySeconds: 3), calibration: Self.identity)
        engine.setPage(page, time: 0)
        var events = Self.feed(&engine, from: 0, seconds: 2.4, point: Self.reading(page, lines: 0..<6, start: 0))
        events += Self.feed(&engine, from: 2.4, seconds: 1, point: { _ in Self.on(page, line: 6) })
        events += Self.feed(&engine, from: 3.4, seconds: 4, point: { _ in nil }, face: false)
        events += Self.feed(&engine, from: 7.4, seconds: 0.6, point: { _ in Self.on(page, line: 3) })
        #expect(events.contains(.flashLine(6)))
        // Короткий уход (полторы секунды) — без подсветки.
        events = Self.feed(&engine, from: 8, seconds: 1, point: { _ in Self.on(page, line: 9) })
        events += Self.feed(&engine, from: 9, seconds: 1.5, point: { _ in GazePoint(x: 0.5, y: -0.9) })
        events += Self.feed(&engine, from: 10.5, seconds: 0.6, point: { _ in Self.on(page, line: 9) })
        #expect(!events.contains { if case .flashLine = $0 { true } else { false } })
    }

    @Test("Пока смотрел мимо, страница сменилась — подсвечивать нечего")
    func returnAfterPageChange() {
        let page = Self.page()
        var engine = GazeEngine(features: GazeFeatures(), calibration: Self.identity)
        engine.setPage(page, time: 0)
        var events = Self.feed(&engine, from: 0, seconds: 1, point: { _ in Self.on(page, line: 4) })
        events += Self.feed(&engine, from: 1, seconds: 2, point: { _ in nil }, face: false)
        engine.setPage(Self.page(key: 2), time: 3)
        events += Self.feed(&engine, from: 3, seconds: 3, point: { _ in nil }, face: false)
        events += Self.feed(&engine, from: 6, seconds: 1, point: { _ in Self.on(page, line: 4) })
        #expect(events.isEmpty)
    }

    // MARK: - Перечитывание

    @Test("Трижды вернулся к одной строке — предложить её разобрать, один раз")
    func reread() {
        let page = Self.page()
        var engine = GazeEngine(features: GazeFeatures(autoTurn: false), calibration: Self.identity)
        engine.setPage(page, time: 0)
        var t = 0.0
        var events: [GazeEvent] = []
        func look(_ line: Int, _ seconds: Double = 0.6) {
            events += Self.feed(&engine, from: t, seconds: seconds, point: { _ in Self.on(page, line: line) })
            t += seconds
        }
        for line in [3, 4, 5, 6] { look(line) }
        look(3)                 // первый возврат
        look(5); look(6)
        look(4)                 // второй — к соседней строке, считается той же
        look(6); look(7)
        #expect(!events.contains { if case .reread = $0 { true } else { false } })
        look(3)                 // третий
        #expect(events.contains(.reread(3)))
        look(6); look(3)        // четвёртый — уже предлагали
        #expect(events.filter { if case .reread = $0 { true } else { false } }.count == 1)
    }

    @Test("Обычное чтение сверху вниз и переход к следующей строке перечитыванием не считаются")
    func rereadNotOnReading() {
        let page = Self.page()
        var engine = GazeEngine(features: GazeFeatures(autoTurn: false), calibration: Self.identity)
        engine.setPage(page, time: 0)
        let events = Self.feed(&engine, from: 0, seconds: 8, point: Self.reading(page, lines: 0..<20, start: 0))
        #expect(events.isEmpty)
    }

    @Test("Слово для разбора: имя посреди предложения, иначе самое длинное")
    func rereadTarget() {
        let line = "сказал он, и Наташа улыбнулась"
        #expect(RereadTarget.word(in: line).map { String(line[$0]) } == "Наташа")
        let plain = "Тихо было вокруг. Ветер"
        #expect(RereadTarget.word(in: plain).map { String(plain[$0]) } == "вокруг")
        let hyphen = "по-моему, невыразимо-"
        #expect(RereadTarget.word(in: hyphen).map { String(hyphen[$0]) } == "невыразимо")
        #expect(RereadTarget.word(in: "— 12, 14 —") == nil)
    }

    // MARK: - Кегль по расстоянию

    @Test("Кегль: отодвинул телефон — ступень крупнее, применяется при листании")
    func fontSteps() {
        var scaler = FontDistanceScaler(reference: 0.35)
        var t = 0.0
        func hold(_ distance: Double, _ seconds: Double) -> [Int] {
            var applied: [Int] = []
            let end = t + seconds
            while t < end {
                if let step = scaler.update(distance: distance, time: t) { applied.append(step) }
                t += 1.0 / 30
            }
            return applied
        }
        // Чуть дальше (0,37 м — меньше ступени) — ничего.
        #expect(hold(0.37, 5).isEmpty)
        #expect(scaler.target == 0)
        // 0,45 м: идеал ≈ 3,3 ступени — выходит три.
        #expect(hold(0.45, 5).isEmpty)
        #expect(scaler.target == 3)
        #expect(scaler.applied == 0)
        #expect(scaler.pageTurned() == 3)
        #expect(scaler.pageTurned() == nil)
        // Дрожь вокруг границы ступени — без перещёлкиваний.
        for i in 0..<300 {
            _ = scaler.update(distance: i.isMultiple(of: 2) ? 0.43 : 0.46, time: t)
            t += 1.0 / 30
        }
        #expect(scaler.target == 3)
        // Близко надолго, а страницу не листают — применится по таймауту.
        let applied = hold(0.3, 17)
        #expect(applied == [-2])
    }

    @Test("Кегль без калибровки учится удобному расстоянию; выбросы трекинга игнорирует")
    func fontLearning() {
        var scaler = FontDistanceScaler()
        var t = 0.0
        while t < 2.5 {
            _ = scaler.update(distance: t < 0.1 ? 3 : 0.4, time: t)
            t += 1.0 / 30
        }
        #expect(scaler.reference == 0.4)
        #expect(FontDistanceScaler.fontSize(base: 19, step: 0) == 19)
        #expect(FontDistanceScaler.fontSize(base: 19, step: 1) == 20.5)
        #expect(FontDistanceScaler.fontSize(base: 19, step: -3) == 15)
    }

    @Test("Движок: кегль работает и без калибровки, событие — при листании")
    func engineFont() {
        var engine = GazeEngine(features: GazeFeatures(autoTurn: false, returnToLine: false, rereadHints: false, constantSize: true), calibration: nil)
        var events: [GazeEvent] = []
        var t = 0.0
        while t < 8 {
            events += engine.process(Self.sample(t, nil, distance: t < 2.2 ? 0.3 : 0.25))
            t += 1.0 / 30
        }
        #expect(events.isEmpty)
        #expect(engine.pageTurned() == [.fontStep(-2)])
    }

    // MARK: - Настройки и энергия

    @Test("По умолчанию выключено; камере без калибровки нечего делать, кроме кегля")
    func settings() throws {
        var settings = GazeSettings()
        #expect(!settings.isEnabled)
        #expect(!settings.needsCamera)
        settings.isEnabled = true
        #expect(!settings.needsCamera)
        settings.constantSize = true
        #expect(settings.needsCamera)
        settings.constantSize = false
        settings.calibration = Self.identity
        #expect(settings.needsCamera)
        settings.autoTurn = false
        settings.returnToLine = false
        settings.rereadHints = false
        #expect(!settings.needsCamera)
        let decoded = try JSONDecoder().decode(GazeSettings.self, from: Data(#"{"isEnabled":true}"#.utf8))
        #expect(decoded.isEnabled && decoded.autoTurn && !decoded.constantSize && decoded.awaySeconds == 3)
    }

    @Test("Энергия: энергосбережение, низкий заряд без зарядки и перегрев — пауза")
    func power() {
        #expect(GazePowerPolicy().pauseReason == nil)
        #expect(GazePowerPolicy(isLowPowerMode: true).pauseReason == .lowPower)
        #expect(GazePowerPolicy(batteryLevel: 0.15).pauseReason == .lowBattery)
        #expect(GazePowerPolicy(batteryLevel: 0.15, isCharging: true).pauseReason == nil)
        #expect(GazePowerPolicy(batteryLevel: -1).pauseReason == nil)
        #expect(GazePowerPolicy(thermalState: 2).pauseReason == .hot)
    }
}

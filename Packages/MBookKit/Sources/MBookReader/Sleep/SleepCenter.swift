import Foundation
import MBookDomain
import MBookWatchLink
import Observation

/// Кто умеет засыпать вместе со слушателем (ADR-096): аудиокнига, чтение вслух,
/// автолистание. Сообщают центру о старте и паузе, отдают контрольные точки и
/// по просьбе тихо останавливаются.
@MainActor
public protocol SleepHost: AnyObject {
    var sleepSubject: SleepSubject { get }
    /// Идёт ли таймер сна: слушатель сам собрался спать.
    var sleepTimerIsSet: Bool { get }
    /// Где книга сейчас; нечего сказать — nil.
    func sleepCheckpoint() -> SleepCheckpoint?
    /// Мягко убавить и остановиться.
    func fadeOutForSleep()
    /// Слушатель дал о себе знать, пока затухало: вернуть громкость.
    func cancelSleepFade()
}

/// Когда ставить на паузу, решив, что слушатель уснул.
public enum SleepPauseMode: String, CaseIterable, Sendable {
    /// Не трогать: только запомнить место.
    case never
    /// Если уверены: так сказали часы или слушатель сам поставил таймер сна.
    case confident
    case always

    public func shouldPause(source: SleepSource, timerIsSet: Bool) -> Bool {
        switch self {
        case .never: false
        case .confident: source.isConfident || timerIsSet
        case .always: true
        }
    }
}

/// Настройки «Где я уснул» — на устройстве, не синхронизируются.
public enum SleepSettings {
    private static var defaults: UserDefaults { .standard }

    public static var isEnabled: Bool {
        get { defaults.object(forKey: "sleep.enabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "sleep.enabled") }
    }

    public static var sensitivity: SleepSensitivity {
        get { defaults.string(forKey: "sleep.sensitivity").flatMap(SleepSensitivity.init) ?? .normal }
        set { defaults.set(newValue.rawValue, forKey: "sleep.sensitivity") }
    }

    public static var pauseMode: SleepPauseMode {
        get { defaults.string(forKey: "sleep.pause").flatMap(SleepPauseMode.init) ?? .confident }
        set { defaults.set(newValue.rawValue, forKey: "sleep.pause") }
    }

    /// Утром уточнять время по сну из «Здоровья». Выключено, пока не разрешат.
    public static var usesHealth: Bool {
        get { defaults.bool(forKey: "sleep.health") }
        set { defaults.set(newValue, forKey: "sleep.health") }
    }
}

/// Что лежит на устройстве: предложения «вернуть?» и последнее прослушивание без решения.
public struct SleepLedger: Codable, Hashable, Sendable {
    public var offers: [SleepOffer] = []
    public var unresolved: SleepUnresolved?

    public init(offers: [SleepOffer] = [], unresolved: SleepUnresolved? = nil) {
        self.offers = offers
        self.unresolved = unresolved
    }

    /// Новое предложение вытесняет прежнее у той же книги; просроченные уходят.
    public mutating func insert(_ offer: SleepOffer, now: Date) {
        offers.removeAll { $0.subject.bookID == offer.subject.bookID || $0.id == offer.id || $0.isExpired(at: now) }
        offers.append(offer)
        if unresolved?.subject.bookID == offer.subject.bookID { unresolved = nil }
    }

    public mutating func replace(_ offer: SleepOffer) {
        guard let index = offers.firstIndex(where: { $0.id == offer.id }) else { return }
        offers[index] = offer
    }

    /// Что показать у книги: свежее и стоящее того.
    public func offer(for bookID: UUID, now: Date) -> SleepOffer? {
        offers.last { $0.subject.bookID == bookID && !$0.isExpired(at: now) && $0.isWorthOffering }
    }

    public func visible(now: Date) -> [SleepOffer] {
        offers.filter { !$0.isExpired(at: now) && $0.isWorthOffering }.sorted { $0.createdAt > $1.createdAt }
    }
}

/// «Где я уснул» (ADR-096): ведёт прослушивание, пока играет то, что засыпает
/// вместе со слушателем, — такт раз в 20 секунд, контрольные точки, датчики, минуты
/// с часов, — и исполняет решения `SleepSession`. Предложения хранит на устройстве.
@MainActor
@Observable
public final class SleepCenter {
    public static let shared = SleepCenter()

    public private(set) var ledger: SleepLedger

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let key = "sleep.ledger"
    @ObservationIgnored private weak var host: (any SleepHost)?
    @ObservationIgnored private var session: SleepSession?
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var sensors: SleepSensors?
    @ObservationIgnored private var savedAt = Date.distantPast
    /// Часы для тестов.
    @ObservationIgnored public var now: () -> Date = Date.init

    public static let tick: Duration = .seconds(20)

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        ledger = defaults.data(forKey: "sleep.ledger").flatMap { try? JSONDecoder().decode(SleepLedger.self, from: $0) } ?? SleepLedger()
    }

    // MARK: - Прослушивание

    /// Следит ли центр за этим проигрывателем — часы предлагают «Следить за сном».
    public func isWatching(_ host: AnyObject) -> Bool { session != nil && self.host === host }

    /// Заиграло. Уже идёт у этого же (новая глава голоса) — ничего: касанием это не считается.
    public func begin(_ host: any SleepHost) {
        guard SleepSettings.isEnabled else { return }
        if self.host === host, session != nil { return }
        if let current = self.host, current !== host { end(current) }
        let start = now()
        // Только что решили, что уснул, а он сам нажал «играть» — не спал.
        let subject = host.sleepSubject
        if let recent = ledger.offers.last(where: { $0.subject.bookID == subject.bookID }),
           start.timeIntervalSince(recent.createdAt) <= SleepSession.wakeGrace {
            ledger.offers.removeAll { $0.id == recent.id }
            save()
        }
        self.host = host
        session = SleepSession(subject: subject, sensitivity: SleepSettings.sensitivity, startedAt: start,
                               hasMotion: SleepSensors.hasMotion)
        run { $0.tick(at: start, checkpoint: host.sleepCheckpoint(), timerIsSet: host.sleepTimerIsSet) }
        let sensors = SleepSensors { [weak self] signal in self?.receive(signal) }
        sensors.start()
        self.sensors = sensors
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.tick, tolerance: .seconds(2))
                guard !Task.isCancelled else { return }
                self?.tickNow()
            }
        }
        notifyRemote(host)
    }

    /// Остановилось. `byUser` — сам нажал паузу: он не спит. `byTimer` — сработал
    /// таймер сна: долгая тишина перед ним — тоже повод предложить вернуться.
    public func end(_ host: any SleepHost, byUser: Bool = false, byTimer: Bool = false) {
        guard self.host === host, session != nil else { return }
        let at = now()
        if byUser { run { $0.record(.interaction(at)) } }
        run { $0.finish(at: at, checkpoint: host.sleepCheckpoint(), byTimer: byTimer) }
        if let session {
            if session.offer == nil {
                ledger.unresolved = session.unresolved(endedAt: at) ?? ledger.unresolved
                // Утром дослушал дальше, не возвращаясь, — прежнее предложение больше не нужно.
                if at.timeIntervalSince(session.startedAt) >= 600 {
                    ledger.offers.removeAll { $0.subject.bookID == session.subject.bookID && $0.createdAt < session.startedAt }
                }
            }
            save()
        }
        session = nil
        self.host = nil
        ticker?.cancel()
        ticker = nil
        sensors?.stop()
        sensors = nil
        notifyRemote(host)
    }

    /// Касание, кнопка, наушники, команда с часов.
    public func noteActivity() {
        guard session != nil else { return }
        let at = now()
        run { $0.record(.interaction(at)) }
    }

    /// Минуты с часов (ADR-093 — тот же канал WatchConnectivity).
    public func receive(wrist samples: [WatchSleepSample]) {
        for sample in samples { receive(.wrist(sample)) }
    }

    func receive(_ signal: SleepSignal) {
        guard session != nil else { return }
        run { $0.record(signal) }
    }

    func tickNow() {
        guard let host, session != nil else { return }
        let at = now()
        run { $0.tick(at: at, checkpoint: host.sleepCheckpoint(), timerIsSet: host.sleepTimerIsSet) }
    }

    private func run(_ body: (inout SleepSession) -> SleepSession.Action?) {
        guard var session else { return }
        let action = body(&session)
        self.session = session
        guard let action else { return }
        switch action {
        case .fellAsleep(let offer):
            ledger.insert(offer, now: now())
            save()
            if let host, SleepSettings.pauseMode.shouldPause(source: offer.estimate.source, timerIsSet: host.sleepTimerIsSet) {
                host.fadeOutForSleep()
            }
        case .update(let offer):
            ledger.replace(offer)
            // Пишем на диск раз в минуту: точка в памяти, а пауза и закрытие сохранят последнюю.
            if now().timeIntervalSince(savedAt) >= 60 { save() }
        case .withdraw(let id):
            ledger.offers.removeAll { $0.id == id }
            host?.cancelSleepFade()
            save()
        }
    }

    private func notifyRemote(_ host: any SleepHost) {
        if let remote = host as? any PlaybackRemote { PlaybackCenter.shared.changed(remote) }
    }

    // MARK: - Предложения

    public func offer(for bookID: UUID) -> SleepOffer? { ledger.offer(for: bookID, now: now()) }

    public var visibleOffers: [SleepOffer] { ledger.visible(now: now()) }

    /// «Вернуть»: предложение уходит, место — тому, кто перейдёт.
    @discardableResult
    public func accept(_ offer: SleepOffer) -> ReadingLocator {
        dismiss(offer)
        return offer.back.locator
    }

    public func dismiss(_ offer: SleepOffer) {
        ledger.offers.removeAll { $0.id == offer.id }
        save()
    }

    private func save() {
        savedAt = now()
        guard let data = try? JSONEncoder().encode(ledger) else { return }
        defaults.set(data, forKey: key)
    }

    // MARK: - «Здоровье»

    /// Утром — уточнить по сну из «Здоровья»: точнее время засыпания у предложений
    /// без часов и предложение там, где телефон засыпания не заметил. Данные о сне
    /// только читаются и нигде не сохраняются — остаётся лишь время засыпания.
    public func refineFromHealth() async {
        guard SleepSettings.usesHealth, SleepHealthReader.isAvailable else { return }
        let at = now()
        for offer in ledger.offers where !offer.estimate.source.isConfident && !offer.isExpired(at: at) {
            let from = offer.startedAt.addingTimeInterval(-SleepHealthMath.leadIn)
            guard let intervals = await SleepHealthReader.intervals(from: from, to: offer.reached.at),
                  let onset = SleepHealthMath.onset(in: intervals, from: offer.startedAt, to: offer.reached.at),
                  abs(onset.timeIntervalSince(offer.estimate.onset)) >= 60 else { continue }
            ledger.replace(offer.refined(with: SleepEstimate(onset: onset, source: .health)))
        }
        if let unresolved = ledger.unresolved {
            let from = unresolved.startedAt.addingTimeInterval(-SleepHealthMath.leadIn)
            if let intervals = await SleepHealthReader.intervals(from: from, to: unresolved.endedAt),
               let onset = SleepHealthMath.onset(in: intervals, from: unresolved.startedAt, to: unresolved.endedAt),
               let offer = unresolved.offer(onset: onset, now: at) {
                ledger.insert(offer, now: at)
            }
            // Ночь давно кончилась — больше не спрашиваем.
            if at.timeIntervalSince(unresolved.endedAt) > 12 * 3600 || ledger.offer(for: unresolved.subject.bookID, now: at) != nil {
                ledger.unresolved = nil
            }
        }
        save()
    }
}

// MARK: - Подпись

/// Что написать на плашке: честно — «уснули» только когда это сказали датчики,
/// по одному бездействию — «без вас».
public enum SleepOfferText {
    public static func headline(_ offer: SleepOffer, calendar: Calendar = .current) -> String {
        let time = offer.estimate.onset.formatted(Date.FormatStyle(date: .omitted, time: .shortened, calendar: calendar))
        switch offer.estimate.source {
        case .watch, .health, .motion: return String(localized: "Вы уснули около \(time)")
        case .inactivity: return String(localized: "Без вас с \(time)")
        }
    }

    /// «На «Глава 5» — книга ушла до «Глава 7»» или «Книга ушла дальше на 35 мин».
    public static func detail(_ offer: SleepOffer) -> String {
        if let from = offer.back.chapter, let to = offer.reached.chapter, from != to, !from.isEmpty, !to.isEmpty {
            return String(localized: "На «\(from)» — книга ушла до «\(to)»")
        }
        return String(localized: "Книга ушла дальше на \(duration(offer.lostSeconds))")
    }

    /// Плашка на полке: какая книга.
    public static func shelfHeadline(_ offer: SleepOffer, calendar: Calendar = .current) -> String {
        let time = offer.estimate.onset.formatted(Date.FormatStyle(date: .omitted, time: .shortened, calendar: calendar))
        switch offer.estimate.source {
        case .watch, .health, .motion: return String(localized: "Вы уснули под «\(offer.subject.title)» около \(time)")
        case .inactivity: return String(localized: "«\(offer.subject.title)» звучала без вас с \(time)")
        }
    }

    public static func duration(_ seconds: TimeInterval) -> String {
        let minutes = max(Int((seconds / 60).rounded()), 1)
        return Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
    }
}

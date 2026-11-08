import Foundation
import MBookLibrary
import MBookWatchLink

/// Кем можно управлять с часов (ADR-093): проигрыватель аудиокниги или чтение вслух.
@MainActor
public protocol PlaybackRemote: AnyObject {
    /// Что звучит, для часов; нечего показать — nil. Обложку кладёт мост.
    var remoteState: WatchSnapshot.Playback? { get }
    func perform(_ command: WatchCommand)
}

/// Что сейчас звучит на iPhone: последний, кто начал играть, — аудиокнига или
/// голос. Проигрыватели сообщают о себе сами; мост к часам слушает `onChange`.
/// Без часов `onChange` пуст, и всё это ничего не стоит.
@MainActor
public final class PlaybackCenter {
    public static let shared = PlaybackCenter()

    public private(set) weak var current: (any PlaybackRemote)?
    public var onChange: (@MainActor () -> Void)?

    public init() {}

    /// Начал играть — теперь пульт управляет им.
    public func activate(_ remote: any PlaybackRemote) {
        current = remote
        MomentCenter.shared.playbackChanged()
        onChange?()
    }

    /// Что-то поменялось у того, кто играет: пауза, глава, скорость, таймер.
    public func changed(_ remote: any PlaybackRemote) {
        guard current === remote else { return }
        onChange?()
    }

    /// Закрыли или остановили.
    public func resign(_ remote: any PlaybackRemote) {
        guard current === remote else { return }
        current = nil
        MomentCenter.shared.playbackChanged()
        onChange?()
    }

    /// Поменялось не у проигрывателя, а вокруг него: идёт или кончилась диктовка
    /// заметки к моменту (ADR-117) — часам нужен свежий снимок.
    public func notify() {
        onChange?()
    }

    public var state: WatchSnapshot.Playback? { current?.remoteState }

    /// Команда с часов; некому выполнить — false.
    @discardableResult
    public func perform(_ command: WatchCommand) -> Bool {
        guard let current else { return false }
        current.perform(command)
        return true
    }
}

extension WatchCommand.SleepRequest {
    public var timer: ReadAloudController.SleepTimer? {
        switch self {
        case .minutes(let minutes): .minutes(minutes)
        case .endOfChapter: .endOfChapter
        case .off: nil
        }
    }
}

extension SleepTimerHost {
    var remoteSleep: WatchSnapshot.Sleep? {
        switch sleepTimer {
        case .minutes?: sleepDeadline.map(WatchSnapshot.Sleep.until)
        case .endOfChapter?: .endOfChapter
        case nil: nil
        }
    }
}

// MARK: - Аудиокнига

extension AudiobookPlayer: PlaybackRemote {
    public var remoteState: WatchSnapshot.Playback? {
        WatchSnapshot.Playback(
            kind: .audiobook, bookID: record.id, title: record.title, author: record.authorLine,
            chapter: chapter?.title, isPlaying: isPlaying, position: currentTime, duration: duration,
            rate: rate, rates: Self.rates, sleep: remoteSleep, asOf: Date(),
            detectsSleep: SleepCenter.shared.isWatching(self),
            canMarkMoment: true, dictating: MomentCenter.shared.isDictating
        )
    }

    public func perform(_ command: WatchCommand) {
        switch command {
        case .togglePlay: togglePlay()
        case .skip(let forward): skip(by: forward ? WatchCommand.skipSeconds : -WatchCommand.skipSeconds)
        case .chapter(let forward): forward ? nextChapter() : previousChapter()
        case .setRate(let value): setRate(value)
        case .sleep(let request): setSleepTimer(request.timer)
        case .refresh: break
        case .markMoment: Task { await MomentCenter.shared.mark(source: .watch) }
        }
    }
}

// MARK: - Чтение вслух

extension ReadAloudController: PlaybackRemote {
    public var remoteState: WatchSnapshot.Playback? {
        guard isActive, let model = remoteModel else { return nil }
        return WatchSnapshot.Playback(
            kind: .readAloud, bookID: model.record.id, title: model.title, author: model.record.authorLine,
            chapter: model.chapterTitle, isPlaying: state == .speaking, rate: rate, rates: Self.rates,
            sleep: remoteSleep, asOf: Date(), detectsSleep: SleepCenter.shared.isWatching(self),
            canMarkMoment: true, dictating: MomentCenter.shared.isDictating
        )
    }

    public func perform(_ command: WatchCommand) {
        switch command {
        case .togglePlay: togglePause()
        case .skip(let forward): skip(forward: forward)
        // Глав по кнопке у голоса нет: следующая глава — это «вперёд» на последнем предложении.
        case .chapter: break
        case .setRate(let value): setRate(value)
        case .sleep(let request): setSleepTimer(request.timer)
        case .refresh: break
        case .markMoment: Task { await MomentCenter.shared.mark(source: .watch) }
        }
    }
}

// MARK: - Снимок для часов

extension WatchSnapshot {
    /// Снимок для часов из снимка виджетов (книга, цель, серия, цитаты, слова)
    /// и того, что звучит. Выбор дня — на сегодня и `days − 1` дней вперёд,
    /// сегодняшний первым: при нехватке места отрезаются дальние.
    public static func make(widget: WidgetSnapshot, playback: Playback?, now: Date = Date(),
                            days: Int = 3, calendar: Calendar = .current) -> WatchSnapshot {
        let book = widget.current
        let reading = Reading(
            bookID: book?.id, title: book?.title, author: book?.author, progression: book?.progression,
            secondsLeft: book?.secondsLeft, todaySeconds: widget.todaySeconds, goalMinutes: widget.goalMinutes,
            streak: widget.streak, day: dayKey(widget.updatedAt == .distantPast ? now : widget.updatedAt, calendar: calendar)
        )
        var picks: [DayPick] = []
        let start = calendar.startOfDay(for: now)
        for offset in 0..<max(days, 1) {
            guard let day = calendar.date(byAdding: .day, value: offset, to: start) else { continue }
            let midday = calendar.date(byAdding: .hour, value: 12, to: day) ?? day
            let word = widget.word(for: midday, calendar: calendar).map {
                Word(id: $0.id, term: $0.term, translation: $0.translation, context: $0.context, title: $0.title)
            }
            let quote = widget.quote(for: midday, calendar: calendar).map {
                Quote(text: $0.text, title: $0.title, author: $0.author)
            }
            guard word != nil || quote != nil else { continue }
            picks.append(DayPick(day: dayKey(day, calendar: calendar), word: word, quote: quote))
        }
        return WatchSnapshot(playback: playback, reading: reading, picks: picks, updatedAt: now)
    }
}

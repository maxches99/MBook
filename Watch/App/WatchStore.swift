import Foundation
import MBookWatchLink
import Observation
import WatchConnectivity
import WatchKit
import WidgetKit

/// Часы ↔ iPhone (ADR-093): последний снимок, доступен ли iPhone, отправка команд
/// пульта и ответов на слово дня. Сети у часов нет — только WatchConnectivity.
@MainActor
@Observable
final class WatchStore: NSObject {
    private(set) var snapshot: WatchSnapshot = WatchShelf.load()
    private(set) var isReachable = false
    /// Короткая плашка сверху: «iPhone недоступен».
    private(set) var notice: String?

    /// Ответы лежат в общей папке, а не здесь; счётчик — чтобы экран слова
    /// перерисовался после ответа.
    private var answersVersion = 0

    @ObservationIgnored private var noticeTask: Task<Void, Never>?

    /// «Следить за сном» (ADR-096): минуты с запястья — на iPhone.
    @ObservationIgnored private(set) lazy var sleep = SleepWatcher { [weak self] samples in self?.sendSleep(samples) }

    func activate() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    // MARK: - Пульт

    func send(_ command: WatchCommand, replied: (@MainActor (WatchSnapshot) -> Void)? = nil) {
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable,
              let message = try? WatchMessage.command(command).encoded() else {
            show(String(localized: "iPhone недоступен"))
            return
        }
        // Пауза отзывается сразу, не дожидаясь ответа: на запястье задержка заметнее.
        if command == .togglePlay, var playback = snapshot.playback {
            playback.position = playback.position(at: Date())
            playback.asOf = Date()
            playback.isPlaying.toggle()
            snapshot.playback = playback
        }
        session.sendMessage(message, replyHandler: { reply in
            let decoded = WatchMessage.decode(reply)
            Task { @MainActor in
                if case .snapshot(let fresh)? = decoded {
                    self.apply(fresh)
                    replied?(fresh)
                }
            }
        }, errorHandler: { _ in
            Task { @MainActor in self.show(String(localized: "iPhone недоступен")) }
        })
    }

    /// «Отметить момент» (ADR-117): закладка на звучащем на iPhone; идёт диктовка
    /// заметки — закончить её. Ответ — снимок, по нему плашка и отклик на запястье.
    func markMoment() {
        let finishing = snapshot.playback?.dictating == true
        WKInterfaceDevice.current().play(.click)
        send(.markMoment) { [weak self] fresh in
            guard let self else { return }
            if finishing {
                self.show(String(localized: "Заметка сохраняется"))
            } else if fresh.playback?.dictating == true {
                WKInterfaceDevice.current().play(.start)
                self.show(String(localized: "Закладка поставлена. Говорите…"))
            } else {
                WKInterfaceDevice.current().play(.success)
                self.show(String(localized: "Закладка поставлена"))
            }
        }
    }

    /// Ничего не играет или снимок старый — попросить свежий.
    func refresh() {
        guard WCSession.default.activationState == .activated, WCSession.default.isReachable else { return }
        send(.refresh)
    }

    // MARK: - Сон

    /// Рядом — сразу, чтобы iPhone успел решить; далеко — очередью: пригодится задним числом.
    private func sendSleep(_ samples: [WatchSleepSample]) {
        let session = WCSession.default
        guard session.activationState == .activated, let message = try? WatchMessage.sleep(samples).encoded() else { return }
        if session.isReachable {
            session.sendMessage(message, replyHandler: nil) { _ in session.transferUserInfo(message) }
        } else {
            session.transferUserInfo(message)
        }
    }

    // MARK: - Слово дня

    func answer(for word: WatchSnapshot.Word, on day: String) -> Bool? {
        _ = answersVersion
        return WatchShelf.answer(for: word.id, day: day)
    }

    /// Ответ уходит очередью: дойдёт, даже если iPhone сейчас далеко.
    func answer(_ word: WatchSnapshot.Word, on day: String, remembered: Bool) {
        WatchShelf.setAnswer(remembered, for: word.id, day: day)
        answersVersion += 1
        WidgetCenter.shared.reloadTimelines(ofKind: WatchWidgetKind.word)
        let answer = WatchAnswer(wordID: word.id, remembered: remembered, at: Date())
        guard WCSession.default.activationState == .activated,
              let message = try? WatchMessage.answer(answer).encoded() else { return }
        WCSession.default.transferUserInfo(message)
    }

    // MARK: - Снимок

    private func apply(_ fresh: WatchSnapshot) {
        let old = snapshot
        snapshot = fresh
        WatchShelf.save(fresh)
        // iPhone больше не следит (пауза, книга кончилась) — и часам незачем.
        if fresh.playback?.detectsSleep != true { sleep.stop() }
        if fresh.complicationsDiffer(from: old) { WidgetCenter.shared.reloadAllTimelines() }
    }

    private func show(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            notice = nil
        }
    }
}

extension WatchStore: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        let decoded = WatchMessage.decode(session.receivedApplicationContext)
        let reachable = session.isReachable
        Task { @MainActor in
            self.isReachable = reachable
            if case .snapshot(let fresh)? = decoded, fresh.updatedAt > self.snapshot.updatedAt { self.apply(fresh) }
            self.refresh()
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor in
            self.isReachable = reachable
            if reachable { self.refresh() }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        receive(applicationContext)
    }

    /// Сюда же приходит снимок «для циферблатов» — вне очереди.
    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        receive(userInfo)
    }

    private nonisolated func receive(_ dictionary: [String: Any]) {
        guard case .snapshot(let fresh)? = WatchMessage.decode(dictionary) else { return }
        Task { @MainActor in
            guard fresh.updatedAt >= self.snapshot.updatedAt else { return }
            self.apply(fresh)
        }
    }
}

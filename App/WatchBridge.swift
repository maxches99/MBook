import Foundation
import ImageIO
import MBookLibrary
import MBookReader
import MBookSharedUI
import MBookWatchLink
import UniformTypeIdentifiers
import WatchConnectivity

/// iPhone → часы (ADR-093). Сессия WatchConnectivity открывается при запуске —
/// иначе не дойдут ответы, накопившиеся в очереди, — но за проигрывателем и
/// снимком виджетов мост следит, только когда часы сопряжены и приложение на
/// них стоит. Снимок уходит в `applicationContext` (часы получают последний,
/// даже если были далеко), команды пульта приходят `sendMessage` с ответом —
/// свежим снимком, ответы на слово дня — `transferUserInfo`. Минуты с запястья
/// для «Где я уснул» (ADR-096) — `sendMessage` без ответа или очередью.
@MainActor
final class WatchBridge: NSObject {
    static let shared = WatchBridge()

    private var store: LibraryStore?
    private var widget: WidgetSnapshot?
    private var lastSent: WatchSnapshot?
    private var pending: Task<Void, Never>?
    private var isWatchReady = false
    /// Обложка книги, что звучит: одна, пересчитывать на каждую паузу незачем.
    private var cover: (id: UUID, data: Data?)?

    func start(store: LibraryStore) {
        guard WCSession.isSupported() else { return }
        self.store = store
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    private func watchStateChanged(paired: Bool, installed: Bool) {
        let ready = paired && installed
        guard ready != isWatchReady else { return }
        isWatchReady = ready
        if ready {
            PlaybackCenter.shared.onChange = { [weak self] in self?.schedule() }
            WidgetPublisher.didPublish = { [weak self] snapshot in
                self?.widget = snapshot
                self?.schedule()
            }
            schedule()
        } else {
            PlaybackCenter.shared.onChange = nil
            WidgetPublisher.didPublish = nil
            pending?.cancel()
            pending = nil
            lastSent = nil
        }
    }

    /// Изменения идут пачками (пауза, глава, обложка) — отправляем одну,
    /// через полсекунды после первой.
    private func schedule() {
        guard pending == nil else { return }
        pending = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self else { return }
            self.pending = nil
            await self.push()
        }
    }

    private func snapshot() async -> WatchSnapshot {
        if widget == nil { widget = WidgetSnapshot.load() }
        var playback = PlaybackCenter.shared.state
        if let id = playback?.bookID { playback?.cover = await coverThumbnail(for: id) }
        return WatchSnapshot.make(widget: widget ?? .empty, playback: playback)
    }

    private func push() async {
        let session = WCSession.default
        guard isWatchReady, session.activationState == .activated else { return }
        let snapshot = await snapshot()
        guard snapshot.differsNoticeably(from: lastSent), let message = try? WatchMessage.fitted(snapshot) else { return }
        do {
            try session.updateApplicationContext(message)
        } catch {
            return
        }
        // Циферблаты обновляются вне очереди, но не чаще дневного бюджета системы
        // (около 50 раз); дальше этот же вызов становится обычной очередью.
        if session.isComplicationEnabled, lastSent.map({ snapshot.complicationsDiffer(from: $0) }) ?? true {
            session.transferCurrentComplicationUserInfo(message)
        }
        lastSent = snapshot
    }

    // MARK: - С часов

    private func handle(_ command: WatchCommand) async -> [String: Any] {
        if command == .markMoment {
            // Ответ — когда закладка уже стоит: в снимке видно, что идёт диктовка (ADR-117).
            await MomentCenter.shared.mark(source: .watch)
        } else {
            PlaybackCenter.shared.perform(command)
        }
        // Голос встаёт на паузу через колбэк синтезатора — дать ему отработать.
        try? await Task.sleep(for: .milliseconds(150))
        let snapshot = await snapshot()
        return (try? WatchMessage.fitted(snapshot)) ?? [:]
    }

    /// «Помню» или «не помню» на слово дня — повторение в словарике, как с карточки
    /// на iPhone. Ответ с тем же временем уже есть в журнале — второй раз не считаем.
    private func apply(_ answer: WatchAnswer) async {
        guard let store else { return }
        for book in await store.books() {
            var annotations = await store.annotations(for: book.id)
            guard let index = annotations.words.firstIndex(where: { $0.id == answer.wordID }) else { continue }
            let log = annotations.words[index].card.log ?? []
            guard !log.contains(where: { abs($0.at.timeIntervalSince(answer.at)) < 1 }) else { return }
            annotations.words[index].review(answer.remembered ? .remembered : .forgot, at: answer.at)
            try? await store.save(annotations, for: book.id)
            NotificationCenter.default.post(name: .syncDidUpdateBook, object: nil, userInfo: ["bookID": book.id])
            return
        }
    }

    private func coverThumbnail(for id: UUID) async -> Data? {
        if let cover, cover.id == id { return cover.data }
        var data: Data?
        if let store, let record = await store.book(id: id), let full = await store.coverData(for: record) {
            data = Self.thumbnail(full)
        }
        cover = (id, data)
        return data
    }

    /// Обложка для часов — 120 точек: на экране она меньше, а сообщение ограничено.
    private nonisolated static func thumbnail(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 120,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }
}

/// Ответ на сообщение часов передаётся в главный поток: замыкание WatchConnectivity
/// не помечено Sendable, но звать его можно из любого потока.
private struct Reply: @unchecked Sendable {
    let send: ([String: Any]) -> Void
}

extension WatchBridge: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        let paired = session.isPaired, installed = session.isWatchAppInstalled
        Task { @MainActor in self.watchStateChanged(paired: paired, installed: installed) }
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        let paired = session.isPaired, installed = session.isWatchAppInstalled
        Task { @MainActor in self.watchStateChanged(paired: paired, installed: installed) }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    /// Сменили часы: старая сессия закрылась — открыть новую.
    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        let reply = Reply(send: replyHandler)
        guard case .command(let command)? = WatchMessage.decode(message) else {
            reply.send([:])
            return
        }
        Task { @MainActor in reply.send(await self.handle(command)) }
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        switch WatchMessage.decode(userInfo) {
        case .answer(let answer)?: Task { @MainActor in await self.apply(answer) }
        case .sleep(let samples)?: Task { @MainActor in SleepCenter.shared.receive(wrist: samples) }
        default: break
        }
    }

    /// Минуты с запястья, пока на часах идёт «Следить за сном» (ADR-096).
    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        guard case .sleep(let samples)? = WatchMessage.decode(message) else { return }
        Task { @MainActor in SleepCenter.shared.receive(wrist: samples) }
    }
}

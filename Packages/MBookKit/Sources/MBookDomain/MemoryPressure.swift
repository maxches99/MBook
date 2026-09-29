import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Память под давлением: кэши, которые можно собрать заново, сбрасываются, когда система
/// предупредила о нехватке памяти или приложение ушло в фон (ADR-068).
///
/// Кэш подписывается `observe` и держит возвращённый жетон: пока жетон жив, обработчик
/// зовётся; жетон ушёл — отписка. Обработчик зовётся на любом потоке, поэтому сбрасывать
/// в нём можно только то, что потокобезопасно (`NSCache`, замок).
public final class MemoryPressure: @unchecked Sendable {
    public enum Event: Sendable {
        /// Система просит вернуть память.
        case warning
        /// Приложение ушло в фон: всё, что не нужно сразу при возвращении, — лишнее.
        case background
    }

    public final class Token: @unchecked Sendable {
        fileprivate let id = UUID()
        fileprivate weak var owner: MemoryPressure?
        deinit { owner?.remove(id) }
    }

    public static let shared = MemoryPressure()

    private let lock = NSLock()
    private var handlers: [UUID: @Sendable (Event) -> Void] = [:]
    private var source: (any DispatchSourceMemoryPressure)?
    private var observers: [any NSObjectProtocol] = []

    private init() {}

    /// Подписаться. Жетон надо держать столько, сколько живёт кэш.
    public func observe(_ handler: @escaping @Sendable (Event) -> Void) -> Token {
        let token = Token()
        token.owner = self
        lock.lock()
        handlers[token.id] = handler
        let first = source == nil
        lock.unlock()
        if first { start() }
        return token
    }

    /// Сообщить подписчикам, что случилось (и для проверки: у настоящих событий те же входы).
    public func post(_ event: Event) {
        lock.lock()
        let current = Array(handlers.values)
        lock.unlock()
        for handler in current { handler(event) }
    }

    private func remove(_ id: UUID) {
        lock.lock()
        handlers[id] = nil
        lock.unlock()
    }

    private func start() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
        source.setEventHandler { [weak self] in self?.post(.warning) }
        source.resume()
        lock.lock()
        self.source = source
        lock.unlock()
        #if canImport(UIKit) && !os(watchOS)
        let center = NotificationCenter.default
        let warning = center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil) { [weak self] _ in
            self?.post(.warning)
        }
        let background = center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [weak self] _ in
            self?.post(.background)
        }
        lock.lock()
        observers = [warning, background]
        lock.unlock()
        #endif
    }
}

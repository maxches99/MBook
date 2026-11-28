import Foundation

/// Автовыгрузка прочитанного (ADR-129): какие книги пора убрать с устройства в облако.
/// Только правило — по записям, файлы не трогает; выгружает тот же путь, что и кнопка
/// «Выгрузить прочитанные» (ADR-069).
public struct AutoOffload: Sendable, Equatable {
    /// Сколько книга лежит нетронутой после того, как её дочитали.
    public enum Delay: Int, CaseIterable, Sendable, Identifiable {
        case day = 1
        case week = 7
        case month = 30

        public var id: Int { rawValue }
        public var interval: TimeInterval { TimeInterval(rawValue) * 86400 }

        public var title: String {
            switch self {
            case .day: String(localized: "Через день")
            case .week: String(localized: "Через неделю")
            case .month: String(localized: "Через месяц")
            }
        }
    }

    /// Мелкие файлы места не освободят, а без сети не откроются — их можно не трогать.
    public enum MinimumSize: Int, CaseIterable, Sendable, Identifiable {
        case any = 0
        case medium = 5
        case large = 50

        public var id: Int { rawValue }
        public var bytes: Int { rawValue * 1_048_576 }

        public var title: String {
            switch self {
            case .any: String(localized: "Любые")
            case .medium: String(localized: "От 5 МБ")
            case .large: String(localized: "От 50 МБ")
            }
        }
    }

    public var delay: Delay
    public var minimumSize: MinimumSize

    public init(delay: Delay = .week, minimumSize: MinimumSize = .medium) {
        self.delay = delay
        self.minimumSize = minimumSize
    }

    /// Книги, которые пора выгрузить: дочитаны, файл на устройстве и не меньше порога,
    /// и к ним не прикасались весь срок — не открывали и не листали.
    public func candidates(_ records: [BookRecord], now: Date = Date(), excluding: Set<UUID> = []) -> [BookRecord] {
        records.filter { !excluding.contains($0.id) && isDue($0, now: now) }
    }

    func isDue(_ record: BookRecord, now: Date) -> Bool {
        guard record.isFinished, !record.isOffloaded, record.fileSize >= minimumSize.bytes else { return false }
        guard !Self.isBeingReread(record) else { return false }
        // Без единой даты не понять, давно ли книгу трогали, — оставляем.
        guard let touched = [record.finishedAt, record.openedAt, record.progressUpdatedAt].compactMap({ $0 }).max() else {
            return false
        }
        return now.timeIntervalSince(touched) >= delay.interval
    }

    /// Отмечена прочитанной, а потом её снова листали и до конца не дошли —
    /// перечитывают: такую не выгружаем, сколько бы она ни лежала.
    static func isBeingReread(_ record: BookRecord) -> Bool {
        guard let finished = record.finishedAt, let moved = record.progressUpdatedAt else { return false }
        return moved.timeIntervalSince(finished) > 60 && record.progression < Shelf.finishedThreshold
    }
}

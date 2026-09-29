import Foundation
#if os(iOS)
import os
#endif

/// Жёсткий предел памяти распознавания (ADR-062). Страница — одна картинка в
/// оттенках серого (байт на пиксель) не больше `fullSide` по длинной стороне: 2 400 ×
/// 1 700 — около 4 МБ, вместе с тем, что строит Vision, — порядка 50 МБ. Перед каждой
/// страницей смотрим, сколько системе ещё готова отдать наше приложение:
/// - хватает с запасом — страница в полный размер;
/// - в обрез — страница уменьшается (буквы мельче, но книга читается);
/// - почти нет — ждём: ни одной новой страницы, пока память не освободится.
public struct OCRMemoryBudget: Sendable {
    public enum Decision: Sendable, Equatable {
        case full(maxSide: Int)
        case reduced(maxSide: Int)
        case wait
    }

    /// Сколько ещё байт можно занять процессу; nil — предела нет (Mac).
    public var available: @Sendable () -> UInt64?
    /// Нагрев устройства мешает работе: серьёзный или критический — ждём.
    public var isCool: @Sendable () -> Bool
    public var fullBytes: UInt64 = 300 << 20
    public var reducedBytes: UInt64 = 160 << 20
    public var fullSide = 2400
    public var reducedSide = 1500

    public init(
        available: @escaping @Sendable () -> UInt64? = OCRMemoryBudget.systemAvailable,
        isCool: @escaping @Sendable () -> Bool = { ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue }
    ) {
        self.available = available
        self.isCool = isCool
    }

    public func decide() -> Decision {
        guard isCool() else { return .wait }
        guard let free = available() else { return .full(maxSide: fullSide) }
        if free >= fullBytes { return .full(maxSide: fullSide) }
        if free >= reducedBytes { return .reduced(maxSide: reducedSide) }
        return .wait
    }

    @Sendable
    public static func systemAvailable() -> UInt64? {
        #if os(iOS)
        return UInt64(max(os_proc_available_memory(), 0))
        #else
        return nil
        #endif
    }
}

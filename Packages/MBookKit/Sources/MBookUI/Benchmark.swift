#if canImport(UIKit)
import Foundation
import MBookTypeset

/// Режим замера для `scripts/profile.sh`: приложение само открывает книгу и
/// листает её, чтобы трассы Instruments можно было сравнивать между прогонами.
/// Включается только аргументами запуска, в обычной работе ничего не делает.
///
///     -benchmark "Heart" -benchmarkTurns 60
enum Benchmark {
    /// Часть названия книги, которую открыть.
    static var bookQuery: String? {
        UserDefaults.standard.string(forKey: "benchmark").flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Сколько страниц пролистать вперёд.
    static var turns: Int {
        let value = UserDefaults.standard.integer(forKey: "benchmarkTurns")
        return value > 0 ? value : 60
    }

    /// Анимация листания на время замера (`slide`, `curl`, `none`…), в настройки не пишется.
    static var transition: PageTransition? {
        UserDefaults.standard.string(forKey: "benchmarkTransition").flatMap(PageTransition.init(rawValue:))
    }

    static var isActive: Bool { bookQuery != nil }
}
#endif

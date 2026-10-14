import Foundation
import MBookDomain
import MBookLibrary
import MBookTypeset

/// Читалка и маршрут (ADR-108): экран в единицах маршрута, переходы, граница
/// прочитанного для пересказа и «Кто это?».
extension ReaderViewModel {
    /// Экран: глава, начало и конец в знаках главы, место чтения, последний ли он в главе.
    var routeScreen: RouteScreen? {
        guard let chapter, let page = currentPage, chapter.typeset.spineIndex == position.spineIndex else { return nil }
        let start = chapter.typeset.plainOffset(for: page.range.location)
        let endIndex = visibleRange.map { $0.location + $0.length } ?? (page.range.location + page.range.length)
        let end = chapter.typeset.plainOffset(for: endIndex)
        let anchor = handoffLocator.flatMap { $0.spineIndex == position.spineIndex ? $0.characterOffset : nil } ?? start
        return RouteScreen(spine: position.spineIndex, start: start, end: end, anchor: anchor,
                           isLastPage: spreadStart + columns >= chapter.pages.count)
    }

    /// Экран сменился — маршрут узнаёт, где мы.
    func routeScreenChanged() {
        guard routes.isActive, let screen = routeScreen else { return }
        routes.screenChanged(screen)
    }

    /// Решение маршрута на «дальше»/«назад».
    func routeTurn(forward: Bool) -> RouteController.Turn {
        guard routes.isActive, let screen = routeScreen else { return .normal }
        return routes.turn(forward: forward, screen: screen)
    }

    /// Перейти к месту маршрута — как переход по оглавлению (с «Назад»).
    func routeGo(spine: Int, offset: Int) async {
        await go(to: ReadingLocator(spineIndex: spine, characterOffset: offset))
        routeScreenChanged()
    }

    /// Граница прочитанного по маршруту: всё пройденное по нему, текущий кусок — до
    /// конца экрана. nil — читают в порядке книги.
    var routeRecapLimit: RecapLimit? {
        guard routes.isActive, !routes.isOffRoute, let coverage = routes.coverage else { return nil }
        let screen = routeScreen
        return RecapLimit(spineIndex: screen?.spine ?? position.spineIndex, offset: screen?.end ?? 0, route: coverage)
    }

    /// «Кто это?» по маршруту: упоминания только из прочитанного по нему, первое — в
    /// порядке маршрута. nil — маршрута нет.
    func routeMentions(_ hits: [SearchHit]) -> [SearchHit]? {
        guard let limit = routeRecapLimit, let coverage = limit.route else { return nil }
        let read = hits.filter { coverage.contains(spine: $0.spineIndex, start: $0.characterOffset, end: $0.characterOffset + $0.length) }
        // Порядок маршрута: номер первого прочитанного куска с этим местом.
        func rank(_ hit: SearchHit) -> Int {
            coverage.spans.firstIndex { $0.spine == hit.spineIndex && $0.start <= hit.characterOffset && hit.characterOffset < $0.end }
                ?? Int.max
        }
        return read.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
    }
}

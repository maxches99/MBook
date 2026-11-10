import Foundation
import MBookTypeset

/// «Напомнить перед чтением» (ADR-089): карточка после перерыва и пересказ,
/// приготовленный заранее.
extension RecapController {
    /// Книга открылась (первая страница на экране): если перерыв не короче порога —
    /// карточка. Сначала то, что есть без модели (последний абзац, цитаты), потом
    /// имена и пересказ — по мере готовности. Один раз за открытие.
    /// `force` — брошенную книгу открыли из «Что почитать» (ADR-121): карточка после любого
    /// перерыва от дня, даже если напоминание в настройках выключено.
    public func prepareReturn(now: Date = Date(), calendar: Calendar = .current, force: Bool = false) async {
        guard !returnChecked else { return }
        returnChecked = true
        let threshold = force ? 1 : ReturnRecapSettings.days
        let record = reader.record
        guard threshold > 0, let locator = record.locator, record.progression > 0.01,
              let limit = reader.recapLimit else { return }
        let sessions = await reader.store.readingSessions()
        guard let last = ReturnGap.lastRead(bookID: record.id, sessions: sessions, progressUpdatedAt: record.progressUpdatedAt,
                                            openedAt: record.openedAt, before: openedNow) else { return }
        let days = ReturnGap.days(from: last, to: now, calendar: calendar)
        guard ReturnGap.isLongBreak(days: days, threshold: threshold) else { return }

        // Место чтения — начало страницы, на которой остановились: «на чём
        // остановились» и пересказ — до него, имена и цитаты — до конца экрана.
        let stop = RecapLimit(spineIndex: locator.spineIndex, offset: min(locator.characterOffset, limit.offset), route: limit.route)
        let search = reader.search
        let text: ReturnRecapBuilder.ChapterText = { await search.chapterText(at: $0) }
        let reader = reader
        var card = ReturnRecapCard(days: days, chapterTitle: reader.title(forSpineIndex: limit.spineIndex))
        if let last = await ReturnRecapBuilder.lastParagraphs(before: stop, text: text) {
            card.lastParagraphs = last.text
        }
        card.notes = ReturnRecapBuilder.notes(reader.annotations.highlights, upTo: limit) { reader.title(forSpineIndex: $0) }
        card.isLoadingPeople = true
        card.summary = RecapModels.systemAvailability.isHidden ? .none : .preparing
        returnCard = card

        returnTask = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await self?.loadReturnPeople(upTo: limit, text: text) }
                group.addTask { await self?.loadReturnSummary(upTo: stop) }
            }
        }
    }

    /// «Продолжить», крестик, тап мимо карточки.
    public func dismissReturn() {
        returnCard = nil
        returnTask?.cancel()
        returnTask = nil
    }

    private func loadReturnPeople(upTo limit: RecapLimit, text: @escaping ReturnRecapBuilder.ChapterText) async {
        let names = await reader.names()
        var people = await ReturnRecapBuilder.people(names, upTo: limit, text: text)
        for index in people.indices {
            let person = people[index]
            let chapter = await text(person.firstSpine)
            people[index].firstSnippet = ReturnRecapBuilder.snippet(in: chapter, at: person.firstOffset,
                                                                    spine: person.firstSpine, limit: limit)
            // По маршруту первое упоминание бывает в непрочитанной главе — её не называем.
            if limit.contains(spine: person.firstSpine, offset: person.firstOffset) {
                people[index].firstChapter = reader.title(forSpineIndex: person.firstSpine)
            }
        }
        guard !Task.isCancelled, returnCard != nil else { return }
        returnCard?.people = people
        returnCard?.isLoadingPeople = false
        if returnCard?.isEmpty == true { returnCard = nil }
    }

    private func loadReturnSummary(upTo stop: RecapLimit) async {
        guard returnCard?.summary == .preparing else { return }
        await refresh()
        guard availability.isAvailable, let engine, let cache, let language = engineLanguage else {
            setReturnSummary(availability.isHidden ? .none : .unavailable(availability.message))
            return
        }
        let key = await Self.returnKey(engine: engine, stop: stop, language: language)
        if let ready = await cache.summary(key), !ready.isEmpty {
            setReturnSummary(.ready(ready))
            return
        }
        do {
            let text = try await engine.recap(upTo: stop, mode: .brief)
            await cache.store(text, for: key)
            setReturnSummary(.ready(text))
        } catch is CancellationError {
            return
        } catch {
            setReturnSummary(.unavailable(Self.message(for: error)))
        }
    }

    private func setReturnSummary(_ summary: ReturnRecapCard.Summary) {
        guard !Task.isCancelled, returnCard != nil else { return }
        returnCard?.summary = summary
        if returnCard?.isEmpty == true { returnCard = nil }
    }

    /// Ключ готового пересказа: язык ответа и прочитанная часть главы с местом
    /// чтения. Сдвинулось место — другой ключ; конспект дальше места не найдётся.
    nonisolated static func returnKey(engine: RecapEngine, stop: RecapLimit, language: String) async -> String {
        let chapter = await engine.book.text(stop.spineIndex)
        let part = RecapText.readPart(of: chapter, spineIndex: stop.spineIndex, limit: stop) ?? ""
        return RecapCache.key(.returnRecap, spine: stop.spineIndex, text: language + "|" + stop.routeTag + part)
    }

    /// Книгу закрывают: пересказ до места, где остановились, готовим в фоне, чтобы
    /// через неделю карточка открылась с ним сразу. Только если книгу уже
    /// пересказывали (конспекты глав в кэше — это один запрос), напоминание
    /// включено и модель понимает язык книги.
    func precomputeReturnRecap() {
        guard ReturnRecapSettings.days > 0, availability.isAvailable, let engine, let cache,
              let language = engineLanguage, let locator = reader.handoffLocator else { return }
        let stop = RecapLimit(spineIndex: locator.spineIndex, offset: locator.characterOffset, route: reader.recapLimit?.route)
        Task.detached(priority: .background) {
            guard await cache.isStarted else { return }
            let key = await Self.returnKey(engine: engine, stop: stop, language: language)
            guard await cache.summary(key) == nil,
                  let text = try? await engine.recap(upTo: stop, mode: .brief), !text.isEmpty else { return }
            await cache.store(text, for: key)
        }
    }
}

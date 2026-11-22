import Foundation
import MBookDomain
import MBookLibrary
import MBookUpdates

/// Препринты arXiv на полке (ADR-123): новые версии — обновлениями книг, выход в журнале —
/// в сведения. Раз в неделю в общей проверке (и в фоновой задаче), «Проверить сейчас» — сразу.
extension UpdateCenter {
    static let arxivCheckedKey = "scholarly.arxivCheckedAt"
    /// Новых версий за одну проверку скачивается не больше: остальные — в следующую.
    static let maxArXivDownloads = 3

    /// Строки для уведомления: что вышло нового.
    func checkArXiv(force: Bool, now: Date = Date()) async -> [String] {
        let defaults = UserDefaults.standard
        if !force, let last = defaults.object(forKey: Self.arxivCheckedKey) as? Date,
           now.timeIntervalSince(last) < ArXivVersionCheck.interval { return [] }
        let books = await store.books()
        let candidates = ArXivVersionCheck.candidates(books)
        guard !candidates.isEmpty else { return [] }
        let check = ArXivVersionCheck()
        guard let findings = await check.check(candidates) else { return [] }
        defaults.set(now, forKey: Self.arxivCheckedKey)
        var lines: [String] = []
        var downloads = 0
        for finding in findings {
            if let publication = finding.publication {
                await store.notePublication(finding.work, bookID: finding.bookID)
                lines.append(String(localized: "«\(finding.title)» вышла в журнале: \(publication)"))
            }
            guard finding.isNewVersion, bookUpdates[finding.bookID] == nil, downloads < Self.maxArXivDownloads,
                  let record = books.first(where: { $0.id == finding.bookID }) else { continue }
            downloads += 1
            if let update = await download(finding, record: record, using: check) {
                let diff = await summarize(update)
                lines.append("«\(finding.title)»: \(diff?.headline ?? update.summary)")
            }
        }
        return lines
    }

    /// Одна книга — из её карточки: «Проверить обновление».
    func checkArXiv(_ record: BookRecord) async -> BookUpdate? {
        let check = ArXivVersionCheck()
        let candidates = ArXivVersionCheck.candidates([record])
        guard !candidates.isEmpty, let findings = await check.check(candidates) else { return nil }
        for finding in findings {
            if finding.publication != nil { await store.notePublication(finding.work, bookID: record.id) }
            if finding.isNewVersion, let update = await download(finding, record: record, using: check) {
                _ = await summarize(update)
                return update
            }
        }
        return nil
    }

    private func download(_ finding: ArXivVersionCheck.Finding, record: BookRecord, using check: ArXivVersionCheck) async -> BookUpdate? {
        guard let file = try? await check.file(for: finding, format: record.format) else { return nil }
        let update = BookUpdate(bookID: record.id, title: record.title, file: file, addedChapters: 0, arxiv: finding.latest)
        bookUpdates[record.id] = update
        return update
    }
}

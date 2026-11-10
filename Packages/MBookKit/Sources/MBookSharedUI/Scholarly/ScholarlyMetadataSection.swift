import MBookDomain
import MBookLibrary
import SwiftUI

/// Научные сведения в правке книги (ADR-118) строками полей; в запись — `apply`.
struct ScholarlyDraft: Equatable {
    var kind: ScholarlyMetadata.Kind?
    var doi = ""
    var arxiv = ""
    var container = ""
    var volume = ""
    var issue = ""
    var pages = ""
    var publisher = ""
    var place = ""

    init() {}

    init(record: BookRecord) {
        let scholarly = record.scholarly
        kind = scholarly?.kind
        doi = scholarly?.doi ?? ""
        arxiv = scholarly?.arxiv ?? ""
        container = scholarly?.container ?? ""
        volume = scholarly?.volume ?? ""
        issue = scholarly?.issue ?? ""
        pages = scholarly?.pages ?? ""
        publisher = record.publisher ?? ""
        place = scholarly?.place ?? ""
    }

    /// Поля — в запись. То, чего здесь не правят (разобранные имена, редакторы, ссылка,
    /// ISSN), остаётся как было.
    func apply(to record: inout BookRecord) {
        var scholarly = record.scholarly ?? ScholarlyMetadata()
        scholarly.kind = kind
        scholarly.doi = doi
        scholarly.arxiv = arxiv
        scholarly.container = container
        scholarly.volume = volume
        scholarly.issue = issue
        scholarly.pages = pages
        scholarly.place = place
        record.scholarly = scholarly.cleaned
        let name = publisher.trimmingCharacters(in: .whitespacesAndNewlines)
        record.publisher = name.isEmpty ? nil : name
    }

    /// Сведения Crossref или arXiv — поверх пустых полей и тех, что они знают точно.
    mutating func fill(from work: ScholarlyWork) {
        let metadata = work.metadata
        kind = metadata.kind ?? kind
        doi = metadata.doi ?? doi
        arxiv = metadata.arxiv ?? arxiv
        container = metadata.container ?? container
        volume = metadata.volume ?? volume
        issue = metadata.issue ?? issue
        pages = metadata.pages ?? pages
        place = metadata.place ?? place
        publisher = work.publisher ?? publisher
    }

    var identifier: ScholarlyID? {
        ScholarlyID.parse(doi) ?? ScholarlyID.parse(arxiv.lowercased().hasPrefix("arxiv") ? arxiv : "arXiv:" + arxiv)
    }
}

/// Раздел «Публикация» в правке книги: тип работы, DOI, arXiv, журнал, том, выпуск,
/// страницы, издательство и город — для ссылок по ГОСТ, APA и BibTeX и экспорта.
struct ScholarlyMetadataSection: View {
    @Binding var draft: ScholarlyDraft
    let onWork: (ScholarlyWork) -> Void
    @State private var isFetching = false
    @State private var failure: String?

    var body: some View {
        Section {
            Picker("Тип", selection: $draft.kind) {
                Text("Не указан").tag(ScholarlyMetadata.Kind?.none)
                ForEach(ScholarlyMetadata.Kind.allCases) { Text($0.title).tag(Optional($0)) }
            }
            identifierFields
            TextField(containerPrompt, text: $draft.container, axis: .vertical)
            HStack {
                TextField("Том", text: $draft.volume)
                TextField("Выпуск", text: $draft.issue)
                TextField("Страницы", text: $draft.pages)
            }
            TextField("Издательство", text: $draft.publisher)
            TextField("Город", text: $draft.place)
            if draft.identifier != nil {
                Button {
                    fetch()
                } label: {
                    HStack {
                        Label("Заполнить по DOI или arXiv", systemImage: "arrow.down.doc")
                        if isFetching { Spacer(); ProgressView() }
                    }
                }
                .disabled(isFetching)
            }
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.footnote)
            }
        } header: {
            Text("Публикация")
        } footer: {
            Text("Для ссылок на источник по ГОСТ, APA и BibTeX и для экспорта списка литературы. Страницы — у статьи в журнале или главы в сборнике: «45–67».")
        }
    }

    private var identifierFields: some View {
        Group {
            TextField(text: $draft.doi, prompt: Text(verbatim: "10.1000/xyz123")) { Text(verbatim: "DOI") }
            TextField(text: $draft.arxiv, prompt: Text(verbatim: "2401.01234")) { Text(verbatim: "arXiv") }
        }
        .autocorrectionDisabled()
        .urlKeyboard()
    }

    private var containerPrompt: String {
        switch draft.kind {
        case .article?: String(localized: "Журнал")
        case .chapter?: String(localized: "Книга, в которой глава")
        case .proceedings?: String(localized: "Сборник или конференция")
        default: String(localized: "Журнал или сборник")
        }
    }

    private func fetch() {
        guard let id = draft.identifier else { return }
        isFetching = true
        failure = nil
        Task {
            do {
                let work = try await ScholarlyClient().work(for: id)
                draft.fill(from: work)
                onWork(work)
            } catch {
                failure = error.localizedDescription
            }
            isFetching = false
        }
    }
}

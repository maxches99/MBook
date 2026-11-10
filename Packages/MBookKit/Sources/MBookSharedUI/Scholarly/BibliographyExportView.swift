import MBookLibrary
import SwiftUI
#if os(macOS)
import AppKit
#endif

/// «Список литературы…» для полки, коллекции или выбранных книг (ADR-118): файл BibTeX
/// или RIS — для Zotero, Mendeley, JabRef, EndNote и LaTeX.
public struct BibliographyExportView: View {
    let records: [BookRecord]
    let name: String
    @State private var format = BibliographyExport.Format.bibtex
    @State private var file: URL?
    @State private var preview = ""
    @Environment(\.dismiss) private var dismiss

    public init(records: [BookRecord], name: String) {
        self.records = records
        self.name = name
    }

    private var eligible: [BookRecord] { records.filter(BibliographyExport.eligible) }

    public var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Формат", selection: $format) {
                        ForEach(BibliographyExport.Format.allCases) { Text(verbatim: $0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                } footer: {
                    Text(footer)
                }
                if !preview.isEmpty {
                    Section("Начало файла") {
                        Text(verbatim: preview)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .lineLimit(24)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Список литературы")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Закрыть") { dismiss() } }
                if let file {
                    ToolbarItem(placement: .confirmationAction) {
                        ShareLink(item: file) { Label("Поделиться", systemImage: "square.and.arrow.up") }
                    }
                    #if os(macOS)
                    ToolbarItem(placement: .primaryAction) {
                        Button("Сохранить…") { save(file) }
                    }
                    #endif
                }
            }
            .task(id: format) { prepare() }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 420)
        #endif
    }

    private var footer: String {
        let skipped = records.count - eligible.count
        let base = String(localized: "Книг в списке: \(eligible.count).")
        let note = skipped > 0 ? " " + String(localized: "Аудиокниги и комиксы не входят (\(skipped)).") : ""
        let hint = format == .bibtex
            ? String(localized: "BibTeX — для LaTeX, JabRef и Zotero.")
            : String(localized: "RIS — для Zotero, Mendeley и EndNote.")
        return base + note + " " + hint
    }

    private func prepare() {
        let records = eligible
        file = records.isEmpty ? nil : try? BibliographyExport.file(records, format: format, name: name)
        preview = BibliographyExport.text(Array(records.prefix(3)), format: format)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    #if os(macOS)
    private func save(_ file: URL) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = file.lastPathComponent
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let target = panel.url else { return }
        try? FileManager.default.removeItem(at: target)
        try? FileManager.default.copyItem(at: file, to: target)
    }
    #endif
}

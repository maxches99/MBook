import MBookDomain
import MBookLibrary
import MBookOPDS
import UniformTypeIdentifiers

/// Какие файлы предлагать в «Добавить книгу»: все форматы, которые читалка открывает.
public enum BookFileTypes {
    public static var importTypes: [UTType] {
        var types: [UTType] = [.epub, .pdf, .plainText, .html, .rtf, .zip, .xml]
        // Свои файлы MBook: книга с заметками, правила источников…
        types += MBookFileType.all.map { UTType(exportedAs: $0.typeIdentifier) }
        for ext in ["fb2", "fbz", "md", "markdown", "docx", "odt", "doc", "mobi", "azw", "azw3", "prc", "cbz", "cbr", "cb7", "cbt", "djvu", "djv"] {
            if let type = UTType(filenameExtension: ext), !types.contains(type) { types.append(type) }
        }
        // Аудиокниги: M4B, M4A, MP3 и папка с MP3 — одна книга.
        for type in [UTType.mpeg4Audio, .mp3, .audio, .folder] where !types.contains(type) { types.append(type) }
        for ext in ["m4b", "m4a", "aac"] {
            if let type = UTType(filenameExtension: ext), !types.contains(type) { types.append(type) }
        }
        return types + [.data]
    }

    public static func isBookFile(_ url: URL) -> Bool {
        if BookFormat.isBookFile(url) || MBookFileType.matching(fileExtension: url.pathExtension) != nil { return true }
        // Папка — если в ней звуковые файлы: это аудиокнига.
        guard url.hasDirectoryPath else { return false }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        return AudiobookSource.isAudiobook(url)
    }
}

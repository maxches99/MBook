import MBookDomain
import UniformTypeIdentifiers

/// Какие файлы предлагать в «Добавить книгу»: все форматы, которые читалка открывает.
public enum BookFileTypes {
    public static var importTypes: [UTType] {
        var types: [UTType] = [.epub, .pdf, .plainText, .html, .rtf, .zip, .xml]
        for ext in ["fb2", "fbz", "md", "markdown", "docx", "odt", "doc", "mobi", "azw", "azw3", "prc", "cbz", "cbr", "cb7", "cbt"] {
            if let type = UTType(filenameExtension: ext), !types.contains(type) { types.append(type) }
        }
        return types + [.data]
    }

    public static func isBookFile(_ url: URL) -> Bool { BookFormat.isBookFile(url) }
}

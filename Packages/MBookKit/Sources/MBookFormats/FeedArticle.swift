import Foundation
import MBookXML

extension Readability {
    /// Статья из готового текста записи ленты (`content:encoded`, Atom `content`): это
    /// уже кусок статьи, а не страница, поэтому без поиска «главного блока» — только
    /// разрешённые теги, абсолютные адреса и трекеры долой. Мало текста — nil.
    public static func article(
        fragment html: String, url: URL, title: String, author: String?, published: String?,
        siteName: String?, language: String?, excerpt: String? = nil
    ) -> WebArticle? {
        let root = WebPage.parse("<div>" + html + "</div>")
        guard let wrapper = root.firstDescendant(named: "div"),
              let cleaned = clean(wrapper) else { return nil }
        var content = MarkupElement(name: "div", children: paragraphs(cleaned.children).compactMap { child in
            switch child {
            case .text: child
            case .element(let inner): finalize(inner, base: url).map(MarkupContent.element)
            }
        })
        content = dropLeadingTitle(content, title: title)
        var images: [URL] = []
        for image in content.descendants(named: "img") {
            if let source = image["src"].flatMap(URL.init(string:)), !images.contains(source) { images.append(source) }
        }
        let article = WebArticle(
            url: url, title: title, author: author, published: published,
            siteName: siteName ?? url.host()?.replacingOccurrences(of: #"^www\."#, with: "", options: .regularExpression),
            language: language, excerpt: excerpt, content: content, images: images
        )
        return article.textLength >= 40 || !images.isEmpty ? article : nil
    }
}

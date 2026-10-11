import Foundation
import MBookDomain
import MBookXML

/// Озвучка EPUB 3 (Media Overlays, ADR-078): у глав манифеста — `media-overlay` со
/// ссылкой на SMIL, в SMIL — пары «кусок текста ↔ отрезок звука»:
/// `<par><text src="ch.xhtml#id"/><audio src="ch.mp3" clipBegin="…" clipEnd="…"/></par>`.
/// Распознавать речь не нужно — книга сама говорит, где что звучит.
public struct MediaOverlay: Sendable, Equatable {
    /// Одна фраза: место в тексте и отрезок звука.
    public struct Clip: Sendable, Hashable {
        /// Глава spine, в которой текст фразы.
        public var spine: Int
        /// `id` элемента в XHTML главы; nil — глава целиком.
        public var fragment: String?
        /// Путь аудиофайла в архиве.
        public var audio: String
        /// Секунды внутри аудиофайла.
        public var begin: Double
        /// nil — до конца файла (SMIL так разрешает).
        public var end: Double?

        public init(spine: Int, fragment: String?, audio: String, begin: Double, end: Double?) {
            self.spine = spine
            self.fragment = fragment
            self.audio = audio
            self.begin = begin
            self.end = end
        }
    }

    /// Фразы в порядке звучания: по spine, внутри главы — как в SMIL.
    public var clips: [Clip]
    /// `media:active-class` — класс, которым книга сама подсвечивает фразу. Подсветка у
    /// нас своя (как у чтения вслух), класс только запоминаем.
    public var activeClass: String?
    /// `media:duration` книги целиком, секунды — если издатель записал.
    public var duration: Double?

    public init(clips: [Clip], activeClass: String? = nil, duration: Double? = nil) {
        self.clips = clips
        self.activeClass = activeClass
        self.duration = duration
    }

    /// Аудиофайлы в порядке первого звучания — дорожки проигрывателя.
    public var audioFiles: [String] {
        var seen = Set<String>()
        return clips.compactMap { seen.insert($0.audio).inserted ? $0.audio : nil }
    }

    /// Длительность дорожки по SMIL: самый поздний конец фразы в файле. У фразы «до
    /// конца файла» конца нет — берётся её начало, остальное доскажет сам файл.
    public func knownDuration(of audio: String) -> Double {
        clips.reduce(0) { longest, clip in
            clip.audio == audio ? max(longest, clip.end ?? clip.begin) : longest
        }
    }
}

// MARK: - SMIL

/// Значения времени SMIL 3.0 (clock values) — как их пишут в Media Overlays:
/// `1:02:03.5` (полное), `02:03.5` (частичное), `12.3s`, `500ms`, `1.5min`, `2h`,
/// просто `12.3` (секунды) и `npt=12.3s` из старых DAISY-книг.
public enum SMILClock {
    public static func seconds(_ raw: String?) -> Double? {
        guard var value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        if value.lowercased().hasPrefix("npt=") { value = String(value.dropFirst(4)) }
        if value.contains(":") {
            let parts = value.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 2 || parts.count == 3 else { return nil }
            let numbers = parts.compactMap { Double($0) }.filter { $0 >= 0 }
            guard numbers.count == parts.count else { return nil }
            return numbers.reduce(0) { $0 * 60 + $1 }
        }
        let lower = value.lowercased()
        for (suffix, scale) in [("ms", 0.001), ("min", 60.0), ("h", 3600.0), ("s", 1.0)] where lower.hasSuffix(suffix) {
            guard let number = Double(lower.dropLast(suffix.count).trimmingCharacters(in: .whitespaces)), number >= 0 else { return nil }
            return number * scale
        }
        guard let number = Double(lower), number >= 0 else { return nil }
        return number
    }
}

/// Разбор одного SMIL-файла: фразы `<par>` в порядке документа, вложенные `<seq>`
/// раскрываются (у `<seq epub:textref>` своего звука нет — это рамка вокруг пар).
public enum SMILParser {
    /// Фраза до сопоставления с главами: путь XHTML в архиве и `id`.
    public struct Entry: Sendable, Hashable {
        public var textPath: String
        public var fragment: String?
        public var audio: String
        public var begin: Double
        public var end: Double?
    }

    /// `smilPath` — путь SMIL в архиве: ссылки в нём относительно его папки.
    public static func entries(in smil: MarkupElement, smilPath: String) -> [Entry] {
        let directory = (smilPath as NSString).deletingLastPathComponent
        guard let body = smil.firstDescendant(named: "body") else { return [] }
        var entries: [Entry] = []
        collect(body, directory: directory, into: &entries)
        return entries
    }

    private static func collect(_ element: MarkupElement, directory: String, into entries: inout [Entry]) {
        for child in element.elements {
            switch child.name {
            case "par":
                if let entry = entry(child, directory: directory) { entries.append(entry) }
            case "seq", "body":
                collect(child, directory: directory, into: &entries)
            default:
                continue
            }
        }
    }

    /// Пара без звука (только текст) или без текста — пропускается: подсвечивать
    /// нечего или нечего играть.
    private static func entry(_ par: MarkupElement, directory: String) -> Entry? {
        guard let text = par.firstChild(named: "text"), let textSource = text["src"], !textSource.isEmpty,
              let audio = par.firstChild(named: "audio"), let audioSource = audio["src"], !audioSource.isEmpty
        else { return nil }
        let begin = SMILClock.seconds(audio["clipbegin"]) ?? 0
        var end = SMILClock.seconds(audio["clipend"])
        if let value = end, value <= begin { end = nil }
        let parts = textSource.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let fragment = parts.count > 1 ? (String(parts[1]).removingPercentEncoding ?? String(parts[1])) : nil
        return Entry(
            textPath: EPUBPath.resolve(String(parts[0]), relativeTo: directory),
            fragment: fragment?.isEmpty == true ? nil : fragment,
            audio: EPUBPath.resolve(audioSource, relativeTo: directory),
            begin: begin,
            end: end
        )
    }
}

extension MediaOverlay {
    /// Озвучка книги по пакету: `media-overlay` у глав spine → SMIL → фразы. Фраза,
    /// текст которой в другом файле (бывает: один SMIL на несколько глав), уходит в
    /// свою главу. Аудиофайла нет в архиве — фраза выбрасывается.
    static func parse(package: EPUBPackage, hrefs: [String], archive: ZIPArchive) -> MediaOverlay? {
        let smilPaths = smilPaths(package: package, hrefs: hrefs)
        guard !smilPaths.isEmpty else { return nil }
        let spineByPath = Dictionary(hrefs.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        var bySpine: [Int: [Clip]] = [:]
        var parsed = Set<String>()
        for path in smilPaths.sorted(by: { $0.key < $1.key }).map(\.value) where parsed.insert(path).inserted {
            guard let data = try? archive.data(for: path) else { continue }
            let smil = XMLReader.parse(String(decoding: data, as: UTF8.self))
            for entry in SMILParser.entries(in: smil, smilPath: path) {
                guard let spine = spineByPath[entry.textPath] ?? spineByPath[entry.textPath.removingPercentEncoding ?? ""],
                      archive.contains(entry.audio) else { continue }
                bySpine[spine, default: []].append(Clip(spine: spine, fragment: entry.fragment, audio: entry.audio,
                                                        begin: entry.begin, end: entry.end))
            }
        }
        // Порядок звучания — порядок глав; внутри главы фразы остаются как в SMIL.
        let clips = bySpine.keys.sorted().flatMap { bySpine[$0] ?? [] }
        guard !clips.isEmpty else { return nil }
        let properties = EPUBMetadata.properties(package.metadataElement)
        let activeClass = properties.first { $0.name == "media:active-class" }?.value
        let duration = properties.first { $0.name == "media:duration" && $0.refines == nil }.flatMap { SMILClock.seconds($0.value) }
        return MediaOverlay(clips: clips, activeClass: activeClass?.isEmpty == false ? activeClass : nil, duration: duration)
    }

    /// spine → путь SMIL: у элемента манифеста главы `media-overlay="id-smil"`.
    static func smilPaths(package: EPUBPackage, hrefs: [String]) -> [Int: String] {
        var hrefToOverlay: [String: String] = [:]
        for item in package.root.firstChild(named: "manifest")?.children(named: "item") ?? [] {
            guard let href = item["href"], let overlayID = item["media-overlay"],
                  let smil = package.manifest[overlayID] else { continue }
            hrefToOverlay[EPUBPath.resolve(href, relativeTo: package.baseDirectory)] = smil.href
        }
        var result: [Int: String] = [:]
        for (index, href) in hrefs.enumerated() {
            if let smil = hrefToOverlay[href] { result[index] = smil }
        }
        return result
    }
}

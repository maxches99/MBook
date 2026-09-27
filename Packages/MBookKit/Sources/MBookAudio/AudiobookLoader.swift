@preconcurrency import AVFoundation
import Foundation
import MBookDomain

/// Метаданные и главы аудиокниги — из самих файлов, средствами AVFoundation:
/// у M4B главы — chapter metadata groups, у MP3 — кадры ID3 CHAP (их AVFoundation
/// отдаёт так же). Книга из нескольких файлов: файл — глава.
public enum AudiobookLoader {
    /// Что нашлось в одном файле. Главы — от начала этого файла.
    struct FileInfo: Sendable {
        var duration: Double
        var title: String?
        var album: String?
        var artist: String?
        var narrator: String?
        var artwork: Data?
        var chapters: [AudioChapter]
    }

    /// Разобрать файлы книги по порядку. `names` — как файлы будут называться в
    /// папке книги (по умолчанию — их имена), `fallbackTitle` — название, если в
    /// метаданных его нет (имя файла или папки).
    public static func load(files: [URL], names: [String]? = nil, fallbackTitle: String) async throws -> (AudiobookManifest, cover: Data?) {
        guard !files.isEmpty else { throw BookError.corrupted(String(localized: "в аудиокниге нет звуковых файлов")) }
        var infos: [FileInfo] = []
        for file in files { infos.append(try await inspect(file)) }
        let names = names ?? files.map(\.lastPathComponent)

        var tracks: [AudioTrack] = []
        var chapters: [AudioChapter] = []
        var start = 0.0
        for (index, info) in infos.enumerated() {
            tracks.append(AudioTrack(fileName: names[index], duration: info.duration))
            if files.count == 1, !info.chapters.isEmpty {
                chapters = info.chapters
            } else {
                let title = info.title?.nilIfBlank ?? files[index].deletingPathExtension().lastPathComponent
                chapters.append(AudioChapter(title: title, start: start, duration: info.duration))
            }
            start += info.duration
        }
        if chapters.isEmpty {
            chapters = [AudioChapter(title: fallbackTitle, start: 0, duration: start)]
        }

        let first = infos[0]
        // Одиночный файл называет книгу своим названием; у набора MP3 название —
        // это файл-глава, а книга — «альбом».
        let title = files.count == 1
            ? (first.title?.nilIfBlank ?? first.album?.nilIfBlank ?? fallbackTitle)
            : (first.album?.nilIfBlank ?? fallbackTitle)
        let authors = first.artist?.nilIfBlank.map(splitAuthors) ?? []
        let manifest = AudiobookManifest(
            title: title, authors: authors, narrator: first.narrator?.nilIfBlank, tracks: tracks, chapters: chapters
        )
        return (manifest, infos.lazy.compactMap(\.artwork).first)
    }

    /// Звуковые файлы папки (и вложенных папок) в естественном порядке:
    /// «2.mp3» раньше «10.mp3».
    public static func audioFiles(in directory: URL) -> [URL] {
        let keys: [URLResourceKey] = [.isRegularFileKey]
        guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: keys,
                                                              options: [.skipsHiddenFiles]) else { return [] }
        var files: [URL] = []
        for case let url as URL in enumerator where BookFormat.isAudioFile(url) {
            files.append(url)
        }
        let base = directory.standardizedFileURL.path
        return files.sorted {
            relative($0, to: base).localizedStandardCompare(relative($1, to: base)) == .orderedAscending
        }
    }

    /// Обложка, лежащая рядом с файлами: cover.jpg, folder.png и подобные.
    public static func folderCover(in directory: URL) -> Data? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        let images = names.filter { ["jpg", "jpeg", "png"].contains(($0 as NSString).pathExtension.lowercased()) }
        let preferred = images.first { name in
            let base = (name as NSString).deletingPathExtension.lowercased()
            return ["cover", "folder", "front", "обложка"].contains(base)
        } ?? images.first
        return preferred.flatMap { try? Data(contentsOf: directory.appendingPathComponent($0)) }
    }

    static func relative(_ url: URL, to base: String) -> String {
        let path = url.standardizedFileURL.path
        return path.hasPrefix(base) ? String(path.dropFirst(base.count)) : url.lastPathComponent
    }

    // MARK: - Один файл

    static func inspect(_ url: URL) async throws -> FileInfo {
        // Точная длительность: у MP3 с переменным битрейтом оценка по заголовку
        // врёт на минуты, а по ней считаются главы и доля прослушанного.
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let duration: CMTime
        do {
            duration = try await asset.load(.duration)
        } catch {
            throw BookError.corrupted(String(localized: "звуковой файл не читается: \(url.lastPathComponent)"))
        }
        let seconds = duration.seconds.isFinite ? duration.seconds : 0
        guard seconds > 0 else { throw BookError.corrupted(String(localized: "звуковой файл не читается: \(url.lastPathComponent)")) }

        let common = (try? await asset.load(.commonMetadata)) ?? []
        let all = (try? await asset.load(.metadata)) ?? []
        var info = FileInfo(duration: seconds, chapters: [])
        info.title = await string(common, key: .commonKeyTitle)
        info.album = await string(common, key: .commonKeyAlbumName)
        var artist = await string(common, key: .commonKeyArtist)
        if artist == nil { artist = await string(all, identifiers: [.iTunesMetadataAlbumArtist, .id3MetadataBand]) }
        if artist == nil { artist = await string(common, key: .commonKeyCreator) }
        info.artist = artist
        info.narrator = await string(all, identifiers: [
            .iTunesMetadataComposer, .id3MetadataComposer, .quickTimeMetadataComposer, .quickTimeUserDataComposer,
        ])
        if let artwork = AVMetadataItem.metadataItems(from: common, filteredByIdentifier: .commonIdentifierArtwork).first {
            info.artwork = try? await artwork.load(.dataValue)
        }
        info.chapters = await chapters(of: asset, duration: seconds)
        return info
    }

    static func chapters(of asset: AVURLAsset, duration: Double) async -> [AudioChapter] {
        let locales = (try? await asset.load(.availableChapterLocales)) ?? []
        guard !locales.isEmpty else { return [] }
        var groups = (try? await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: Locale.preferredLanguages)) ?? []
        if groups.isEmpty, let locale = locales.first {
            groups = (try? await asset.loadChapterMetadataGroups(withTitleLocale: locale, containingItemsWithCommonKeys: [.commonKeyTitle])) ?? []
        }
        var result: [AudioChapter] = []
        for (index, group) in groups.enumerated() {
            let start = group.timeRange.start.seconds
            var length = group.timeRange.duration.seconds
            guard start.isFinite else { continue }
            if !length.isFinite || length <= 0 { length = max(duration - start, 0) }
            let title = await string(group.items, key: .commonKeyTitle) ?? String(localized: "Глава \(index + 1)")
            result.append(AudioChapter(title: title, start: start, duration: length))
        }
        return result.sorted { $0.start < $1.start }
    }

    private static func string(_ items: [AVMetadataItem], key: AVMetadataKey) async -> String? {
        for item in AVMetadataItem.metadataItems(from: items, withKey: key, keySpace: .common) {
            if let value = try? await item.load(.stringValue), let text = value.nilIfBlank { return text }
        }
        return nil
    }

    private static func string(_ items: [AVMetadataItem], identifiers: [AVMetadataIdentifier]) async -> String? {
        for identifier in identifiers {
            for item in AVMetadataItem.metadataItems(from: items, filteredByIdentifier: identifier) {
                if let value = try? await item.load(.stringValue), let text = value.nilIfBlank { return text }
            }
        }
        return nil
    }

    /// «Толстой, Лев; Чехов» и «А & Б» — несколько авторов.
    static func splitAuthors(_ line: String) -> [String] {
        line.components(separatedBy: CharacterSet(charactersIn: ";/&"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}

extension String {
    var nilIfBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

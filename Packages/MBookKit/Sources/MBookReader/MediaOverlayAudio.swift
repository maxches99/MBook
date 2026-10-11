import Foundation
import MBookFormatEPUB

/// Звук озвучки EPUB (ADR-078): AVPlayer играет файлы, а не куски архива, поэтому
/// аудиофайл главы извлекается из ZIP во временную папку — по одному, когда
/// понадобился, и следующие по порядку заранее. Книга целиком не распаковывается
/// (ADR-009); закончили слушать — папка удаляется.
@MainActor
final class MediaOverlayAudio {
    let paths: [String]
    let directory: URL
    /// Файлы по порядку дорожек — куда ляжет каждый, даже если ещё не извлечён.
    let urls: [URL]
    /// Дорожка готова — проигрыватель ставит её в очередь.
    var onReady: ((Int) -> Void)?

    private let document: EPUBDocument
    private var ready = Set<Int>()
    private var running: [Int: Task<Bool, Never>] = [:]
    private var prefetching: Task<Void, Never>?

    init(document: EPUBDocument, paths: [String], key: String) {
        self.document = document
        self.paths = paths
        let root = Self.root
        let directory = root.appendingPathComponent(key, isDirectory: true)
        self.directory = directory
        // Прошлые книги могли остаться после закрытого на ходу приложения.
        for old in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        where old.lastPathComponent != key {
            try? FileManager.default.removeItem(at: old)
        }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Расширение оставляем: по нему AVFoundation узнаёт MP3, M4A и прочее.
        urls = paths.enumerated().map { index, path in
            let ext = (path as NSString).pathExtension
            return directory.appendingPathComponent(ext.isEmpty ? "\(index)" : "\(index).\(ext)")
        }
        for (index, url) in urls.enumerated() where FileManager.default.fileExists(atPath: url.path) {
            ready.insert(index)
        }
    }

    static var root: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("MediaOverlay", isDirectory: true)
    }

    func isReady(_ index: Int) -> Bool { ready.contains(index) }

    /// Извлечь дорожку, если её ещё нет. `false` — файла в архиве не прочесть.
    @discardableResult
    func prepare(_ index: Int) async -> Bool {
        guard paths.indices.contains(index) else { return false }
        if ready.contains(index) { return true }
        if let task = running[index] { return await task.value }
        let document = document
        let path = paths[index]
        let url = urls[index]
        let task = Task.detached(priority: .userInitiated) { () -> Bool in
            (try? document.extractFile(path, to: url)) != nil
        }
        running[index] = task
        let ok = await task.value
        running[index] = nil
        if ok {
            ready.insert(index)
            onReady?(index)
        }
        return ok
    }

    /// Следующие дорожки по порядку — в фоне, чтобы глава за главой играли без паузы.
    func prefetch(from index: Int) {
        prefetching?.cancel()
        prefetching = Task { [weak self] in
            guard let count = self?.paths.count else { return }
            for next in index..<count {
                guard !Task.isCancelled, let self else { return }
                await self.prepare(next)
            }
        }
    }

    /// Звук больше не нужен: фоновое извлечение — стоп, временные файлы — прочь.
    func discard() {
        prefetching?.cancel()
        for task in running.values { task.cancel() }
        running.removeAll()
        try? FileManager.default.removeItem(at: directory)
    }
}

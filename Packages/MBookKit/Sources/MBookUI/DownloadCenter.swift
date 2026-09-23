#if canImport(UIKit)
import Foundation
import MBookLibrary
import MBookOPDS
import Observation

/// Очередь загрузок из каталогов: не больше двух одновременно, скачанное сразу
/// импортируется в библиотеку (дубликат по SHA-256 не создаётся — ROADMAP M5).
@MainActor
@Observable
final class DownloadCenter {
    enum State: Equatable {
        case queued
        case downloading(Double)
        case importing
        case done(UUID)
        case failed(String)

        var isActive: Bool {
            switch self {
            case .queued, .downloading, .importing: true
            default: false
            }
        }
    }

    private struct Job {
        let url: URL
        let client: OPDSClient
    }

    private(set) var states: [URL: State] = [:]
    private var queue: [Job] = []
    private var running = 0
    private let limit = 2
    let store: LibraryStore
    /// Библиотека изменилась — полке пора обновиться.
    var onImported: (() -> Void)?

    init(store: LibraryStore) {
        self.store = store
    }

    var activeCount: Int { states.values.filter(\.isActive).count }

    func state(for url: URL) -> State? { states[url] }

    func enqueue(_ url: URL, client: OPDSClient) {
        if let state = states[url], state.isActive { return }
        if case .done? = states[url] { return }
        states[url] = .queued
        queue.append(Job(url: url, client: client))
        pump()
    }

    func retry(_ url: URL, client: OPDSClient) {
        states[url] = nil
        enqueue(url, client: client)
    }

    private func pump() {
        while running < limit, !queue.isEmpty {
            let job = queue.removeFirst()
            running += 1
            Task { await run(job) }
        }
    }

    private func run(_ job: Job) async {
        defer {
            running -= 1
            pump()
        }
        states[job.url] = .downloading(0)
        do {
            let url = job.url
            let file = try await job.client.download(url) { [weak self] fraction in
                Task { @MainActor in
                    guard case .downloading? = self?.states[url] else { return }
                    self?.states[url] = .downloading(fraction)
                }
            }
            states[url] = .importing
            defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
            let result = try await store.importBook(from: file)
            switch result {
            case .imported(let record), .duplicate(let record):
                states[url] = .done(record.id)
            }
            onImported?()
        } catch {
            states[job.url] = .failed(error.localizedDescription)
        }
    }
}
#endif

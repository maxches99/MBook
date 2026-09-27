import MBookLibrary
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// «Поделиться → MBook»: ссылка из Safari или файл книги из «Файлов» и почты
/// ложатся во входящие общего контейнера. Приложение заберёт их, когда его
/// откроют, — расширению не дают ни времени, ни памяти на разбор книги.
final class ShareViewController: UIViewController {
    private let status = ShareStatus()

    override func viewDidLoad() {
        super.viewDidLoad()
        let host = UIHostingController(rootView: ShareCard(status: status) { [weak self] in self?.finish() })
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.view.backgroundColor = .clear
        view.addSubview(host.view)
        host.didMove(toParent: self)
        Task { await collect() }
    }

    private func collect() async {
        guard SharedInbox.directory != nil else {
            status.state = .failed(String(localized: "Расширению недоступна общая папка с приложением (App Group). Нужна сборка с подписью."))
            return
        }
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        var added = 0
        for provider in providers {
            do {
                if try await addFile(from: provider) {
                    added += 1
                } else if try await addLink(from: provider) {
                    added += 1
                }
            } catch {
                status.state = .failed(error.localizedDescription)
                return
            }
        }
        status.state = added > 0 ? .added(added) : .failed(String(localized: "Здесь нет ни ссылки, ни файла книги."))
        if added > 0 {
            try? await Task.sleep(for: .seconds(1.4))
            finish()
        }
    }

    /// Файл книги: копируем, пока система держит его для нас.
    private func addFile(from provider: NSItemProvider) async throws -> Bool {
        let bookTypes = ["org.idpf.epub-container", "ru.gribuser.fictionbook2", UTType.zip.identifier, UTType.xml.identifier]
        guard let type = provider.registeredTypeIdentifiers.first(where: { id in
            bookTypes.contains(id) || (UTType(id)?.conforms(to: .data) == true && !(UTType(id)?.conforms(to: .url) ?? false)
                && ["epub", "fb2", "fbz", "zip"].contains(UTType(id)?.preferredFilenameExtension ?? ""))
        }) else { return false }
        return try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                if let error { continuation.resume(throwing: error); return }
                guard let url else { continuation.resume(returning: false); return }
                do {
                    try SharedInbox.add(file: url)
                    continuation.resume(returning: true)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Ссылка: страница книги или прямая ссылка на файл — разберётся приложение.
    private func addLink(from provider: NSItemProvider) async throws -> Bool {
        guard provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) else { return false }
        let item = try await provider.loadItem(forTypeIdentifier: UTType.url.identifier)
        guard let url = item as? URL ?? (item as? Data).flatMap({ URL(dataRepresentation: $0, relativeTo: nil) }) else { return false }
        if url.isFileURL {
            try SharedInbox.add(file: url)
        } else {
            try SharedInbox.add(link: url)
        }
        return true
    }

    private func finish() {
        extensionContext?.completeRequest(returningItems: nil)
    }
}

@MainActor
@Observable
final class ShareStatus {
    enum State: Equatable {
        case working
        case added(Int)
        case failed(String)
    }

    var state = State.working
}

struct ShareCard: View {
    let status: ShareStatus
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            switch status.state {
            case .working:
                ProgressView()
                Text("Добавляю в MBook…")
            case .added(let count):
                Image(systemName: "checkmark.circle.fill").font(.system(size: 40)).foregroundStyle(.green)
                Text(count == 1 ? String(localized: "Добавлено в MBook") : String(localized: "Добавлено в MBook: \(count)")).font(.headline)
                Text("Книга или статья появится на полке, когда вы откроете приложение.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            case .failed(let message):
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 36)).foregroundStyle(.orange)
                Text(message).multilineTextAlignment(.center)
                Button("Закрыть", action: onClose).buttonStyle(.borderedProminent)
            }
        }
        .padding(28)
        .frame(maxWidth: 320)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

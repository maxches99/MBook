import MBookLibrary
import MBookOPDS
import MBookSharedUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// «Поделиться → MBook»: ссылка из Safari, файл книги, книга с заметками
/// (`.mbookshare`) или правила источников (`.mbookrules`) из «Файлов», почты и
/// мессенджеров ложатся во входящие общего контейнера. Приложение заберёт их, когда его
/// откроют, — расширению не дают ни времени, ни памяти на разбор книги.
final class ShareViewController: UIViewController {
    private let status = ShareStatus()

    override func viewDidLoad() {
        super.viewDidLoad()
        let host = UIHostingController(rootView: ShareCard(
            status: status,
            onChoose: { [weak self] wish in self?.store(wish: wish) },
            onClose: { [weak self] in self?.finish() }
        ))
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
                } else if let url = try await link(from: provider) {
                    if url.isFileURL {
                        try SharedInbox.add(file: url)
                        added += 1
                    } else {
                        links.append(url)
                    }
                }
            } catch {
                status.state = .failed(error.localizedDescription)
                return
            }
        }
        // Ссылка: скачать на полку или только запомнить — спрашиваем.
        if !links.isEmpty {
            filesAdded = added
            status.state = .choose
            return
        }
        // Пришли только правила — карточка про них: что в файле и что дальше.
        if added > 0, rules.count == added {
            status.state = .rules(rules)
        } else {
            status.state = added > 0 ? .added(added, wish: false) : .failed(String(localized: "Здесь нет ни ссылки, ни файла книги."))
        }
        if added > 0 {
            try? await Task.sleep(for: .seconds(1.4))
            finish()
        }
    }

    private var links: [URL] = []
    private var filesAdded = 0
    /// Строки карточки о присланных правилах — по одной на файл.
    private var rules: [String] = []

    /// Выбор на карточке: на полку (как раньше) или в «Хочу прочитать».
    private func store(wish: Bool) {
        do {
            for url in links {
                if wish { try SharedInbox.add(wish: url) } else { try SharedInbox.add(link: url) }
            }
        } catch {
            status.state = .failed(error.localizedDescription)
            return
        }
        status.state = .added(filesAdded + links.count, wish: wish)
        Task {
            try? await Task.sleep(for: .seconds(1.4))
            finish()
        }
    }

    /// Файл книги, книги с заметками или правил: копируем, пока система держит
    /// его для нас. Свои типы MBook узнаются и по имени (ShareIntake).
    private func addFile(from provider: NSItemProvider) async throws -> Bool {
        let name = provider.suggestedName
        guard let match = ShareIntake.type(among: provider.registeredTypeIdentifiers, suggestedName: name) else { return false }
        let kind = match.kind
        let (added, summary): (Bool, String?) = try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: match.identifier) { url, error in
                if let error { continuation.resume(throwing: error); return }
                guard let url else { continuation.resume(returning: (false, nil)); return }
                do {
                    // Правила разбираются сразу: не правила — честная ошибка здесь, а не в приложении.
                    var summary: String?
                    if kind == .rules {
                        let package = try RuleSourcePackage.parse(Data(contentsOf: url))
                        summary = ShareIntake.rulesSummary(package, fileName: name ?? url.lastPathComponent)
                    }
                    try SharedInbox.add(shared: url, kind: kind, suggestedName: name)
                    continuation.resume(returning: (true, summary))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        if let summary { rules.append(summary) }
        return added
    }

    /// Ссылка: страница книги или прямая ссылка на файл — разберётся приложение.
    private func link(from provider: NSItemProvider) async throws -> URL? {
        guard provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) else { return nil }
        let item = try await provider.loadItem(forTypeIdentifier: UTType.url.identifier)
        return item as? URL ?? (item as? Data).flatMap({ URL(dataRepresentation: $0, relativeTo: nil) })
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
        /// Пришла ссылка: скачать на полку или в «Хочу прочитать».
        case choose
        case added(Int, wish: Bool)
        /// Пришли правила источников: добавятся в приложении после предпросмотра.
        case rules([String])
        case failed(String)
    }

    var state = State.working
}

struct ShareCard: View {
    let status: ShareStatus
    let onChoose: (_ wish: Bool) -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            switch status.state {
            case .working:
                ProgressView()
                Text("Добавляю в MBook…")
            case .choose:
                Image(systemName: "link").font(.system(size: 34)).foregroundStyle(Color.accentColor)
                Text("Что сделать со ссылкой?").font(.headline)
                Button { onChoose(false) } label: {
                    Label("На полку", systemImage: "books.vertical").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                Button { onChoose(true) } label: {
                    Label("Хочу прочитать", systemImage: "bookmark").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                Text("«На полку» — скачать книгу или сохранить статью. «Хочу прочитать» — только запомнить: название и автор возьмутся со страницы.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button("Отмена", role: .cancel, action: onClose).font(.footnote)
            case .added(let count, let wish):
                Image(systemName: "checkmark.circle.fill").font(.system(size: 40)).foregroundStyle(.green)
                Text(count == 1 ? String(localized: "Добавлено в MBook") : String(localized: "Добавлено в MBook: \(count)")).font(.headline)
                Text(wish
                     ? String(localized: "Книга появится в «Хочу прочитать», когда вы откроете приложение.")
                     : String(localized: "Книга или статья появится на полке, когда вы откроете приложение."))
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            case .rules(let lines):
                Image(systemName: "puzzlepiece.extension.fill").font(.system(size: 36)).foregroundStyle(Color.accentColor)
                Text("Отправлено в MBook").font(.headline)
                ForEach(lines, id: \.self) { line in
                    Text(line).font(.footnote).multilineTextAlignment(.center)
                }
                Text("Откройте MBook: правила покажутся для проверки и добавятся только после подтверждения.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button("Готово", action: onClose).buttonStyle(.borderedProminent)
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

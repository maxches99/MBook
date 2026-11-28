import MBookOPDS
import SwiftUI

/// Что сейчас качается: книги из каталогов и главы источников комиксов.
/// Экран можно закрыть — загрузки идут дальше, книги сами лягут на полку.
public struct DownloadsListView: View {
    let downloads: DownloadCenter
    @Environment(\.dismiss) private var dismiss

    public init(downloads: DownloadCenter) {
        self.downloads = downloads
    }

    public var body: some View {
        NavigationStack {
            List {
                let books = downloads.bookJobs
                if !books.isEmpty {
                    Section("Книги из каталогов") {
                        ForEach(books, id: \.url) { job in
                            row(title: job.title, subtitle: nil, state: job.state)
                                .swipeActions {
                                    if job.state.isActive {
                                        Button(role: .destructive) { downloads.cancel(job.url) } label: {
                                            Label("Отменить", systemImage: "xmark")
                                        }
                                    } else {
                                        Button { downloads.retry(job.url) } label: {
                                            Label("Повторить", systemImage: "arrow.clockwise")
                                        }
                                    }
                                }
                        }
                    }
                }
                let chapters = downloads.chapterOrder.compactMap { url in
                    downloads.chapterJobs[url].flatMap { job in downloads.chapterState(for: url).map { (url, job, $0) } }
                }
                if !chapters.isEmpty {
                    Section {
                        ForEach(chapters, id: \.0) { url, job, state in
                            row(title: job.chapter.title, subtitle: job.series.title, state: state)
                                .swipeActions {
                                    if state.isActive {
                                        Button(role: .destructive) { downloads.cancelChapter(url) } label: {
                                            Label("Отменить", systemImage: "xmark")
                                        }
                                    } else if case .failed = state {
                                        Button { downloads.retryChapter(url) } label: {
                                            Label("Повторить", systemImage: "arrow.clockwise")
                                        }
                                    }
                                }
                        }
                    } header: {
                        Text("Главы комиксов")
                    } footer: {
                        Text("Главы качаются, пока приложение открыто, — можно читать. Если свернуть его, текущая глава докачается, а остальные продолжатся, когда вы вернётесь.")
                    }
                }
                if books.isEmpty && chapters.isEmpty {
                    Text("Сейчас ничего не качается.").foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Загрузки")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button { downloads.clearFinishedChapters() } label: {
                            Label("Убрать завершённые", systemImage: "checkmark.circle")
                        }
                        Button(role: .destructive) { downloads.cancelChapters() } label: {
                            Label("Остановить главы", systemImage: "stop.circle")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("Ещё")
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 360)
        #endif
    }

    private func row(title: String, subtitle: String?, state: DownloadCenter.State) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).lineLimit(2)
                if let subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                if case .failed(let message) = state {
                    Text(message).font(.caption).foregroundStyle(.orange).lineLimit(3)
                }
            }
            Spacer()
            RuleChapterDownloadMark(state: state)
        }
    }
}

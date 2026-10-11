import MBookWatchLink
import SwiftUI

/// MBook на часах (ADR-093): пульт аудиокниги и чтения вслух на iPhone, цель дня,
/// слово и цитата дня. Страницы листаются колёсиком сверху вниз.
@main
struct MBookWatchApp: App {
    @State private var store = WatchStore()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(store)
                .task { store.activate() }
        }
    }
}

enum WatchPage: Hashable {
    case playing, reading, word, quote
}

struct RootView: View {
    @Environment(WatchStore.self) private var store
    @State private var page: WatchPage = .reading

    var body: some View {
        NavigationStack {
            TabView(selection: $page) {
                NowPlayingView().tag(WatchPage.playing)
                ReadingView().tag(WatchPage.reading)
                WordView().tag(WatchPage.word)
                QuoteView().tag(WatchPage.quote)
            }
            .tabViewStyle(.verticalPage)
        }
        .overlay(alignment: .top) {
            if let notice = store.notice {
                Label(notice, systemImage: "iphone.slash")
                    .font(.footnote)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.red.opacity(0.85), in: Capsule())
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut, value: store.notice)
        // Что-то играет — открываемся на пульте; нажали виджет — на его странице.
        .onAppear { if store.snapshot.playback != nil { page = .playing } }
        .onChange(of: store.snapshot.playback?.bookID) { _, id in if id != nil, page == .reading { page = .playing } }
        .onOpenURL { url in
            switch url.host() {
            case "word": page = .word
            case "goal", "book": page = .reading
            case "playing": page = .playing
            default: break
            }
        }
    }
}

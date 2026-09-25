import ImageIO
import SwiftUI

/// Карточка с цитатой — картинкой, чтобы поделиться: в мессенджере, в сторис.
public struct QuoteCard: View {
    public enum Style: String, CaseIterable, Identifiable, Sendable {
        case paper, sepia, night

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .paper: String(localized: "Бумага")
            case .sepia: String(localized: "Сепия")
            case .night: String(localized: "Ночь")
            }
        }

        var background: Color {
            switch self {
            case .paper: Color(red: 0.99, green: 0.98, blue: 0.96)
            case .sepia: Color(red: 0.96, green: 0.91, blue: 0.80)
            case .night: Color(red: 0.10, green: 0.11, blue: 0.13)
            }
        }

        var ink: Color {
            switch self {
            case .paper: Color(red: 0.12, green: 0.12, blue: 0.13)
            case .sepia: Color(red: 0.25, green: 0.18, blue: 0.10)
            case .night: Color(red: 0.90, green: 0.89, blue: 0.86)
            }
        }

        var accent: Color {
            switch self {
            case .paper: Color(red: 0.75, green: 0.35, blue: 0.20)
            case .sepia: Color(red: 0.55, green: 0.30, blue: 0.10)
            case .night: Color(red: 0.95, green: 0.70, blue: 0.35)
            }
        }
    }

    public enum Shape: String, CaseIterable, Identifiable, Sendable {
        case square, story

        public var id: String { rawValue }
        public var title: String { self == .square ? String(localized: "Квадрат") : String(localized: "Сторис") }
        /// Размер в точках; картинка рендерится втрое крупнее.
        public var size: CGSize { self == .square ? CGSize(width: 360, height: 360) : CGSize(width: 360, height: 640) }
    }

    let text: String
    let title: String
    let author: String
    let fontFamily: String
    let style: Style
    let shape: Shape

    public init(text: String, title: String, author: String, fontFamily: String, style: Style, shape: Shape) {
        self.text = text
        self.title = title
        self.author = author
        self.fontFamily = fontFamily
        self.style = style
        self.shape = shape
    }

    /// Длинная цитата — мельче: карточка не должна обрезать текст.
    private var fontSize: CGFloat {
        let length = CGFloat(text.count)
        let area = shape.size.width * shape.size.height
        return min(26, max(11, sqrt(area / max(length, 1)) * 0.52))
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("«")
                .font(.custom(fontFamily, size: 64))
                .foregroundStyle(style.accent)
                .frame(height: 44, alignment: .top)
            Spacer(minLength: 8)
            Text(text)
                .font(.custom(fontFamily, size: fontSize))
                .lineSpacing(fontSize * 0.25)
                .foregroundStyle(style.ink)
                .minimumScaleFactor(0.5)
                .fixedSize(horizontal: false, vertical: shape == .story)
            Spacer(minLength: 16)
            Rectangle().fill(style.accent).frame(width: 36, height: 2)
                .padding(.bottom, 10)
            Text(title)
                .font(.custom(fontFamily, size: 13).weight(.semibold))
                .foregroundStyle(style.ink)
                .lineLimit(2)
            if !author.isEmpty {
                Text(author)
                    .font(.custom(fontFamily, size: 12))
                    .foregroundStyle(style.ink.opacity(0.7))
                    .lineLimit(1)
            }
        }
        .padding(30)
        .frame(width: shape.size.width, height: shape.size.height, alignment: .topLeading)
        .background(style.background)
    }

    /// PNG втрое крупнее размера в точках — чётко на любом экране.
    @MainActor
    public func png() -> Data? {
        let renderer = ImageRenderer(content: self)
        renderer.scale = 3
        guard let image = renderer.cgImage else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}

/// Лист «Карточка цитаты»: стиль, форма, поделиться.
public struct QuoteCardSheet: View {
    let text: String
    let title: String
    let author: String
    let fontFamily: String
    @State private var style = QuoteCard.Style.paper
    @State private var shape = QuoteCard.Shape.square
    @State private var file: URL?
    @Environment(\.dismiss) private var dismiss

    public init(text: String, title: String, author: String, fontFamily: String) {
        self.text = text
        self.title = title
        self.author = author
        self.fontFamily = fontFamily
    }

    private var card: QuoteCard {
        QuoteCard(text: text, title: title, author: author, fontFamily: fontFamily, style: style, shape: shape)
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                card
                    .scaleEffect(shape == .story ? 0.62 : 0.9)
                    .frame(width: shape.size.width * (shape == .story ? 0.62 : 0.9),
                           height: shape.size.height * (shape == .story ? 0.62 : 0.9))
                    .shadow(color: .black.opacity(0.15), radius: 10, y: 4)
                Picker("Стиль", selection: $style) {
                    ForEach(QuoteCard.Style.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                Picker("Форма", selection: $shape) {
                    ForEach(QuoteCard.Shape.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                if let file {
                    ShareLink(item: file) { Label("Поделиться", systemImage: "square.and.arrow.up") }
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding(20)
            .navigationTitle("Карточка цитаты")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Готово") { dismiss() } }
            }
            .task(id: "\(style.rawValue)|\(shape.rawValue)") { render() }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 640)
        #endif
    }

    /// Картинка — файлом во временной папке: так её примут и «Сохранить
    /// изображение», и мессенджеры, и Finder.
    private func render() {
        guard let data = card.png() else { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(String(localized: "Цитата — \(title.prefix(40)).png"))
        try? data.write(to: url, options: .atomic)
        file = url
    }
}

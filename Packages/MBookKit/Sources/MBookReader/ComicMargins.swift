import CoreGraphics
import Foundation

/// Поля страницы комикса, найденные для обрезки (ADR-076). `crop` — что показывать,
/// в долях картинки (начало — левый верхний угол); nil — обрезать нечего или нельзя.
public struct PageMargins: Codable, Sendable, Equatable {
    public var crop: CGRect?

    public init(crop: CGRect?) {
        self.crop = crop
    }
}

/// Поиск однотонных полей по краям страницы: белая бумага скана, чёрная рамка цифрового
/// издания. Страница уменьшается до `maxSide` и переводится в серое (как у поиска кадров);
/// с каждого края внутрь идут строки (столбцы), пока они «пустые»: отличаются от цвета
/// края не больше чем на `tolerance` уровней — кроме доли `noise` (пыль, артефакты JPEG).
///
/// Поле не обрезается, если оно уже `minMargin` стороны (не стоит дёргать страницу ради
/// пары точек). Страница не обрезается вовсе, если поле нашлось только с одной стороны
/// (белое небо у верхнего края — это рисунок, а не поле) или обрезка съела бы больше
/// `maxCroppedArea` площади (почти пустая страница с маленькой картинкой).
public enum MarginDetector {
    public struct Options: Sendable {
        /// Длинная сторона картинки для разбора, пиксели.
        public var maxSide = 400
        /// Пиксель ещё «поле», если отличается от цвета края не больше чем на столько уровней.
        public var tolerance = 36
        /// Строка поля может содержать столько «чернил» (доля длины): пыль, JPEG, номер страницы.
        public var noise = 0.03
        /// Поле уже этой доли стороны не обрезается.
        public var minMargin = 0.015
        /// Не больше этой доли площади уходит в обрезку — иначе «поле» скорее часть рисунка.
        public var maxCroppedArea = 0.4
        /// Цвет края — поле, если он светлее (бумага) или темнее (чёрная рамка) этого.
        public var lightLevel = 190
        public var darkLevel = 60
        /// Запас внутрь поля, доля стороны: рамка кадра и край рисунка не срезаются.
        public var padding = 0.004

        public init() {}
    }

    /// Поля страницы из файла картинки. nil — картинку не прочитать.
    public static func detect(data: Data, options: Options = Options()) -> PageMargins? {
        autoreleasepool {
            guard let image = PanelDetector.gray(from: data, maxSide: options.maxSide) else { return nil }
            return PageMargins(crop: detect(image, options: options))
        }
    }

    /// Прямоугольник без полей (доли картинки); nil — показывать страницу целиком.
    public static func detect(_ image: GrayImage, options: Options = Options()) -> CGRect? {
        guard image.width >= 16, image.height >= 16 else { return nil }
        let width = image.width, height = image.height
        let minX = Int((Double(width) * options.minMargin).rounded(.up))
        let minY = Int((Double(height) * options.minMargin).rounded(.up))
        var top = margin(image, edge: .top, options: options)
        var bottom = margin(image, edge: .bottom, options: options)
        var left = margin(image, edge: .left, options: options)
        var right = margin(image, edge: .right, options: options)
        if top < minY { top = 0 }
        if bottom < minY { bottom = 0 }
        if left < minX { left = 0 }
        if right < minX { right = 0 }
        // Поле с одной стороны — скорее часть рисунка (небо, снег), чем поле скана.
        guard [top, bottom, left, right].filter({ $0 > 0 }).count >= 2 else { return nil }
        let padX = Int((Double(width) * options.padding).rounded())
        let padY = Int((Double(height) * options.padding).rounded())
        let x0 = left > 0 ? max(0, left - padX) : 0
        let y0 = top > 0 ? max(0, top - padY) : 0
        let x1 = right > 0 ? min(width, width - right + padX) : width
        let y1 = bottom > 0 ? min(height, height - bottom + padY) : height
        guard x1 > x0, y1 > y0 else { return nil }
        let kept = Double((x1 - x0) * (y1 - y0)) / Double(width * height)
        guard 1 - kept <= options.maxCroppedArea else { return nil }
        return CGRect(x: Double(x0) / Double(width), y: Double(y0) / Double(height),
                      width: Double(x1 - x0) / Double(width), height: Double(y1 - y0) / Double(height))
    }

    enum Edge { case top, bottom, left, right }

    /// Ширина поля у края в пикселях: сколько строк (столбцов) подряд от края — цвета края.
    static func margin(_ image: GrayImage, edge: Edge, options: Options) -> Int {
        let horizontal = edge == .top || edge == .bottom
        let lines = horizontal ? image.height : image.width
        let length = horizontal ? image.width : image.height
        func value(line: Int, at position: Int) -> UInt8 {
            switch edge {
            case .top: image[position, line]
            case .bottom: image[position, image.height - 1 - line]
            case .left: image[line, position]
            case .right: image[image.width - 1 - line, position]
            }
        }
        // Цвет края — медиана самой крайней линии: бумага или рамка, иначе поля нет.
        var histogram = [Int](repeating: 0, count: 256)
        for position in 0..<length { histogram[Int(value(line: 0, at: position))] += 1 }
        var seen = 0, background = 0
        for (level, count) in histogram.enumerated() {
            seen += count
            if seen * 2 >= length { background = level; break }
        }
        guard background >= options.lightLevel || background <= options.darkLevel else { return 0 }
        let allowed = Int(Double(length) * options.noise)
        // Дальше половины стороны поле не бывает: там уже рисунок.
        let limit = lines / 2
        for line in 0..<limit {
            var ink = 0
            for position in 0..<length where abs(Int(value(line: line, at: position)) - background) > options.tolerance {
                ink += 1
                if ink > allowed { return line }
            }
        }
        return limit
    }
}

/// Что показывать от картинки страницы: обрезка полей и половина разворота — доли картинки.
public enum ComicCrop {
    /// Кадр (доли всей страницы) в долях обрезанной: для приближения по кадрам на
    /// странице без полей. Выходящее за обрезку прижимается к её краю.
    public static func map(_ panel: CGRect, into crop: CGRect?) -> CGRect {
        guard let crop, crop.width > 0, crop.height > 0 else { return panel }
        let clipped = panel.intersection(crop)
        let source = clipped.isNull || clipped.isEmpty ? panel : clipped
        return CGRect(x: (source.minX - crop.minX) / crop.width, y: (source.minY - crop.minY) / crop.height,
                      width: source.width / crop.width, height: source.height / crop.height)
    }

    /// Прямоугольник в пикселях картинки размером `size` для доли `rect` — для `CGImage.cropping`.
    public static func pixels(_ rect: CGRect, in size: CGSize) -> CGRect {
        CGRect(x: (rect.minX * size.width).rounded(), y: (rect.minY * size.height).rounded(),
               width: (rect.width * size.width).rounded(), height: (rect.height * size.height).rounded())
            .intersection(CGRect(origin: .zero, size: size))
    }

    /// Размер показываемой части страницы размером `size`.
    public static func size(_ size: CGSize, showing rect: CGRect) -> CGSize {
        CGSize(width: size.width * rect.width, height: size.height * rect.height)
    }
}

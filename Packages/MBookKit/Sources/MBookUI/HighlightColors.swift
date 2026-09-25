#if canImport(UIKit)
import CoreGraphics
import MBookLibrary
import MBookReader
import MBookTypeset
import UIKit

extension HighlightColor {
    /// Непрозрачный образец цвета — для кружков в меню и полосок в списке.
    var swatch: UIColor {
        switch self {
        case .yellow: UIColor(red: 1.0, green: 0.78, blue: 0.1, alpha: 1)
        case .green: UIColor(red: 0.3, green: 0.75, blue: 0.35, alpha: 1)
        case .blue: UIColor(red: 0.3, green: 0.55, blue: 1.0, alpha: 1)
        case .pink: UIColor(red: 1.0, green: 0.4, blue: 0.6, alpha: 1)
        }
    }

    /// Кружок для меню цитаты; выбранный цвет — с кольцом.
    func menuImage(selected: Bool) -> UIImage {
        let size = CGSize(width: 24, height: 24)
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            let bounds = CGRect(origin: .zero, size: size)
            swatch.setFill()
            UIBezierPath(ovalIn: bounds.insetBy(dx: selected ? 5 : 3, dy: selected ? 5 : 3)).fill()
            if selected {
                swatch.setStroke()
                let ring = UIBezierPath(ovalIn: bounds.insetBy(dx: 1.5, dy: 1.5))
                ring.lineWidth = 1.5
                ring.stroke()
            }
        }.withRenderingMode(.alwaysOriginal)
        image.accessibilityLabel = selected ? String(localized: "\(title), выбран") : title
        return image
    }

    var swatchImage: UIImage {
        let size = CGSize(width: 22, height: 22)
        return UIGraphicsImageRenderer(size: size).image { _ in
            swatch.setFill()
            UIBezierPath(ovalIn: CGRect(origin: .zero, size: size).insetBy(dx: 2, dy: 2)).fill()
        }.withRenderingMode(.alwaysOriginal)
    }
}
#endif

import CoreGraphics
import MBookLibrary
import MBookTypeset

extension HighlightColor {
    /// Цвет подсветки в теме: на тёмном фоне заливка плотнее и холоднее,
    /// иначе светлый текст на жёлтом не читается.
    public func fill(in theme: ReaderTheme) -> CGColor {
        let dark = theme.isDarkContent
        let alpha: CGFloat = dark ? 0.38 : 0.45
        switch self {
        case .yellow: return CGColor(red: 1.0, green: 0.82, blue: 0.2, alpha: alpha)
        case .green: return CGColor(red: 0.35, green: 0.8, blue: 0.4, alpha: alpha)
        case .blue: return CGColor(red: 0.35, green: 0.6, blue: 1.0, alpha: alpha)
        case .pink: return CGColor(red: 1.0, green: 0.45, blue: 0.65, alpha: alpha)
        }
    }
}

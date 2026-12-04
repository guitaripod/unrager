import UIKit
import UnragerKit

/// How the reader sets an article: text size, typeface and page colour.
/// Saved once for every article, like a book app's text settings.
struct ArticleReaderSettings: Equatable, Codable {
    enum Typeface: String, CaseIterable, Codable {
        case standard, serif, classic, mono

        var title: String {
            switch self {
            case .standard: "Default"
            case .serif: "Serif"
            case .classic: "Classic"
            case .mono: "Mono"
            }
        }
    }

    enum Theme: String, CaseIterable, Codable {
        case auto, light, sepia, dim, black

        var title: String {
            switch self {
            case .auto: "Auto"
            case .light: "Light"
            case .sepia: "Sepia"
            case .dim: "Dim"
            case .black: "Black"
            }
        }
    }

    var scale: Double = 1
    var typeface: Typeface = .standard
    var theme: Theme = .auto

    static let scaleRange: ClosedRange<Double> = 0.8...1.6
    static let scaleStep = 0.05

    /// The setting snapped to a whole step and kept in range.
    func normalized() -> ArticleReaderSettings {
        var copy = self
        let stepped = (scale / Self.scaleStep).rounded() * Self.scaleStep
        copy.scale = min(max(stepped, Self.scaleRange.lowerBound), Self.scaleRange.upperBound)
        return copy
    }

    var percentText: String { "\(Int((scale * 100).rounded()))%" }

    var isDefault: Bool { self == ArticleReaderSettings() }

    private static let key = "unrager.ios.articleReader"

    static var saved: ArticleReaderSettings {
        get {
            guard let data = UserDefaults.standard.data(forKey: key),
                  let decoded = try? JSONDecoder().decode(ArticleReaderSettings.self, from: data) else {
                return ArticleReaderSettings()
            }
            return decoded.normalized()
        }
        set {
            UserDefaults.standard.set(try? JSONEncoder().encode(newValue.normalized()), forKey: key)
        }
    }
}

/// The colours of one reader theme. The fixed themes keep body text at 7:1
/// and secondary text and links at 4.5:1 against their page (checked by
/// `ArticleStyleTests`); Auto follows the system's light or dark mode.
struct ArticlePalette {
    let background: UIColor
    let text: UIColor
    let secondary: UIColor
    let accent: UIColor
    let rule: UIColor
    let surface: UIColor
    /// The interface style the rest of the screen (bars, embedded posts,
    /// menus) takes on under this theme.
    let interfaceStyle: UIUserInterfaceStyle

    static func of(_ theme: ArticleReaderSettings.Theme) -> ArticlePalette {
        switch theme {
        case .auto:
            return ArticlePalette(background: .systemBackground, text: .label, secondary: .secondaryLabel,
                                  accent: DesignSystem.Color.accent, rule: .separator,
                                  surface: .secondarySystemBackground, interfaceStyle: .unspecified)
        case .light:
            return fixed(background: 0xFFFFFF, text: 0x0F1419, secondary: 0x536471, accent: 0x0B6DB8,
                         rule: 0xE1E8ED, surface: 0xF4F6F7, style: .light)
        case .sepia:
            return fixed(background: 0xF6EEDF, text: 0x3A2E22, secondary: 0x6E5A45, accent: 0x93420E,
                         rule: 0xE3D5BC, surface: 0xEEE2CB, style: .light)
        case .dim:
            return fixed(background: 0x15202B, text: 0xF2F5F7, secondary: 0x9AA7B3, accent: 0x4DB1F5,
                         rule: 0x38444D, surface: 0x1E2A36, style: .dark)
        case .black:
            return fixed(background: 0x000000, text: 0xE7E9EA, secondary: 0x8B9096, accent: 0x4DB1F5,
                         rule: 0x2F3336, surface: 0x16181C, style: .dark)
        }
    }

    private static func fixed(background: Int, text: Int, secondary: Int, accent: Int, rule: Int,
                              surface: Int, style: UIUserInterfaceStyle) -> ArticlePalette {
        ArticlePalette(background: UIColor(rgb: background), text: UIColor(rgb: text),
                       secondary: UIColor(rgb: secondary), accent: UIColor(rgb: accent),
                       rule: UIColor(rgb: rule), surface: UIColor(rgb: surface), interfaceStyle: style)
    }
}

/// The reader's fonts for one setting, scaled by the setting's size and the
/// system's Dynamic Type.
struct ArticleTypography {
    let settings: ArticleReaderSettings
    let traits: UITraitCollection

    static let bodySize: CGFloat = 18
    static let lineHeightMultiple: CGFloat = 1.32

    var body: UIFont { font(size: Self.bodySize) }
    var quote: UIFont { font(size: Self.bodySize * 1.06, italic: true) }
    var caption: UIFont { font(size: 14, design: .standard) }
    var meta: UIFont { font(size: 15, design: .standard) }
    var byline: UIFont { font(size: 16, weight: .semibold, design: .standard) }
    var title: UIFont { font(size: 31, weight: .heavy) }
    var code: UIFont { font(size: 14.5, design: .mono) }
    var tableBody: UIFont { font(size: 15) }
    var tableHeader: UIFont { font(size: 15, weight: .bold) }

    func heading(_ level: Int) -> UIFont {
        switch level {
        case 1: font(size: 26, weight: .bold)
        case 2: font(size: 22, weight: .bold)
        default: font(size: 19.5, weight: .semibold)
        }
    }

    /// `size` in the setting's typeface (or `design` when given), multiplied
    /// by the setting's scale and the reader's Dynamic Type size.
    func font(size: CGFloat, weight: UIFont.Weight = .regular, italic: Bool = false,
              design: ArticleReaderSettings.Typeface? = nil) -> UIFont {
        let points = UIFontMetrics(forTextStyle: .body)
            .scaledValue(for: size * settings.scale, compatibleWith: traits)
        var descriptor = Self.descriptor(for: design ?? settings.typeface, weight: weight)
        if italic, let slanted = descriptor.withSymbolicTraits(descriptor.symbolicTraits.union(.traitItalic)) {
            descriptor = slanted
        }
        return UIFont(descriptor: descriptor, size: points)
    }

    /// `font` with bold and/or italic added, keeping its face and size.
    static func adding(_ traits: UIFontDescriptor.SymbolicTraits, to font: UIFont) -> UIFont {
        guard let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(traits))
        else { return font }
        return UIFont(descriptor: descriptor, size: font.pointSize)
    }

    private static func descriptor(for typeface: ArticleReaderSettings.Typeface,
                                   weight: UIFont.Weight) -> UIFontDescriptor {
        let base = UIFontDescriptor.preferredFontDescriptor(withTextStyle: .body)
        switch typeface {
        case .classic:
            let family = UIFont.familyNames.contains("Charter") ? "Charter" : "Georgia"
            let plain = UIFontDescriptor(fontAttributes: [.family: family])
            guard weight.rawValue >= UIFont.Weight.semibold.rawValue else { return plain }
            return plain.withSymbolicTraits(.traitBold) ?? plain
        case .standard, .serif, .mono:
            let design: UIFontDescriptor.SystemDesign = switch typeface {
            case .serif: .serif
            case .mono: .monospaced
            default: .default
            }
            let designed = base.withDesign(design) ?? base
            return designed.addingAttributes([.traits: [UIFontDescriptor.TraitKey.weight: weight]])
        }
    }
}

/// Builds the attributed text the reader shows from an article's blocks.
@MainActor
enum ArticleTextBuilder {
    /// Points a list indents per level.
    static let listIndent: CGFloat = 26

    /// One block's text with its spans applied: bold and italic add to the
    /// face, code switches to the monospaced face on a tinted ground, and
    /// links carry their address for the text view to open.
    static func styled(_ text: ArticleText, font: UIFont, palette: ArticlePalette) -> NSMutableAttributedString {
        let cleaned = joiningBlankLines(text.text)
        let out = NSMutableAttributedString(string: cleaned, attributes: [
            .font: font, .foregroundColor: palette.text,
        ])
        for span in text.spans {
            guard let range = span.range(in: cleaned) else { continue }
            switch span.style {
            case .bold: addTraits(.traitBold, in: range, of: out)
            case .italic: addTraits(.traitItalic, in: range, of: out)
            case .strikethrough:
                out.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: range)
            case .code:
                out.addAttributes([
                    .font: UIFont.monospacedSystemFont(ofSize: font.pointSize * 0.9, weight: .regular),
                    .backgroundColor: palette.surface,
                ], range: range)
            case .link:
                guard let target = span.url.flatMap(URL.init(string:)) else { continue }
                out.addAttribute(.link, value: target, range: range)
            }
        }
        return out
    }

    /// `text` with each run of blank lines folded into one paragraph break,
    /// keeping its UTF-16 length so span offsets still line up: every line
    /// break but the last in a run becomes a zero-width space.
    static func joiningBlankLines(_ text: String) -> String {
        guard text.contains("\n\n") else { return text }
        var units = Array(text.utf16)
        var index = 0
        while index < units.count {
            guard units[index] == 0x0A else { index += 1; continue }
            var end = index
            while end + 1 < units.count, units[end + 1] == 0x0A { end += 1 }
            for position in index..<end { units[position] = 0x200B }
            index = end + 1
        }
        return String(decoding: units, as: UTF16.self)
    }

    /// The marker a list entry starts with: its number, or a bullet whose
    /// shape changes with depth.
    static func listMarker(ordered: Bool, depth: Int, number: Int) -> String {
        if ordered { return "\(max(number, 1))." }
        return ["•", "◦", "▪︎"][depth % 3]
    }

    /// Paragraph style for a list entry at `depth`: the marker hangs right-
    /// aligned in the gutter and wrapped lines align with the text.
    static func listParagraph(depth: Int, base: NSParagraphStyle) -> NSMutableParagraphStyle {
        let style = (base.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
        let textStart = listIndent * CGFloat(depth + 1)
        style.firstLineHeadIndent = listIndent * CGFloat(depth)
        style.headIndent = textStart
        style.tabStops = [
            NSTextTab(textAlignment: .right, location: textStart - 8),
            NSTextTab(textAlignment: .natural, location: textStart),
        ]
        style.defaultTabInterval = listIndent
        return style
    }

    private static func addTraits(_ traits: UIFontDescriptor.SymbolicTraits, in range: NSRange,
                                  of text: NSMutableAttributedString) {
        text.enumerateAttribute(.font, in: range) { value, subrange, _ in
            guard let font = value as? UIFont else { return }
            text.addAttribute(.font, value: ArticleTypography.adding(traits, to: font), range: subrange)
        }
    }
}

/// Where the reader left each article, so reopening one picks up there.
enum ArticleReadingPositions {
    private static let key = "unrager.ios.articlePositions"
    private static let limit = 200

    /// How far through article `id` the reader got, 0…1, or nil if never
    /// opened.
    static func fraction(for id: String) -> Double? {
        (UserDefaults.standard.dictionary(forKey: key)?[id] as? [Double])?.first
    }

    /// Saves `fraction` for `id`, forgetting the articles opened longest ago
    /// past the limit.
    static func save(_ fraction: Double, for id: String, now: Date = Date()) {
        var all = (UserDefaults.standard.dictionary(forKey: key) as? [String: [Double]]) ?? [:]
        all[id] = [min(max(fraction, 0), 1), now.timeIntervalSince1970]
        if all.count > limit {
            let oldest = all.sorted { ($0.value.last ?? 0) < ($1.value.last ?? 0) }.prefix(all.count - limit)
            oldest.forEach { all.removeValue(forKey: $0.key) }
        }
        UserDefaults.standard.set(all, forKey: key)
    }
}

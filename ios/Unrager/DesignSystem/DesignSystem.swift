import MidgarUI
import UIKit
import UnragerKit

/// The single source of visual truth. Colors are computed (so no non-Sendable
/// global state under strict concurrency); light/dark is handled by dynamic
/// `UIColor`s, never by branching at call sites.
enum DesignSystem {
    enum Color {
        /// X brand blue, brightened in dark mode and deepened in light mode so
        /// text and white-on-blue buttons clear 4.5:1 contrast.
        static var accent: UIColor {
            UIColor { trait in
                (trait.userInterfaceStyle == .dark
                    ? UIColor(red: 0.231, green: 0.671, blue: 0.961, alpha: 1)
                    : UIColor(red: 0.05, green: 0.47, blue: 0.80, alpha: 1)).forContrast(of: trait)
            }
        }
        static var background: UIColor { .systemBackground }
        /// The iPad rail's own surface: a step off the page, so the sidebar and
        /// the content beside it read as two columns rather than one sheet.
        static var sidebar: UIColor { .secondarySystemBackground }
        static var elevatedBackground: UIColor { .secondarySystemBackground }
        static var surface: UIColor { .secondarySystemBackground }
        static var label: UIColor { .label }
        static var secondaryLabel: UIColor { .secondaryLabel }
        static var tertiaryLabel: UIColor { .tertiaryLabel }
        static var separator: UIColor { .separator }

        static var like: UIColor {
            UIColor { trait in
                (trait.userInterfaceStyle == .dark
                    ? UIColor(red: 0.976, green: 0.231, blue: 0.518, alpha: 1)
                    : UIColor(red: 0.85, green: 0.12, blue: 0.42, alpha: 1)).forContrast(of: trait)
            }
        }
        static var retweet: UIColor {
            UIColor { trait in
                (trait.userInterfaceStyle == .dark
                    ? UIColor(red: 0.0, green: 0.729, blue: 0.408, alpha: 1)
                    : UIColor(red: 0.0, green: 0.52, blue: 0.28, alpha: 1)).forContrast(of: trait)
            }
        }
        static var quote: UIColor { UIColor(red: 0.471, green: 0.353, blue: 0.961, alpha: 1) }
        /// New followers: a clear teal that sits apart from the reply blue and
        /// the repost green.
        static var follow: UIColor {
            UIColor { trait in
                (trait.userInterfaceStyle == .dark
                    ? UIColor(red: 0.247, green: 0.831, blue: 0.902, alpha: 1)
                    : UIColor(red: 0.055, green: 0.486, blue: 0.549, alpha: 1)).forContrast(of: trait)
            }
        }
        /// Notes and trends: a warm amber for activity that isn't a person.
        static var spark: UIColor {
            UIColor { trait in
                (trait.userInterfaceStyle == .dark
                    ? UIColor(red: 1.0, green: 0.541, blue: 0.31, alpha: 1)
                    : UIColor(red: 0.69, green: 0.337, blue: 0.106, alpha: 1)).forContrast(of: trait)
            }
        }
        static var verified: UIColor { accent }
        static var live: UIColor { .systemRed }
        /// The unread count on the Notifications tab: a calm blue that holds
        /// white digits at 4.5:1 in light and dark mode, where the system's
        /// default is an alarm red.
        static var badge: UIColor { UIColor(red: 0.05, green: 0.47, blue: 0.80, alpha: 1) }
        /// In-body hashtag tint — matches the accent so `#tag` reads as a link.
        static var hashtag: UIColor { accent }
    }

    /// The look Midgar's components take from Unrager, the iPhone's sidebar
    /// first: the accent, and the rail's own surface under the panel's glass,
    /// so the phone's sidebar reads as the iPad's rail.
    static var midgarTheme: MidgarTheme {
        MidgarTheme(
            accent: MidgarColor(Color.accent),
            background: MidgarColor(Color.background),
            surface: MidgarColor(Color.sidebar),
            label: MidgarColor(Color.label),
            secondaryLabel: MidgarColor(Color.secondaryLabel),
            separator: MidgarColor(Color.separator)
        )
    }

    /// Deterministic per-handle tint, ported from the TUI's `theme::handle_color`
    /// (FNV-1a over the lowercased handle, indexed into a fixed palette). The same
    /// handle always gets the same color so an in-body `@mention` matches that
    /// author's header tint. The palette is a spectral sweep that stays legible
    /// on both light and dark backgrounds.
    @MainActor
    static func handleColor(_ handle: String) -> UIColor {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in handle.lowercased().utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return handlePalette[Int(hash % UInt64(handlePalette.count))]
    }

    /// Each handle tint as packed light- and dark-mode RGB. Every light tint
    /// clears 4.5:1 on white and every dark one 4.5:1 on black, so a name or
    /// mention reads as body text does (checked by `HandlePaletteTests`).
    static let handlePaletteRGB: [(light: Int, dark: Int)] = [
        (0x1B6FB0, 0x4FB4FF),
        (0x0E7C8C, 0x3FD4E6),
        (0x0B7A4E, 0x36E0A0),
        (0x427A0A, 0x9BE055),
        (0x76690B, 0xE0D44F),
        (0x94650F, 0xFFC04F),
        (0xB0561B, 0xFF8A4F),
        (0xB01B3A, 0xFF6B8A),
        (0xA01B7A, 0xFF6BD4),
        (0x7A1BA0, 0xC06BFF),
        (0x4F35C0, 0x9B8AFF),
        (0x355AC0, 0x6B9BFF),
    ]

    @MainActor
    private static let handlePalette: [UIColor] = handlePaletteRGB.map { dynamic(light: $0.light, dark: $0.dark) }

    @MainActor
    private static func dynamic(light: Int, dark: Int) -> UIColor {
        UIColor { trait in
            UIColor(rgb: trait.userInterfaceStyle == .dark ? dark : light).forContrast(of: trait)
        }
    }

    /// The widest a content column grows on a large canvas (iPad, a resized
    /// window): feeds, lists and text stay readable instead of stretching.
    static let maxContentWidth: CGFloat = 640
    /// The reading column on iPad: wider than a phone's, so a portrait window
    /// fills instead of leaving a hand's width of empty page on both sides.
    static let padContentWidth: CGFloat = 880
    /// A list that carries the window itself — notifications, settings — on a
    /// wide iPad, where a centred stripe would waste the third column.
    static let padWideWidth: CGFloat = 1120
    /// The article reader's column on iPad: a comfortable line of prose at
    /// the reader's default size, the cover and pictures as wide as it.
    static let readerWidth: CGFloat = 720

    enum Spacing {
        static let xxs: CGFloat = 2
        static let xs: CGFloat = 4
        static let s: CGFloat = 8
        static let m: CGFloat = 12
        static let l: CGFloat = 16
        static let xl: CGFloat = 24
        static let xxl: CGFloat = 32
    }

    enum Radius {
        static let card: CGFloat = 16
        static let media: CGFloat = 14
        static let control: CGFloat = 12
        static let avatar: CGFloat = 22
        static let pill: CGFloat = 999
    }

    enum Typography {
        /// The user's text-size multiplier, composed on top of the system's
        /// Dynamic Type scale (a user who bumps both gets both).
        static var scale: CGFloat { AppSettings.fontScale.multiplier }

        private static func scaled(_ style: UIFont.TextStyle, size: CGFloat, weight: UIFont.Weight) -> UIFont {
            UIFontMetrics(forTextStyle: style).scaledFont(for: .systemFont(ofSize: size * scale, weight: weight))
        }

        /// A system font at `size`, scaled by the user's text-size choice (no
        /// Dynamic Type metric). Literal-size fonts route through here so nothing
        /// escapes the scale — the regression guard greps for stray
        /// `systemFont(ofSize:` outside this file.
        static func system(_ size: CGFloat, weight: UIFont.Weight) -> UIFont {
            .systemFont(ofSize: size * scale, weight: weight)
        }

        static func name() -> UIFont { scaled(.subheadline, size: 15, weight: .bold) }
        static func handle() -> UIFont { scaled(.subheadline, size: 15, weight: .regular) }
        static func body() -> UIFont {
            let base = UIFont.preferredFont(forTextStyle: .body)
            return base.withSize(base.pointSize * scale)
        }
        static func editor() -> UIFont { scaled(.title3, size: 20, weight: .regular) }
        static func metric() -> UIFont { scaled(.footnote, size: 13, weight: .regular) }
        /// The action bar's counts: `metric()`, but capped at 20 pt so five
        /// buttons and the views count still fit one row at the accessibility
        /// text sizes, where the counts matter less than reaching the buttons.
        static func actionMetric() -> UIFont {
            UIFontMetrics(forTextStyle: .footnote).scaledFont(
                for: .systemFont(ofSize: 13 * scale, weight: .regular), maximumPointSize: 20)
        }
        static func caption() -> UIFont { scaled(.caption1, size: 12, weight: .regular) }
        /// `caption()` capped at 15 pt, for a caption that sits in the
        /// navigation bar, which keeps its height at every text size.
        static func barCaption() -> UIFont {
            UIFontMetrics(forTextStyle: .caption1).scaledFont(
                for: .systemFont(ofSize: 12 * scale, weight: .regular), maximumPointSize: 15)
        }
        /// `name()` capped at 20 pt, for a title that rides in the navigation
        /// bar beside its buttons.
        static func barTitle() -> UIFont {
            UIFontMetrics(forTextStyle: .subheadline).scaledFont(
                for: .systemFont(ofSize: 15 * scale, weight: .bold), maximumPointSize: 20)
        }
        /// The label under a bottom bar's icon: small enough for five tabs on
        /// one row, capped so a large text size can't push the bar taller than
        /// the screens have room for.
        static func tabLabel() -> UIFont {
            UIFontMetrics(forTextStyle: .caption2).scaledFont(
                for: .systemFont(ofSize: 10 * scale, weight: .medium), maximumPointSize: 13)
        }
        /// A person's name in a people list.
        static func rowName() -> UIFont { scaled(.callout, size: 16, weight: .semibold) }
        /// `metric()` in semibold, for a phrase that stands out beside it.
        static func metricEmphasis() -> UIFont { scaled(.footnote, size: 13, weight: .semibold) }
        /// A people row's Follow button, capped at 22 pt so the button leaves
        /// the name room at the accessibility text sizes.
        static func rowButton() -> UIFont {
            UIFontMetrics(forTextStyle: .subheadline).scaledFont(
                for: .systemFont(ofSize: 14 * scale, weight: .semibold), maximumPointSize: 22)
        }
        /// What an empty screen says is missing.
        static func emptyTitle() -> UIFont { scaled(.title3, size: 20, weight: .bold) }
        static func title() -> UIFont { scaled(.title2, size: 22, weight: .heavy) }
        /// The figure a card leads with.
        static func figure() -> UIFont { scaled(.title1, size: 26, weight: .heavy) }
        /// A peek card's person: a step above a row's name, capped so a long
        /// name and its seal still fit a narrow card at the accessibility sizes.
        static func peekName() -> UIFont {
            UIFontMetrics(forTextStyle: .title3).scaledFont(
                for: .systemFont(ofSize: 19 * scale, weight: .bold), maximumPointSize: 26)
        }
        static func peekHandle() -> UIFont {
            UIFontMetrics(forTextStyle: .subheadline).scaledFont(
                for: .systemFont(ofSize: 14 * scale, weight: .regular), maximumPointSize: 20)
        }
        static func peekBody() -> UIFont {
            UIFontMetrics(forTextStyle: .subheadline).scaledFont(
                for: .systemFont(ofSize: 14 * scale, weight: .regular), maximumPointSize: 20)
        }
        static func peekMetric() -> UIFont {
            UIFontMetrics(forTextStyle: .footnote).scaledFont(
                for: .systemFont(ofSize: 12 * scale, weight: .regular), maximumPointSize: 14)
        }
        /// A peek's counts: larger than its words, capped so a four-digit figure
        /// still leaves the labels and the action room on one line.
        static func peekNumber() -> UIFont {
            UIFontMetrics(forTextStyle: .footnote).scaledFont(
                for: .systemFont(ofSize: 13 * scale, weight: .semibold), maximumPointSize: 16)
        }
        /// The "+1,419" at the foot of a group: a figure that carries the card.
        static func peekCount() -> UIFont {
            UIFontMetrics(forTextStyle: .largeTitle).scaledFont(
                for: .systemFont(ofSize: 38 * scale, weight: .heavy), maximumPointSize: 48)
        }
    }

    /// A symbol for a list row, drawn to go with the row's text at every text
    /// size.
    @MainActor
    static func rowIcon(_ systemName: String) -> UIImage? {
        UIImage(systemName: systemName, withConfiguration: UIImage.SymbolConfiguration(font: Typography.body()))
    }

    @MainActor
    static func icon(_ systemName: String, pointSize: CGFloat = 16, weight: UIFont.Weight = .regular) -> UIImage? {
        UIImage(systemName: systemName,
                withConfiguration: UIImage.SymbolConfiguration(pointSize: pointSize, weight: .init(weight)))
    }
}

extension UIColor {
    /// The colour as drawn under `trait`: unchanged normally, and with
    /// Increase Contrast on a step further from the background, darker in
    /// light mode and lighter in dark mode.
    func forContrast(of trait: UITraitCollection) -> UIColor {
        guard trait.accessibilityContrast == .high else { return self }
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        guard getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return self }
        if trait.userInterfaceStyle == .dark {
            let lift: CGFloat = 0.3
            return UIColor(red: red + (1 - red) * lift, green: green + (1 - green) * lift,
                           blue: blue + (1 - blue) * lift, alpha: alpha)
        }
        let deepen: CGFloat = 0.78
        return UIColor(red: red * deepen, green: green * deepen, blue: blue * deepen, alpha: alpha)
    }

    /// Builds an opaque color from a packed `0xRRGGBB` integer.
    convenience init(rgb: Int) {
        self.init(
            red: CGFloat((rgb >> 16) & 0xFF) / 255,
            green: CGFloat((rgb >> 8) & 0xFF) / 255,
            blue: CGFloat(rgb & 0xFF) / 255,
            alpha: 1)
    }
}

private extension UIImage.SymbolWeight {
    init(_ weight: UIFont.Weight) {
        switch weight {
        case .bold: self = .bold
        case .semibold: self = .semibold
        case .medium: self = .medium
        case .heavy: self = .heavy
        case .light: self = .light
        default: self = .regular
        }
    }
}

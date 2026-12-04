import Testing
import UIKit
import UnragerKit
@testable import Unrager

@Suite("Article reader")
@MainActor
struct ArticleReaderTests {
    private func luminance(_ color: UIColor) -> CGFloat {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        color.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        func linear(_ channel: CGFloat) -> CGFloat {
            channel <= 0.03928 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    private func contrast(_ a: UIColor, _ b: UIColor) -> CGFloat {
        let (la, lb) = (luminance(a), luminance(b))
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    @Test("Fixed themes keep text at 7:1 and secondary text and links at 4.5:1",
          arguments: [ArticleReaderSettings.Theme.light, .sepia, .dim, .black])
    func themeContrast(theme: ArticleReaderSettings.Theme) {
        let palette = ArticlePalette.of(theme)
        #expect(contrast(palette.text, palette.background) >= 7)
        #expect(contrast(palette.secondary, palette.background) >= 4.5)
        #expect(contrast(palette.accent, palette.background) >= 4.5)
        #expect(contrast(palette.text, palette.surface) >= 7)
    }

    @Test("Text size snaps to 5% steps inside 80–160%")
    func sizeSnaps() {
        #expect(ArticleReaderSettings(scale: 1.123).normalized().percentText == "110%")
        #expect(ArticleReaderSettings(scale: 0.2).normalized().scale == 0.8)
        #expect(ArticleReaderSettings(scale: 9).normalized().scale == 1.6)
        #expect(ArticleReaderSettings().isDefault)
    }

    @Test("Folding blank lines keeps the UTF-16 length, so spans still line up")
    func blankLines() {
        let text = "One.\n\n\nTwo 😀.\nThree"
        let folded = ArticleTextBuilder.joiningBlankLines(text)
        #expect((folded as NSString).length == (text as NSString).length)
        #expect(folded.components(separatedBy: "\n").count == 3)
        #expect(ArticleTextBuilder.joiningBlankLines("no breaks") == "no breaks")
    }

    @Test("Spans become bold, italic, code and links on the right characters")
    func styledSpans() throws {
        let text = ArticleText("😀 bold link", spans: [
            ArticleSpan(offset: 3, length: 4, style: .bold),
            ArticleSpan(offset: 3, length: 4, style: .italic),
            ArticleSpan(offset: 8, length: 4, style: .link, url: "https://example.com"),
        ])
        let font = UIFont.preferredFont(forTextStyle: .body)
        let styled = ArticleTextBuilder.styled(text, font: font, palette: .of(.light))
        let bold = try #require(styled.attribute(.font, at: 4, effectiveRange: nil) as? UIFont)
        #expect(bold.fontDescriptor.symbolicTraits.contains([.traitBold, .traitItalic]))
        let plain = try #require(styled.attribute(.font, at: 0, effectiveRange: nil) as? UIFont)
        #expect(!plain.fontDescriptor.symbolicTraits.contains(.traitBold))
        #expect(styled.attribute(.link, at: 9, effectiveRange: nil) as? URL == URL(string: "https://example.com"))
    }

    @Test("List markers number ordered entries and vary bullets by depth")
    func markers() {
        #expect(ArticleTextBuilder.listMarker(ordered: true, depth: 0, number: 3) == "3.")
        #expect(ArticleTextBuilder.listMarker(ordered: false, depth: 0, number: 0) == "•")
        #expect(ArticleTextBuilder.listMarker(ordered: false, depth: 1, number: 0) == "◦")
    }

    @Test("Every typeface resolves to a real face that can be bolded")
    func typefaces() {
        for typeface in ArticleReaderSettings.Typeface.allCases {
            let typography = ArticleTypography(settings: .init(typeface: typeface),
                                               traits: UITraitCollection(preferredContentSizeCategory: .large))
            let body = typography.body
            #expect(body.pointSize >= 17)
            #expect(ArticleTypography.adding(.traitBold, to: body).fontDescriptor.symbolicTraits.contains(.traitBold))
        }
    }

    @Test("Reading positions are saved per article and clamped")
    func positions() {
        let id = "test-\(UUID().uuidString)"
        #expect(ArticleReadingPositions.fraction(for: id) == nil)
        ArticleReadingPositions.save(1.7, for: id)
        #expect(ArticleReadingPositions.fraction(for: id) == 1)
        ArticleReadingPositions.save(0.42, for: id)
        #expect(ArticleReadingPositions.fraction(for: id) == 0.42)
    }

    @Test("An article's address on X opens the reader; the /i/ form stays on the web", arguments: [
        ("https://x.com/anyavoss/article/2110000000000077824", true),
        ("https://twitter.com/anyavoss/article/2110000000000077824/", true),
        ("https://x.com/i/article/7700000000000000019", false),
        ("https://x.com/anyavoss/article/notanumber", false),
    ])
    func articleLinks(address: String, opensReader: Bool) throws {
        let link = XLink.classify(try #require(URL(string: address)))
        #expect((link == .article(tweetID: "2110000000000077824")) == opensReader)
    }

    @Test("The progress line fills from the leading edge", arguments: [0.0, 0.25, 0.5, 1.0])
    func progressFillsFromLeadingEdge(fraction: Double) {
        let width: CGFloat = 1194
        let bounds = CGRect(x: -width / 2, y: -1, width: width, height: 2)
        let ltr = bounds.applying(ArticleViewController.progressTransform(fraction: fraction, width: width,
                                                                          rightToLeft: false))
        #expect(abs(ltr.minX + width / 2) < 0.01)
        #expect(abs(ltr.maxX + width / 2 - max(fraction, 0.0001) * width) < 0.01)
        let rtl = bounds.applying(ArticleViewController.progressTransform(fraction: fraction, width: width,
                                                                          rightToLeft: true))
        #expect(abs(rtl.maxX - width / 2) < 0.01)
    }
}

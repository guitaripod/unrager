import UIKit

/// The reader's text settings: size, typeface and page colour. Every change
/// shows in the article underneath at once and is saved for every article;
/// Reset puts the defaults back.
final class ArticleTextSettingsViewController: UIViewController {
    var onChange: ((ArticleReaderSettings) -> Void)?

    private var settings: ArticleReaderSettings
    private let sizeValue = UILabel()
    private let slider = UISlider()
    private var typefaceButtons: [ArticleReaderSettings.Typeface: UIButton] = [:]
    private var themeButtons: [ArticleReaderSettings.Theme: UIButton] = [:]
    private let resetButton = UIButton(configuration: .unragerGlass())
    private let selection = UISelectionFeedbackGenerator()

    init(settings: ArticleReaderSettings) {
        self.settings = settings
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Presents the sheet over `host` at the height its rows need, leaving the
    /// article visible above it.
    static func present(over host: UIViewController, settings: ArticleReaderSettings,
                        onChange: @escaping (ArticleReaderSettings) -> Void) {
        let sheet = ArticleTextSettingsViewController(settings: settings)
        sheet.onChange = onChange
        if let presentation = sheet.sheetPresentationController {
            presentation.detents = [.custom(identifier: .init("text")) { _ in 380 }]
            presentation.prefersGrabberVisible = true
            presentation.largestUndimmedDetentIdentifier = .init("text")
        }
        if let popover = sheet.popoverPresentationController {
            popover.sourceItem = host.navigationItem.rightBarButtonItems?.first
        }
        sheet.modalPresentationStyle = host.traitCollection.userInterfaceIdiom == .pad ? .popover : .pageSheet
        sheet.preferredContentSize = CGSize(width: 380, height: 380)
        host.present(sheet, animated: true)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        let title = UILabel()
        title.text = "Text settings"
        title.font = DesignSystem.Typography.system(17, weight: .bold)
        title.accessibilityTraits = .header

        let content = UIStackView(arrangedSubviews: [
            title, sizeSection(), section("Font", typefaceRow()), section("Theme", themeRow()), footer(),
        ])
        content.axis = .vertical
        content.spacing = 18
        view.addManaged(content)
        let guide = makeContentGuide(maxWidth: 520)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 20),
            content.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -20),
            content.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 22),
        ])
        refresh()
    }

    private func sizeSection() -> UIView {
        let label = caption("Text size")
        sizeValue.font = DesignSystem.Typography.caption()
        sizeValue.textColor = DesignSystem.Color.secondaryLabel
        sizeValue.setContentHuggingPriority(.required, for: .horizontal)
        let heading = UIStackView(arrangedSubviews: [label, sizeValue])

        slider.minimumValue = Float(ArticleReaderSettings.scaleRange.lowerBound)
        slider.maximumValue = Float(ArticleReaderSettings.scaleRange.upperBound)
        slider.accessibilityLabel = "Text size"
        slider.addAction(UIAction { [weak self] _ in self?.sliderMoved() }, for: .valueChanged)
        let small = glyph(size: 13)
        let large = glyph(size: 22)
        let row = UIStackView(arrangedSubviews: [small, slider, large])
        row.spacing = 12
        row.alignment = .center

        let stack = UIStackView(arrangedSubviews: [heading, row])
        stack.axis = .vertical
        stack.spacing = 6
        return stack
    }

    private func typefaceRow() -> UIView {
        let row = UIStackView()
        row.distribution = .fillEqually
        row.spacing = 10
        for typeface in ArticleReaderSettings.Typeface.allCases {
            var config = UIButton.Configuration.plain()
            config.attributedTitle = AttributedString("Aa", attributes: AttributeContainer([
                .font: ArticleTypography(settings: .init(scale: 1, typeface: typeface, theme: .auto),
                                         traits: UITraitCollection(preferredContentSizeCategory: .large))
                    .font(size: 20, weight: .semibold),
            ]))
            config.attributedSubtitle = AttributedString(typeface.title, attributes: AttributeContainer([
                .font: DesignSystem.Typography.system(11, weight: .medium),
            ]))
            config.titleAlignment = .center
            config.titlePadding = 2
            config.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 4, bottom: 8, trailing: 4)
            config.background.cornerRadius = DesignSystem.Radius.control
            config.baseForegroundColor = DesignSystem.Color.label
            let button = UIButton(configuration: config)
            button.accessibilityLabel = "\(typeface.title) font"
            button.addAction(UIAction { [weak self] _ in self?.choose(typeface: typeface) }, for: .touchUpInside)
            typefaceButtons[typeface] = button
            row.addArrangedSubview(button)
        }
        return row
    }

    private func themeRow() -> UIView {
        let row = UIStackView()
        row.distribution = .fillEqually
        row.spacing = 8
        for theme in ArticleReaderSettings.Theme.allCases {
            var config = UIButton.Configuration.plain()
            config.title = theme == .auto ? "Auto" : "Aa"
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var outgoing = incoming
                outgoing.font = DesignSystem.Typography.system(14, weight: .semibold)
                return outgoing
            }
            config.contentInsets = NSDirectionalEdgeInsets(top: 11, leading: 2, bottom: 11, trailing: 2)
            config.background.cornerRadius = DesignSystem.Radius.control
            if theme == .auto {
                config.background.backgroundColor = DesignSystem.Color.surface
                config.baseForegroundColor = DesignSystem.Color.label
            } else {
                let palette = ArticlePalette.of(theme)
                config.background.backgroundColor = palette.background
                config.baseForegroundColor = palette.text
            }
            let button = UIButton(configuration: config)
            button.accessibilityLabel = "\(theme.title) theme"
            button.addAction(UIAction { [weak self] _ in self?.choose(theme: theme) }, for: .touchUpInside)
            themeButtons[theme] = button
            row.addArrangedSubview(button)
        }
        return row
    }

    private func footer() -> UIView {
        var reset = UIButton.Configuration.unragerGlass()
        reset.title = "Reset"
        reset.cornerStyle = .capsule
        resetButton.configuration = reset
        resetButton.addAction(UIAction { [weak self] _ in self?.resetAll() }, for: .touchUpInside)
        var done = UIButton.Configuration.unragerProminentGlass()
        done.title = "Done"
        done.cornerStyle = .capsule
        let doneButton = UIButton(configuration: done)
        doneButton.addAction(UIAction { [weak self] _ in self?.dismiss(animated: true) }, for: .touchUpInside)
        let row = UIStackView(arrangedSubviews: [resetButton, doneButton])
        row.distribution = .fillEqually
        row.spacing = 12
        row.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
        return row
    }

    private func section(_ title: String, _ body: UIView) -> UIView {
        let stack = UIStackView(arrangedSubviews: [caption(title), body])
        stack.axis = .vertical
        stack.spacing = 8
        return stack
    }

    private func caption(_ text: String) -> UILabel {
        let label = UILabel()
        label.text = text
        label.font = DesignSystem.Typography.caption()
        label.textColor = DesignSystem.Color.secondaryLabel
        return label
    }

    private func glyph(size: CGFloat) -> UILabel {
        let label = UILabel()
        label.text = "A"
        label.font = DesignSystem.Typography.system(size, weight: .semibold)
        label.isAccessibilityElement = false
        label.setContentHuggingPriority(.required, for: .horizontal)
        return label
    }

    private func sliderMoved() {
        let snapped = ArticleReaderSettings(scale: Double(slider.value), typeface: settings.typeface,
                                            theme: settings.theme).normalized()
        guard snapped.scale != settings.scale else { return }
        selection.selectionChanged()
        apply(snapped, moveSlider: false)
    }

    private func choose(typeface: ArticleReaderSettings.Typeface) {
        guard typeface != settings.typeface else { return }
        selection.selectionChanged()
        var next = settings
        next.typeface = typeface
        apply(next)
    }

    private func choose(theme: ArticleReaderSettings.Theme) {
        guard theme != settings.theme else { return }
        selection.selectionChanged()
        var next = settings
        next.theme = theme
        apply(next)
    }

    private func resetAll() {
        guard !settings.isDefault else { return }
        Haptics.selection()
        apply(ArticleReaderSettings())
    }

    private func apply(_ next: ArticleReaderSettings, moveSlider: Bool = true) {
        settings = next
        ArticleReaderSettings.saved = next
        onChange?(next)
        refresh(moveSlider: moveSlider)
    }

    private func refresh(moveSlider: Bool = true) {
        sizeValue.text = settings.percentText
        slider.accessibilityValue = settings.percentText
        if moveSlider { slider.setValue(Float(settings.scale), animated: true) }
        for (typeface, button) in typefaceButtons {
            mark(button, selected: typeface == settings.typeface, filled: false)
        }
        for (theme, button) in themeButtons {
            mark(button, selected: theme == settings.theme, filled: true)
        }
        resetButton.isEnabled = !settings.isDefault
        overrideUserInterfaceStyle = ArticlePalette.of(settings.theme).interfaceStyle
    }

    /// Rings the chosen option in the accent colour; the others get a
    /// hairline (themes) or nothing (fonts).
    private func mark(_ button: UIButton, selected: Bool, filled: Bool) {
        var config = button.configuration
        config?.background.strokeColor = selected ? DesignSystem.Color.accent
            : (filled ? DesignSystem.Color.separator : .clear)
        config?.background.strokeWidth = selected ? 2 : 1
        if !filled {
            config?.background.backgroundColor = selected ? DesignSystem.Color.surface : .clear
        }
        button.configuration = config
        button.accessibilityTraits = selected ? [.button, .selected] : .button
    }
}

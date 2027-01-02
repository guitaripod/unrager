import UIKit
import UnragerKit

/// Edits the rage-filter rubric — the topics to drop, free-form guidance and how
/// strict the filter is — persisted server-side via `PATCH /api/config/filter`.
/// The model on the server uses it to hide matching tweets. The editor stays
/// locked until the server's current rubric has loaded, so saving can never
/// replace it with an empty one, and leaving with unsaved edits asks first (the
/// custom Cancel button also switches off the swipe-back that would skip that).
final class FilterSettingsViewController: UIViewController {
    private let scrollView = UIScrollView()
    private let topicsView = UITextView()
    private let guidanceView = UITextView()
    private let guidanceHint = UILabel()
    private let strictnessControl = UISegmentedControl(items: FilterStrictness.allCases.map(\.title))
    private let strictnessSummary = UILabel()
    private let strictnessGroup = UIStackView()
    private let builtInLabel = UILabel()
    private let builtInNote = UILabel()
    private let builtInCard = UIView()
    private let builtInGroup = UIStackView()
    private let modelLabel = UILabel()
    private let content = UIStackView()
    private let loadingIndicator = UIActivityIndicatorView(style: .medium)
    private lazy var saveButton = UIBarButtonItem(
        title: "Save", style: .unragerProminent, target: self, action: #selector(save))
    private lazy var cancelButton = UIBarButtonItem(
        title: "Cancel", style: .plain, target: self, action: #selector(cancel))

    private var loaded: (topics: String, guidance: String, strictness: FilterStrictness?)?

    private var selectedStrictness: FilterStrictness? {
        guard !strictnessGroup.isHidden else { return nil }
        return FilterStrictness.allCases[strictnessControl.selectedSegmentIndex]
    }

    private var isDirty: Bool {
        guard let loaded else { return false }
        return topicsView.text != loaded.topics || guidanceView.text != loaded.guidance
            || selectedStrictness != loaded.strictness
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Rage Filter"
        view.backgroundColor = DesignSystem.Color.background
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.hidesBackButton = true
        navigationItem.leftBarButtonItem = cancelButton
        navigationItem.rightBarButtonItem = saveButton
        saveButton.isEnabled = false

        strictnessControl.addTarget(self, action: #selector(strictnessChanged), for: .valueChanged)
        strictnessControl.accessibilityLabel = "Strictness"
        fill(strictnessGroup, title: "Strictness", body: strictnessControl, note: strictnessSummary)
        strictnessGroup.isHidden = true

        let topicsNote = UILabel()
        topicsNote.text = "One per line. Posts the model matches to a topic are hidden."
        let topicsGroup = UIStackView()
        fill(topicsGroup, title: "Topics to hide", body: boxed(topicsView, minHeight: 140, label: "Topics to hide"),
             note: topicsNote)

        let guidanceNote = UILabel()
        guidanceNote.text = "Anything else the model should know, in your own words."
        let guidanceGroup = UIStackView()
        fill(guidanceGroup, title: "Extra guidance", body: boxed(guidanceView, minHeight: 88, label: "Extra guidance"),
             note: guidanceNote)

        guidanceHint.text = "Keep science news, even when the headline is loud"
        guidanceHint.font = DesignSystem.Typography.body()
        guidanceHint.textColor = DesignSystem.Color.tertiaryLabel
        guidanceHint.numberOfLines = 0
        guidanceHint.isAccessibilityElement = false
        guidanceView.addManaged(guidanceHint)
        NSLayoutConstraint.activate([
            guidanceHint.topAnchor.constraint(equalTo: guidanceView.topAnchor, constant: Self.cardInsets.top),
            guidanceHint.leadingAnchor.constraint(equalTo: guidanceView.leadingAnchor, constant: Self.cardInsets.left),
            guidanceHint.widthAnchor.constraint(
                equalTo: guidanceView.widthAnchor, constant: -Self.cardInsets.left - Self.cardInsets.right),
        ])

        builtInLabel.font = DesignSystem.Typography.body()
        builtInLabel.textColor = DesignSystem.Color.label
        builtInLabel.numberOfLines = 0
        builtInCard.backgroundColor = DesignSystem.Color.surface
        builtInCard.layer.cornerRadius = Self.cardRadius
        builtInCard.layer.cornerCurve = .continuous
        builtInCard.addManaged(builtInLabel)
        builtInLabel.pinEdges(to: builtInCard, insets: Self.cardInsets)
        fill(builtInGroup, title: "Built-in rules", body: builtInCard, note: builtInNote)
        builtInGroup.isHidden = true

        modelLabel.font = DesignSystem.Typography.metric()
        modelLabel.textColor = DesignSystem.Color.tertiaryLabel
        modelLabel.textAlignment = .center
        modelLabel.numberOfLines = 0

        let stack = content
        for group in [strictnessGroup, topicsGroup, guidanceGroup, builtInGroup, modelLabel] {
            stack.addArrangedSubview(group)
        }
        stack.axis = .vertical
        stack.spacing = DesignSystem.Spacing.xl
        stack.isLayoutMarginsRelativeArrangement = true
        stack.directionalLayoutMargins = .init(top: 16, leading: 16, bottom: 24, trailing: 16)

        scrollView.keyboardDismissMode = .interactive
        scrollView.alwaysBounceVertical = true
        let contentGuide = makeContentGuide()
        view.keyboardLayoutGuide.usesBottomSafeArea = false
        view.addManaged(scrollView)
        scrollView.addManaged(stack)
        view.addManaged(loadingIndicator)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: contentGuide.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: contentGuide.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
            stack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: scrollView.frameLayoutGuide.trailingAnchor),
            loadingIndicator.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            loadingIndicator.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
        setEditable(false)
        load()
    }

    private static let cardRadius: CGFloat = 22
    private static let cardInsets = UIEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)

    /// Sets `group` as one section, the way the Settings list draws its own: a
    /// title, the control or card, and a note under it.
    private func fill(_ group: UIStackView, title: String, body: UIView, note: UILabel) {
        let heading = UILabel()
        heading.text = title
        heading.font = .preferredFont(forTextStyle: .headline)
        heading.adjustsFontForContentSizeCategory = true
        heading.textColor = DesignSystem.Color.secondaryLabel
        heading.numberOfLines = 0
        heading.accessibilityTraits = .header
        note.font = DesignSystem.Typography.metric()
        note.textColor = DesignSystem.Color.secondaryLabel
        note.numberOfLines = 0
        group.axis = .vertical
        group.spacing = DesignSystem.Spacing.s
        for view in [inset(heading), body, inset(note)] { group.addArrangedSubview(view) }
    }

    /// `view` moved in to line up with the words inside a card.
    private func inset(_ view: UIView) -> UIView {
        let box = UIView()
        box.addManaged(view)
        view.pinEdges(to: box, insets: UIEdgeInsets(top: 0, left: Self.cardInsets.left, bottom: 0, right: Self.cardInsets.right))
        return box
    }

    private func boxed(_ textView: UITextView, minHeight: CGFloat, label: String) -> UIView {
        textView.font = DesignSystem.Typography.body()
        textView.backgroundColor = DesignSystem.Color.surface
        textView.textColor = DesignSystem.Color.label
        textView.layer.cornerRadius = Self.cardRadius
        textView.layer.cornerCurve = .continuous
        textView.textContainerInset = Self.cardInsets
        textView.textContainer.lineFragmentPadding = 0
        textView.autocapitalizationType = .none
        textView.isScrollEnabled = false
        textView.accessibilityLabel = label
        textView.heightAnchor.constraint(greaterThanOrEqualToConstant: minHeight).isActive = true
        textView.delegate = self
        return textView
    }

    private func setEditable(_ editable: Bool) {
        topicsView.isEditable = editable
        guidanceView.isEditable = editable
        strictnessControl.isEnabled = editable
        topicsView.alpha = editable ? 1 : 0.5
        guidanceView.alpha = editable ? 1 : 0.5
    }

    private func load() {
        loadingIndicator.startAnimating()
        Task {
            defer { loadingIndicator.stopAnimating() }
            do {
                let config = try await AppEnvironment.shared.api.filterConfig()
                apply(config)
            } catch {
                AppLogger.shared.warn("filter rules load failed: \(error)", category: .settings)
                presentLoadFailure(error)
            }
        }
    }

    private func apply(_ config: FilterConfig) {
        topicsView.text = config.dropTopics.joined(separator: "\n")
        guidanceView.text = config.extraGuidance
        guidanceHint.isHidden = !guidanceView.text.isEmpty
        if let strictness = config.strictness {
            strictnessControl.selectedSegmentIndex = FilterStrictness.allCases.firstIndex(of: strictness) ?? 1
            strictnessSummary.text = strictness.summary
            strictnessGroup.isHidden = false
        }
        if !config.builtInRules.isEmpty {
            builtInLabel.attributedText = Self.ruleList(config.builtInRules)
            builtInGroup.isHidden = false
        }
        if let ollama = config.ollama {
            modelLabel.text = "Judged by \(ollama.model) at \(ollama.host)"
        }
        loaded = (topicsView.text, guidanceView.text, config.strictness)
        setEditable(true)
        showBuiltInState()
        refreshSaveState()
    }

    /// The built-in rules a line each, spaced like rows.
    private static func ruleList(_ rules: [String]) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.paragraphSpacing = 6
        let lines = rules.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: "\n")
        return NSAttributedString(string: lines, attributes: [
            .font: DesignSystem.Typography.body(), .foregroundColor: DesignSystem.Color.label,
            .paragraphStyle: paragraph,
        ])
    }

    /// Dims the built-in rules under Relaxed, which doesn't apply them.
    private func showBuiltInState() {
        let applies = selectedStrictness != .relaxed
        builtInCard.alpha = applies ? 1 : 0.4
        builtInNote.text = applies ? "Applied on top of your topics." : "Relaxed leaves these out."
    }

    private func presentLoadFailure(_ error: any Error) {
        let alert = UIAlertController(
            title: "Couldn't load the filter",
            message: error.localizedDescription,
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Retry", style: .default) { [weak self] _ in self?.load() })
        alert.addAction(UIAlertAction(title: "Back", style: .cancel) { [weak self] _ in
            self?.navigationController?.popViewController(animated: true)
        })
        present(alert, animated: true)
    }

    private func refreshSaveState() {
        saveButton.isEnabled = loaded != nil && isDirty
    }

    @objc private func strictnessChanged() {
        Haptics.selection()
        UIView.transition(with: content, duration: 0.2, options: [.transitionCrossDissolve, .allowUserInteraction]) {
            if let strictness = self.selectedStrictness { self.strictnessSummary.text = strictness.summary }
            self.showBuiltInState()
        }
        refreshSaveState()
    }

    /// Leaves the screen, asking first when there are edits that would be lost.
    @objc private func cancel() {
        guard isDirty else {
            navigationController?.popViewController(animated: true)
            return
        }
        let sheet = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: "Discard Changes", style: .destructive) { [weak self] _ in
            self?.navigationController?.popViewController(animated: true)
        })
        sheet.addAction(UIAlertAction(title: "Keep Editing", style: .cancel))
        sheet.popoverPresentationController?.barButtonItem = cancelButton
        present(sheet, animated: true)
    }

    @objc private func save() {
        guard loaded != nil else { return }
        let topics = topicsView.text
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let guidance = guidanceView.text.trimmingCharacters(in: .whitespacesAndNewlines)
        saveButton.isEnabled = false
        view.endEditing(true)
        Task {
            do {
                _ = try await AppEnvironment.shared.api.patchFilterConfig(
                    FilterPatch(dropTopics: topics, extraGuidance: guidance, strictness: selectedStrictness))
                Haptics.success()
                NotificationCenter.default.post(name: AppSettings.filterRulesDidChange, object: nil)
                navigationController?.popViewController(animated: true)
            } catch {
                AppLogger.shared.warn("filter rules save failed: \(error)", category: .settings)
                refreshSaveState()
                present(AlertFactory.error(error, title: "Couldn't save"), animated: true)
            }
        }
    }
}

extension FilterSettingsViewController: UITextViewDelegate {
    func textViewDidChange(_ textView: UITextView) {
        guidanceHint.isHidden = !guidanceView.text.isEmpty
        refreshSaveState()
    }
}

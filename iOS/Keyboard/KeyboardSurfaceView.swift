import UIKit

/// The keyboard's UIKit surface can be rendered independently of microphone,
/// permissions and model loading. The controller owns every action and result.
@MainActor
final class KeyboardSurfaceView: UIView {
    struct Presentation {
        var status: String
        var primaryTitle = "Dictate"
        var primarySymbol = "mic.fill"
        var primaryEnabled = true
        var showsCancel = false
        var showsInsert = false
        var typingEnabled = true
        var previewText: String? = nil
    }

    var onAction: ((KeyboardInputState.Action) -> Void)?
    var onInputModeList: ((UIView, UIEvent) -> Void)?
    var bottomInset: CGFloat = 0 {
        didSet { invalidateIntrinsicContentSize(); setNeedsLayout() }
    }
    var preferredHeight: CGFloat { 44 + (preview.isHidden ? 0 : 88) + 4 * 52 + 8 + bottomInset }
    var currentStatus: String? { status.text }

    private let status = UILabel()
    private let preview = UITextView()
    private let record = KeyboardKeyButton(modifier: true, toolbar: true)
    private let insert = KeyboardKeyButton(modifier: true, toolbar: true)
    private let cancel = KeyboardKeyButton(modifier: true, toolbar: true)
    private let globe = KeyboardKeyButton(modifier: true)
    private var rows: [[KeyboardKeyButton]] = []
    private var bottom: [KeyboardKeyButton] = []
    private var input = KeyboardInputState()
    private var needsGlobe = true
    private var returnLabel = "return"
    private var typingEnabled = true

    override init(frame: CGRect) {
        super.init(frame: frame)
        status.font = .systemFont(ofSize: 12.5)
        status.numberOfLines = 2
        status.accessibilityIdentifier = "dictationStatus"
        addSubview(status)
        preview.isEditable = false
        preview.isSelectable = false
        preview.font = .systemFont(ofSize: 16)
        preview.textContainerInset = UIEdgeInsets(top: 10, left: 9, bottom: 10, right: 9)
        preview.layer.cornerRadius = 9
        preview.accessibilityIdentifier = "transcriptPreview"
        preview.isHidden = true
        addSubview(preview)
        for button in [record, insert, cancel, globe] { addSubview(button) }
        record.addAction(UIAction { [weak self] _ in self?.onAction?(.dictate) }, for: .touchUpInside)
        insert.addAction(UIAction { [weak self] _ in self?.onAction?(.insert) }, for: .touchUpInside)
        cancel.addAction(UIAction { [weak self] _ in self?.onAction?(.cancel) }, for: .touchUpInside)
        insert.configure(title: "Insert", symbol: nil, label: "Insert transcript")
        cancel.configure(title: nil, symbol: "xmark", label: "Cancel dictation")
        globe.configure(title: nil, symbol: "globe", label: "Next keyboard")
        globe.accessibilityIdentifier = "key.globe"
        globe.addTarget(self, action: #selector(showInputModes(_:event:)), for: .allTouchEvents)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: KeyboardSurfaceView, _: UITraitCollection) in
            view.updateColors()
        }
        rebuildKeys()
        render(.init(status: "FreeFlow"))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: preferredHeight) }

    func render(_ presentation: Presentation) {
        status.text = presentation.status
        record.configure(title: presentation.primaryTitle, symbol: presentation.primarySymbol,
                         label: presentation.primaryTitle == "Stop" ? "Stop recording" : presentation.primaryTitle)
        record.isEnabled = presentation.primaryEnabled
        record.isHidden = presentation.showsInsert
        insert.isHidden = !presentation.showsInsert
        cancel.isHidden = !presentation.showsCancel
        typingEnabled = presentation.typingEnabled
        preview.text = presentation.previewText
        preview.isHidden = presentation.previewText?.isEmpty != false
        updateEnabledKeys()
        updateColors()
        invalidateIntrinsicContentSize()
        setNeedsLayout()
    }

    func setInputState(_ state: KeyboardInputState, needsGlobe: Bool, returnLabel: String) {
        let rebuild = state.page != input.page || self.needsGlobe != needsGlobe || self.returnLabel != returnLabel
        input = state
        self.needsGlobe = needsGlobe
        self.returnLabel = returnLabel
        if rebuild { rebuildKeys() } else { updateKeyLabels() }
        globe.isHidden = !needsGlobe
        setNeedsLayout()
    }

    private func updateColors() {
        let dark = traitCollection.userInterfaceStyle == .dark
        backgroundColor = dark ? UIColor(white: 0.15, alpha: 1) : UIColor(red: 0.81, green: 0.83, blue: 0.85, alpha: 1)
        status.textColor = dark ? UIColor(white: 0.78, alpha: 1) : UIColor(white: 0.29, alpha: 1)
        preview.backgroundColor = dark ? UIColor(white: 0.23, alpha: 1) : UIColor(white: 0.97, alpha: 1)
        preview.textColor = dark ? .white : .black
        (rows.flatMap { $0 } + bottom + [record, insert, cancel, globe]).forEach { $0.updateColors() }
    }

    private func rebuildKeys() {
        (rows.flatMap { $0 } + bottom).forEach { $0.removeFromSuperview() }
        rows = input.rows.enumerated().map { rowIndex, values in
            var buttons = values.map { makeKey(action: .text($0)) }
            if rowIndex == 2 {
                buttons.insert(makeKey(action: input.page == .letters ? .shift : .changeSymbols), at: 0)
                buttons.append(makeKey(action: .delete))
            }
            return buttons
        }
        bottom = [makeKey(action: .changePage), makeKey(action: .space), makeKey(action: .returnKey)]
        updateKeyLabels()
        updateEnabledKeys()
        updateColors()
    }

    private func makeKey(action: KeyboardInputState.Action) -> KeyboardKeyButton {
        let modifier: Bool
        switch action {
        case .text, .space: modifier = false
        default: modifier = true
        }
        let button = KeyboardKeyButton(modifier: modifier)
        button.action = action
        button.addAction(UIAction { [weak self] _ in self?.onAction?(action) }, for: .touchUpInside)
        addSubview(button)
        return button
    }

    private func updateKeyLabels() {
        for button in rows.flatMap({ $0 }) + bottom {
            switch button.action {
            case .text(let value):
                button.configure(title: input.displayed(value), symbol: nil, label: input.displayed(value))
                button.accessibilityIdentifier = "key.\(value)"
            case .shift:
                let symbol = input.shift == .locked ? "capslock.fill" : (input.shift == .once ? "shift.fill" : "shift")
                button.configure(title: nil, symbol: symbol, label: input.shift == .locked ? "Caps Lock" : "Shift")
                button.accessibilityValue = input.shift == .off ? "Off" : "On"
            case .delete: button.configure(title: nil, symbol: "delete.left", label: "Delete")
            case .changeSymbols:
                button.configure(title: input.page == .symbols ? "123" : "#+=", symbol: nil, label: "More symbols")
            case .changePage:
                let label = input.page == .letters ? "123" : "ABC"
                button.configure(title: label, symbol: nil, label: input.page == .letters ? "Numbers" : "Letters")
            case .space:
                button.configure(title: "FreeFlow", symbol: nil, label: "Space")
                button.accessibilityIdentifier = "key.space"
            case .returnKey:
                button.configure(title: returnLabel, symbol: nil, label: returnLabel == "return" ? "Return" : returnLabel)
                button.accessibilityIdentifier = "key.return"
            default: break
            }
        }
    }

    private func updateEnabledKeys() {
        (rows.flatMap { $0 } + bottom).forEach { $0.isEnabled = typingEnabled }
        // Changing keyboards remains available even while dictation is busy.
        globe.isEnabled = true
    }

    @objc private func showInputModes(_ sender: UIButton, event: UIEvent) {
        onInputModeList?(sender, event)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = bounds.width
        let toolbarY: CGFloat = 0
        let left: CGFloat
        let right: CGFloat
        if insert.isHidden {
            record.frame = CGRect(x: 4, y: toolbarY, width: 88, height: 44)
            cancel.frame = CGRect(x: width - 48, y: toolbarY, width: 44, height: 44)
            left = 98
            right = cancel.isHidden ? 8 : 52
        } else {
            cancel.frame = CGRect(x: 4, y: toolbarY, width: 44, height: 44)
            insert.frame = CGRect(x: width - 78, y: toolbarY, width: 74, height: 44)
            left = 54
            right = 84
        }
        status.frame = CGRect(x: left, y: 3, width: max(0, width - left - right), height: 38)
        var y: CGFloat = 44
        if !preview.isHidden {
            preview.frame = CGRect(x: 7, y: y + 2, width: max(0, width - 14), height: 80)
            y += 88
        }
        for (index, buttons) in rows.enumerated() {
            let inset: CGFloat = index == 1 && input.page == .letters ? 6 : 0
            if index == 2 {
                let side = max(44, width * 0.115)
                buttons.first?.frame = CGRect(x: 0, y: y, width: side, height: 52)
                buttons.last?.frame = CGRect(x: width - side, y: y, width: side, height: 52)
                let letters = Array(buttons.dropFirst().dropLast())
                let middleInset: CGFloat = input.page == .letters ? 9 : 16
                let keyWidth = max(0, width - 2 * side - 2 * middleInset) / CGFloat(letters.count)
                for (column, button) in letters.enumerated() {
                    button.frame = CGRect(x: side + middleInset + CGFloat(column) * keyWidth, y: y, width: keyWidth, height: 52)
                }
            } else {
                let keyWidth = max(0, width - 2 * inset) / CGFloat(buttons.count)
                for (column, button) in buttons.enumerated() {
                    button.frame = CGRect(x: inset + CGFloat(column) * keyWidth, y: y, width: keyWidth, height: 52)
                }
            }
            y += 52
        }
        guard bottom.count == 3 else { return }
        let pageWidth: CGFloat = 48
        let globeWidth: CGFloat = needsGlobe ? 44 : 0
        let returnWidth = min(96, max(76, width * 0.22))
        bottom[0].frame = CGRect(x: 0, y: y, width: pageWidth, height: 52)
        globe.frame = CGRect(x: pageWidth, y: y, width: globeWidth, height: 52)
        let spaceStart = pageWidth + globeWidth
        bottom[1].frame = CGRect(x: spaceStart, y: y, width: max(0, width - spaceStart - returnWidth), height: 52)
        bottom[2].frame = CGRect(x: width - returnWidth, y: y, width: returnWidth, height: 52)
    }
}

@MainActor
private final class KeyboardKeyButton: UIButton {
    var action: KeyboardInputState.Action?
    private let keycap = UIView()
    private let modifier: Bool
    private let toolbar: Bool

    init(modifier: Bool, toolbar: Bool = false) {
        self.modifier = modifier
        self.toolbar = toolbar
        super.init(frame: .zero)
        keycap.isUserInteractionEnabled = false
        keycap.layer.cornerRadius = toolbar ? 14 : 5
        insertSubview(keycap, at: 0)
        isAccessibilityElement = true
        accessibilityTraits = toolbar ? [.button] : [.button, .keyboardKey]
        titleLabel?.adjustsFontSizeToFitWidth = true
        titleLabel?.minimumScaleFactor = 0.75
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(title: String?, symbol: String?, label: String) {
        setTitle(title, for: .normal)
        let configuration = UIImage.SymbolConfiguration(pointSize: toolbar ? 14 : 20, weight: .regular)
        setImage(symbol.flatMap { UIImage(systemName: $0, withConfiguration: configuration) }, for: .normal)
        titleLabel?.font = .systemFont(ofSize: toolbar ? 13 : (title?.count == 1 ? 24 : 16), weight: toolbar ? .medium : .regular)
        accessibilityLabel = label
        updateColors()
    }

    override var isHighlighted: Bool { didSet { updateColors() } }
    override var isEnabled: Bool { didSet { alpha = isEnabled ? 1 : 0.4 } }

    func updateColors() {
        let dark = traitCollection.userInterfaceStyle == .dark
        let normal = dark ? UIColor(white: modifier ? 0.26 : 0.39, alpha: 1)
                          : (modifier ? UIColor(red: 0.67, green: 0.70, blue: 0.74, alpha: 1) : .white)
        keycap.backgroundColor = isHighlighted ? (dark ? UIColor(white: 0.51, alpha: 1) : UIColor(white: 0.78, alpha: 1)) : normal
        let text: UIColor = dark ? .white : .black
        setTitleColor(text, for: .normal)
        tintColor = text
        keycap.layer.shadowColor = UIColor.black.cgColor
        keycap.layer.shadowOffset = CGSize(width: 0, height: 1)
        keycap.layer.shadowRadius = 0
        keycap.layer.shadowOpacity = toolbar ? 0 : (dark ? 0.5 : 0.2)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        keycap.frame = bounds.insetBy(dx: 3, dy: toolbar ? 6 : 4)
        sendSubviewToBack(keycap)
        if toolbar, let imageView, let image = imageView.image,
           let titleLabel, let title = title(for: .normal), !title.isEmpty {
            let imageSize = image.size
            let titleSize = titleLabel.sizeThatFits(bounds.size)
            let total = imageSize.width + 6 + titleSize.width
            let x = (bounds.width - total) / 2
            imageView.frame = CGRect(x: x, y: (bounds.height - imageSize.height) / 2,
                                     width: imageSize.width, height: imageSize.height)
            titleLabel.frame = CGRect(x: x + imageSize.width + 6, y: 0,
                                      width: titleSize.width, height: bounds.height)
        }
    }
}

import AppKit
import SwiftUI

extension FinderTagColor {
    var nsColor: NSColor {
        switch self {
        case .gray: .systemGray
        case .green: .systemGreen
        case .purple: .systemPurple
        case .blue: .systemBlue
        case .yellow: .systemYellow
        case .red: .systemRed
        case .orange: .systemOrange
        }
    }
}

final class FinderTagDotView: NSView {
    private var tagColor: NSColor = .clear

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = 4
        // Keep a blue tag distinct from the active selection background.
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.9).cgColor
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 8),
            heightAnchor.constraint(equalToConstant: 8)
        ])
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
    }

    func configure(tag: FinderTag, color: FinderTagColor) {
        tagColor = color.nsColor
        layer?.backgroundColor = tagColor.cgColor
        layer?.cornerRadius = 4
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.9).cgColor
        toolTip = tag.name
        setAccessibilityLabel(tag.name)
    }

    func clear() {
        tagColor = .clear
        layer?.backgroundColor = nil
        toolTip = nil
        setAccessibilityLabel(nil)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        layer?.backgroundColor = tagColor.cgColor
        layer?.borderColor = NSColor.white.withAlphaComponent(0.9).cgColor
    }
}

final class FileTextTableCellView: NSTableCellView {
    /// Space between the cell's edges and its text, on each side.
    static let horizontalInset: CGFloat = 6
    let valueField: SelectionAwareTextField

    init(identifier: NSUserInterfaceItemIdentifier) {
        let field = FileTableView.Coordinator.makeLabelField()
        self.valueField = field
        super.init(frame: .zero)
        self.identifier = identifier
        self.textField = field
        field.translatesAutoresizingMaskIntoConstraints = false
        addSubview(field)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.horizontalInset),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.horizontalInset),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
            field.heightAnchor.constraint(lessThanOrEqualTo: heightAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        valueField.stringValue = ""
        valueField.alignment = FileTableView.alignment(for: .kind)
        valueField.textColor = .labelColor
        toolTip = nil
        setAccessibilityLabel(nil)
    }

    /// `annotation` explains an unfinished value (#206) in the help tag and to VoiceOver.
    func configure(text: String, alignment: NSTextAlignment, annotation: String? = nil) {
        valueField.stringValue = text
        valueField.alignment = alignment
        toolTip = annotation
        setAccessibilityLabel(annotation)
    }
}

final class FileNameTableCellView: NSTableCellView {
    let iconView: NSImageView
    let nameField: SelectionAwareTextField
    let contentStack: NSStackView
    private var activeTagDots: [FinderTagDotView] = []
    private var pooledTagDots: [FinderTagDotView] = []
    private var appliedTags: [FinderTag] = []
    var representedIconPath: String?

    init(identifier: NSUserInterfaceItemIdentifier) {
        let icon = NSImageView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        self.iconView = icon

        let field = FileTableView.Coordinator.makeLabelField()
        field.lineBreakMode = .byTruncatingMiddle
        field.alignment = FileTableView.alignment(for: .name)
        field.translatesAutoresizingMaskIntoConstraints = false
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        self.nameField = field

        let stack = NSStackView(views: [field])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.setHuggingPriority(.required, for: .horizontal)
        self.contentStack = stack

        super.init(frame: .zero)
        self.identifier = identifier
        self.imageView = icon
        self.textField = field
        addSubview(icon)
        addSubview(stack)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: FileTableView.nameColumnIconLeadingInset),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: FileTableView.nameColumnIconWidth),
            icon.heightAnchor.constraint(equalToConstant: FileTableView.nameColumnIconWidth),
            stack.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: FileTableView.nameColumnIconTextSpacing),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -6),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.heightAnchor.constraint(lessThanOrEqualTo: heightAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        representedIconPath = nil
        nameField.stringValue = ""
        nameField.textColor = .labelColor
        iconView.image = nil
        applyTags([])
        toolTip = nil
        setAccessibilityLabel(nil)
    }

    func configure(name: String, image: NSImage, tags: [FinderTag], iconPath: String?) {
        representedIconPath = iconPath
        iconView.image = image
        nameField.stringValue = name
        applyTags(tags)
        let description = tags.isEmpty ? name : name + " — " + tags.map(\.name).joined(separator: ", ")
        toolTip = description
        setAccessibilityLabel(description)
    }

    private func applyTags(_ tags: [FinderTag]) {
        guard appliedTags != tags else { return }
        appliedTags = tags
        let coloredTags = tags.compactMap { tag -> (FinderTag, FinderTagColor)? in
            guard let color = FinderTagColor(rawValue: tag.color) else { return nil }
            return (tag, color)
        }
        while activeTagDots.count > coloredTags.count {
            let dot = activeTagDots.removeLast()
            dot.clear()
            contentStack.removeArrangedSubview(dot)
            dot.removeFromSuperview()
            pooledTagDots.append(dot)
        }
        while activeTagDots.count < coloredTags.count {
            let dot = pooledTagDots.popLast() ?? FinderTagDotView()
            activeTagDots.append(dot)
            contentStack.addArrangedSubview(dot)
        }
        for (dot, (tag, color)) in zip(activeTagDots, coloredTags) {
            dot.configure(tag: tag, color: color)
        }
    }
}

final class SelectionAwareTextField: NSTextField {
    override func draw(_ dirtyRect: NSRect) {
        if let tableView = enclosingScrollView?.documentView as? NSTableView {
            let row = tableView.row(for: self)
            let activeSelection = row >= 0
                && tableView.selectedRowIndexes.contains(row)
                && (tableView.rowView(atRow: row, makeIfNecessary: false) as? FlatTableRowView)?.isActive == true
            textColor = activeSelection ? .white : .labelColor
        }
        super.draw(dirtyRect)
    }
}

final class SelectionAwareImageView: NSImageView {
    let normalTint: NSColor

    init(image: NSImage, normalTint: NSColor) {
        self.normalTint = normalTint
        super.init(frame: .zero)
        self.image = image
        contentTintColor = normalTint
    }

    required init?(coder: NSCoder) {
        normalTint = .secondaryLabelColor
        super.init(coder: coder)
    }
}

final class FlatTableRowView: NSTableRowView {
    var isActive: Bool
    var colorScheme: ColorScheme
    var hasFileSelection = false
    var isQuickSearchPreview = false

    init(identifier: NSUserInterfaceItemIdentifier, isActive: Bool, colorScheme: ColorScheme) {
        self.isActive = isActive
        self.colorScheme = colorScheme
        super.init(frame: .zero)
        self.identifier = identifier
    }

    required init?(coder: NSCoder) {
        isActive = false
        colorScheme = .light
        super.init(coder: coder)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        hasFileSelection = false
        isQuickSearchPreview = false
    }

    override func drawBackground(in dirtyRect: NSRect) {
        let backgroundColor: NSColor
        if hasFileSelection {
            backgroundColor = isActive
                ? (colorScheme == .dark
                    ? NSColor(srgbRed: CGFloat(0x4A) / 255, green: CGFloat(0x62) / 255, blue: CGFloat(0x80) / 255, alpha: 1)
                    : .systemBlue)
                : (colorScheme == .dark
                    ? NSColor(srgbRed: CGFloat(0x45) / 255, green: CGFloat(0x48) / 255, blue: CGFloat(0x4C) / 255, alpha: 1)
                    : NSColor(srgbRed: CGFloat(0xDE) / 255, green: CGFloat(0xE3) / 255, blue: CGFloat(0xEA) / 255, alpha: 1))
        } else if isQuickSearchPreview {
            backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.2)
        } else {
            backgroundColor = colorScheme == .dark
                ? NSColor(srgbRed: CGFloat(0x1C) / 255, green: CGFloat(0x1E) / 255, blue: CGFloat(0x21) / 255, alpha: 1)
                : NSColor(srgbRed: CGFloat(0xFC) / 255, green: CGFloat(0xFC) / 255, blue: CGFloat(0xFD) / 255, alpha: 1)
        }

        backgroundColor.setFill()
        dirtyRect.fill()
    }

    override func drawSelection(in dirtyRect: NSRect) {
        // Neutralize NSTableRowView's theme-dependent selection overlay. The
        // flat selection is already rendered by drawBackground(in:).
    }

    override func drawSeparator(in dirtyRect: NSRect) {
        NSColor.separatorColor.withAlphaComponent(0.16).setFill()
        dirtyRect.fill()
    }
}

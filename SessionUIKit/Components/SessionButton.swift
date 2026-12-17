// Copyright © 2022 Rangeproof Pty Ltd. All rights reserved.

import UIKit

public final class SessionButton: UIButton {
    public enum Style {
        case bordered
        case borderless
        case destructive
        case destructiveBorderless
        case filled
    }
    
    public enum Size {
        case small
        case medium
        case large
    }
    
    /// A view rendered as an image within the title, such as the PRO badge
    public struct InlineImage: Equatable {
        /// Marks where the image goes in the title; without it the image follows the title
        public static let marker: String = "\u{FFFC}"
        
        public let cacheKey: UIView.CachedImageKey
        public let accessibilityLabel: String?
        let viewGenerator: @MainActor () -> UIView
        
        public init(
            cacheKey: UIView.CachedImageKey,
            accessibilityLabel: String?,
            viewGenerator: @MainActor @escaping () -> UIView
        ) {
            self.cacheKey = cacheKey
            self.accessibilityLabel = accessibilityLabel
            self.viewGenerator = viewGenerator
        }
        
        public static func == (lhs: InlineImage, rhs: InlineImage) -> Bool {
            return (
                lhs.cacheKey == rhs.cacheKey &&
                lhs.accessibilityLabel == rhs.accessibilityLabel
            )
        }
    }
    
    public struct Info: Equatable {
        public let style: Style
        public let title: String
        public let inlineImage: InlineImage?
        public let isEnabled: Bool
        public let accessibility: Accessibility?
        public let minWidth: CGFloat
        public let onTap: @MainActor () -> ()
        
        public init(
            style: Style,
            title: String,
            inlineImage: InlineImage? = nil,
            isEnabled: Bool,
            accessibility: Accessibility? = nil,
            minWidth: CGFloat = 0,
            onTap: @MainActor @escaping () -> ()
        ) {
            self.style = style
            self.title = title
            self.inlineImage = inlineImage
            self.isEnabled = isEnabled
            self.accessibility = accessibility
            self.onTap = onTap
            self.minWidth = minWidth
        }
        
        public static func == (lhs: SessionButton.Info, rhs: SessionButton.Info) -> Bool {
            return (
                lhs.style == rhs.style &&
                lhs.title == rhs.title &&
                lhs.inlineImage == rhs.inlineImage &&
                lhs.isEnabled == rhs.isEnabled &&
                lhs.accessibility == rhs.accessibility &&
                lhs.minWidth == rhs.minWidth
            )
        }
    }
    
    public var style: Style {
        didSet {
            guard style != oldValue else { return }
            
            setup(style: style)
        }
    }
    
    public override var isEnabled: Bool {
        didSet {
            guard isEnabled else {
                setThemeTitleColor(
                    {
                        switch style {
                            case .bordered, .borderless, .destructive,
                                .destructiveBorderless:
                                return .disabled
                            
                            case .filled: return .white
                        }
                    }(),
                    for: .normal
                )
                setThemeBackgroundColor(
                    {
                        switch style {
                            case .bordered, .borderless, .destructive,
                                .destructiveBorderless:
                                return .clear
                            
                            case .filled: return .disabled
                        }
                    }(),
                    for: .normal
                )
                setThemeBackgroundColor(nil, for: .highlighted)
                
                themeBorderColor = {
                    switch style {
                        case .bordered, .destructive: return .disabled
                        case .filled, .borderless, .destructiveBorderless: return nil
                    }
                }()
                return
            }
            
            // If we enable the button they just re-apply the existing style
            setup(style: style)
        }
    }
    
    private var inlineImageTitle: (title: String, inlineImage: InlineImage)?
    
    /// Sets the title, with `inlineImage` placed at `InlineImage.marker` in the title (or after it if there is no marker)
    public func setTitle(_ title: String, inlineImage: InlineImage?) {
        guard let inlineImage: InlineImage = inlineImage else {
            inlineImageTitle = nil
            setAttributedTitle(nil, for: .normal)
            setTitle(title, for: .normal)
            return
        }
        
        inlineImageTitle = (title, inlineImage)
        setTitle(title.replacingOccurrences(of: InlineImage.marker, with: ""), for: .normal)
        updateInlineImageTitle()
    }
    
    /// Returns the frame of the inline image in the coordinate space of `view`, or `nil` while the title has none
    ///
    /// The image is drawn as part of the title, so this is what lets something else sit on top of it (eg. an accessibility element
    /// for the image alone, as the button is a single element).
    public func inlineImageFrame(in view: UIView) -> CGRect? {
        guard inlineImageTitle != nil, let titleLabel: UILabel = titleLabel else { return nil }
        
        layoutIfNeeded()
        
        return titleLabel.firstAttachmentFrame().map { titleLabel.convert($0, to: view) }
    }
    
    /// An attributed title ignores the title colour, so it is rebuilt whenever the title colour changes (including theme changes)
    public override func setTitleColor(_ color: UIColor?, for state: UIControl.State) {
        super.setTitleColor(color, for: state)
        
        guard state == .normal else { return }
        
        updateInlineImageTitle()
    }
    
    private func updateInlineImageTitle() {
        guard let (title, inlineImage) = inlineImageTitle else { return }
        
        let font: UIFont = (titleLabel?.font ?? .boldSystemFont(ofSize: Values.mediumFontSize))
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: (titleColor(for: .normal) ?? .white)
        ]
        let image: UIImage = UIView.image(for: inlineImage.cacheKey, generator: inlineImage.viewGenerator)
        let attachment: NSTextAttachment = NSTextAttachment(image: image)
        attachment.accessibilityLabel = inlineImage.accessibilityLabel
        attachment.bounds = CGRect(
            x: 0,
            y: ((font.capHeight - image.size.height) / 2),
            width: image.size.width,
            height: image.size.height
        )
        
        let parts: [String] = (title.contains(InlineImage.marker) ?
            title.components(separatedBy: InlineImage.marker) :
            [title + " ", ""]
        )
        let result: NSMutableAttributedString = NSMutableAttributedString()
        
        parts.enumerated().forEach { index, part in
            if index > 0 {
                result.append(NSAttributedString(attachment: attachment))
            }
            
            result.append(NSAttributedString(string: part, attributes: attributes))
        }
        
        setAttributedTitle(result, for: .normal)
    }
    
    // MARK: - Initialization
    
    public init(style: Style, size: Size) {
        self.style = style
        
        super.init(frame: .zero)
        
        setup(size: size)
        setup(style: style)
    }
    
    override init(frame: CGRect) {
        preconditionFailure("Use init(style:) instead.")
    }
    
    required init?(coder: NSCoder) {
        preconditionFailure("Use init(style:) instead.")
    }
    
    private func setup(size: Size) {
        clipsToBounds = true
        let spacing: CGFloat = (size == .small ? Values.smallSpacing : Values.largeSpacing)
        contentEdgeInsets = UIEdgeInsets(
            top: 0,
            left: spacing,
            bottom: 0,
            right: spacing
        )
        titleLabel?.font = .boldSystemFont(ofSize: (size == .small ?
            Values.smallFontSize :
            Values.mediumFontSize
        ))
        
        let height: CGFloat = {
            switch size {
                case .small: return Values.smallButtonHeight
                case .medium: return Values.mediumButtonHeight
                case .large: return Values.largeButtonHeight
            }
        }()
        set(.height, to: height)
        layer.cornerRadius = {
            switch style {
                case .borderless, .destructiveBorderless: return 5
                default: return (height / 2)
            }
        }()
    }

    private func setup(style: Style) {
        setThemeTitleColor(
            {
                switch style {
                    case .bordered, .borderless: return .sessionButton_text
                    case .destructive, .destructiveBorderless: return .sessionButton_destructiveText
                    case .filled: return .sessionButton_filledText
                }
            }(),
            for: .normal
        )
        setThemeTitleColor(
            {
                switch style {
                    case .borderless: return .highlighted(.sessionButton_text)
                    case .destructiveBorderless: return .highlighted(.sessionButton_destructiveText)
                    case .bordered, .destructive, .filled: return nil
                }
            }(),
            for: .highlighted
        )
        
        setThemeBackgroundColor(
            {
                switch style {
                    case .bordered: return .sessionButton_background
                    case .destructive: return .sessionButton_destructiveBackground
                    case .borderless, .destructiveBorderless: return .clear
                    case .filled: return .sessionButton_filledBackground
                }
            }(),
            for: .normal
        )
        setThemeBackgroundColor(
            {
                switch style {
                    case .bordered: return .sessionButton_highlight
                    case .destructive: return .sessionButton_destructiveHighlight
                    case .borderless, .destructiveBorderless: return nil
                    case .filled: return .sessionButton_filledHighlight
                }
            }(),
            for: .highlighted
        )
        
        layer.borderWidth = {
            switch style {
                case .borderless, .destructiveBorderless: return 0
                default: return 1
            }
        }()
        themeBorderColor = {
            switch style {
                case .bordered: return .sessionButton_border
                case .destructive: return .sessionButton_destructiveBorder
                case .filled, .borderless, .destructiveBorderless: return nil
            }
        }()
    }
}

// MARK: - Convenience

public extension SessionButton.InlineImage {
    static func proBadge(size: SessionProBadge.Size = .small) -> SessionButton.InlineImage {
        return SessionButton.InlineImage(
            cacheKey: .themedKey(size.cacheKey, themeBackgroundColor: .primary),
            accessibilityLabel: SessionProBadge.accessibilityLabel,
            viewGenerator: { SessionProBadge(size: size) }
        )
    }
}

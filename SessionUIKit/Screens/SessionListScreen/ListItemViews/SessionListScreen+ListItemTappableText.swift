// Copyright © 2025 Rangeproof Pty Ltd. All rights reserved.

import SwiftUI
import DifferenceKit

// MARK: - ListItemTappableText

public struct ListItemTappableText: View {
    public struct Info: Equatable, Hashable, Differentiable {
        let text: String
        let font: UIFont
        let themeForegroundColor: ThemeValue
        let imageAttachment: SessionListScreenContent.TextInfo.ImageAttachment?
        
        /// Gives the image its own accessibility element with this identifier, as it is otherwise part of the text's element
        let imageAccessibilityIdentifier: String?
        let onTextTap: (@MainActor @Sendable () -> Void)?
        let onImageTap: (@MainActor @Sendable () -> Void)?
        
        public init(
            text: String,
            font: UIFont,
            themeForegroundColor: ThemeValue = .textPrimary,
            imageAttachment: SessionListScreenContent.TextInfo.ImageAttachment? = nil,
            imageAccessibilityIdentifier: String? = nil,
            onTextTap: (@MainActor @Sendable () -> Void)? = nil,
            onImageTap: (@MainActor @Sendable () -> Void)? = nil
        ) {
            self.text = text
            self.font = font
            self.themeForegroundColor = themeForegroundColor
            self.imageAttachment = imageAttachment
            self.imageAccessibilityIdentifier = imageAccessibilityIdentifier
            self.onTextTap = onTextTap
            self.onImageTap = onImageTap
        }
        
        public static func == (lhs: Info, rhs: Info) -> Bool {
            return
                lhs.text == rhs.text &&
                lhs.font == rhs.font &&
                lhs.themeForegroundColor == rhs.themeForegroundColor &&
                lhs.imageAttachment?.position == rhs.imageAttachment?.position &&
                lhs.imageAttachment?.cacheKey == rhs.imageAttachment?.cacheKey &&
                lhs.imageAttachment?.accessibilityLabel == rhs.imageAttachment?.accessibilityLabel &&
                lhs.imageAccessibilityIdentifier == rhs.imageAccessibilityIdentifier
        }
        
        public func hash(into hasher: inout Hasher) {
            text.hash(into: &hasher)
            font.hash(into: &hasher)
            themeForegroundColor.hash(into: &hasher)
            imageAttachment?.position.hash(into: &hasher)
            imageAttachment?.cacheKey.hash(into: &hasher)
            imageAttachment?.accessibilityLabel.hash(into: &hasher)
            imageAccessibilityIdentifier.hash(into: &hasher)
        }
        
        @MainActor public func makeAttributedString(spacing: String = " ") -> ThemedAttributedString {
            let base = ThemedAttributedString()
            
            if
                let imageAttachment: SessionListScreenContent.TextInfo.ImageAttachment = imageAttachment,
                imageAttachment.position == .leading
            {
                base.append(
                    ThemedAttributedString(
                        image: UIView.image(
                            for: imageAttachment.cacheKey,
                            generator: imageAttachment.viewGenerator
                        ),
                        accessibilityLabel: imageAttachment.accessibilityLabel,
                        font: font
                    )
                )
                base.append(NSAttributedString(string: spacing))
            }
            
            base.append(
                ThemedAttributedString(
                    string: text,
                    attributes: [
                        .font: font as Any,
                        .themeForegroundColor: themeForegroundColor
                    ]
                )
            )
            
            if
                let imageAttachment: SessionListScreenContent.TextInfo.ImageAttachment = imageAttachment,
                imageAttachment.position == .trailing
            {
                base.append(NSAttributedString(string: spacing))
                base.append(
                    ThemedAttributedString(
                        image: UIView.image(
                            for: imageAttachment.cacheKey,
                            generator: imageAttachment.viewGenerator
                        ),
                        accessibilityLabel: imageAttachment.accessibilityLabel,
                        font: font
                    )
                )
            }
            
            return base
        }
    }
    
    let info: Info
    let height: CGFloat
    let accessibility: Accessibility?
    let onAnyTap: (@MainActor() -> Void)?
    
    /// The frame of the image within the text, while it has its own accessibility element
    @State private var imageFrame: CGRect?
    
    /// - Parameter accessibility: Applied to the text alone, so that it doesn't reach the image's own element (when it has one)
    public init(info: Info, height: CGFloat, accessibility: Accessibility? = nil, onAnyTap: (() -> Void)? = nil) {
        self.info = info
        self.height = height
        self.accessibility = accessibility
        self.onAnyTap = onAnyTap
    }
    
    public var body: some View {
        AttributedLabel(
            info.makeAttributedString(),
            alignment: .center,
            maxWidth: (UIScreen.main.bounds.width - Values.mediumSpacing * 2 - Values.largeSpacing * 2),
            onTextTap: {
                info.onTextTap?()
                onAnyTap?()
            },
            onImageTap: {
                info.onImageTap?()
                onAnyTap?()
            },
            onAttachmentFrameChange: (info.imageAccessibilityIdentifier == nil ? nil : { imageFrame = $0 })
        )
        .fixedSize(horizontal: false, vertical: true)
        .accessibility(accessibility)
        .overlay(alignment: .topLeading) {
            if let identifier: String = info.imageAccessibilityIdentifier, let imageFrame: CGRect = imageFrame {
                /// Nearly clear rather than clear, as a fully transparent view can be left out of the accessibility tree
                Rectangle()
                    .fill(Color.black.opacity(0.001))
                    .frame(width: imageFrame.width, height: imageFrame.height)
                    .offset(x: imageFrame.minX, y: imageFrame.minY)
                    .allowsHitTesting(false)
                    .accessibilityElement()
                    .accessibilityIdentifier(identifier)
                    .accessibilityLabel(info.imageAttachment?.accessibilityLabel ?? "")
                    .accessibilityAddTraits(.isImage)
            }
        }
        .padding(.horizontal, Values.mediumSpacing)
    }
}


// Copyright © 2025 Rangeproof Pty Ltd. All rights reserved.

import UIKit

public extension UILabel {
    /// Appends a rendered snapshot of `view` as an inline image attachment.
    @MainActor func attachTrailing(
        cacheKey: CachedImageKey?,
        accessibilityLabel: String? = nil,
        viewGenerator: (() -> UIView)?,
        spacing: String = " "
    ) {
        guard let cacheKey, let viewGenerator else { return }

        let base = ThemedAttributedString()
        if let existing = attributedText, existing.length > 0 {
            base.append(existing)
        }
        else if let t = text {
            base.append(NSAttributedString(string: t, attributes: [.font: font as Any, .foregroundColor: textColor as Any]))
        }

        let image: UIImage = UIView.image(for: cacheKey, generator: viewGenerator)
        base.append(NSAttributedString(string: spacing))
        base.append(
            ThemedAttributedString(
                image: image,
                accessibilityLabel: accessibilityLabel,
                font: font
            )
        )

        themeAttributedText = base
        numberOfLines = 0
        lineBreakMode = .byWordWrapping
    }
    
    func isPointOnAttachment(_ point: CGPoint, hitPadding: CGFloat = 0) -> Bool {
        guard let attributed = attributedText, attributed.length > 0 else { return false }

        let layoutManager = NSLayoutManager()
        let textContainer = NSTextContainer(size: CGSize(width: bounds.width, height: .greatestFiniteMagnitude))
        textContainer.lineFragmentPadding = 0
        textContainer.maximumNumberOfLines = numberOfLines
        textContainer.lineBreakMode = lineBreakMode

        let textStorage = NSTextStorage(attributedString: attributed)
        textStorage.addLayoutManager(layoutManager)
        layoutManager.addTextContainer(textContainer)
        layoutManager.ensureLayout(for: textContainer)

        let glyphRange = layoutManager.glyphRange(for: textContainer)
        if glyphRange.length == 0 { return false }

        // Find which line fragment contains the point
        var lineOrigin = CGPoint.zero
        var lineRect = CGRect.zero
        var foundLine = false
        
        layoutManager.enumerateLineFragments(forGlyphRange: glyphRange) { rect, usedRect, _, _, stop in
            if rect.contains(CGPoint(x: 0, y: point.y)) {
                lineRect = usedRect
                lineOrigin = rect.origin
                foundLine = true
                stop.pointee = true
            }
        }
        
        guard foundLine else { return false }

        // Calculate horizontal offset for this specific line
        let xOffset: CGFloat = horizontalOffset(lineOrigin: lineOrigin, lineWidth: lineRect.width)

        let pt = CGPoint(x: point.x - xOffset, y: point.y)
        
        // Check if point is within text bounds with padding
        let textBounds = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
        if !textBounds.insetBy(dx: -hitPadding, dy: -hitPadding).contains(pt) { return false }

        let idx = layoutManager.characterIndex(for: pt, in: textContainer, fractionOfDistanceBetweenInsertionPoints: nil)
        guard idx < attributed.length else { return false }

        var range = NSRange(location: 0, length: 0)
        guard attributed.attribute(.attachment, at: idx, effectiveRange: &range) is NSTextAttachment else {
            return false
        }

        let attGlyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        let attRect = layoutManager.boundingRect(forGlyphRange: attGlyphRange, in: textContainer)
        return attRect.insetBy(dx: -hitPadding, dy: -hitPadding).contains(pt)
    }
    
    /// Returns the frame of the first image attachment in the label's text, in the label's coordinate space, or `nil` if there is none
    ///
    /// An attachment is drawn as part of the text, so this is what lets something else (eg. an accessibility element) sit on top of it.
    func firstAttachmentFrame() -> CGRect? {
        guard let attributed = attributedText, attributed.length > 0, bounds.width > 0 else { return nil }
        
        var attachmentRange: NSRange?
        attributed.enumerateAttribute(.attachment, in: NSRange(location: 0, length: attributed.length)) { value, range, stop in
            guard value is NSTextAttachment else { return }
            
            attachmentRange = range
            stop.pointee = true
        }
        
        guard let attachmentRange: NSRange = attachmentRange else { return nil }
        
        let layoutManager = NSLayoutManager()
        let textContainer = NSTextContainer(size: CGSize(width: bounds.width, height: .greatestFiniteMagnitude))
        textContainer.lineFragmentPadding = 0
        textContainer.maximumNumberOfLines = numberOfLines
        textContainer.lineBreakMode = lineBreakMode
        
        let textStorage = NSTextStorage(attributedString: attributed)
        textStorage.addLayoutManager(layoutManager)
        layoutManager.addTextContainer(textContainer)
        layoutManager.ensureLayout(for: textContainer)
        
        let attGlyphRange = layoutManager.glyphRange(forCharacterRange: attachmentRange, actualCharacterRange: nil)
        
        guard attGlyphRange.length > 0, attGlyphRange.location < layoutManager.numberOfGlyphs else { return nil }
        
        let lineRect: CGRect = layoutManager.lineFragmentRect(forGlyphAt: attGlyphRange.location, effectiveRange: nil)
        let lineUsedRect: CGRect = layoutManager.lineFragmentUsedRect(forGlyphAt: attGlyphRange.location, effectiveRange: nil)
        let attRect = layoutManager.boundingRect(forGlyphRange: attGlyphRange, in: textContainer)
        
        /// A label centres its text vertically when it is taller than the text
        let textHeight: CGFloat = layoutManager.usedRect(for: textContainer).height
        
        return attRect.offsetBy(
            dx: horizontalOffset(lineOrigin: lineRect.origin, lineWidth: lineUsedRect.width),
            dy: max(0, (bounds.height - textHeight) / 2)
        )
    }
    
    /// Returns how far a line of text `lineWidth` wide is shifted to follow the label's alignment
    private func horizontalOffset(lineOrigin: CGPoint, lineWidth: CGFloat) -> CGFloat {
        switch textAlignment {
            case .center:
                return lineOrigin.x + (lineWidth < bounds.width ? (bounds.width - lineWidth) / 2.0 : 0)
            case .right:
                return lineOrigin.x + (lineWidth < bounds.width ? bounds.width - lineWidth : 0)
            case .natural where effectiveUserInterfaceLayoutDirection == .rightToLeft:
                return lineOrigin.x + (lineWidth < bounds.width ? bounds.width - lineWidth : 0)
            default:
                return lineOrigin.x
        }
    }
}

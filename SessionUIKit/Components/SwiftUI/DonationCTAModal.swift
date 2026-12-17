// Copyright © 2025 Rangeproof Pty Ltd. All rights reserved.

import SwiftUI
import Lucide
import Combine

public struct DonationCTAModal: View {
    public enum Variant {
        case powerfulForces
        case appeal
        case ongoingAppeal
        case interfoldAnnouncement
    }
    
    @EnvironmentObject var host: HostWrapper
    
    /// The height of the title and message, measured so their scroll view is only as tall as its content and scrolls only when
    /// the content doesn't fit on screen
    ///
    /// The scroll view is left unbounded until the content has been measured, so that the first layout doesn't give it no height.
    @State private var textContentHeight: TextContentHeight?
    
    /// The height of the scroll view around the title and message, which is the smaller of their height and the height left for them
    @State private var textViewportHeight: CGFloat?
    
    @State private var textLayout: TextLayout = .regular
    
    private let variant: DonationCTAModal.Variant
    private let dataManager: ImageDataManagerType
    
    let dismissType: Modal.DismissType
    let donatePressed: (@MainActor () -> Void)?
    let skipPressed: (@MainActor () -> Void)?
    
    public init(
        variant: DonationCTAModal.Variant,
        dataManager: ImageDataManagerType,
        dismissType: Modal.DismissType = .recursive,
        donatePressed: (@MainActor () -> Void)? = nil,
        skipPressed: (@MainActor () -> Void)? = nil
    ) {
        self.variant = variant
        self.dataManager = dataManager
        self.dismissType = dismissType
        self.donatePressed = donatePressed
        self.skipPressed = skipPressed
    }
    
    public var body: some View {
        Modal_SwiftUI(
            host: host,
            dismissType: dismissType,
            afterClosed: skipPressed
        ) { close in
            VStack(spacing: 0) {
                ZStack(alignment: .topTrailing) {
                    // Background images
                    ZStack {
                        Image(uiImage: UIImage(named: variant.backgroundImageName) ?? UIImage())
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(maxWidth: .infinity)
                    }
                    .backgroundColor(themeColor: .primary)
                    .overlay(alignment: .bottom, content: {
                        ThemeLinearGradient(
                            themeColors: [
                                .clear,
                                .alert_background
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .framing(
                            maxWidth: .infinity,
                            height: variant.imageGradientHeight
                        )
                    })
                    .frame(
                        maxWidth: .infinity,
                        alignment: .bottom
                    )
                    
                    if variant.hasCloseButton {
                        Button(action: { close(nil) }) {
                            LucideIcon(.x, size: IconSize.medium.size)
                                .foregroundColor(themeColor: .white)
                        }
                        .frame(
                            width: 32,
                            height: 32
                        )
                        .background(
                            RoundedRectangle(cornerRadius: 16)
                                .fill(themeColor: .value(.black, alpha: 0.5))
                        )
                        .padding(.top, 14)
                        .padding(.trailing, 14)
                    }
                }
                
                // Content
                VStack(spacing: textLayout.buttonSpacing) {
                    ScrollView(.vertical) {
                        VStack(spacing: 0) {
                            AttributedText(variant.title(font: textLayout.titleFont))
                                .font(Font(textLayout.titleFont))
                                .foregroundColor(themeColor: .textPrimary)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.bottom, textLayout.titleSpacing)
                                .accessibility(
                                    Accessibility(identifier: "cta-heading")
                                )
                            
                            VStack(spacing: textLayout.paragraphSpacing) {
                                let message: ThemedAttributedString = variant.message(font: textLayout.messageFont)
                                let paragraphs: [ThemedAttributedString] = (textLayout == .regular ?
                                    [message] :
                                    message.paragraphs
                                )
                                
                                ForEach(Array(paragraphs.enumerated()), id: \.offset) { _, paragraph in
                                    AttributedText(paragraph)
                                        .font(Font(textLayout.messageFont))
                                        .foregroundColor(themeColor: .textSecondary)
                                        .multilineTextAlignment(.center)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .accessibility(
                                            Accessibility(identifier: "cta-body")
                                        )
                                }
                            }
                        }
                        .background(
                            GeometryReader { [textLayout] proxy in
                                Color.clear.preference(
                                    key: TextContentHeightKey.self,
                                    value: TextContentHeight(layout: textLayout, height: proxy.size.height)
                                )
                            }
                        )
                    }
                    .frame(maxHeight: textContentHeight?.height ?? .infinity)
                    .background(
                        GeometryReader { proxy in
                            Color.clear.preference(key: TextViewportHeightKey.self, value: proxy.size.height)
                        }
                    )
                    .onPreferenceChange(TextContentHeightKey.self) { value in
                        textContentHeight = value
                        compactTextLayoutIfNeeded()
                    }
                    .onPreferenceChange(TextViewportHeightKey.self) { value in
                        textViewportHeight = value
                        compactTextLayoutIfNeeded()
                    }
                    
                    // Buttons
                    HStack(spacing: Values.smallSpacing) {
                        // Donate Button
                        Button(
                            action: {
                                self.donatePressed?()
                                close(nil)
                            },
                            label: {
                                Text(variant.confirmTitle)
                                    .font(.Body.baseRegular)
                                    .foregroundColor(themeColor: .sessionButton_primaryFilledText)
                                    .framing(
                                        maxWidth: .infinity,
                                        height: Values.largeButtonHeight
                                    )
                            }
                        )
                        .frame(height: Values.largeButtonHeight)
                        .backgroundColor(themeColor: .sessionButton_primaryFilledBackground)
                        .cornerRadius(6)
                        .clipped()
                        .buttonStyle(PlainButtonStyle()) // prevents default blue highlight
                        .accessibility(
                            Accessibility(identifier: "cta-button-positive")
                        )

                        if variant.hasSkipButton {
                            Button(
                                action: { close(nil) },
                                label: {
                                    Text("maybeLater".localized())
                                        .font(.Body.baseRegular)
                                        .foregroundColor(themeColor: .textPrimary)
                                        .framing(
                                            maxWidth: .infinity,
                                            height: Values.largeButtonHeight
                                        )
                                }
                            )
                            .backgroundColor(themeColor: .inputButton_background)
                            .cornerRadius(6)
                            .clipped()
                            .buttonStyle(PlainButtonStyle())
                            .accessibility(
                                Accessibility(identifier: "cta-button-negative")
                            )
                        }
                    }
                }
                .padding(.horizontal, Values.mediumSpacing)
                .padding(.vertical, textLayout.verticalPadding)
            }
        }
    }
    
    /// Switches to the next more compact text layout if the variant allows it and the text doesn't fit in the space left for it
    ///
    /// The layout only ever becomes more compact while the modal is shown, so that a layout which makes the text fit can't switch
    /// back to one that overflows and start a loop. The content height is only used for the layout it was measured in, because it
    /// is out of date until the text has been laid out again. The viewport height can also be out of date after a switch, but only
    /// by being larger than it will be: the previous layout overflowed, so the viewport was already the full height available.
    private func compactTextLayoutIfNeeded() {
        guard
            variant.allowsCompactTextLayout,
            let contentHeight: TextContentHeight = textContentHeight,
            contentHeight.layout == textLayout,
            let viewportHeight: CGFloat = textViewportHeight,
            viewportHeight > 0,
            contentHeight.height > (viewportHeight + 1),    /// Allow for rounding
            let nextLayout: TextLayout = TextLayout(rawValue: textLayout.rawValue + 1)
        else { return }
        
        textLayout = nextLayout
    }
}

// MARK: - TextLayout

/// The fonts and spacing used for the title and message
///
/// A variant which allows a compact text layout steps through these in order while its text doesn't fit on screen, and scrolls
/// only if the last one doesn't fit either. Each compact step uses the next smaller spacing values; `compact` shows the title at
/// about 75% of its regular size, and `compactSmallBody` also shows the message one text size smaller.
private enum TextLayout: Int {
    case regular
    case compact
    case compactSmallBody
    
    var titleFont: UIFont {
        switch self {
            case .regular: return Fonts.Headings.H4
            case .compact, .compactSmallBody: return Fonts.Headings.H6
        }
    }
    
    var messageFont: UIFont {
        switch self {
            case .regular, .compact: return Fonts.Body.largeRegular
            case .compactSmallBody: return Fonts.Body.baseRegular
        }
    }
    
    var titleSpacing: CGFloat {
        switch self {
            case .regular: return Values.mediumSpacing
            case .compact, .compactSmallBody: return Values.mediumSmallSpacing
        }
    }
    
    /// The space between separately laid out paragraphs of the message
    ///
    /// The regular layout shows the message as a single text, with a blank line between its paragraphs.
    var paragraphSpacing: CGFloat {
        switch self {
            case .regular: return 0
            case .compact, .compactSmallBody: return Values.mediumSmallSpacing
        }
    }
    
    var buttonSpacing: CGFloat {
        switch self {
            case .regular: return Values.largeSpacing
            case .compact, .compactSmallBody: return Values.mediumSpacing
        }
    }
    
    var verticalPadding: CGFloat {
        switch self {
            case .regular: return Values.mediumSpacing
            case .compact, .compactSmallBody: return Values.mediumSmallSpacing
        }
    }
}

// MARK: - Text Measurement

private struct TextContentHeight: Equatable {
    let layout: TextLayout
    let height: CGFloat
}

private struct TextContentHeightKey: PreferenceKey {
    static let defaultValue: TextContentHeight? = nil
    
    /// The tallest value is kept because the scroll view's own views also report the default value, and keeping the last value
    /// reported would discard the measurement.
    static func reduce(value: inout TextContentHeight?, nextValue: () -> TextContentHeight?) {
        guard let next: TextContentHeight = nextValue(), next.height > (value?.height ?? -1) else { return }
        
        value = next
    }
}

private struct TextViewportHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

// MARK: - Paragraphs

private extension ThemedAttributedString {
    /// The text split into its paragraphs at each blank line, so that a compact text layout can set the space between them
    ///
    /// Localised strings separate paragraphs with two line break tags, which `localized()` turns into a blank line. A translation
    /// without a blank line is returned as a single paragraph.
    var paragraphs: [ThemedAttributedString] {
        var location: Int = 0
        
        return string.components(separatedBy: "\n\n").map { paragraph in
            let length: Int = (paragraph as NSString).length
            defer { location += length + 2 }
            
            return attributedSubstring(from: NSRange(location: location, length: length))
        }
    }
}

// MARK: - Variant Content

public extension DonationCTAModal.Variant {
    // stringlint:ignore_contents
    var backgroundImageName: String {
        switch self {
            case .powerfulForces: return "DonationsCTA.webp"
            case .appeal: return "AppealCTA.webp"
            case .ongoingAppeal: return "SessionHeroWeb.webp"
            case .interfoldAnnouncement: return "InterfoldAnnouncementCTA.webp"
        }
    }
    
    func title(font: UIFont) -> ThemedAttributedString {
        switch self {
            case .powerfulForces:
                return "donateSessionHelp"
                    .localizedFormatted(baseFont: font)
                
            case .appeal:
                return "donateSessionAppealTitle"
                    .localizedFormatted(baseFont: font)
                
            case .ongoingAppeal:
                return "ongoingAppeal"
                    .localizedFormatted(baseFont: font)
                
            case .interfoldAnnouncement:
                return "announcementInterfoldTitle"
                    .localizedFormatted(baseFont: font)
        }
    }
    
    func message(font: UIFont) -> ThemedAttributedString {
        switch self {
            case .powerfulForces:
                return "donateSessionDescription"
                    .localizedFormatted(baseFont: font)
                
            case .appeal:
                return "donateSessionAppealDescription"
                    .localizedFormatted(baseFont: font)
                
            case .ongoingAppeal:
                return "ongoingAppealDescription"
                    .localizedFormatted(baseFont: font)
                
            case .interfoldAnnouncement:
                return "announcementInterfoldDescription"
                    .localizedFormatted(baseFont: font)
        }
    }
    
    /// Whether the title and message may switch to a more compact layout so that they fit on small screens without scrolling
    var allowsCompactTextLayout: Bool {
        switch self {
            case .powerfulForces, .appeal, .ongoingAppeal: return false
            case .interfoldAnnouncement: return true
        }
    }
    
    var confirmTitle: String {
        switch self {
            case .powerfulForces: return "donate".localized()
            case .appeal: return "donateSessionAppealReadMore".localized()
            case .ongoingAppeal, .interfoldAnnouncement: return "readMoreCapital".localized()
        }
    }
    
    var hasCloseButton: Bool {
        switch self {
            case .powerfulForces: return false
            case .appeal: return true
            case .ongoingAppeal: return true
            case .interfoldAnnouncement: return true
        }
    }
    
    var hasSkipButton: Bool {
        switch self {
            case .powerfulForces: return true
            case .appeal: return false
            case .ongoingAppeal: return false
            case .interfoldAnnouncement: return false
        }
    }
    
    var imageGradientHeight: CGFloat {
        switch self {
            case .powerfulForces, .appeal: return 90
            case .ongoingAppeal, .interfoldAnnouncement: return 20
        }
    }
}

// MARK: - Previews

#Preview("Classic Dark") {
    let variant: DonationCTAModal.Variant = .powerfulForces
    
    PreviewThemeWrapper(theme: .classicDark) {
        DonationCTAModal(
            variant: variant,
            dataManager: ImageDataManager(),
            dismissType: .single,
            donatePressed: nil,
            skipPressed: nil
        )
        .environmentObject(HostWrapper())
        .environment(\.colorScheme, .dark)
    }
}

#Preview("Classic Light") {
    let variant: DonationCTAModal.Variant = .powerfulForces
    
    PreviewThemeWrapper(theme: .classicLight) {
        DonationCTAModal(
            variant: variant,
            dataManager: ImageDataManager(),
            dismissType: .single,
            donatePressed: nil,
            skipPressed: nil
        )
        .environmentObject(HostWrapper())
    }
}

#Preview("Ocean Dark") {
    let variant: DonationCTAModal.Variant = .powerfulForces
    
    PreviewThemeWrapper(theme: .oceanDark) {
        DonationCTAModal(
            variant: variant,
            dataManager: ImageDataManager(),
            dismissType: .single,
            donatePressed: nil,
            skipPressed: nil
        )
        .environmentObject(HostWrapper())
    }
}

#Preview("Ocean Light") {
    let variant: DonationCTAModal.Variant = .powerfulForces
    
    PreviewThemeWrapper(theme: .oceanLight) {
        DonationCTAModal(
            variant: variant,
            dataManager: ImageDataManager(),
            dismissType: .single,
            donatePressed: nil,
            skipPressed: nil
        )
        .environmentObject(HostWrapper())
    }
}


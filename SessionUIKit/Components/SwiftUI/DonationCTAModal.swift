// Copyright © 2025 Rangeproof Pty Ltd. All rights reserved.

import SwiftUI
import Lucide
import Combine

public struct DonationCTAModal: View {
    public enum Variant {
        case powerfulForces
        case appeal
        case ongoingAppeal
    }
    
    @EnvironmentObject var host: HostWrapper
    
    /// The height of the title and message, measured so their scroll view is only as tall as its content and scrolls only when
    /// the content doesn't fit on screen
    ///
    /// The scroll view is left unbounded until the content has been measured, so that the first layout doesn't give it no height.
    @State private var textContentHeight: CGFloat?
    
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
                VStack(spacing: Values.largeSpacing) {
                    ScrollView(.vertical) {
                        VStack(spacing: 0) {
                            AttributedText(variant.title)
                                .font(.Headings.H4)
                                .foregroundColor(themeColor: .textPrimary)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.bottom, 16)
                                .accessibility(
                                    Accessibility(identifier: "cta-heading")
                                )
                            
                            AttributedText(variant.message)
                                .font(.Body.largeRegular)
                                .foregroundColor(themeColor: .textSecondary)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibility(
                                    Accessibility(identifier: "cta-body")
                                )
                        }
                        .background(
                            GeometryReader { proxy in
                                Color.clear.preference(key: TextContentHeightKey.self, value: proxy.size.height)
                            }
                        )
                    }
                    .frame(maxHeight: textContentHeight ?? .infinity)
                    .onPreferenceChange(TextContentHeightKey.self) { textContentHeight = $0 }
                    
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
                .padding(Values.mediumSpacing)
            }
        }
    }
}

// MARK: - TextContentHeightKey

private struct TextContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    
    /// The largest value is kept because the scroll view's own views also report the default value, and keeping the last value
    /// reported would discard the measurement.
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

// MARK: - Variant Content

public extension DonationCTAModal.Variant {
    // stringlint:ignore_contents
    var backgroundImageName: String {
        switch self {
            case .powerfulForces: return "DonationsCTA.webp"
            case .appeal: return "AppealCTA.webp"
            case .ongoingAppeal: return "SessionHeroWeb.webp"
        }
    }
    
    var title: ThemedAttributedString {
        switch self {
            case .powerfulForces:
                return "donateSessionHelp"
                    .localizedFormatted(baseFont: Fonts.Headings.H4)
                
            case .appeal:
                return "donateSessionAppealTitle"
                    .localizedFormatted(baseFont: Fonts.Headings.H4)
                
            case .ongoingAppeal:
                return "ongoingAppeal"
                    .localizedFormatted(baseFont: Fonts.Headings.H4)
        }
    }
    
    var message: ThemedAttributedString {
        switch self {
            case .powerfulForces:
                return "donateSessionDescription"
                    .localizedFormatted(baseFont: Fonts.Body.largeRegular)
                
            case .appeal:
                return "donateSessionAppealDescription"
                    .localizedFormatted(baseFont: Fonts.Body.largeRegular)
                
            case .ongoingAppeal:
                return "ongoingAppealDescription"
                    .localizedFormatted(baseFont: Fonts.Body.largeRegular)
        }
    }
    
    var confirmTitle: String {
        switch self {
            case .powerfulForces: return "donate".localized()
            case .appeal: return "donateSessionAppealReadMore".localized()
            case .ongoingAppeal: return "readMoreCapital".localized()
        }
    }
    
    var hasCloseButton: Bool {
        switch self {
            case .powerfulForces: return false
            case .appeal: return true
            case .ongoingAppeal: return true
        }
    }
    
    var hasSkipButton: Bool {
        switch self {
            case .powerfulForces: return true
            case .appeal: return false
            case .ongoingAppeal: return false
        }
    }
    
    var imageGradientHeight: CGFloat {
        switch self {
            case .powerfulForces, .appeal: return 90
            case .ongoingAppeal: return 20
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


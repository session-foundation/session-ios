// Copyright © 2025 Rangeproof Pty Ltd. All rights reserved.

import SwiftUI
import Lucide

// MARK: - Request Refund Originating Platform Content

struct RequestRefundOriginatingPlatformContent: View {
    let requestRefundAction: @MainActor () -> Void
    
    var body: some View {
        VStack(spacing: Values.mediumSmallSpacing) {
            VStack(
                alignment: .leading,
                spacing: Values.verySmallSpacing
            ) {
                Text(
                    "proRefunding"
                        .localized()
                )
                .font(.Headings.H7)
                .foregroundColor(themeColor: .textPrimary)
                .accessibility(Accessibility(identifier: SessionProUI.AccessibilityIdentifier.screenRefundPlan))
                
                AttributedText(
                    "proRefundingDescription"
                        .put(key: "platform", value: SNUIKit.proClientPlatformStringProvider(for: .iOS).platform)
                        .put(key: "platform_store", value: SNUIKit.proClientPlatformStringProvider(for: .iOS).store)
                        .localizedFormatted(Fonts.Body.baseRegular)
                )
                .font(.Body.baseRegular)
                .foregroundColor(themeColor: .textPrimary)
                .padding(.bottom, Values.mediumSmallSpacing)
                .accessibility(Accessibility(identifier: SessionProUI.AccessibilityIdentifier.screenDescription))
                
                Text("important".localized())
                    .font(.Headings.H7)
                    .foregroundColor(themeColor: .textPrimary)
                
                AttributedText(
                    "proImportantDescription"
                        .localizedFormatted(Fonts.Body.baseRegular)
                )
                .font(.Body.baseRegular)
                .foregroundColor(themeColor: .textPrimary)
                .padding(.bottom, Values.smallSpacing)
            }
            .padding(Values.mediumSpacing)
            .background(
                RoundedRectangle(cornerRadius: 11)
                    .fill(themeColor: .backgroundSecondary)
            )
            
            Button {
                requestRefundAction()
            } label: {
                Text("requestRefund".localized())
                    .font(.Body.largeRegular)
                    .foregroundColor(themeColor: .sessionButton_primaryFilledText)
                    .framing(
                        maxWidth: .infinity,
                        height: 50,
                        alignment: .center
                    )
                    .background(
                        RoundedRectangle(cornerRadius: 7)
                            .fill(themeColor: .danger)
                    )
                    .padding(.vertical, Values.smallSpacing)
            }
            .accessibility(Accessibility(identifier: SessionProUI.AccessibilityIdentifier.screenAction))
            
            Spacer(minLength: 0)
        }
    }
}

// MARK: - Native Refund Request Sheet Returns Success

struct RequestRefundSuccessContent: View {
    let returnAction: () -> Void
    let openRefundSupportAction: () -> Void
    
    var body: some View {
        VStack(spacing: Values.mediumSmallSpacing) {
            VStack(
                alignment: .leading,
                spacing: Values.verySmallSpacing
            ) {
                Text("nextSteps".localized())
                    .font(.Headings.H7)
                    .foregroundColor(themeColor: .textPrimary)
                    .accessibility(Accessibility(identifier: SessionProUI.AccessibilityIdentifier.screenRefundInProgress))
                
                Text(
                    "proRefundNextSteps"
                        .put(key: "platform", value: SNUIKit.proClientPlatformStringProvider(for: .iOS).platform)
                        .localized()
                )
                .font(.Body.baseRegular)
                .foregroundColor(themeColor: .textPrimary)
                .padding(.bottom, Values.mediumSmallSpacing)
                .accessibility(Accessibility(identifier: SessionProUI.AccessibilityIdentifier.screenDescription))
                
                Text("helpSupport".localized())
                    .font(.Headings.H7)
                    .foregroundColor(themeColor: .textPrimary)
                
                AttributedText(
                    "proRefundSupport"
                        .put(key: "platform", value: SNUIKit.proClientPlatformStringProvider(for: .iOS).platform)
                        .put(key: "icon", value: Lucide.Icon.squareArrowUpRight)
                        .localizedFormatted(Fonts.Body.baseRegular)
                )
                .font(.Body.baseRegular)
                .padding(.bottom, Values.smallSpacing)
                .onTapGesture {
                    openRefundSupportAction()
                }
            }
            .padding(Values.mediumSpacing)
            .background(
                RoundedRectangle(cornerRadius: 11)
                    .fill(themeColor: .backgroundSecondary)
            )
            
            Button {
                returnAction()
            } label: {
                Text("theReturn".localized())
                    .font(.Body.largeRegular)
                    .foregroundColor(themeColor: .sessionButton_primaryFilledText)
                    .framing(
                        maxWidth: .infinity,
                        height: 50,
                        alignment: .center
                    )
                    .background(
                        RoundedRectangle(cornerRadius: 7)
                            .fill(themeColor: .sessionButton_primaryFilledBackground)
                    )
                    .padding(.vertical, Values.smallSpacing)
            }
            .accessibility(Accessibility(identifier: SessionProUI.AccessibilityIdentifier.screenAction))
            
            Spacer(minLength: 0)
        }
    }
}

// MARK: - Request Refund Non Originator Content

struct RequestRefundNonOriginatorContent: View {
    let originatingPlatform: SessionProUI.ClientPlatform
    let isNonOriginatingAccount: Bool?
    /// Whether the store's own quick-refund window is still open, which decides both the copy below and which URL the
    /// button opens. Resolved by the caller from `platform_refund_expiry_ts` against network time — see
    /// `SessionPro.State.isWithinQuickRefundWindow(atTimestampSeconds:)` — because the window is the store's to define
    /// and this view has neither the payment item nor a trustworthy clock.
    let isWithinQuickRefundWindow: Bool
    let openPlatformStoreWebsiteAction: () -> Void
    var description: ThemedAttributedString {
        switch (originatingPlatform, isNonOriginatingAccount, isWithinQuickRefundWindow) {
            /// A store-less grant can only be refunded by Session Support, so its copy names no provider.
            case (.nonStore, _, _):
                return "proRefundRequestSessionSupport"
                    .localizedFormatted(Fonts.Body.baseRegular)

            case (.iOS, true, _):
                return "refundNonOriginatorApple"
                    .put(key: "platform_account", value: originatingPlatform.platformAccount)
                    .localizedFormatted(Fonts.Body.baseRegular)
            
            case (_, _, true):
                return "proPlanPlatformRefund"
                    .put(key: "platform_store", value: originatingPlatform.store)
                    .put(key: "platform_account", value: originatingPlatform.platformAccount)
                    .localizedFormatted(Fonts.Body.baseRegular)
            
            case (_, _, false):
                return "proPlanPlatformRefundLong"
                    .put(key: "platform_store", value: originatingPlatform.store)
                    .localizedFormatted(Fonts.Body.baseRegular)
        }
    }
    
    var body: some View {
        VStack(spacing: Values.mediumSpacing) {
            VStack(
                alignment: .leading,
                spacing: Values.mediumSpacing
            ) {
                VStack(
                    alignment: .leading,
                    spacing: Values.verySmallSpacing
                ) {
                    Text(
                        "proRefunding"
                            .localized()
                    )
                    .font(.Headings.H7)
                    .foregroundColor(themeColor: .textPrimary)
                    .accessibility(Accessibility(identifier: SessionProUI.AccessibilityIdentifier.screenRefundPlanNonOriginating))
                    
                    AttributedText(description)
                        .font(.Body.baseRegular)
                        .foregroundColor(themeColor: .textPrimary)
                        .multilineTextAlignment(.leading)
                        .accessibility(
                            Accessibility(identifier: SessionProUI.AccessibilityIdentifier.screenDescription)
                        )
                }
                
                /// The store's own routes are offered only while its window is open: once it closes, a Google refund is the
                /// developer's to make, so Session Support is the only route. Apple's other-account copy asks for that account,
                /// so it keeps them. A store-less grant never reports a window, so it never gets them.
                if isWithinQuickRefundWindow || (isNonOriginatingAccount == true && originatingPlatform == .iOS) {
                    Text("refundRequestOptions".localized())
                        .font(.Body.baseRegular)
                        .foregroundColor(themeColor: .textSecondary)
                    
                    ApproachCell(
                        info: ApproachCell.Info(
                            title: "onDevice"
                                .put(key: "device_type", value: originatingPlatform.device)
                                .localized(),
                            description: "proRefundAccountDevice"
                                .put(key: "device_type", value: originatingPlatform.device)
                                .put(key: "platform_account", value: originatingPlatform.platformAccount)
                                .localizedFormatted(),
                            variant: .device
                        )
                    )
                    
                    ApproachCell(
                        info: ApproachCell.Info(
                            title: "onPlatformWebsite"
                                .put(key: "platform", value: originatingPlatform.platformDisplayName)
                                .localized(),
                            description: "requestRefundPlatformWebsite"
                                .put(key: "platform_account", value: originatingPlatform.platformAccount)
                                .put(key: "platform", value: originatingPlatform.platformDisplayName)
                                .localizedFormatted(Fonts.Body.baseRegular),
                            variant: .website
                        )
                    )
                } else {
                    VStack(
                        alignment: .leading,
                        spacing: Values.verySmallSpacing
                    ) {
                        Text("important".localized())
                            .font(.Headings.H7)
                            .foregroundColor(themeColor: .textPrimary)
                        
                        AttributedText(
                            "proImportantDescription"
                                .localizedFormatted(Fonts.Body.baseRegular)
                        )
                        .font(.Body.baseRegular)
                        .foregroundColor(themeColor: .textPrimary)
                        .multilineTextAlignment(.leading)
                    }
                }
                    
            }
            .padding(Values.mediumSpacing)
            .background(
                RoundedRectangle(cornerRadius: 11)
                    .fill(themeColor: .backgroundSecondary)
            )
            
            Button {
                openPlatformStoreWebsiteAction()
            } label: {
                Text(
                    isWithinQuickRefundWindow ?
                        "openPlatformStoreWebsite"
                            .put(key: "platform_store", value: originatingPlatform.platformDisplayName)
                            .localized() :
                        "requestRefund"
                            .localized()
                )
                .font(.Body.largeRegular)
                .foregroundColor(themeColor: .sessionButton_primaryFilledText)
                .framing(
                    maxWidth: .infinity,
                    height: 50,
                    alignment: .center
                )
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill(themeColor: .danger)
                )
                .padding(.vertical, Values.smallSpacing)
            }
            .accessibility(Accessibility(identifier: SessionProUI.AccessibilityIdentifier.screenAction))
            
            Spacer(minLength: 0)
        }
    }
}
    

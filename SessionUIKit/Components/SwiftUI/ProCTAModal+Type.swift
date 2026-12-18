// Copyright © 2025 Rangeproof Pty Ltd. All rights reserved.

import UIKit
import SwiftUI

// MARK: - ProCTAOutcome

/// Why a Pro CTA was or was not shown.
///
/// Replaces a `Bool`, which collapsed the two "not shown" reasons into one and left every caller to
/// re-derive what to do next - which is how five call sites reached five different answers about the same
/// state.
public enum ProCTAOutcome: Equatable {
    /// The CTA was presented.
    case shown

    /// Suppressed because the user's PLAN reads active, so an upsell would offer them what they already pay
    /// for.
    ///
    /// A gate that refuses a feature for lack of `ACCESS` should not act on this outcome directly. It should call
    /// `explainProFeatureRefusal` instead, which returns `checkingProStatus` when the plan reads active but no
    /// usable proof is held. Do NOT reinstate the upsell for that state; offering Pro to someone whose plan is
    /// active is the bug this outcome exists to prevent.
    case suppressedPlanActive

    /// The user's plan reads active but this device holds no usable proof yet, so instead of the CTA a toast said
    /// that the Pro status is being checked, and a proof was requested. The caller refuses whatever was gated and
    /// shows nothing else, leaving the user's draft or selection in place so that they can try again once the
    /// proof lands.
    case checkingProStatus

    /// Suppressed because Session Pro is switched off, so there is nothing to sell. The caller carries on with whatever
    /// it offers non-Pro users instead of the upsell.
    case suppressedProDisabled
}

// MARK: - SessionProCTAManagerType

public protocol SessionProCTAManagerType: AnyObject {
    @discardableResult @MainActor func showSessionProCTAIfNeeded(
        _ variant: ProCTAModal.Variant,
        dismissType: Modal.DismissType,
        onConfirm: (() -> Void)?,
        onCancel: (() -> Void)?,
        afterClosed: (() -> Void)?,
        presenting: ((UIViewController) -> Void)?
    ) -> ProCTAOutcome
    
    @MainActor func showSessionProBottomSheetIfNeeded(
        afterClosed: (() -> Void)?,
        presenting: ((UIViewController) -> Void)?
    )
}

// MARK: - Convenience

public extension SessionProCTAManagerType {
    @discardableResult @MainActor func showSessionProCTAIfNeeded(
        _ variant: ProCTAModal.Variant,
        onConfirm: (() -> Void)?,
        onCancel: (() -> Void)?,
        afterClosed: (() -> Void)?,
        presenting: ((UIViewController) -> Void)?
    ) -> ProCTAOutcome {
        showSessionProCTAIfNeeded(
            variant,
            dismissType: .recursive,
            onConfirm: onConfirm,
            onCancel: onCancel,
            afterClosed: afterClosed,
            presenting: presenting
        )
    }
    
    @discardableResult @MainActor func showSessionProCTAIfNeeded(
        _ variant: ProCTAModal.Variant,
        onConfirm: (() -> Void)?,
        onCancel: (() -> Void)?,
        presenting: ((UIViewController) -> Void)?
    ) -> ProCTAOutcome {
        showSessionProCTAIfNeeded(
            variant,
            dismissType: .recursive,
            onConfirm: onConfirm,
            onCancel: onCancel,
            afterClosed: nil,
            presenting: presenting
        )
    }
    
    @discardableResult @MainActor func showSessionProCTAIfNeeded(
        _ variant: ProCTAModal.Variant,
        onConfirm: (() -> Void)?,
        presenting: ((UIViewController) -> Void)?
    ) -> ProCTAOutcome {
        showSessionProCTAIfNeeded(
            variant,
            dismissType: .recursive,
            onConfirm: onConfirm,
            onCancel: nil,
            afterClosed: nil,
            presenting: presenting
        )
    }
    
    @MainActor func showSessionProBottomSheetIfNeeded(presenting: ((UIViewController) -> Void)?) {
        showSessionProBottomSheetIfNeeded(
            afterClosed: nil,
            presenting: presenting
        )
    }
}

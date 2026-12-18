// Copyright © 2026 Session Technology Foundation. All rights reserved.

import UIKit
import SessionMessagingKit
import SessionUtilitiesKit

// MARK: - HomePromptArbiter

/// Decides which automatic prompt, if any, each appearance of Home shows
///
/// Home shows at most one automatic prompt at a time so that they are never stacked. When more than one is due, the one highest
/// in `Prompt` order takes the appearance and the others wait for a later appearance, when each is decided again. The Pro expiry
/// CTA is the exception: once the prompt that took the appearance has closed, the CTA may still be shown on the same appearance,
/// so that a user who stays on Home is not kept from it until they next leave Home or the app.
///
/// The Interfold announcement and the donations CTA are decided and scheduled here when Home appears, and at most one of them is
/// scheduled each time the app comes to the foreground. The Pro expiry CTA and the app review prompt are presented by
/// `HomeViewModel` after asynchronous checks, so they only reserve the appearance here and must call `claim` immediately before
/// presenting
final class HomePromptArbiter {
    /// The automatic prompts that Home can show, highest priority first
    enum Prompt: Int, Comparable {
        case proExpiryCTA
        case interfoldAnnouncement
        case donationsCTA
        case appReview

        static func < (lhs: Prompt, rhs: Prompt) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    private enum Claim: Equatable {
        /// The prompt is expected to be shown on this appearance but has not been presented yet. A higher priority prompt
        /// can still take the appearance from it
        case reserved(Prompt)

        /// The prompt has been presented on this appearance, or has been scheduled and will be presented without another check,
        /// and has not been reported closed
        case taken(Prompt)

        /// The prompt was shown on this appearance and has since closed
        case closed(Prompt)

        var prompt: Prompt {
            switch self {
                case .reserved(let prompt), .taken(let prompt), .closed(let prompt): return prompt
            }
        }
    }

    private let dependencies: Dependencies
    private var currentClaim: Claim?
    
    /// Whether the Interfold announcement or the donations CTA has been scheduled since the app last came to the foreground
    private var hasScheduledAnnouncementOrDonationsCTA: Bool = false

    // MARK: - Initialization

    init(using dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    // MARK: - Functions

    /// Returns whether Home can present an automatic prompt now, which requires Home to be the front-most screen with nothing
    /// presented over it
    ///
    /// A prompt presented at any other time would be shown over another screen, or would not be shown at all while still being
    /// recorded as shown, so a prompt that finds this `false` must record nothing so that it is decided again later.
    /// `AppContext.frontMostViewController` skips alerts, so `presentedViewController` is checked as well to catch an alert
    /// presented over Home. `homeType` is only replaced in tests, which can't create a `HomeVC`
    @MainActor static func canPresentPrompt(
        homeType: UIViewController.Type = HomeVC.self,
        using dependencies: Dependencies
    ) -> Bool {
        guard
            let frontMostViewController: UIViewController = dependencies[singleton: .appContext].frontMostViewController,
            frontMostViewController.isKind(of: homeType)
        else { return false }
        
        return (frontMostViewController.presentedViewController == nil)
    }

    /// Starts a new foreground of the app, in which the Interfold announcement or the donations CTA may be scheduled again
    ///
    /// The arbiter is created when Home is first set up, which counts as the start of the first foreground
    @MainActor func appWillEnterForeground() {
        hasScheduledAnnouncementOrDonationsCTA = false
    }

    /// Starts a new appearance of Home and returns the prompt that this appearance is for, or `nil` if none is due
    ///
    /// The Pro expiry CTA is only presented once a `get_pro_status` has confirmed `proState`, which can finish after this
    /// returns, so it takes the appearance whenever `proState` calls for it whether or not it has been confirmed. If the
    /// confirmed state calls for no CTA then nothing is shown on this appearance, and the lower prompts are decided again on
    /// the next one. While Session Pro is disabled the CTA is never due, so the other prompts are decided as if it did not exist
    ///
    /// Only one of the Interfold announcement and the donations CTA is scheduled in each foreground. The one that is held back
    /// records nothing and is decided again in a later foreground
    ///
    /// The app review prompt is only considered when `hasPendingAppReviewRequest` is `true`, because the conditions that
    /// hold it back are decided by `HomeViewModel.shouldRequestAppReview` on every update
    @MainActor func homeDidAppear(proState: SessionPro.State, hasPendingAppReviewRequest: Bool) -> Prompt? {
        let donationsManager: DonationsManager = dependencies[singleton: .donationsManager]

        if HomeViewModel.isProExpiryCTADue(proState: proState, using: dependencies) {
            currentClaim = .reserved(.proExpiryCTA)
        }
        else if !hasScheduledAnnouncementOrDonationsCTA && donationsManager.scheduleInterfoldAnnouncementIfDue() {
            currentClaim = .taken(.interfoldAnnouncement)
            hasScheduledAnnouncementOrDonationsCTA = true
        }
        else if !hasScheduledAnnouncementOrDonationsCTA && donationsManager.scheduleAutomaticCTAIfDue() {
            currentClaim = .taken(.donationsCTA)
            hasScheduledAnnouncementOrDonationsCTA = true
        }
        else if hasPendingAppReviewRequest {
            currentClaim = .reserved(.appReview)
        }
        else {
            currentClaim = nil
        }

        return currentClaim?.prompt
    }

    /// Takes the current appearance of Home for `prompt` and returns whether `prompt` may be presented now
    ///
    /// This succeeds when nothing has taken the appearance, or when only `prompt` or a lower priority prompt has reserved it.
    /// Otherwise it fails, so that a prompt that becomes due after another one was presented is not stacked on top of it and
    /// is not presented twice. A prompt that fails here should record nothing, so that it is still due later
    ///
    /// The Pro expiry CTA also succeeds once the prompt that took the appearance has been reported closed through
    /// `promptDidClose`. The Pro expiry CTA itself is never reported closed, so it is still shown at most once on an appearance.
    /// The app review prompt is never reported closed either, because the system does not say when its sheet closes: the app
    /// stays active and its window posts no notification when it goes. A Pro expiry CTA held back by the review therefore waits
    /// for the next appearance of Home, rather than for a delay that could run out while the sheet is still on screen
    @MainActor func claim(_ prompt: Prompt) -> Bool {
        switch currentClaim {
            case .none:
                currentClaim = .taken(prompt)
                return true

            case .reserved(let reservedPrompt) where prompt <= reservedPrompt:
                currentClaim = .taken(prompt)
                return true
                
            case .closed where prompt == .proExpiryCTA:
                currentClaim = .taken(prompt)
                return true

            case .reserved, .taken, .closed: return false
        }
    }
    
    /// Records that `prompt` has closed and returns `true` if it held the current appearance, in which case the Pro expiry CTA
    /// may now claim the appearance and should be checked again
    ///
    /// The CTA should be checked again whether or not it was held back while `prompt` was open, because it can become due
    /// while another prompt is open without anything checking it then. A close reported for a prompt that does not hold the
    /// current appearance, for example one from an earlier appearance, changes nothing
    @MainActor func promptDidClose(_ prompt: Prompt) -> Bool {
        guard currentClaim == .taken(prompt) else { return false }
        
        currentClaim = .closed(prompt)
        return true
    }
}

// Copyright © 2026 Session Technology Foundation. All rights reserved.

import Foundation
import SessionMessagingKit
import SessionUtilitiesKit

// MARK: - HomePromptArbiter

/// Decides which automatic prompt, if any, each appearance of Home shows
///
/// Home shows at most one automatic prompt on each appearance so that they are never stacked. When more than one is due, the
/// one highest in `Prompt` order takes the appearance and the others wait for a later appearance, when each is decided again.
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

    private enum Claim {
        /// The prompt is expected to be shown on this appearance but has not been presented yet. A higher priority prompt
        /// can still take the appearance from it
        case reserved(Prompt)

        /// The prompt has been presented on this appearance, or has been scheduled and will be presented without another check
        case taken(Prompt)

        var prompt: Prompt {
            switch self {
                case .reserved(let prompt), .taken(let prompt): return prompt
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
    /// It fails once any prompt, including `prompt` itself, has taken the appearance, so a prompt that becomes due after
    /// another one was presented is not stacked on top of it and is not presented twice. A prompt that fails here should
    /// record nothing, so that it is still due on the next appearance
    @MainActor func claim(_ prompt: Prompt) -> Bool {
        switch currentClaim {
            case .none:
                currentClaim = .taken(prompt)
                return true

            case .reserved(let reservedPrompt) where prompt <= reservedPrompt:
                currentClaim = .taken(prompt)
                return true

            case .reserved, .taken: return false
        }
    }
}

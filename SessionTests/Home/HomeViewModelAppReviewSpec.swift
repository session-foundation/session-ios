// Copyright © 2026 Session Technology Foundation. All rights reserved.

import Foundation
import Quick
import Nimble
import SessionUtilitiesKit

@testable import Session

class HomeViewModelAppReviewSpec: QuickSpec {
    override class func spec() {
        // MARK: Configuration

        func changes(_ events: (UserDefaults.BoolKey, Bool)...) -> EventChangeset {
            return events
                .map { key, value in ObservedEvent(key: .userDefault(key), value: value) }
                .split()
        }

        func shouldRequest(
            _ changes: EventChangeset,
            hasReachedSentMessageThreshold: Bool = true,
            hasRequestedAppReview: Bool = false
        ) -> Bool {
            return HomeViewModel.shouldRequestAppReview(
                changes,
                hasReachedSentMessageThreshold: hasReachedSentMessageThreshold,
                hasRequestedAppReview: hasRequestedAppReview
            )
        }

        // MARK: - HomeViewModel
        describe("HomeViewModel") {
            // MARK: -- when deciding whether to request an app review
            context("when deciding whether to request an app review") {
                // MARK: ---- requests it for each trigger once enough messages have been sent
                it("requests it for each trigger once enough messages have been sent") {
                    expect(shouldRequest(changes((.hasVisitedPathScreen, true)))).to(beTrue())
                    expect(shouldRequest(changes((.hasPressedDonateButton, true)))).to(beTrue())
                    expect(shouldRequest(changes((.hasChangedTheme, true)))).to(beTrue())
                }

                // MARK: ---- does not request it before enough messages have been sent
                it("does not request it before enough messages have been sent") {
                    expect(
                        shouldRequest(
                            changes((.hasVisitedPathScreen, true)),
                            hasReachedSentMessageThreshold: false
                        )
                    ).to(beFalse())
                    expect(
                        shouldRequest(
                            changes((.hasPressedDonateButton, true)),
                            hasReachedSentMessageThreshold: false
                        )
                    ).to(beFalse())
                    expect(
                        shouldRequest(
                            changes((.hasChangedTheme, true)),
                            hasReachedSentMessageThreshold: false
                        )
                    ).to(beFalse())
                }

                // MARK: ---- does not request it again once it has been requested
                it("does not request it again once it has been requested") {
                    expect(
                        shouldRequest(
                            changes((.hasPressedDonateButton, true)),
                            hasRequestedAppReview: true
                        )
                    ).to(beFalse())
                }

                // MARK: ---- does not request it without a trigger
                it("does not request it without a trigger") {
                    expect(shouldRequest(changes())).to(beFalse())
                    expect(shouldRequest(changes((.hasPressedDonateButton, false)))).to(beFalse())
                    expect(shouldRequest(changes((.shouldRemindGrantingCameraPermissionForCalls, true)))).to(beFalse())
                }
            }
        }
    }
}

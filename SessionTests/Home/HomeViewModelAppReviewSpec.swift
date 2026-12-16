// Copyright © 2026 Session Technology Foundation. All rights reserved.

import Foundation
import Quick
import Nimble
import SessionUtilitiesKit
import TestUtilities

@testable import Session

class HomeViewModelAppReviewSpec: AsyncSpec {
    override class func spec() {
        // MARK: Configuration

        func shouldRequest(
            hasReachedSentMessageThreshold: Bool = true,
            hasRequestedAppReview: Bool = false
        ) -> Bool {
            return HomeViewModel.shouldRequestAppReview(
                hasReachedSentMessageThreshold: hasReachedSentMessageThreshold,
                hasRequestedAppReview: hasRequestedAppReview
            )
        }

        // MARK: - HomeViewModel
        describe("HomeViewModel") {
            // MARK: -- when deciding whether to request an app review
            context("when deciding whether to request an app review") {
                // MARK: ---- requests it once enough messages have been sent without waiting for any action
                it("requests it once enough messages have been sent without waiting for any action") {
                    expect(shouldRequest()).to(beTrue())
                }

                // MARK: ---- does not request it before enough messages have been sent
                it("does not request it before enough messages have been sent") {
                    expect(shouldRequest(hasReachedSentMessageThreshold: false)).to(beFalse())
                }

                // MARK: ---- does not request it again once it has been requested
                it("does not request it again once it has been requested") {
                    expect(shouldRequest(hasRequestedAppReview: true)).to(beFalse())
                }
            }
        }
    }
}

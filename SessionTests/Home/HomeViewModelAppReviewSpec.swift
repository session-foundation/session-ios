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

        let now: Date = Date(timeIntervalSince1970: 1_800_000_000)
        let day: TimeInterval = (24 * 60 * 60)

        @TestState var dependencies: TestDependencies! = TestDependencies { dependencies in
            dependencies.dateNow = now
            dependencies.set(
                feature: .customFirstInstallDateTime,
                to: now.addingTimeInterval(-(30 * day)).timeIntervalSince1970
            )
        }

        func installed(daysAgo days: TimeInterval) {
            dependencies.set(
                feature: .customFirstInstallDateTime,
                to: now.addingTimeInterval(-(days * day)).timeIntervalSince1970
            )
        }

        func shouldRequest(
            hasReachedSentMessageThreshold: Bool = true,
            hasRequestedAppReview: Bool = false
        ) -> Bool {
            return HomeViewModel.shouldRequestAppReview(
                hasReachedSentMessageThreshold: hasReachedSentMessageThreshold,
                hasRequestedAppReview: hasRequestedAppReview,
                using: dependencies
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

                // MARK: ---- does not request it within a week of installation
                it("does not request it within a week of installation") {
                    installed(daysAgo: 1)
                    expect(shouldRequest()).to(beFalse())

                    installed(daysAgo: 7 - (1 / 24))
                    expect(shouldRequest()).to(beFalse())
                }

                // MARK: ---- requests it once the app has been installed for a week
                it("requests it once the app has been installed for a week") {
                    installed(daysAgo: 7)
                    expect(shouldRequest()).to(beTrue())
                }

                // MARK: ---- does not request it after a week if it has already been requested
                it("does not request it after a week if it has already been requested") {
                    installed(daysAgo: 7)
                    expect(shouldRequest(hasRequestedAppReview: true)).to(beFalse())
                }
            }
        }
    }
}

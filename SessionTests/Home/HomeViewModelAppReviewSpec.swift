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

        @TestState var dependencies: TestDependencies! = TestDependencies()
        @TestState var mockUserDefaults: MockUserDefaults! = .create(using: dependencies)

        beforeEach {
            dependencies.set(defaults: .standard, to: mockUserDefaults)
            try await mockUserDefaults.defaultInitialSetup()
            try await mockUserDefaults.when { $0.bool(forKey: .any) }.thenReturn(false)
        }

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

            // MARK: -- when recording an app review trigger
            context("when recording an app review trigger") {
                // MARK: ---- records it every time so an early occurrence does not use it up
                it("records it every time so an early occurrence does not use it up") {
                    HomeViewModel.recordAppReviewTrigger(.hasVisitedPathScreen, using: dependencies)
                    HomeViewModel.recordAppReviewTrigger(.hasVisitedPathScreen, using: dependencies)

                    await mockUserDefaults
                        .verify { $0.set(true, forKey: UserDefaults.BoolKey.hasVisitedPathScreen.rawValue) }
                        .wasCalled(exactly: 2)
                }

                // MARK: ---- stops recording once the review has been requested
                it("stops recording once the review has been requested") {
                    try await mockUserDefaults
                        .when { $0.bool(forKey: UserDefaults.BoolKey.didShowAppReviewPrompt.rawValue) }
                        .thenReturn(true)

                    HomeViewModel.recordAppReviewTrigger(.hasPressedDonateButton, using: dependencies)

                    await mockUserDefaults.verify { $0.set(Bool.any, forKey: .any) }.wasNotCalled()
                }
            }
        }
    }
}

// Copyright © 2026 Session Technology Foundation. All rights reserved.

import Foundation
import Quick
import Nimble
import SessionUtilitiesKit
import TestUtilities

@testable import Session
@testable import SessionMessagingKit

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

        @TestState var mockUserDefaults: MockUserDefaults! = .create(using: dependencies)

        beforeEach {
            dependencies.set(defaults: .standard, to: mockUserDefaults)
            try await mockUserDefaults.defaultInitialSetup()
            try await mockUserDefaults.when { $0.bool(forKey: .any) }.thenReturn(false)
            try await mockUserDefaults.when { $0.integer(forKey: .any) }.thenReturn(0)
            try await mockUserDefaults.when { $0.double(forKey: .any) }.thenReturn(0)
            try await mockUserDefaults
                .when { $0.double(forKey: UserDefaults.DoubleKey.donationsCTAModalLastResetTimestamp.rawValue) }
                .thenReturn(now.addingTimeInterval(-60).timeIntervalSince1970)
            try await mockUserDefaults
                .when { $0.bool(forKey: UserDefaults.BoolKey.hasShownInterfoldAnnouncement.rawValue) }
                .thenReturn(true)
            dependencies.set(
                singleton: .donationsManager,
                to: DonationsManager(automaticCTAEnabled: false, using: dependencies)
            )
        }

        func installed(daysAgo days: TimeInterval) {
            dependencies.set(
                feature: .customFirstInstallDateTime,
                to: now.addingTimeInterval(-(days * day)).timeIntervalSince1970
            )
        }

        func donationsCTA(
            automaticCTAEnabled: Bool,
            appearanceCount: Int = 0,
            lastShownDaysAgo: TimeInterval? = nil
        ) async throws {
            try await mockUserDefaults
                .when { $0.integer(forKey: UserDefaults.IntKey.donationsCTAModalAppearanceCount.rawValue) }
                .thenReturn(appearanceCount)

            if let lastShownDaysAgo: TimeInterval = lastShownDaysAgo {
                try await mockUserDefaults
                    .when { $0.double(forKey: UserDefaults.DoubleKey.donationsCTAModalLastAppearanceTimestamp.rawValue) }
                    .thenReturn(now.addingTimeInterval(-(lastShownDaysAgo * day)).timeIntervalSince1970)
            }

            dependencies.set(
                singleton: .donationsManager,
                to: DonationsManager(automaticCTAEnabled: automaticCTAEnabled, using: dependencies)
            )
        }

        func interfoldAnnouncement(hasShown: Bool, shownDaysAgo: TimeInterval? = nil) async throws {
            try await mockUserDefaults
                .when { $0.bool(forKey: UserDefaults.BoolKey.hasShownInterfoldAnnouncement.rawValue) }
                .thenReturn(hasShown)

            if let shownDaysAgo: TimeInterval = shownDaysAgo {
                try await mockUserDefaults
                    .when { $0.double(forKey: UserDefaults.DoubleKey.interfoldAnnouncementShownTimestamp.rawValue) }
                    .thenReturn(now.addingTimeInterval(-(shownDaysAgo * day)).timeIntervalSince1970)
            }
        }

        /// A plan that does not renew and falls due in 3 days, which calls for the expiring CTA
        func expiringProState() -> SessionPro.State {
            return SessionPro.State.invalid.with(
                status: .set(to: .active),
                autoRenewing: .set(to: false),
                accessExpiryTimestampSeconds: .set(to: UInt64(now.addingTimeInterval(3 * day).timeIntervalSince1970)),
                using: dependencies
            )
        }

        /// A plan whose coverage ended 2 days ago, which calls for the expired CTA
        func expiredProState() -> SessionPro.State {
            return SessionPro.State.invalid.with(
                status: .set(to: .expired),
                accessExpiryTimestampSeconds: .set(to: UInt64(now.addingTimeInterval(-(2 * day)).timeIntervalSince1970)),
                using: dependencies
            )
        }

        /// A plan that renews itself, which calls for neither CTA
        func renewingProState() -> SessionPro.State {
            return SessionPro.State.invalid.with(
                status: .set(to: .active),
                autoRenewing: .set(to: true),
                accessExpiryTimestampSeconds: .set(to: UInt64(now.addingTimeInterval(3 * day).timeIntervalSince1970)),
                using: dependencies
            )
        }

        func proExpiryCTA(hasShownExpiringCTA: Bool = false, lastShownDaysAgo: TimeInterval) async throws {
            try await mockUserDefaults
                .when { $0.bool(forKey: UserDefaults.BoolKey.hasShownProExpiringCTA.rawValue) }
                .thenReturn(hasShownExpiringCTA)
            try await mockUserDefaults
                .when { $0.double(forKey: UserDefaults.DoubleKey.proExpiryCTALastShownTimestamp.rawValue) }
                .thenReturn(now.addingTimeInterval(-(lastShownDaysAgo * day)).timeIntervalSince1970)
        }

        func shouldRequest(
            hasReachedSentMessageThreshold: Bool = true,
            hasRequestedAppReview: Bool = false,
            proState: SessionPro.State = .invalid
        ) -> Bool {
            return HomeViewModel.shouldRequestAppReview(
                hasReachedSentMessageThreshold: hasReachedSentMessageThreshold,
                hasRequestedAppReview: hasRequestedAppReview,
                proState: proState,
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

                // MARK: ---- does not request it while the donations CTA is due
                it("does not request it while the donations CTA is due") {
                    try await donationsCTA(automaticCTAEnabled: true)

                    expect(shouldRequest()).to(beFalse())
                }

                // MARK: ---- does not request it within a day of the donations CTA being shown
                it("does not request it within a day of the donations CTA being shown") {
                    try await donationsCTA(automaticCTAEnabled: true, appearanceCount: 1, lastShownDaysAgo: 1 / 24)
                    expect(shouldRequest()).to(beFalse())

                    try await donationsCTA(automaticCTAEnabled: true, appearanceCount: 1, lastShownDaysAgo: 1 - (1 / 24))
                    expect(shouldRequest()).to(beFalse())
                }

                // MARK: ---- does not request it within a day of the donations CTA being shown while its automatic schedule is off
                it("does not request it within a day of the donations CTA being shown while its automatic schedule is off") {
                    try await donationsCTA(automaticCTAEnabled: false, appearanceCount: 1, lastShownDaysAgo: 1 / 24)

                    expect(shouldRequest()).to(beFalse())
                }

                // MARK: ---- requests it a day after the donations CTA was shown
                it("requests it a day after the donations CTA was shown") {
                    try await donationsCTA(automaticCTAEnabled: true, appearanceCount: 1, lastShownDaysAgo: 1)

                    expect(shouldRequest()).to(beTrue())
                }

                // MARK: ---- requests it while the automatic donations CTA is disabled
                it("requests it while the automatic donations CTA is disabled") {
                    try await donationsCTA(automaticCTAEnabled: false)

                    expect(shouldRequest()).to(beTrue())
                }

                // MARK: ---- does not request it while the Interfold announcement is due
                it("does not request it while the Interfold announcement is due") {
                    try await interfoldAnnouncement(hasShown: false)

                    expect(shouldRequest()).to(beFalse())
                }

                // MARK: ---- does not request it within a day of the Interfold announcement being shown
                it("does not request it within a day of the Interfold announcement being shown") {
                    try await interfoldAnnouncement(hasShown: true, shownDaysAgo: 0)
                    expect(shouldRequest()).to(beFalse())

                    try await interfoldAnnouncement(hasShown: true, shownDaysAgo: 1 - (1 / 24))
                    expect(shouldRequest()).to(beFalse())
                }

                // MARK: ---- requests it a day after the Interfold announcement was shown
                it("requests it a day after the Interfold announcement was shown") {
                    try await interfoldAnnouncement(hasShown: true, shownDaysAgo: 1)

                    expect(shouldRequest()).to(beTrue())
                }

                // MARK: ---- is not held back by the Interfold announcement from its end date
                it("is not held back by the Interfold announcement from its end date") {
                    try await interfoldAnnouncement(hasShown: false)

                    dependencies.dateNow = DonationsManager.interfoldAnnouncementEndDate
                    expect(shouldRequest()).to(beTrue())

                    dependencies.dateNow = DonationsManager.interfoldAnnouncementEndDate.addingTimeInterval(30 * day)
                    expect(shouldRequest()).to(beTrue())
                }

                // MARK: ---- does not request it while the Pro expiring CTA is due
                it("does not request it while the Pro expiring CTA is due") {
                    dependencies.set(feature: .sessionProEnabled, to: true)

                    expect(shouldRequest(proState: expiringProState())).to(beFalse())
                }

                // MARK: ---- does not request it while the Pro expired CTA is due
                it("does not request it while the Pro expired CTA is due") {
                    dependencies.set(feature: .sessionProEnabled, to: true)

                    expect(shouldRequest(proState: expiredProState())).to(beFalse())
                }

                // MARK: ---- does not request it while a Pro CTA is due on a status that has not been confirmed yet
                it("does not request it while a Pro CTA is due on a status that has not been confirmed yet") {
                    dependencies.set(feature: .sessionProEnabled, to: true)
                    let proState: SessionPro.State = expiredProState()

                    expect(proState.loadingState).toNot(equal(.success))
                    expect(shouldRequest(proState: proState)).to(beFalse())
                }

                // MARK: ---- requests it while Session Pro is enabled and no Pro CTA is due
                it("requests it while Session Pro is enabled and no Pro CTA is due") {
                    dependencies.set(feature: .sessionProEnabled, to: true)

                    expect(shouldRequest()).to(beTrue())
                    expect(shouldRequest(proState: renewingProState())).to(beTrue())
                }

                // MARK: ---- does not request it within a day of a Pro CTA being shown
                it("does not request it within a day of a Pro CTA being shown") {
                    dependencies.set(feature: .sessionProEnabled, to: true)

                    try await proExpiryCTA(hasShownExpiringCTA: true, lastShownDaysAgo: 1 / 24)
                    expect(shouldRequest(proState: expiringProState())).to(beFalse())

                    try await proExpiryCTA(hasShownExpiringCTA: true, lastShownDaysAgo: 1 - (1 / 24))
                    expect(shouldRequest(proState: expiringProState())).to(beFalse())
                }

                // MARK: ---- requests it a day after a Pro CTA was shown once no Pro CTA is due
                it("requests it a day after a Pro CTA was shown once no Pro CTA is due") {
                    dependencies.set(feature: .sessionProEnabled, to: true)
                    try await proExpiryCTA(hasShownExpiringCTA: true, lastShownDaysAgo: 1)

                    expect(shouldRequest(proState: expiringProState())).to(beTrue())
                }

                // MARK: ---- is not held back by a due Pro CTA while Session Pro is disabled
                it("is not held back by a due Pro CTA while Session Pro is disabled") {
                    dependencies.set(feature: .sessionProEnabled, to: false)

                    expect(shouldRequest(proState: expiringProState())).to(beTrue())
                    expect(shouldRequest(proState: expiredProState())).to(beTrue())
                }
            }
        }
    }
}

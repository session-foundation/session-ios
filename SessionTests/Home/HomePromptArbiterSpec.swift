// Copyright © 2026 Session Technology Foundation. All rights reserved.

import UIKit
import Quick
import Nimble
import SessionUtilitiesKit
import TestUtilities

@testable import Session
@testable import SessionMessagingKit

class HomePromptArbiterSpec: AsyncSpec {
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
        @TestState var donationsEvents: PromptEventCounter! = PromptEventCounter()
        @TestState var announcementEvents: PromptEventCounter! = PromptEventCounter()
        @TestState var observationTasks: [Task<Void, Never>]! = []
        @TestState var arbiter: HomePromptArbiter! = HomePromptArbiter(using: dependencies)

        beforeEach {
            dependencies.set(defaults: .standard, to: mockUserDefaults)
            try await mockUserDefaults.defaultInitialSetup()
            try await mockUserDefaults.when { $0.bool(forKey: .any) }.thenReturn(false)
            try await mockUserDefaults.when { $0.integer(forKey: .any) }.thenReturn(0)
            try await mockUserDefaults.when { $0.double(forKey: .any) }.thenReturn(0)
            try await mockUserDefaults
                .when { $0.double(forKey: UserDefaults.DoubleKey.donationsCTAModalLastResetTimestamp.rawValue) }
                .thenReturn(now.addingTimeInterval(-60).timeIntervalSince1970)
            dependencies.set(feature: .sessionProEnabled, to: true)
            dependencies.set(
                singleton: .donationsManager,
                to: DonationsManager(automaticCTAEnabled: false, using: dependencies)
            )

            let donationsStream: AsyncStream<ObservedEvent> = await dependencies[singleton: .observationManager]
                .observe(.showDonationsCTAModal)
            let announcementStream: AsyncStream<ObservedEvent> = await dependencies[singleton: .observationManager]
                .observe(.showInterfoldAnnouncementModal)
            observationTasks = [
                Task { [donationsEvents] in
                    for await _ in donationsStream { await donationsEvents?.increment() }
                },
                Task { [announcementEvents] in
                    for await _ in announcementStream { await announcementEvents?.increment() }
                }
            ]
        }

        afterEach {
            observationTasks.forEach { $0.cancel() }
        }

        /// Makes the automatic donations CTA due on its schedule
        func donationsCTADue() {
            dependencies.set(
                singleton: .donationsManager,
                to: DonationsManager(automaticCTAEnabled: true, using: dependencies)
            )
        }

        func interfoldAnnouncement(hasShown: Bool) async throws {
            try await mockUserDefaults
                .when { $0.bool(forKey: UserDefaults.BoolKey.hasShownInterfoldAnnouncement.rawValue) }
                .thenReturn(hasShown)
        }

        func proExpiringCTA(hasShown: Bool) async throws {
            try await mockUserDefaults
                .when { $0.bool(forKey: UserDefaults.BoolKey.hasShownProExpiringCTA.rawValue) }
                .thenReturn(hasShown)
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

        /// A plan that renews itself, which calls for no Pro CTA
        func renewingProState() -> SessionPro.State {
            return SessionPro.State.invalid.with(
                status: .set(to: .active),
                autoRenewing: .set(to: true),
                accessExpiryTimestampSeconds: .set(to: UInt64(now.addingTimeInterval(3 * day).timeIntervalSince1970)),
                using: dependencies
            )
        }

        func appear(
            proState: SessionPro.State,
            hasPendingAppReviewRequest: Bool = false
        ) async -> HomePromptArbiter.Prompt? {
            return await arbiter.homeDidAppear(
                proState: proState,
                hasPendingAppReviewRequest: hasPendingAppReviewRequest
            )
        }

        func verifyInterfoldAnnouncementNotRecorded() async {
            await mockUserDefaults
                .verify { $0.set(true, forKey: UserDefaults.BoolKey.hasShownInterfoldAnnouncement.rawValue) }
                .wasNotCalled()
            await mockUserDefaults
                .verify { $0.set(Double.any, forKey: UserDefaults.DoubleKey.interfoldAnnouncementShownTimestamp.rawValue) }
                .wasNotCalled()
        }

        // MARK: - a HomePromptArbiter
        describe("a HomePromptArbiter") {
            // MARK: -- when the Pro expiry CTA and the Interfold announcement are both due
            context("when the Pro expiry CTA and the Interfold announcement are both due") {
                // MARK: ---- gives the appearance to the Pro CTA and does not record the announcement as shown
                it("gives the appearance to the Pro CTA and does not record the announcement as shown") {
                    await expect { await appear(proState: expiringProState()) }.to(equal(.proExpiryCTA))
                    await expect { await arbiter.claim(.proExpiryCTA) }.to(beTrue())

                    await expect { await announcementEvents.count }.toNever(beGreaterThan(0), until: .seconds(2))
                    await verifyInterfoldAnnouncementNotRecorded()
                }

                // MARK: ---- gives the next appearance to the announcement once the Pro CTA has been shown
                it("gives the next appearance to the announcement once the Pro CTA has been shown") {
                    await expect { await appear(proState: expiringProState()) }.to(equal(.proExpiryCTA))
                    await expect { await arbiter.claim(.proExpiryCTA) }.to(beTrue())
                    try await proExpiringCTA(hasShown: true)

                    await expect { await appear(proState: expiringProState()) }.to(equal(.interfoldAnnouncement))
                    await expect { await announcementEvents.count }.toEventually(equal(1), timeout: .seconds(3))
                    await mockUserDefaults
                        .verify { $0.set(true, forKey: UserDefaults.BoolKey.hasShownInterfoldAnnouncement.rawValue) }
                        .wasCalled(exactly: 1)
                }

                // MARK: ---- gives the next appearance to the announcement when the confirmed status calls for no Pro CTA
                it("gives the next appearance to the announcement when the confirmed status calls for no Pro CTA") {
                    await expect { await appear(proState: expiringProState()) }.to(equal(.proExpiryCTA))

                    await expect { await appear(proState: renewingProState()) }.to(equal(.interfoldAnnouncement))
                    await expect { await announcementEvents.count }.toEventually(equal(1), timeout: .seconds(3))
                }
            }

            // MARK: -- when the Pro expiry CTA and the donations CTA are both due
            context("when the Pro expiry CTA and the donations CTA are both due") {
                beforeEach {
                    try await interfoldAnnouncement(hasShown: true)
                    donationsCTADue()
                }

                // MARK: ---- gives the appearance to the Pro CTA and does not schedule the donations CTA
                it("gives the appearance to the Pro CTA and does not schedule the donations CTA") {
                    await expect { await appear(proState: expiringProState()) }.to(equal(.proExpiryCTA))

                    await expect { await donationsEvents.count }.toNever(beGreaterThan(0), until: .seconds(2))
                }

                // MARK: ---- gives the next appearance to the donations CTA once the Pro CTA has been shown
                it("gives the next appearance to the donations CTA once the Pro CTA has been shown") {
                    await expect { await appear(proState: expiringProState()) }.to(equal(.proExpiryCTA))
                    await expect { await arbiter.claim(.proExpiryCTA) }.to(beTrue())
                    try await proExpiringCTA(hasShown: true)

                    await expect { await appear(proState: expiringProState()) }.to(equal(.donationsCTA))
                    await expect { await donationsEvents.count }.toEventually(equal(1), timeout: .seconds(3))
                }
            }

            // MARK: -- when the Interfold announcement and the donations CTA are both due
            context("when the Interfold announcement and the donations CTA are both due") {
                beforeEach {
                    donationsCTADue()
                }

                // MARK: ---- gives the appearance to the announcement and does not schedule the donations CTA
                it("gives the appearance to the announcement and does not schedule the donations CTA") {
                    await expect { await appear(proState: renewingProState()) }.to(equal(.interfoldAnnouncement))

                    await expect { await announcementEvents.count }.toEventually(equal(1), timeout: .seconds(3))
                    await expect { await donationsEvents.count }.toNever(beGreaterThan(0), until: .seconds(2))
                }

                // MARK: ---- gives an appearance in the next foreground to the donations CTA
                it("gives an appearance in the next foreground to the donations CTA") {
                    await expect { await appear(proState: renewingProState()) }.to(equal(.interfoldAnnouncement))
                    try await interfoldAnnouncement(hasShown: true)
                    await arbiter.appWillEnterForeground()

                    await expect { await appear(proState: renewingProState()) }.to(equal(.donationsCTA))
                    await expect { await donationsEvents.count }.toEventually(equal(1), timeout: .seconds(3))
                }

                // MARK: ---- does not give a later appearance in the same foreground to the donations CTA
                it("does not give a later appearance in the same foreground to the donations CTA") {
                    await expect { await appear(proState: renewingProState()) }.to(equal(.interfoldAnnouncement))
                    try await interfoldAnnouncement(hasShown: true)

                    await expect { await appear(proState: renewingProState()) }.to(beNil())
                    await expect { await donationsEvents.count }.toNever(beGreaterThan(0), until: .seconds(2))
                }
            }

            // MARK: -- when the donations CTA is due again in the same foreground
            context("when the donations CTA is due again in the same foreground") {
                beforeEach {
                    try await interfoldAnnouncement(hasShown: true)
                    donationsCTADue()
                }

                // MARK: ---- does not schedule it a second time until the next foreground
                it("does not schedule it a second time until the next foreground") {
                    await expect { await appear(proState: renewingProState()) }.to(equal(.donationsCTA))
                    await expect { await donationsEvents.count }.toEventually(equal(1), timeout: .seconds(3))

                    await expect { await appear(proState: renewingProState()) }.to(beNil())
                    await arbiter.appWillEnterForeground()
                    await expect { await appear(proState: renewingProState()) }.to(equal(.donationsCTA))
                    await expect { await donationsEvents.count }.toEventually(equal(2), timeout: .seconds(3))
                }
            }

            // MARK: -- when the app review prompt is pending
            context("when the app review prompt is pending") {
                // MARK: ---- gives the appearance to the app review prompt when nothing else is due
                it("gives the appearance to the app review prompt when nothing else is due") {
                    try await interfoldAnnouncement(hasShown: true)

                    await expect { await appear(proState: renewingProState(), hasPendingAppReviewRequest: true) }
                        .to(equal(.appReview))
                    await expect { await arbiter.claim(.appReview) }.to(beTrue())
                }

                // MARK: ---- does not give the appearance to the app review prompt while the Pro CTA is due
                it("does not give the appearance to the app review prompt while the Pro CTA is due") {
                    try await interfoldAnnouncement(hasShown: true)

                    await expect { await appear(proState: expiringProState(), hasPendingAppReviewRequest: true) }
                        .to(equal(.proExpiryCTA))
                    await expect { await arbiter.claim(.appReview) }.to(beFalse())
                    await expect { await arbiter.claim(.proExpiryCTA) }.to(beTrue())
                }

                // MARK: ---- does not give the appearance to the app review prompt while the announcement is due
                it("does not give the appearance to the app review prompt while the announcement is due") {
                    await expect { await appear(proState: renewingProState(), hasPendingAppReviewRequest: true) }
                        .to(equal(.interfoldAnnouncement))
                    await expect { await arbiter.claim(.appReview) }.to(beFalse())
                }

                // MARK: ---- does not give the appearance to the app review prompt while the donations CTA is due
                it("does not give the appearance to the app review prompt while the donations CTA is due") {
                    try await interfoldAnnouncement(hasShown: true)
                    donationsCTADue()

                    await expect { await appear(proState: renewingProState(), hasPendingAppReviewRequest: true) }
                        .to(equal(.donationsCTA))
                    await expect { await arbiter.claim(.appReview) }.to(beFalse())
                }

                // MARK: ---- gives the next appearance to the app review prompt when the confirmed status calls for no Pro CTA
                it("gives the next appearance to the app review prompt when the confirmed status calls for no Pro CTA") {
                    try await interfoldAnnouncement(hasShown: true)

                    await expect { await appear(proState: expiringProState(), hasPendingAppReviewRequest: true) }
                        .to(equal(.proExpiryCTA))

                    await expect { await appear(proState: renewingProState(), hasPendingAppReviewRequest: true) }
                        .to(equal(.appReview))
                    await expect { await arbiter.claim(.appReview) }.to(beTrue())
                }
            }

            // MARK: -- when the Pro expiry CTA is confirmed after Home appeared
            context("when the Pro expiry CTA is confirmed after Home appeared") {
                // MARK: ---- is not shown on top of the announcement shown on the same appearance
                it("is not shown on top of the announcement shown on the same appearance") {
                    await expect { await appear(proState: renewingProState()) }.to(equal(.interfoldAnnouncement))

                    await expect { await arbiter.claim(.proExpiryCTA) }.to(beFalse())
                }

                // MARK: ---- is not shown on top of the donations CTA shown on the same appearance
                it("is not shown on top of the donations CTA shown on the same appearance") {
                    try await interfoldAnnouncement(hasShown: true)
                    donationsCTADue()

                    await expect { await appear(proState: renewingProState()) }.to(equal(.donationsCTA))

                    await expect { await arbiter.claim(.proExpiryCTA) }.to(beFalse())
                }

                // MARK: ---- is not shown on top of an app review prompt that has been requested
                it("is not shown on top of an app review prompt that has been requested") {
                    try await interfoldAnnouncement(hasShown: true)

                    await expect { await appear(proState: renewingProState(), hasPendingAppReviewRequest: true) }
                        .to(equal(.appReview))
                    await expect { await arbiter.claim(.appReview) }.to(beTrue())

                    await expect { await arbiter.claim(.proExpiryCTA) }.to(beFalse())
                }

                // MARK: ---- takes the appearance from an app review prompt that has not been requested yet
                it("takes the appearance from an app review prompt that has not been requested yet") {
                    try await interfoldAnnouncement(hasShown: true)

                    await expect { await appear(proState: renewingProState(), hasPendingAppReviewRequest: true) }
                        .to(equal(.appReview))

                    await expect { await arbiter.claim(.proExpiryCTA) }.to(beTrue())
                    await expect { await arbiter.claim(.appReview) }.to(beFalse())
                }

                // MARK: ---- is shown when nothing else was shown on the appearance
                it("is shown when nothing else was shown on the appearance") {
                    try await interfoldAnnouncement(hasShown: true)

                    await expect { await appear(proState: renewingProState()) }.to(beNil())

                    await expect { await arbiter.claim(.proExpiryCTA) }.to(beTrue())
                }

                // MARK: ---- is shown at most once on an appearance
                it("is shown at most once on an appearance") {
                    await expect { await appear(proState: expiringProState()) }.to(equal(.proExpiryCTA))

                    await expect { await arbiter.claim(.proExpiryCTA) }.to(beTrue())
                    await expect { await arbiter.claim(.proExpiryCTA) }.to(beFalse())
                }

                // MARK: ---- is shown on the same appearance once the announcement closes
                it("is shown on the same appearance once the announcement closes") {
                    await expect { await appear(proState: renewingProState()) }.to(equal(.interfoldAnnouncement))
                    await expect { await arbiter.claim(.proExpiryCTA) }.to(beFalse())

                    await expect { await arbiter.promptDidClose(.interfoldAnnouncement) }.to(beTrue())
                    await expect { await arbiter.claim(.proExpiryCTA) }.to(beTrue())
                    await expect { await arbiter.claim(.proExpiryCTA) }.to(beFalse())
                }

                // MARK: ---- is shown on the same appearance once the donations CTA closes
                it("is shown on the same appearance once the donations CTA closes") {
                    try await interfoldAnnouncement(hasShown: true)
                    donationsCTADue()

                    await expect { await appear(proState: renewingProState()) }.to(equal(.donationsCTA))
                    await expect { await arbiter.claim(.proExpiryCTA) }.to(beFalse())

                    await expect { await arbiter.promptDidClose(.donationsCTA) }.to(beTrue())
                    await expect { await arbiter.claim(.proExpiryCTA) }.to(beTrue())
                }

                // MARK: ---- is shown on the next appearance after the app review prompt was requested
                it("is shown on the next appearance after the app review prompt was requested") {
                    try await interfoldAnnouncement(hasShown: true)

                    await expect { await appear(proState: renewingProState(), hasPendingAppReviewRequest: true) }
                        .to(equal(.appReview))
                    await expect { await arbiter.claim(.appReview) }.to(beTrue())
                    await expect { await arbiter.claim(.proExpiryCTA) }.to(beFalse())

                    await expect { await appear(proState: expiringProState()) }.to(equal(.proExpiryCTA))
                    await expect { await arbiter.claim(.proExpiryCTA) }.to(beTrue())
                }

                // MARK: ---- is shown on the appearance that returning to the foreground starts after the app review prompt
                it("is shown on the appearance that returning to the foreground starts after the app review prompt") {
                    try await interfoldAnnouncement(hasShown: true)

                    await expect { await appear(proState: renewingProState(), hasPendingAppReviewRequest: true) }
                        .to(equal(.appReview))
                    await expect { await arbiter.claim(.appReview) }.to(beTrue())
                    await expect { await arbiter.claim(.proExpiryCTA) }.to(beFalse())

                    await arbiter.appWillEnterForeground()
                    await expect { await appear(proState: expiringProState()) }.to(equal(.proExpiryCTA))
                    await expect { await arbiter.claim(.proExpiryCTA) }.to(beTrue())
                }

                // MARK: ---- ignores a close reported for a prompt from an earlier appearance
                it("ignores a close reported for a prompt from an earlier appearance") {
                    await expect { await appear(proState: renewingProState()) }.to(equal(.interfoldAnnouncement))
                    try await interfoldAnnouncement(hasShown: true)
                    await arbiter.appWillEnterForeground()
                    donationsCTADue()
                    await expect { await appear(proState: renewingProState()) }.to(equal(.donationsCTA))

                    await expect { await arbiter.promptDidClose(.interfoldAnnouncement) }.to(beFalse())
                    await expect { await arbiter.claim(.proExpiryCTA) }.to(beFalse())
                }

                // MARK: ---- is given the next appearance after being held back
                it("is given the next appearance after being held back") {
                    await expect { await appear(proState: renewingProState()) }.to(equal(.interfoldAnnouncement))
                    await expect { await arbiter.claim(.proExpiryCTA) }.to(beFalse())
                    try await interfoldAnnouncement(hasShown: true)
                    donationsCTADue()

                    await expect { await appear(proState: expiringProState(), hasPendingAppReviewRequest: true) }
                        .to(equal(.proExpiryCTA))
                    await expect { await arbiter.claim(.proExpiryCTA) }.to(beTrue())
                    await expect { await donationsEvents.count }.toNever(beGreaterThan(0), until: .seconds(2))
                }
            }

            // MARK: -- when a prompt below the Pro expiry CTA has closed
            context("when a prompt below the Pro expiry CTA has closed") {
                // MARK: ---- does not give the same appearance to another of them
                it("does not give the same appearance to another of them") {
                    await expect { await appear(proState: renewingProState(), hasPendingAppReviewRequest: true) }
                        .to(equal(.interfoldAnnouncement))
                    await expect { await arbiter.promptDidClose(.interfoldAnnouncement) }.to(beTrue())

                    await expect { await arbiter.claim(.appReview) }.to(beFalse())
                }
            }

            // MARK: -- when checking whether Home can present a prompt
            context("when checking whether Home can present a prompt") {
                @TestState var mockAppContext: MockAppContext! = .create(using: dependencies)

                beforeEach {
                    dependencies.set(singleton: .appContext, to: mockAppContext)
                }

                func canPresentPrompt(frontMost viewController: UIViewController?) async throws -> Bool {
                    try await mockAppContext.when { await $0.frontMostViewController }.thenReturn(viewController)

                    return await HomePromptArbiter.canPresentPrompt(homeType: StubHomeViewController.self, using: dependencies)
                }

                // MARK: ---- can when Home is the front-most screen with nothing presented over it
                it("can when Home is the front-most screen with nothing presented over it") {
                    let home: StubHomeViewController = await MainActor.run { StubHomeViewController() }

                    await expect { try await canPresentPrompt(frontMost: home) }.to(beTrue())
                }

                // MARK: ---- cannot when something is presented over Home
                it("cannot when something is presented over Home") {
                    let home: StubHomeViewController = await MainActor.run {
                        let home: StubHomeViewController = StubHomeViewController()
                        home.stubbedPresentedViewController = UIViewController()
                        return home
                    }

                    await expect { try await canPresentPrompt(frontMost: home) }.to(beFalse())
                }

                // MARK: ---- cannot when another screen is in front of Home
                it("cannot when another screen is in front of Home") {
                    let otherScreen: UIViewController = await MainActor.run { UIViewController() }

                    await expect { try await canPresentPrompt(frontMost: otherScreen) }.to(beFalse())
                }

                // MARK: ---- cannot when there is no front-most screen
                it("cannot when there is no front-most screen") {
                    await expect { try await canPresentPrompt(frontMost: nil) }.to(beFalse())
                }
            }

            // MARK: -- when Session Pro is disabled
            context("when Session Pro is disabled") {
                beforeEach {
                    dependencies.set(feature: .sessionProEnabled, to: false)
                }

                // MARK: ---- gives the appearance to the announcement whatever the Pro state
                it("gives the appearance to the announcement whatever the Pro state") {
                    await expect { await appear(proState: expiringProState()) }.to(equal(.interfoldAnnouncement))
                    await expect { await announcementEvents.count }.toEventually(equal(1), timeout: .seconds(3))
                }

                // MARK: ---- gives the appearance to the donations CTA whatever the Pro state
                it("gives the appearance to the donations CTA whatever the Pro state") {
                    try await interfoldAnnouncement(hasShown: true)
                    donationsCTADue()

                    await expect { await appear(proState: expiringProState()) }.to(equal(.donationsCTA))
                    await expect { await donationsEvents.count }.toEventually(equal(1), timeout: .seconds(3))
                }

                // MARK: ---- gives the appearance to the app review prompt whatever the Pro state
                it("gives the appearance to the app review prompt whatever the Pro state") {
                    try await interfoldAnnouncement(hasShown: true)

                    await expect { await appear(proState: expiringProState(), hasPendingAppReviewRequest: true) }
                        .to(equal(.appReview))
                    await expect { await arbiter.claim(.appReview) }.to(beTrue())
                }

                // MARK: ---- gives no appearance to anything when nothing is due
                it("gives no appearance to anything when nothing is due") {
                    try await interfoldAnnouncement(hasShown: true)

                    await expect { await appear(proState: expiringProState()) }.to(beNil())
                }
            }
        }
    }
}

// MARK: - StubHomeViewController

/// Stands in for `HomeVC`, which needs far more set up than these specs provide, and lets a spec say what is presented over it
private final class StubHomeViewController: UIViewController {
    var stubbedPresentedViewController: UIViewController?

    override var presentedViewController: UIViewController? { stubbedPresentedViewController }
}

// MARK: - PromptEventCounter

actor PromptEventCounter {
    private(set) var count: Int = 0

    func increment() { count += 1 }
}

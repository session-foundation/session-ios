// Copyright © 2026 Session Technology Foundation. All rights reserved.

import Foundation
import Quick
import Nimble
import SessionUtilitiesKit
import TestUtilities

@testable import Session

class DonationsManagerSpec: AsyncSpec {
    override class func spec() {
        // MARK: Configuration
        
        let now: Date = Date(timeIntervalSince1970: 1_800_000_000)
        let day: TimeInterval = (24 * 60 * 60)
        
        @TestState var dependencies: TestDependencies! = TestDependencies { dependencies in
            dependencies.dateNow = now
            dependencies.set(
                feature: .customFirstInstallDateTime,
                to: now.addingTimeInterval(-(30 * 24 * 60 * 60)).timeIntervalSince1970
            )
        }
        @TestState var mockUserDefaults: MockUserDefaults! = .create(using: dependencies)
        @TestState var modalEvents: EventCounter! = EventCounter()
        @TestState var announcementEvents: EventCounter! = EventCounter()
        @TestState var observationTask: Task<Void, Never>?
        @TestState var announcementObservationTask: Task<Void, Never>?
        @TestState var manager: DonationsManager!
        
        beforeEach {
            dependencies.set(defaults: .standard, to: mockUserDefaults)
            try await mockUserDefaults.defaultInitialSetup()
            try await mockUserDefaults.when { $0.bool(forKey: .any) }.thenReturn(false)
            try await mockUserDefaults.when { $0.integer(forKey: .any) }.thenReturn(0)
            try await mockUserDefaults.when { $0.double(forKey: .any) }.thenReturn(0)
            try await mockUserDefaults
                .when { $0.double(forKey: UserDefaults.DoubleKey.donationsCTAModalLastResetTimestamp.rawValue) }
                .thenReturn(now.addingTimeInterval(-60).timeIntervalSince1970)
            
            let stream: AsyncStream<ObservedEvent> = await dependencies[singleton: .observationManager]
                .observe(.showDonationsCTAModal)
            observationTask = Task { [modalEvents] in
                for await _ in stream { await modalEvents?.increment() }
            }
            
            let announcementStream: AsyncStream<ObservedEvent> = await dependencies[singleton: .observationManager]
                .observe(.showInterfoldAnnouncementModal)
            announcementObservationTask = Task { [announcementEvents] in
                for await _ in announcementStream { await announcementEvents?.increment() }
            }
        }
        
        afterEach {
            observationTask?.cancel()
            announcementObservationTask?.cancel()
        }
        
        func mockInterfoldAnnouncementAlreadyShown() async throws {
            try await mockUserDefaults
                .when { $0.bool(forKey: UserDefaults.BoolKey.hasShownInterfoldAnnouncement.rawValue) }
                .thenReturn(true)
        }
        
        func verifyNoDonationStateWritten() async {
            await mockUserDefaults.verify { $0.set(Bool.any, forKey: .any) }.wasNotCalled()
            await mockUserDefaults.verify { $0.set(Int.any, forKey: .any) }.wasNotCalled()
            await mockUserDefaults.verify { $0.set(Double.any, forKey: .any) }.wasNotCalled()
            await mockUserDefaults.verify { $0.set(anyAny(), forKey: .any) }.wasNotCalled()
        }
        
        // MARK: - a DonationsManager
        describe("a DonationsManager") {
            // MARK: -- ships with the automatic CTA disabled
            it("ships with the automatic CTA disabled") {
                expect(DonationsManager.isAutomaticCTAEnabled).to(beFalse())
            }
            
            // MARK: -- when the automatic CTA is disabled
            context("when the automatic CTA is disabled") {
                beforeEach {
                    try await mockInterfoldAnnouncementAlreadyShown()
                    manager = DonationsManager(automaticCTAEnabled: false, using: dependencies)
                }
                
                // MARK: ---- does not show the modal when it is due on its schedule
                it("does not show the modal when it is due on its schedule") {
                    await expect { await manager.scheduleAutomaticCTAIfDue() }.to(beFalse())
                    
                    await expect { await modalEvents.count }.toNever(beGreaterThan(0), until: .seconds(2))
                    await verifyNoDonationStateWritten()
                }
                
                // MARK: ---- is not due when it would be due on its schedule
                it("is not due when it would be due on its schedule") {
                    expect(manager.isAutomaticCTADue).to(beFalse())
                }
            }
            
            // MARK: -- when the automatic CTA is enabled
            context("when the automatic CTA is enabled") {
                beforeEach {
                    try await mockInterfoldAnnouncementAlreadyShown()
                    manager = DonationsManager(automaticCTAEnabled: true, using: dependencies)
                }
                
                // MARK: ---- shows the modal when it is due on its schedule
                it("shows the modal when it is due on its schedule") {
                    await expect { await manager.scheduleAutomaticCTAIfDue() }.to(beTrue())
                    
                    await expect { await modalEvents.count }.toEventually(equal(1), timeout: .seconds(3))
                }
                
                // MARK: ---- does not show the modal within a week of installation
                it("does not show the modal within a week of installation") {
                    dependencies.set(
                        feature: .customFirstInstallDateTime,
                        to: now.addingTimeInterval(-(24 * 60 * 60)).timeIntervalSince1970
                    )
                    
                    await expect { await manager.scheduleAutomaticCTAIfDue() }.to(beFalse())
                    
                    await expect { await modalEvents.count }.toNever(beGreaterThan(0), until: .seconds(2))
                }
                
                // MARK: ---- is due when it is due on its schedule
                it("is due when it is due on its schedule") {
                    expect(manager.isAutomaticCTADue).to(beTrue())
                }
                
                // MARK: ---- is not due within a week of installation
                it("is not due within a week of installation") {
                    dependencies.set(
                        feature: .customFirstInstallDateTime,
                        to: now.addingTimeInterval(-(24 * 60 * 60)).timeIntervalSince1970
                    )
                    
                    expect(manager.isAutomaticCTADue).to(beFalse())
                }
                
                // MARK: ---- is not due again until 3 days after its first showing
                it("is not due again until 3 days after its first showing") {
                    try await mockUserDefaults
                        .when { $0.integer(forKey: UserDefaults.IntKey.donationsCTAModalAppearanceCount.rawValue) }
                        .thenReturn(1)
                    try await mockUserDefaults
                        .when { $0.double(forKey: UserDefaults.DoubleKey.donationsCTAModalLastAppearanceTimestamp.rawValue) }
                        .thenReturn(now.addingTimeInterval(-(24 * 60 * 60)).timeIntervalSince1970)
                    
                    expect(manager.isAutomaticCTADue).to(beFalse())
                }
            }
            
            // MARK: -- when checking when the CTA was last shown
            context("when checking when the CTA was last shown") {
                beforeEach {
                    manager = DonationsManager(automaticCTAEnabled: false, using: dependencies)
                }
                
                func lastShown(secondsAgo: TimeInterval) async throws {
                    try await mockUserDefaults
                        .when { $0.double(forKey: UserDefaults.DoubleKey.donationsCTAModalLastAppearanceTimestamp.rawValue) }
                        .thenReturn(now.addingTimeInterval(-secondsAgo).timeIntervalSince1970)
                }
                
                // MARK: ---- reports a CTA that was never shown as not shown within a day
                it("reports a CTA that was never shown as not shown within a day") {
                    expect(manager.wasCTAShown(within: 24 * 60 * 60)).to(beFalse())
                }
                
                // MARK: ---- reports a CTA shown an hour ago as shown within a day
                it("reports a CTA shown an hour ago as shown within a day") {
                    try await lastShown(secondsAgo: 60 * 60)
                    
                    expect(manager.wasCTAShown(within: 24 * 60 * 60)).to(beTrue())
                }
                
                // MARK: ---- reports a CTA shown exactly a day ago as not shown within a day
                it("reports a CTA shown exactly a day ago as not shown within a day") {
                    try await lastShown(secondsAgo: 24 * 60 * 60)
                    
                    expect(manager.wasCTAShown(within: 24 * 60 * 60)).to(beFalse())
                }
                
                // MARK: ---- reports a CTA shown two days ago as not shown within a day
                it("reports a CTA shown two days ago as not shown within a day") {
                    try await lastShown(secondsAgo: 2 * 24 * 60 * 60)
                    
                    expect(manager.wasCTAShown(within: 24 * 60 * 60)).to(beFalse())
                }
            }
        }
        
        // MARK: - the Interfold announcement rule
        describe("the Interfold announcement rule") {
            // MARK: -- is not shown within 7 days of installation
            it("is not shown within 7 days of installation") {
                expect(
                    DonationsManager.shouldShowInterfoldAnnouncement(
                        now: now,
                        appInstallationDate: now.addingTimeInterval(-day),
                        hasShown: false
                    )
                ).to(beFalse())
                expect(
                    DonationsManager.shouldShowInterfoldAnnouncement(
                        now: now,
                        appInstallationDate: now.addingTimeInterval(-7 * day),
                        hasShown: false
                    )
                ).to(beFalse())
            }
            
            // MARK: -- is shown once the app has been installed for more than 7 days
            it("is shown once the app has been installed for more than 7 days") {
                expect(
                    DonationsManager.shouldShowInterfoldAnnouncement(
                        now: now,
                        appInstallationDate: now.addingTimeInterval(-(7 * day) - 1),
                        hasShown: false
                    )
                ).to(beTrue())
            }
            
            // MARK: -- is not shown again once it has been shown
            it("is not shown again once it has been shown") {
                expect(
                    DonationsManager.shouldShowInterfoldAnnouncement(
                        now: now,
                        appInstallationDate: now.addingTimeInterval(-30 * day),
                        hasShown: true
                    )
                ).to(beFalse())
            }
            
            // MARK: -- ends on 2027-01-16 UTC
            it("ends on 2027-01-16 UTC") {
                expect(DonationsManager.interfoldAnnouncementEndDate.timeIntervalSince1970).to(equal(1800057600))
            }
            
            // MARK: -- is shown just before the end date
            it("is shown just before the end date") {
                let justBeforeEnd: Date = DonationsManager.interfoldAnnouncementEndDate.addingTimeInterval(-1)
                
                expect(
                    DonationsManager.shouldShowInterfoldAnnouncement(
                        now: justBeforeEnd,
                        appInstallationDate: justBeforeEnd.addingTimeInterval(-30 * day),
                        hasShown: false
                    )
                ).to(beTrue())
            }
            
            // MARK: -- is not shown at or after the end date
            it("is not shown at or after the end date") {
                let end: Date = DonationsManager.interfoldAnnouncementEndDate
                
                expect(
                    DonationsManager.shouldShowInterfoldAnnouncement(
                        now: end,
                        appInstallationDate: end.addingTimeInterval(-30 * day),
                        hasShown: false
                    )
                ).to(beFalse())
                expect(
                    DonationsManager.shouldShowInterfoldAnnouncement(
                        now: end.addingTimeInterval(day),
                        appInstallationDate: end.addingTimeInterval(-30 * day),
                        hasShown: false
                    )
                ).to(beFalse())
            }
        }
        
        // MARK: - the Interfold announcement
        describe("the Interfold announcement") {
            beforeEach {
                manager = DonationsManager(automaticCTAEnabled: true, using: dependencies)
            }
            
            // MARK: -- is shown when due and recorded as shown
            it("is shown when due and recorded as shown") {
                await expect { await manager.scheduleInterfoldAnnouncementIfDue() }.to(beTrue())
                
                await expect { await announcementEvents.count }.toEventually(equal(1), timeout: .seconds(3))
                await mockUserDefaults
                    .verify { $0.set(true, forKey: UserDefaults.BoolKey.hasShownInterfoldAnnouncement.rawValue) }
                    .wasCalled(exactly: 1)
                await mockUserDefaults
                    .verify {
                        $0.set(
                            now.timeIntervalSince1970,
                            forKey: UserDefaults.DoubleKey.interfoldAnnouncementShownTimestamp.rawValue
                        )
                    }
                    .wasCalled(exactly: 1)
            }
            
            // MARK: -- is due again when it was scheduled but could not be presented
            it("is due again when it was scheduled but could not be presented") {
                try await mockUserDefaults.when { $0.removeObject(forKey: .any, using: dependencies) }.thenReturn(())
                await expect { await manager.scheduleInterfoldAnnouncementIfDue() }.to(beTrue())
                
                manager.interfoldAnnouncementWasNotPresented()
                
                await mockUserDefaults
                    .verify {
                        $0.removeObject(
                            forKey: UserDefaults.BoolKey.hasShownInterfoldAnnouncement.rawValue,
                            using: dependencies
                        )
                    }
                    .wasCalled(exactly: 1)
                await mockUserDefaults
                    .verify {
                        $0.removeObject(
                            forKey: UserDefaults.DoubleKey.interfoldAnnouncementShownTimestamp.rawValue,
                            using: dependencies
                        )
                    }
                    .wasCalled(exactly: 1)
            }
            
            // MARK: -- is shown when the automatic donations CTA is disabled
            it("is shown when the automatic donations CTA is disabled") {
                manager = DonationsManager(automaticCTAEnabled: false, using: dependencies)
                
                await expect { await manager.scheduleInterfoldAnnouncementIfDue() }.to(beTrue())
                
                await expect { await announcementEvents.count }.toEventually(equal(1), timeout: .seconds(3))
            }
            
            // MARK: -- is not shown within 7 days of installation
            it("is not shown within 7 days of installation") {
                dependencies.set(
                    feature: .customFirstInstallDateTime,
                    to: now.addingTimeInterval(-(7 * day)).timeIntervalSince1970
                )
                
                await expect { await manager.scheduleInterfoldAnnouncementIfDue() }.to(beFalse())
                
                await expect { await announcementEvents.count }.toNever(beGreaterThan(0), until: .seconds(2))
                await mockUserDefaults
                    .verify { $0.set(true, forKey: UserDefaults.BoolKey.hasShownInterfoldAnnouncement.rawValue) }
                    .wasNotCalled()
                await mockUserDefaults
                    .verify {
                        $0.set(Double.any, forKey: UserDefaults.DoubleKey.interfoldAnnouncementShownTimestamp.rawValue)
                    }
                    .wasNotCalled()
            }
            
            // MARK: -- is not shown again once it has been shown
            it("is not shown again once it has been shown") {
                try await mockInterfoldAnnouncementAlreadyShown()
                
                await expect { await manager.scheduleInterfoldAnnouncementIfDue() }.to(beFalse())
                
                await expect { await announcementEvents.count }.toNever(beGreaterThan(0), until: .seconds(2))
            }
            
            // MARK: -- is not shown at or after the end date
            it("is not shown at or after the end date") {
                dependencies.dateNow = DonationsManager.interfoldAnnouncementEndDate
                
                await expect { await manager.scheduleInterfoldAnnouncementIfDue() }.to(beFalse())
                
                await expect { await announcementEvents.count }.toNever(beGreaterThan(0), until: .seconds(2))
            }
            
            // MARK: -- is due when it has not been shown
            it("is due when it has not been shown") {
                expect(manager.isInterfoldAnnouncementDue).to(beTrue())
            }
            
            // MARK: -- is not due once it has been shown
            it("is not due once it has been shown") {
                try await mockInterfoldAnnouncementAlreadyShown()
                
                expect(manager.isInterfoldAnnouncementDue).to(beFalse())
            }
            
            // MARK: -- is not due within 7 days of installation
            it("is not due within 7 days of installation") {
                dependencies.set(
                    feature: .customFirstInstallDateTime,
                    to: now.addingTimeInterval(-(7 * day)).timeIntervalSince1970
                )
                
                expect(manager.isInterfoldAnnouncementDue).to(beFalse())
            }
            
            // MARK: -- is not due at or after the end date
            it("is not due at or after the end date") {
                dependencies.dateNow = DonationsManager.interfoldAnnouncementEndDate
                
                expect(manager.isInterfoldAnnouncementDue).to(beFalse())
            }
            
            // MARK: -- when checking when it was shown
            context("when checking when it was shown") {
                func shown(secondsAgo: TimeInterval) async throws {
                    try await mockInterfoldAnnouncementAlreadyShown()
                    try await mockUserDefaults
                        .when { $0.double(forKey: UserDefaults.DoubleKey.interfoldAnnouncementShownTimestamp.rawValue) }
                        .thenReturn(now.addingTimeInterval(-secondsAgo).timeIntervalSince1970)
                }
                
                // MARK: ---- reports an announcement that was never shown as not shown within a day
                it("reports an announcement that was never shown as not shown within a day") {
                    expect(manager.wasInterfoldAnnouncementShown(within: day)).to(beFalse())
                }
                
                // MARK: ---- reports an announcement shown an hour ago as shown within a day
                it("reports an announcement shown an hour ago as shown within a day") {
                    try await shown(secondsAgo: 60 * 60)
                    
                    expect(manager.wasInterfoldAnnouncementShown(within: day)).to(beTrue())
                }
                
                // MARK: ---- reports an announcement shown exactly a day ago as not shown within a day
                it("reports an announcement shown exactly a day ago as not shown within a day") {
                    try await shown(secondsAgo: day)
                    
                    expect(manager.wasInterfoldAnnouncementShown(within: day)).to(beFalse())
                }
            }
        }
    }
}

// MARK: - EventCounter

private actor EventCounter {
    private(set) var count: Int = 0
    
    func increment() { count += 1 }
}

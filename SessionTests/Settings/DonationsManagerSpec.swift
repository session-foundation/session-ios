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
        
        @TestState var dependencies: TestDependencies! = TestDependencies { dependencies in
            dependencies.dateNow = now
            dependencies.set(
                feature: .customFirstInstallDateTime,
                to: now.addingTimeInterval(-(30 * 24 * 60 * 60)).timeIntervalSince1970
            )
        }
        @TestState var mockUserDefaults: MockUserDefaults! = .create(using: dependencies)
        @TestState var modalEvents: EventCounter! = EventCounter()
        @TestState var observationTask: Task<Void, Never>?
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
        }
        
        afterEach {
            observationTask?.cancel()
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
                    manager = DonationsManager(automaticCTAEnabled: false, using: dependencies)
                }
                
                // MARK: ---- does not show the modal when it is due on its schedule
                it("does not show the modal when it is due on its schedule") {
                    await manager.conversationListDidAppear()
                    
                    await expect { await modalEvents.count }.toNever(beGreaterThan(0), until: .seconds(2))
                    await verifyNoDonationStateWritten()
                }
                
                // MARK: ---- does not record a positive review
                it("does not record a positive review") {
                    await manager.positiveReviewChosen()
                    await manager.conversationListDidAppear()
                    
                    await expect { await modalEvents.count }.toNever(beGreaterThan(0), until: .seconds(2))
                    await verifyNoDonationStateWritten()
                }
                
                // MARK: ---- leaves a pending force-show flag in place
                it("leaves a pending force-show flag in place") {
                    try await mockUserDefaults
                        .when { $0.bool(forKey: UserDefaults.BoolKey.donationsCTAModalShouldForceShow.rawValue) }
                        .thenReturn(true)
                    
                    await manager.conversationListDidAppear()
                    
                    await expect { await modalEvents.count }.toNever(beGreaterThan(0), until: .seconds(2))
                    await verifyNoDonationStateWritten()
                }
            }
            
            // MARK: -- when the automatic CTA is enabled
            context("when the automatic CTA is enabled") {
                beforeEach {
                    manager = DonationsManager(automaticCTAEnabled: true, using: dependencies)
                }
                
                // MARK: ---- shows the modal when it is due on its schedule
                it("shows the modal when it is due on its schedule") {
                    await manager.conversationListDidAppear()
                    
                    await expect { await modalEvents.count }.toEventually(equal(1), timeout: .seconds(3))
                }
                
                // MARK: ---- does not show the modal within a week of installation
                it("does not show the modal within a week of installation") {
                    dependencies.set(
                        feature: .customFirstInstallDateTime,
                        to: now.addingTimeInterval(-(24 * 60 * 60)).timeIntervalSince1970
                    )
                    
                    await manager.conversationListDidAppear()
                    
                    await expect { await modalEvents.count }.toNever(beGreaterThan(0), until: .seconds(2))
                }
                
                // MARK: ---- records a positive review
                it("records a positive review") {
                    await manager.positiveReviewChosen()
                    
                    await mockUserDefaults
                        .verify {
                            $0.set(true, forKey: UserDefaults.BoolKey.donationsCTAModalShouldForceShow.rawValue)
                        }
                        .wasCalled(exactly: 1)
                }
                
                // MARK: ---- consumes a pending force-show flag when showing the modal
                it("consumes a pending force-show flag when showing the modal") {
                    dependencies.set(
                        feature: .customFirstInstallDateTime,
                        to: now.addingTimeInterval(-(24 * 60 * 60)).timeIntervalSince1970
                    )
                    try await mockUserDefaults
                        .when { $0.bool(forKey: UserDefaults.BoolKey.donationsCTAModalShouldForceShow.rawValue) }
                        .thenReturn(true)
                    
                    await manager.conversationListDidAppear()
                    
                    await expect { await modalEvents.count }.toEventually(equal(1), timeout: .seconds(3))
                    await mockUserDefaults
                        .verify {
                            $0.set(false, forKey: UserDefaults.BoolKey.donationsCTAModalShouldForceShow.rawValue)
                        }
                        .wasCalled(exactly: 1)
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

// Copyright © 2026 Session Technology Foundation. All rights reserved.

import Foundation
import SessionUIKit
import SessionUtilitiesKit
import TestUtilities

import Quick
import Nimble

@testable import SessionNetworkingKit
@testable import SessionMessagingKit

class SessionProGateSpec: AsyncSpec {
    override class func spec() {
        // MARK: Configuration

        @TestState var dependencies: TestDependencies! = TestDependencies { dependencies in
            dependencies.dateNow = Date(timeIntervalSince1970: 1234567890)
            dependencies.forceSynchronous = true
        }
        @TestState var mockStorage: Storage! = try! Storage.createForTesting(using: dependencies)
        @TestState var mockGeneralCache: MockGeneralCache! = .create(using: dependencies)
        @TestState var mockLibSessionCache: MockLibSessionCache! = .create(using: dependencies)
        @TestState var mockNetwork: MockNetwork! = .create(using: dependencies)
        @TestState var mockAppContext: MockAppContext! = .create(using: dependencies)
        @TestState var manager: SessionProManager!

        beforeEach {
            dependencies.set(cache: .general, to: mockGeneralCache)
            try await mockGeneralCache.defaultInitialSetup()

            dependencies.set(cache: .libSession, to: mockLibSessionCache)
            try await mockLibSessionCache.defaultInitialSetup()

            dependencies.set(singleton: .storage, to: mockStorage)
            try await mockStorage.perform(migrations: SNMessagingKit.migrations)

            /// Not the main app by default, so the manager's main app only background work (which needs a lot more stubbing) stays off
            dependencies.set(singleton: .appContext, to: mockAppContext)
            try await mockAppContext.when { $0.isMainApp }.thenReturn(false)
            try await mockAppContext.when { $0.isShareExtension }.thenReturn(false)

            dependencies.set(singleton: .network, to: mockNetwork)
            try await mockNetwork.when { await $0.networkTimeOffsetMs }.thenReturn(0)
            try await mockNetwork
                .when { $0.networkStatus }
                .thenReturn(.singleValue(value: .connected))

            /// Grants our own Pro on its own when the gate lets it through, so a leak shows up without a real proof
            dependencies[feature: .mockCurrentUserSessionProProof] = .simulate(.valid)
        }
        
        func profile(id: String) -> Profile {
            return Profile(
                id: id,
                name: "TestProfileName",
                nickname: nil,
                displayPictureUrl: nil,
                displayPictureEncryptionKey: nil,
                profileLastUpdated: nil,
                blocksCommunityMessageRequests: nil,
                proFeatures: .proBadge,
                proExpiryUnixTimestampSeconds: 2_000_000_000,
                proRevocationTagHex: "aa"
            )
        }
        let ourProfile: Profile = profile(id: "05\(TestConstants.publicKey)")
        let otherProfile: Profile = profile(id: "05\(String(repeating: "1", count: 64))")

        /// The flag is set before the manager exists because flipping it afterwards is observed, and the observer goes to
        /// the network when Pro turns on
        func createManager(sessionProEnabled: Bool) {
            dependencies[feature: .sessionProEnabled] = sessionProEnabled
            manager = SessionProManager(using: dependencies)
        }

        /// Sends to another contact unless told otherwise, since Note to Self is the one destination treated differently
        func attach(message: Message, destination: Message.Destination = .contact(publicKey: otherProfile.id)) -> Message {
            return manager.attachProInfoIfNeeded(message: message, destination: destination)
        }

        // MARK: - the Session Pro gate
        describe("the Session Pro gate") {
            // MARK: -- when Session Pro is disabled
            context("when Session Pro is disabled") {
                beforeEach {
                    createManager(sessionProEnabled: false)
                }

                // MARK: ---- grants no Pro access
                it("grants no Pro access") {
                    expect(manager.currentUserHasProAccess).to(beFalse())
                }

                // MARK: ---- uses the standard character limit
                it("uses the standard character limit") {
                    expect(manager.characterLimit).to(equal(SessionPro.CharacterLimit))
                }

                // MARK: ---- reports no Pro features for us
                it("reports no Pro features for us") {
                    expect(manager.profileFeatures(for: ourProfile)).to(equal(SessionPro.ProfileFeatures.none))
                }
                
                // MARK: ---- still reports another user's Pro features
                it("still reports another user's Pro features") {
                    expect(manager.profileFeatures(for: otherProfile)).to(equal(.proBadge))
                    expect(manager.profileProFeatureList(.proBadge)).to(equal(.proBadge))
                    expect(manager.messageProFeatureList(.largerCharacterLimit)).to(equal(.largerCharacterLimit))
                }

                // MARK: ---- lets any profile animate
                it("lets any profile animate") {
                    expect(ProfilePictureView.canProfileAnimate(nil, using: dependencies)).to(beTrue())
                }

                // MARK: ---- declines to show a CTA
                it("declines to show a CTA") {
                    let outcome: ProCTAOutcome = await manager.showSessionProCTAIfNeeded(.longerMessages(renew: false))

                    expect(outcome).to(equal(.suppressedProDisabled))
                }

                // MARK: ---- has no expiring CTA to show
                it("has no expiring CTA to show") {
                    /// Awaits initialisation internally, so this also fails (by timing out) if the disabled path stops
                    /// signalling that initialisation finished
                    await expect { await manager.sessionProExpiringCTAInfo() == nil }
                        .toEventually(beTrue(), timeout: .seconds(5))
                }
            }

            // MARK: -- when Session Pro is enabled
            context("when Session Pro is enabled") {
                beforeEach {
                    createManager(sessionProEnabled: true)
                }

                // MARK: ---- grants Pro access
                it("grants Pro access") {
                    expect(manager.currentUserHasProAccess).to(beTrue())
                }

                // MARK: ---- uses the Pro character limit
                it("uses the Pro character limit") {
                    expect(manager.characterLimit).to(equal(SessionPro.ProCharacterLimit))
                }

                // MARK: ---- reports our Pro features
                it("reports our Pro features") {
                    expect(manager.profileFeatures(for: ourProfile)).to(equal(.proBadge))
                }
                
                // MARK: ---- reports another user's Pro features
                it("reports another user's Pro features") {
                    expect(manager.profileFeatures(for: otherProfile)).to(equal(.proBadge))
                }

                // MARK: ---- does not let a missing profile animate
                it("does not let a missing profile animate") {
                    expect(ProfilePictureView.canProfileAnimate(nil, using: dependencies)).to(beFalse())
                }
            }
        }
        
        // MARK: - a SessionProManager
        describe("a SessionProManager") {
            /// Initialisation finishing is the last thing the background work does before returning, so waiting on it (via
            /// `sessionProExpiringCTAInfo`) means anything the manager was going to touch on startup has been touched
            ///
            /// **Note:** The wait is bounded because the main app path doesn't finish initialising with Pro enabled in this setup, so
            /// a regression which sent an extension down it would otherwise hang the test run rather than fail
            func createManagerAndWaitForInitialisation(sessionProEnabled: Bool) async {
                createManager(sessionProEnabled: sessionProEnabled)
                
                let initialisation: InitialisationFlag = InitialisationFlag()
                Task { [manager] in
                    _ = await manager?.sessionProExpiringCTAInfo()
                    initialisation.markFinished()
                }
                await expect(initialisation.hasFinished).toEventually(beTrue(), timeout: .seconds(5))
            }
            
            // MARK: -- in the main app
            context("in the main app") {
                beforeEach {
                    try await mockAppContext.when { $0.isMainApp }.thenReturn(true)
                }
                
                // MARK: ---- uses the network on startup
                it("uses the network on startup") {
                    await createManagerAndWaitForInitialisation(sessionProEnabled: false)
                    
                    await mockNetwork
                        .verify { $0.networkStatus }
                        .wasCalled(timeout: .seconds(1))
                }
            }
            
            // MARK: -- in the share extension
            context("in the share extension") {
                beforeEach {
                    try await mockAppContext.when { $0.isShareExtension }.thenReturn(true)
                }

                // MARK: ---- uses the network on startup
                it("uses the network on startup") {
                    await createManagerAndWaitForInitialisation(sessionProEnabled: false)

                    await mockNetwork
                        .verify { $0.networkStatus }
                        .wasCalled(timeout: .seconds(1))
                }

                // MARK: ---- applies the stored revocation list before the network connects
                it("applies the stored revocation list before the network connects") {
                    let revokedItem: RevocationItem = try JSONDecoder().decode(
                        RevocationItem.self,
                        from: Data(#"{"revocationTag":[170],"effectiveTimestampSeconds":0}"#.utf8)
                    )
                    try await mockStorage.write { (db: ObservingDatabase) -> Void in
                        db[.proRevocationList] = [revokedItem]
                    }

                    /// The continuation is kept alive and never reports a connection, so the network wait stays pending for
                    /// the whole test and only a load that does not depend on it can revoke the profile
                    let (networkStatus, networkStatusContinuation) = AsyncStream<NetworkStatus>.makeStream()
                    networkStatusContinuation.yield(.connecting)
                    try await mockNetwork
                        .when { $0.networkStatus }
                        .thenReturn(networkStatus)

                    createManager(sessionProEnabled: false)

                    await expect(manager.profileFeatures(for: otherProfile))
                        .toEventually(equal(SessionPro.ProfileFeatures.none), timeout: .seconds(5))
                    networkStatusContinuation.finish()
                }
            }

            // MARK: -- when our own proof is on the stored revocation list
            context("when our own proof is on the stored revocation list") {
                @TestState var networkStatusContinuation: AsyncStream<NetworkStatus>.Continuation?

                /// Stores a revocation of our own proof, held as config, that takes effect at `effectiveTimestampSeconds`.
                /// The share extension loads the stored list at launch and requests no proofs, so only the clear can be
                /// observed. The network never connects, so no poll replaces the list.
                func launch(withOwnProofRevocationEffectiveAt effectiveTimestampSeconds: UInt64) async throws {
                    let revokedItem: RevocationItem = try JSONDecoder().decode(
                        RevocationItem.self,
                        from: Data(#"{"revocationTag":[170],"effectiveTimestampSeconds":\#(effectiveTimestampSeconds)}"#.utf8)
                    )
                    try await mockStorage.write { (db: ObservingDatabase) -> Void in
                        db[.proRevocationList] = [revokedItem]
                    }
                    try await mockLibSessionCache
                        .when { $0.proConfig }
                        .thenReturn(
                            SessionPro.ProConfig(
                                rotatingPrivateKey: Array(Data(hex: TestConstants.edSecretKey)),
                                proProof: Network.SessionPro.ProProof(
                                    revocationTag: [170],
                                    expiryUnixTimestampSeconds: 2_000_000_000
                                )
                            )
                        )
                    try await mockAppContext.when { $0.isShareExtension }.thenReturn(true)

                    let (networkStatus, continuation) = AsyncStream<NetworkStatus>.makeStream()
                    continuation.yield(.connecting)
                    networkStatusContinuation = continuation
                    try await mockNetwork
                        .when { $0.networkStatus }
                        .thenReturn(networkStatus)

                    createManager(sessionProEnabled: true)
                }

                afterEach {
                    networkStatusContinuation?.finish()
                }

                // MARK: ---- keeps it while the revocation has not taken effect
                it("keeps it while the revocation has not taken effect") {
                    try await launch(withOwnProofRevocationEffectiveAt: 2_000_000_000)

                    await expect(manager.proofIsRevoked(
                        Network.SessionPro.ProProof(revocationTag: [170]),
                        atTimestampMs: .max
                    )).toEventually(beTrue(), timeout: .seconds(5))
                    await mockLibSessionCache
                        .verify { try $0.performAndPushChange(.any, for: .userProfile, sessionId: .any, change: { _ in }) }
                        .wasNotCalled(timeout: .milliseconds(500))
                }

                // MARK: ---- clears it at launch once the revocation has taken effect
                it("clears it at launch once the revocation has taken effect") {
                    try await launch(withOwnProofRevocationEffectiveAt: 1_000_000_000)

                    await mockLibSessionCache
                        .verify { try $0.performAndPushChange(.any, for: .userProfile, sessionId: .any, change: { _ in }) }
                        .wasCalled(timeout: .seconds(5))
                }
            }

            // MARK: -- with a latest payment stored by an earlier launch
            context("with a latest payment stored by an earlier launch") {
                @TestState var networkStatusContinuation: AsyncStream<NetworkStatus>.Continuation?

                afterEach {
                    networkStatusContinuation?.finish()
                }

                // MARK: ---- restores it before any status fetch
                it("restores it before any status fetch") {
                    let storedItem: Network.SessionPro.PaymentItem = try JSONDecoder().decode(
                        Network.SessionPro.PaymentItem.self,
                        from: Data(#"""
                        {"status":{"redeemed":{}},"plan":{"count":1,"unit":{"month":{}}},
                        "paymentProvider":{"playStore":{}},"autoRenewing":true,"purchasedTimestampMs":0,
                        "expiryTimestampSeconds":2000000000,"gracePeriodDurationSeconds":0,
                        "platformRefundExpiryTimestampSeconds":1234567990,"revokedTimestampMs":0,"paymentId":"test"}
                        """#.utf8)
                    )
                    try await mockStorage.write { (db: ObservingDatabase) -> Void in
                        db[.proLatestPaymentItem] = storedItem
                    }
                    try await mockAppContext.when { $0.isShareExtension }.thenReturn(true)

                    /// Held at connecting, so no status fetch can land and replace it
                    let (networkStatus, continuation) = AsyncStream<NetworkStatus>.makeStream()
                    continuation.yield(.connecting)
                    networkStatusContinuation = continuation
                    try await mockNetwork
                        .when { $0.networkStatus }
                        .thenReturn(networkStatus)

                    createManager(sessionProEnabled: true)

                    await expect(manager.currentUserCurrentProState.latestPaymentItem)
                        .toEventually(equal(storedItem), timeout: .seconds(5))
                    expect(manager.currentUserCurrentProState.originatingPlatform).to(equal(.android))
                    expect(manager.currentUserCurrentProState.hasConfirmedStatusFetch).to(beFalse())
                    expect(
                        manager.currentUserCurrentProState.isWithinQuickRefundWindow(atTimestampSeconds: 1234567890)
                    ).to(beTrue())
                }
            }

            // MARK: -- when attaching Pro data to an outgoing message
            context("when attaching Pro data to an outgoing message") {
                beforeEach {
                    try await mockLibSessionCache
                        .when { $0.proConfig }
                        .thenReturn(
                            SessionPro.ProConfig(
                                rotatingPrivateKey: Array(Data(hex: TestConstants.edSecretKey)),
                                proProof: Network.SessionPro.ProProof(expiryUnixTimestampSeconds: 2_000_000_000)
                            )
                        )
                    try await mockLibSessionCache
                        .when { $0.profile(contactId: .any, threadId: .any, threadVariant: .any, visibleMessage: .any) }
                        .thenReturn(ourProfile)

                    await createManagerAndWaitForInitialisation(sessionProEnabled: true)
                }

                // MARK: ---- attaches it to a visible message carrying our profile
                it("attaches it to a visible message carrying our profile") {
                    let message: Message = attach(
                        message: VisibleMessage(text: "Test", profile: VisibleMessage.VMProfile(profile: ourProfile))
                    )

                    expect(message.proProof).toNot(beNil())
                    expect(message.proProfileFeatures).to(equal(.proBadge))
                }

                // MARK: ---- attaches it to a message request response carrying our profile
                it("attaches it to a message request response carrying our profile") {
                    let message: Message = attach(
                        message: MessageRequestResponse(
                            isApproved: true,
                            profile: VisibleMessage.VMProfile(profile: ourProfile)
                        )
                    )

                    expect(message.proProof).toNot(beNil())
                    expect(message.proProfileFeatures).to(equal(.proBadge))
                }

                // MARK: ---- writes it into a group update carrying our profile
                it("writes it into a group update carrying our profile") {
                    let message: Message = attach(
                        message: GroupUpdateInviteResponseMessage(
                            isApproved: true,
                            profile: VisibleMessage.VMProfile(profile: ourProfile)
                        )
                    )
                    let proMessage: SNProtoProMessage? = message.toProto()?.proMessage

                    expect(proMessage?.proof).toNot(beNil())
                    expect(proMessage?.profileBitset).to(equal(SessionPro.ProfileFeatures.proBadge.rawValue))
                }

                // MARK: ---- with the badge turned off
                context("with the badge turned off") {
                    let badgeOffProfile: Profile = Profile(
                        id: "05\(TestConstants.publicKey)",
                        name: "TestProfileName",
                        nickname: nil,
                        displayPictureUrl: nil,
                        displayPictureEncryptionKey: nil,
                        profileLastUpdated: nil,
                        blocksCommunityMessageRequests: nil,
                        proFeatures: .none,
                        proExpiryUnixTimestampSeconds: 2_000_000_000,
                        proRevocationTagHex: "aa"
                    )

                    beforeEach {
                        /// The badge setting lives in our profile's Pro features in config, which is where the state reads them
                        try await mockLibSessionCache
                            .when { $0.profile(contactId: .any, threadId: .any, threadVariant: .any, visibleMessage: .any) }
                            .thenReturn(badgeOffProfile)
                        await manager.updateWithLatestFromUserConfig()
                    }

                    // MARK: ------ attaches nothing to a visible message carrying our profile
                    it("attaches nothing to a visible message carrying our profile") {
                        let message: Message = attach(
                            message: VisibleMessage(text: "Test", profile: VisibleMessage.VMProfile(profile: badgeOffProfile))
                        )

                        expect(message.proProof).to(beNil())
                        expect(message.proProfileFeatures).to(beNil())
                        expect(message.toProto()?.proMessage).to(beNil())
                    }

                    // MARK: ------ attaches nothing to a group update carrying our profile
                    it("attaches nothing to a group update carrying our profile") {
                        let message: Message = attach(
                            message: GroupUpdateInviteResponseMessage(
                                isApproved: true,
                                profile: VisibleMessage.VMProfile(profile: badgeOffProfile)
                            )
                        )

                        expect(message.proProof).to(beNil())
                        expect(message.toProto()?.proMessage).to(beNil())
                    }

                    // MARK: ------ attaches the proof to a longer message, without profile features
                    it("attaches the proof to a longer message, without profile features") {
                        let message: Message = attach(
                            message: VisibleMessage(
                                text: String(repeating: "a", count: (SessionPro.CharacterLimit + 1)),
                                profile: VisibleMessage.VMProfile(profile: badgeOffProfile)
                            )
                        )

                        expect(message.proProof).toNot(beNil())
                        expect(message.proMessageFeatures).to(equal(.largerCharacterLimit))
                        expect(message.proProfileFeatures).to(equal(SessionPro.ProfileFeatures.none))
                    }
                }

                // MARK: ---- attaches only the message features to a longer message without a profile
                it("attaches only the message features to a longer message without a profile") {
                    let message: Message = attach(
                        message: VisibleMessage(text: String(repeating: "a", count: (SessionPro.CharacterLimit + 1)))
                    )

                    expect(message.proProof).toNot(beNil())
                    expect(message.proMessageFeatures).to(equal(.largerCharacterLimit))
                    expect(message.proProfileFeatures).to(equal(SessionPro.ProfileFeatures.none))
                }

                // MARK: ---- attaches nothing to a short visible message without a profile
                it("attaches nothing to a short visible message without a profile") {
                    let message: Message = attach(message: VisibleMessage(text: "Test"))

                    expect(message.proProof).to(beNil())
                    expect(message.proMessageFeatures).to(beNil())
                    expect(message.proProfileFeatures).to(beNil())
                }

                // MARK: ---- attaches the profile features to a message to Note to Self
                it("attaches the profile features to a message to Note to Self") {
                    let message: Message = attach(
                        message: VisibleMessage(text: "Test"),
                        destination: .contact(publicKey: ourProfile.id)
                    )

                    expect(message.proProof).toNot(beNil())
                    expect(message.proMessageFeatures).to(equal(SessionPro.MessageFeatures.none))
                    expect(message.proProfileFeatures).to(equal(.proBadge))
                }

                // MARK: ---- attaches nothing to a control message to Note to Self
                it("attaches nothing to a control message to Note to Self") {
                    let message: Message = attach(
                        message: DataExtractionNotification(kind: .screenshot),
                        destination: .contact(publicKey: ourProfile.id)
                    )

                    expect(message.proProof).to(beNil())
                    expect(message.proProfileFeatures).to(beNil())
                }

                // MARK: ---- attaches nothing to a control message without a profile
                it("attaches nothing to a control message without a profile") {
                    let message: Message = attach(
                        message: DataExtractionNotification(kind: .screenshot)
                    )

                    expect(message.proProof).to(beNil())
                    expect(message.proMessageFeatures).to(beNil())
                    expect(message.proProfileFeatures).to(beNil())
                }

                // MARK: ---- removes Pro data an earlier encode left on a message that no longer qualifies
                it("removes Pro data an earlier encode left on a message that no longer qualifies") {
                    let message: Message = attach(
                        message: VisibleMessage(
                            text: "Test",
                            proProof: Network.SessionPro.ProProof(expiryUnixTimestampSeconds: 2_000_000_000),
                            proMessageFeatures: .none,
                            proProfileFeatures: .proBadge
                        )
                    )

                    expect(message.proProof).to(beNil())
                    expect(message.proProfileFeatures).to(beNil())
                }

                // MARK: ---- attaches nothing to a read receipt
                it("attaches nothing to a read receipt") {
                    let message: Message = attach(message: ReadReceipt(timestamps: [1]))

                    expect(message.proProof).to(beNil())
                    expect(message.proMessageFeatures).to(beNil())
                    expect(message.proProfileFeatures).to(beNil())
                }

                // MARK: ---- attaches nothing to a typing indicator
                it("attaches nothing to a typing indicator") {
                    let message: Message = attach(message: TypingIndicator(kind: .started))

                    expect(message.proProof).to(beNil())
                    expect(message.proMessageFeatures).to(beNil())
                    expect(message.proProfileFeatures).to(beNil())
                }
            }

            // MARK: -- when inferring its status from config
            context("when inferring its status from config") {
                /// Past `E` by an hour, so only the grace period decides whether coverage has ended
                let expirySeconds: UInt64 = (1234567890 - 3600)

                beforeEach {
                    try await mockLibSessionCache
                        .when { $0.proAccessExpiryTimestampSeconds }
                        .thenReturn(expirySeconds)
                }

                // MARK: ---- reports an active plan inside the grace window
                it("reports an active plan inside the grace window") {
                    try await mockLibSessionCache.when { $0.proGracePeriodSeconds }.thenReturn(7200)

                    await createManagerAndWaitForInitialisation(sessionProEnabled: true)

                    expect(manager.currentUserProPlanIsActive).to(beTrue())
                }

                // MARK: ---- reports an expired plan once the grace window has ended
                it("reports an expired plan once the grace window has ended") {
                    try await mockLibSessionCache.when { $0.proGracePeriodSeconds }.thenReturn(1800)

                    await createManagerAndWaitForInitialisation(sessionProEnabled: true)

                    expect(manager.currentUserProPlanIsActive).to(beFalse())
                }

                // MARK: ---- reports a renewing plan from config before any status fetch
                it("reports a renewing plan from config before any status fetch") {
                    try await mockLibSessionCache.when { $0.proGracePeriodSeconds }.thenReturn(7200)
                    try await mockLibSessionCache.when { $0.proAutoRenewing }.thenReturn(true)

                    await createManagerAndWaitForInitialisation(sessionProEnabled: true)

                    expect(manager.currentUserCurrentProState.hasConfirmedStatusFetch).to(beFalse())
                    expect(manager.currentUserCurrentProState.autoRenewing).to(beFalse())
                    expect(manager.currentUserCurrentProState.autoRenewingInConfig).to(beTrue())
                }
            }

            // MARK: -- in the notification extension
            context("in the notification extension") {
                beforeEach {
                    dependencies[singleton: .storage] = nil as Storage?
                }
                
                // MARK: ---- does not use the network on startup
                it("does not use the network on startup") {
                    await createManagerAndWaitForInitialisation(sessionProEnabled: false)
                    
                    await mockNetwork
                        .verify { $0.networkStatus }
                        .wasNotCalled(timeout: .milliseconds(200))
                }
                
                // MARK: ---- does not use the network on startup when Session Pro is enabled
                it("does not use the network on startup when Session Pro is enabled") {
                    await createManagerAndWaitForInitialisation(sessionProEnabled: true)
                    
                    await mockNetwork
                        .verify { $0.networkStatus }
                        .wasNotCalled(timeout: .milliseconds(200))
                }
                
                // MARK: ---- does not open the database on startup
                it("does not open the database on startup") {
                    await createManagerAndWaitForInitialisation(sessionProEnabled: true)
                    try await Task.sleep(for: .milliseconds(200))
                    
                    let storage: Storage? = dependencies[singleton: .storage]
                    expect(storage).to(beNil())
                }
            }
        }

        // MARK: - a status refresh
        describe("a status refresh") {
            let successAnswer: Data = Data(#"""
            {"status":"ok","result":{"user_status":"never","auto_renewing":false,"expiry_ts":0,
            "grace_period_duration":0,"latest_payment":null}}
            """#.utf8)
            let errorAnswer: Data = Data(#"{"status":"error","error_code":"internal","error":"Test error"}"#.utf8)
            @TestState var outcome: RefreshOutcome! = RefreshOutcome()

            beforeEach {
                /// Each attempt waits for a connection, and a stream that has already been read reports nothing more
                try await mockNetwork
                    .when { $0.networkStatus }
                    .thenReturn { _ in .singleValue(value: .connected) }

                createManager(sessionProEnabled: true)
                await manager.ensureInitialized()
            }

            func stubStatusRequest(throwing error: Error) async throws {
                try await mockNetwork
                    .when {
                        try await $0.send(
                            endpoint: MockEndpoint.any,
                            destination: .any,
                            body: .any,
                            category: .any,
                            requestTimeout: .any,
                            overallTimeout: .any
                        )
                    }
                    .thenThrow(error)
            }

            func stubStatusRequest(answering data: Data) async throws {
                try await mockNetwork
                    .when {
                        try await $0.send(
                            endpoint: MockEndpoint.any,
                            destination: .any,
                            body: .any,
                            category: .any,
                            requestTimeout: .any,
                            overallTimeout: .any
                        )
                    }
                    .thenReturn(MockNetwork.response(data: data))
            }

            func verifyStatusRequests(exactly count: Int) async {
                await mockNetwork
                    .verify {
                        try await $0.send(
                            endpoint: MockEndpoint.any,
                            destination: .any,
                            body: .any,
                            category: .any,
                            requestTimeout: .any,
                            overallTimeout: .any
                        )
                    }
                    .wasCalled(exactly: count, timeout: .seconds(5))
            }

            /// Runs in a task of its own because a refresh waiting out the retry delay only returns once time is moved on
            func startRefresh() {
                Task { [manager, outcome] in
                    do {
                        try await manager?.refreshProState(immediate: true, forceLoadingState: true)
                        outcome?.finish(with: nil)
                    }
                    catch { outcome?.finish(with: error) }
                }
            }

            func waitOutRetryDelay() async throws {
                /// The delay only ends if it has started before time is moved past it
                try await Task.sleep(for: .milliseconds(200))
                for _ in 0..<SessionPro.StatusRefresh.noAnswerRetryDelaySeconds { await dependencies.stepForwardInTime() }
            }

            // MARK: -- sends the request once more when the first gets no answer
            it("sends the request once more when the first gets no answer") {
                try await stubStatusRequest(throwing: NetworkError.timeout(error: "Test", rawData: nil))
                startRefresh()
                await verifyStatusRequests(exactly: 1)
                expect(manager.currentUserCurrentProState.loadingState).to(equal(.loading))

                try await stubStatusRequest(answering: successAnswer)
                try await waitOutRetryDelay()

                /// The state is checked rather than the refresh returning, because after a success the refresh goes on to
                /// read the StoreKit entitlements, which do not finish in a test host
                await expect(manager.currentUserCurrentProState.loadingState)
                    .toEventually(equal(.success), timeout: .seconds(5))
                expect(manager.currentUserCurrentProState.hasConfirmedStatusFetch).to(beTrue())
                expect(outcome.error).to(beNil())
                await verifyStatusRequests(exactly: 2)
            }

            // MARK: -- waits before sending it again
            it("waits before sending it again") {
                try await stubStatusRequest(throwing: NetworkError.timeout(error: "Test", rawData: nil))
                startRefresh()
                await verifyStatusRequests(exactly: 1)

                for _ in 0..<(SessionPro.StatusRefresh.noAnswerRetryDelaySeconds - 1) {
                    await dependencies.stepForwardInTime()
                }
                try await Task.sleep(for: .milliseconds(200))
                await verifyStatusRequests(exactly: 1)
                expect(outcome.hasFinished).to(beFalse())
                expect(manager.currentUserCurrentProState.loadingState).to(equal(.loading))

                try await waitOutRetryDelay()
                await verifyStatusRequests(exactly: 2)
            }

            // MARK: -- drops another refresh while it waits to send the request again
            it("drops another refresh while it waits to send the request again") {
                try await stubStatusRequest(throwing: NetworkError.timeout(error: "Test", rawData: nil))
                startRefresh()
                await verifyStatusRequests(exactly: 1)

                try await manager.refreshProState(immediate: true, forceLoadingState: true)
                await verifyStatusRequests(exactly: 1)

                try await waitOutRetryDelay()
                await expect(outcome.hasFinished).toEventually(beTrue(), timeout: .seconds(5))
                await verifyStatusRequests(exactly: 2)
            }

            // MARK: -- reports an error when the second request gets no answer either
            it("reports an error when the second request gets no answer either") {
                try await stubStatusRequest(throwing: NetworkError.serviceUnavailable)
                startRefresh()
                await verifyStatusRequests(exactly: 1)
                try await waitOutRetryDelay()

                await expect(outcome.hasFinished).toEventually(beTrue(), timeout: .seconds(5))
                expect(outcome.error as? SessionProError).toNot(beNil())
                await verifyStatusRequests(exactly: 2)
                expect(manager.currentUserCurrentProState.loadingState).to(equal(.error))
            }

            // MARK: -- does not send the request again after an error answer
            it("does not send the request again after an error answer") {
                try await stubStatusRequest(answering: errorAnswer)
                startRefresh()

                await expect(outcome.hasFinished).toEventually(beTrue(), timeout: .seconds(5))
                expect(outcome.error as? SessionProError).toNot(beNil())
                expect(manager.currentUserCurrentProState.loadingState).to(equal(.error))

                try await waitOutRetryDelay()
                try await Task.sleep(for: .milliseconds(200))
                await verifyStatusRequests(exactly: 1)
            }

            // MARK: -- does not send the request again after an answer it cannot read
            it("does not send the request again after an answer it cannot read") {
                try await stubStatusRequest(answering: Data("{invalid}".utf8))
                startRefresh()

                await expect(outcome.hasFinished).toEventually(beTrue(), timeout: .seconds(5))
                expect(manager.currentUserCurrentProState.loadingState).to(equal(.error))

                try await waitOutRetryDelay()
                try await Task.sleep(for: .milliseconds(200))
                await verifyStatusRequests(exactly: 1)
            }

            // MARK: -- does not send the request again after a refusal
            it("does not send the request again after a refusal") {
                try await stubStatusRequest(throwing: NetworkError.unauthorised)
                startRefresh()

                await expect(outcome.hasFinished).toEventually(beTrue(), timeout: .seconds(5))
                expect(manager.currentUserCurrentProState.loadingState).to(equal(.error))

                try await waitOutRetryDelay()
                try await Task.sleep(for: .milliseconds(200))
                await verifyStatusRequests(exactly: 1)
            }
        }

        // MARK: - a received message
        describe("a received message") {
            /// The revocation took effect long before the test's current time, so judging it at the time of processing would revoke
            /// every message
            let effectiveTimestampSeconds: UInt64 = 1_000_000_000
            let proof: Network.SessionPro.ProProof = Network.SessionPro.ProProof(
                revocationTag: [170],
                expiryUnixTimestampSeconds: 2_000_000_000
            )
            @TestState var networkStatusContinuation: AsyncStream<NetworkStatus>.Continuation?

            func decodedMessage(status: SessionPro.DecodedStatus, sentTimestampMs: UInt64) -> DecodedMessage {
                return DecodedMessage(
                    content: Data(),
                    sender: SessionId(.standard, hex: TestConstants.publicKey),
                    decodedPro: SessionPro.DecodedProForMessage(
                        status: status,
                        proProof: proof,
                        messageFeatures: .largerCharacterLimit,
                        profileFeatures: .proBadge
                    ),
                    decodedEnvelope: nil,
                    sentTimestampMs: sentTimestampMs
                )
            }

            beforeEach {
                let revokedItem: RevocationItem = try JSONDecoder().decode(
                    RevocationItem.self,
                    from: Data(#"{"revocationTag":[170],"effectiveTimestampSeconds":\#(effectiveTimestampSeconds)}"#.utf8)
                )
                try await mockStorage.write { (db: ObservingDatabase) -> Void in
                    db[.proRevocationList] = [revokedItem]
                }

                /// The share extension loads the stored list. The network never connects, so the list is not replaced by a poll.
                try await mockAppContext.when { $0.isShareExtension }.thenReturn(true)
                let (networkStatus, continuation) = AsyncStream<NetworkStatus>.makeStream()
                continuation.yield(.connecting)
                networkStatusContinuation = continuation
                try await mockNetwork
                    .when { $0.networkStatus }
                    .thenReturn(networkStatus)

                createManager(sessionProEnabled: false)
                dependencies.set(singleton: .sessionProManager, to: manager)
                await expect(manager.proofIsRevoked(proof, atTimestampMs: .max))
                    .toEventually(beTrue(), timeout: .seconds(5))
            }

            afterEach {
                networkStatusContinuation?.finish()
            }

            // MARK: -- is entitled when sent before its proof's revocation took effect
            it("is entitled when sent before its proof's revocation took effect") {
                let message: DecodedMessage = decodedMessage(
                    status: .valid,
                    sentTimestampMs: ((effectiveTimestampSeconds * 1000) - 1)
                )

                expect(MessageReceiver.messageIsProEntitled(message, using: dependencies)).to(beTrue())
            }

            // MARK: -- is not entitled when sent once its proof's revocation took effect
            it("is not entitled when sent once its proof's revocation took effect") {
                let message: DecodedMessage = decodedMessage(
                    status: .valid,
                    sentTimestampMs: (effectiveTimestampSeconds * 1000)
                )

                expect(MessageReceiver.messageIsProEntitled(message, using: dependencies)).to(beFalse())
            }

            // MARK: -- is not entitled when its proof had expired when it was sent
            it("is not entitled when its proof had expired when it was sent") {
                let message: DecodedMessage = decodedMessage(
                    status: .expired,
                    sentTimestampMs: ((effectiveTimestampSeconds * 1000) - 1)
                )

                expect(MessageReceiver.messageIsProEntitled(message, using: dependencies)).to(beFalse())
            }
        }

        // MARK: - the proof retry schedule
        describe("the proof retry schedule") {
            // MARK: -- waits 60, 60, 300 and 600 seconds, then every hour
            it("waits 60, 60, 300 and 600 seconds, then every hour") {
                let delays: [Int] = (1...7).map { SessionPro.ProofAcquisition.retryDelaySeconds(afterFailures: $0) }

                expect(delays).to(equal([60, 60, 300, 600, 3600, 3600, 3600]))
            }
        }

        // MARK: - a forced proof request
        describe("a forced proof request") {
            // MARK: -- is allowed a minute after the last request
            it("is allowed a minute after the last request") {
                expect(SessionPro.ProofAcquisition.forcedRequestIsAllowed(
                    now: 1_000,
                    lastRequestAt: 940,
                    rateLimitedRetryAt: 0
                )).to(beTrue())
            }

            // MARK: -- is refused within a minute of the last request
            it("is refused within a minute of the last request") {
                expect(SessionPro.ProofAcquisition.forcedRequestIsAllowed(
                    now: 1_000,
                    lastRequestAt: 941,
                    rateLimitedRetryAt: 0
                )).to(beFalse())
            }

            // MARK: -- is allowed when no request has been sent
            it("is allowed when no request has been sent") {
                expect(SessionPro.ProofAcquisition.forcedRequestIsAllowed(
                    now: 1_000,
                    lastRequestAt: -.greatestFiniteMagnitude,
                    rateLimitedRetryAt: 0
                )).to(beTrue())
            }

            // MARK: -- waits out a rate limited backoff
            it("waits out a rate limited backoff") {
                expect(SessionPro.ProofAcquisition.forcedRequestIsAllowed(
                    now: 1_000,
                    lastRequestAt: 0,
                    rateLimitedRetryAt: 1_001
                )).to(beFalse())
                expect(SessionPro.ProofAcquisition.forcedRequestIsAllowed(
                    now: 1_001,
                    lastRequestAt: 0,
                    rateLimitedRetryAt: 1_001
                )).to(beTrue())
            }
        }

        // MARK: - a refused Pro feature
        describe("a refused Pro feature") {
            @TestState var shown: ShownRecorder! = ShownRecorder()

            func refuse() async -> ProCTAOutcome {
                return await manager.explainProFeatureRefusal(
                    .longerMessages(renew: false),
                    presenting: { _ in shown.record("modal") },
                    showToast: { text in shown.record(text) }
                )
            }

            // MARK: -- when the plan reads active and no usable proof is held
            context("when the plan reads active and no usable proof is held") {
                beforeEach {
                    dependencies[feature: .mockCurrentUserSessionProBackendStatus] = .simulate(.active)
                    dependencies[feature: .mockCurrentUserSessionProProof] = .simulate(.none)
                    createManager(sessionProEnabled: true)

                    await expect(manager.currentUserProPlanIsActive).toEventually(beTrue(), timeout: .seconds(5))
                }

                // MARK: ---- reports that it is awaiting a proof
                it("reports that it is awaiting a proof") {
                    expect(manager.currentUserIsAwaitingProof).to(beTrue())
                }

                // MARK: ---- shows the checking toast instead of the CTA
                it("shows the checking toast instead of the CTA") {
                    let outcome: ProCTAOutcome = await refuse()

                    expect(outcome).to(equal(.checkingProStatus))
                    expect(shown.values).to(equal(["checkingProStatusContinue".localized()]))
                }
            }

            // MARK: -- when the plan reads active and a usable proof is held
            context("when the plan reads active and a usable proof is held") {
                beforeEach {
                    dependencies[feature: .mockCurrentUserSessionProBackendStatus] = .simulate(.active)
                    dependencies[feature: .mockCurrentUserSessionProProof] = .simulate(.valid)
                    createManager(sessionProEnabled: true)

                    await expect(manager.currentUserProPlanIsActive).toEventually(beTrue(), timeout: .seconds(5))
                }

                // MARK: ---- reports that it is not awaiting a proof
                it("reports that it is not awaiting a proof") {
                    expect(manager.currentUserIsAwaitingProof).to(beFalse())
                }

                // MARK: ---- shows nothing
                it("shows nothing") {
                    let outcome: ProCTAOutcome = await refuse()

                    expect(outcome).to(equal(.suppressedPlanActive))
                    expect(shown.values).to(beEmpty())
                }
            }

            // MARK: -- when the plan does not read active
            context("when the plan does not read active") {
                beforeEach {
                    dependencies[feature: .mockCurrentUserSessionProBackendStatus] = .simulate(.expired)
                    dependencies[feature: .mockCurrentUserSessionProProof] = .simulate(.none)
                    createManager(sessionProEnabled: true)

                    await expect(manager.currentUserCurrentProState.status)
                        .toEventually(equal(.expired), timeout: .seconds(5))
                }

                // MARK: ---- reports that it is not awaiting a proof
                it("reports that it is not awaiting a proof") {
                    expect(manager.currentUserIsAwaitingProof).to(beFalse())
                }

                // MARK: ---- shows the CTA
                it("shows the CTA") {
                    let outcome: ProCTAOutcome = await refuse()

                    expect(outcome).to(equal(.shown))
                    expect(shown.values).to(equal(["modal"]))
                }
            }

            // MARK: -- when Session Pro is disabled
            context("when Session Pro is disabled") {
                beforeEach {
                    dependencies[feature: .mockCurrentUserSessionProBackendStatus] = .simulate(.active)
                    dependencies[feature: .mockCurrentUserSessionProProof] = .simulate(.none)
                    createManager(sessionProEnabled: false)
                }

                // MARK: ---- reports that it is not awaiting a proof
                it("reports that it is not awaiting a proof") {
                    expect(manager.currentUserIsAwaitingProof).to(beFalse())
                }

                // MARK: ---- shows nothing
                it("shows nothing") {
                    let outcome: ProCTAOutcome = await refuse()

                    expect(outcome).to(equal(.suppressedProDisabled))
                    expect(shown.values).to(beEmpty())
                }
            }
        }

        // MARK: - a store-less payment provider
        describe("a store-less payment provider") {
            // MARK: -- names its platform from its translation and every other field by its slug
            it("names its platform from its translation and every other field by its slug") {
                let info: Constants.PaymentProvider.Info = Constants.PaymentProvider.nonStore(slug: "stf")

                expect(info.platform).to(equal("Session Technology Foundation"))
                expect(info.device).to(equal("stf"))
                expect(info.store).to(equal("stf"))
                expect(info.platformAccount).to(equal("stf"))
            }

            // MARK: -- names every field of an unknown provider by its own slug
            it("names every field of an unknown provider by its own slug") {
                let platform: SessionProUI.ClientPlatform = SessionProUI.ClientPlatform(.other("example_provider"))
                let info: Constants.PaymentProvider.Info = Constants.PaymentProvider.nonStore(slug: "example_provider")

                expect(platform).to(equal(.nonStore(slug: "example_provider")))
                expect(info.platform).to(equal("example_provider"))
                expect(info.device).to(equal("example_provider"))
                expect(info.store).to(equal("example_provider"))
                expect(info.platformAccount).to(equal("example_provider"))
                expect(info.cancelSubscriptionUrl).to(equal(""))
            }

            // MARK: -- keeps the Foundation's slug
            it("keeps the Foundation's slug") {
                expect(SessionProUI.ClientPlatform(.stf)).to(equal(.nonStore(slug: "stf")))
            }
        }

        // MARK: - a store-less grant
        describe("a store-less grant") {
            beforeEach {
                dependencies[feature: .mockCurrentUserSessionProOriginatingPlatform] = .simulate(.nonStore(slug: "stf"))
            }

            // MARK: -- offers a store plan from the Update row
            it("offers a store plan from the Update row") {
                let state: SessionPro.State = SessionPro.State.invalid.with(status: .set(to: .active), using: dependencies)
                let flow: SessionProPaymentScreenContent.SessionProPlanPaymentFlow = SessionProPaymentScreenContent
                    .SessionProPlanPaymentFlow(state: state, nowSeconds: 1_234_567_890, using: dependencies)

                expect(flow).to(equal(.purchase(billingAccess: state.buildVariant.billingAccess)))
            }

            // MARK: -- has no store refund window, even when one is mocked open
            it("has no store refund window, even when one is mocked open") {
                dependencies[feature: .mockCurrentUserSessionProQuickRefundWindow] = .simulate(.open)
                let state: SessionPro.State = SessionPro.State.invalid.with(status: .set(to: .active), using: dependencies)

                expect(state.isWithinQuickRefundWindow(atTimestampSeconds: 1_234_567_890, using: dependencies)).to(beFalse())
            }

            // MARK: -- leaves a store's mocked window open
            it("leaves a store's mocked window open") {
                dependencies[feature: .mockCurrentUserSessionProOriginatingPlatform] = .simulate(.android)
                dependencies[feature: .mockCurrentUserSessionProQuickRefundWindow] = .simulate(.open)
                let state: SessionPro.State = SessionPro.State.invalid.with(status: .set(to: .active), using: dependencies)

                expect(state.isWithinQuickRefundWindow(atTimestampSeconds: 1_234_567_890, using: dependencies)).to(beTrue())
            }
        }

        // MARK: - a synced refund request
        describe("a synced refund request") {
            func refundingStatus(latestPaymentFrom platform: SessionProUI.ClientPlatform) -> SessionPro.RefundingStatus {
                dependencies[feature: .mockCurrentUserSessionProOriginatingPlatform] = .simulate(platform)

                return SessionPro.State.invalid
                    .with(
                        status: .set(to: .active),
                        refundRequestedTimestampSeconds: .set(to: 1_234_567_000),
                        using: dependencies
                    )
                    .refundingStatus
            }

            // MARK: -- is pending while the latest payment is Apple's
            it("is pending while the latest payment is Apple's") {
                expect(refundingStatus(latestPaymentFrom: .iOS)).to(equal(.refunding))
            }

            // MARK: -- is ignored once another store's payment is the latest
            it("is ignored once another store's payment is the latest") {
                expect(refundingStatus(latestPaymentFrom: .android)).to(equal(.notRefunding))
            }

            // MARK: -- is ignored for a store-less grant
            it("is ignored for a store-less grant") {
                expect(refundingStatus(latestPaymentFrom: .nonStore(slug: "stf"))).to(equal(.notRefunding))
            }
        }

        // MARK: - Cancel
        describe("Cancel") {
            func offersCancel(
                status: Network.SessionPro.BackendUserProStatus = .active,
                autoRenewingInConfig: Bool = true,
                refundRequested: Bool = false,
                latestPaymentFrom platform: SessionProUI.ClientPlatform = .iOS
            ) -> Bool {
                dependencies[feature: .mockCurrentUserSessionProOriginatingPlatform] = .simulate(platform)

                return SessionPro.State.invalid
                    .with(
                        status: .set(to: status),
                        autoRenewingInConfig: .set(to: autoRenewingInConfig),
                        refundRequestedTimestampSeconds: .set(to: (refundRequested ? 1_234_567_000 : 0)),
                        using: dependencies
                    )
                    .offersCancel
            }

            /// Synthetic payments, newest first as the backend lists them
            func payment(
                provider: String,
                autoRenewing: Bool,
                purchasedTimestampMs: UInt64,
                paymentId: String
            ) throws -> Network.SessionPro.PaymentItem {
                return try JSONDecoder().decode(
                    Network.SessionPro.PaymentItem.self,
                    from: Data(#"""
                    {"status":{"redeemed":{}},"plan":{"count":1,"unit":{"month":{}}},
                    "paymentProvider":{"\#(provider)":{}},"autoRenewing":\#(autoRenewing),
                    "purchasedTimestampMs":\#(purchasedTimestampMs),"expiryTimestampSeconds":2000000000,
                    "gracePeriodDurationSeconds":0,"platformRefundExpiryTimestampSeconds":0,"revokedTimestampMs":0,
                    "paymentId":"\#(paymentId)"}
                    """#.utf8)
                )
            }

            // MARK: -- is offered while the account renews
            it("is offered while the account renews") {
                expect(offersCancel()).to(beTrue())
            }

            // MARK: -- is offered for a grant on top of a renewing store plan
            it("is offered for a grant on top of a renewing store plan") {
                expect(offersCancel(latestPaymentFrom: .nonStore(slug: "stf"))).to(beTrue())
            }

            // MARK: -- is not offered once the account stops renewing
            it("is not offered once the account stops renewing") {
                expect(offersCancel(autoRenewingInConfig: false)).to(beFalse())
                expect(offersCancel(autoRenewingInConfig: false, latestPaymentFrom: .nonStore(slug: "stf"))).to(beFalse())
            }

            // MARK: -- is not offered while a refund is pending
            it("is not offered while a refund is pending") {
                expect(offersCancel(refundRequested: true)).to(beFalse())
            }

            // MARK: -- is not offered without active access
            it("is not offered without active access") {
                expect(offersCancel(status: .expired)).to(beFalse())
            }

            // MARK: -- picks the newest renewing store payment past a grant
            it("picks the newest renewing store payment past a grant") {
                let items: [Network.SessionPro.PaymentItem] = [
                    try payment(provider: "stf", autoRenewing: false, purchasedTimestampMs: 4000, paymentId: "grant"),
                    try payment(provider: "playStore", autoRenewing: true, purchasedTimestampMs: 3000, paymentId: "google"),
                    try payment(provider: "appStore", autoRenewing: true, purchasedTimestampMs: 2000, paymentId: "apple")
                ]

                expect(SessionPro.renewingStorePayment(in: items)?.paymentId).to(equal("google"))
            }

            // MARK: -- skips a store payment that no longer renews
            it("skips a store payment that no longer renews") {
                let items: [Network.SessionPro.PaymentItem] = [
                    try payment(provider: "appStore", autoRenewing: false, purchasedTimestampMs: 3000, paymentId: "lapsed"),
                    try payment(provider: "appStore", autoRenewing: true, purchasedTimestampMs: 2000, paymentId: "apple")
                ]

                expect(SessionPro.renewingStorePayment(in: items)?.paymentId).to(equal("apple"))
            }

            // MARK: -- finds nothing when only grants or lapsed plans are listed
            it("finds nothing when only grants or lapsed plans are listed") {
                let items: [Network.SessionPro.PaymentItem] = [
                    try payment(provider: "stf", autoRenewing: true, purchasedTimestampMs: 3000, paymentId: "grant"),
                    try payment(provider: "playStore", autoRenewing: false, purchasedTimestampMs: 2000, paymentId: "google")
                ]

                expect(SessionPro.renewingStorePayment(in: items)).to(beNil())
            }
        }

        // MARK: - a StoreKit transaction
        describe("a StoreKit transaction") {
            let ownToken: UUID = UUID()
            let proProductId: String = "com.getsession.org.pro_sub_1_month"

            // MARK: -- is our purchase when it carries our token for a Pro plan
            it("is our purchase when it carries our token for a Pro plan") {
                expect(
                    SessionPro.transactionOwnership(
                        appAccountToken: ownToken,
                        productId: proProductId,
                        revocationDate: nil,
                        ownAccountToken: ownToken
                    )
                ).to(equal(.ownPurchase))
            }

            // MARK: -- is our revoked purchase when it carries our token and was revoked
            it("is our revoked purchase when it carries our token and was revoked") {
                expect(
                    SessionPro.transactionOwnership(
                        appAccountToken: ownToken,
                        productId: proProductId,
                        revocationDate: Date(timeIntervalSince1970: 1234567890),
                        ownAccountToken: ownToken
                    )
                ).to(equal(.ownRevokedPurchase))
            }

            // MARK: -- is not ours when it carries another account's token
            it("is not ours when it carries another account's token") {
                expect(
                    SessionPro.transactionOwnership(
                        appAccountToken: UUID(),
                        productId: proProductId,
                        revocationDate: nil,
                        ownAccountToken: ownToken
                    )
                ).to(equal(.notOwn))
            }

            // MARK: -- is not ours when it carries no token
            it("is not ours when it carries no token") {
                expect(
                    SessionPro.transactionOwnership(
                        appAccountToken: nil,
                        productId: proProductId,
                        revocationDate: nil,
                        ownAccountToken: ownToken
                    )
                ).to(equal(.notOwn))
            }

            // MARK: -- is not ours when it is for a product that is not a Pro plan
            it("is not ours when it is for a product that is not a Pro plan") {
                expect(
                    SessionPro.transactionOwnership(
                        appAccountToken: ownToken,
                        productId: "com.example.other_product",
                        revocationDate: nil,
                        ownAccountToken: ownToken
                    )
                ).to(equal(.notOwn))
            }
        }
    }
}

// MARK: - InitialisationFlag

private final class InitialisationFlag: @unchecked Sendable {
    private let lock: NSLock = NSLock()
    private var _hasFinished: Bool = false
    
    var hasFinished: Bool { lock.withLock { _hasFinished } }
    
    func markFinished() { lock.withLock { _hasFinished = true } }
}

// MARK: - RefreshOutcome

/// Records how a status refresh started in a task of its own ended.
private final class RefreshOutcome: @unchecked Sendable {
    private let lock: NSLock = NSLock()
    private var _hasFinished: Bool = false
    private var _error: Error?

    var hasFinished: Bool { lock.withLock { _hasFinished } }
    var error: Error? { lock.withLock { _error } }

    func finish(with error: Error?) {
        lock.withLock {
            _hasFinished = true
            _error = error
        }
    }
}

// MARK: - ShownRecorder

/// Records what a refused Pro feature showed: the toast's text, or "modal" for a presented CTA.
private final class ShownRecorder: @unchecked Sendable {
    private let lock: NSLock = NSLock()
    private var _values: [String] = []

    var values: [String] { lock.withLock { _values } }

    func record(_ value: String) { lock.withLock { _values.append(value) } }
}

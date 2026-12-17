// Copyright © 2026 Session Technology Foundation. All rights reserved.

import Foundation
import GRDB
import SessionUtilitiesKit
import TestUtilities

import Quick
import Nimble

@testable import SessionMessagingKit

class InteractionSeedBannerSpec: AsyncSpec {
    override class func spec() {
        // MARK: Configuration

        let contactId: String = "05\(String(repeating: "aa", count: 32))"
        let groupId: String = "03\(String(repeating: "bb", count: 32))"
        let communityId: String = "https://open.example.main"

        @TestState var dependencies: TestDependencies! = TestDependencies()
        @TestState var mockStorage: Storage! = try! Storage.createForTesting(using: dependencies)
        @TestState var mockLibSessionCache: MockLibSessionCache! = .create(using: dependencies)
        @TestState var mockUserDefaults: MockUserDefaults! = .create(using: dependencies)

        beforeEach {
            dependencies.set(singleton: .storage, to: mockStorage)
            try await mockStorage.perform(migrations: SNMessagingKit.migrations)

            dependencies.set(cache: .libSession, to: mockLibSessionCache)
            try await mockLibSessionCache.defaultInitialSetup()
            try await mockLibSessionCache.when { $0.get(.hasViewedSeed) }.thenReturn(false)
            try await mockLibSessionCache.when { $0.get(.hasReachedSeedBannerThreshold) }.thenReturn(false)

            dependencies.set(defaults: .standard, to: mockUserDefaults)
            try await mockUserDefaults.defaultInitialSetup()
            try await mockUserDefaults.when { $0.bool(forKey: .any) }.thenReturn(false)

            try await mockStorage.write { db in
                try SessionThread(id: contactId, variant: .contact, creationDateTimestamp: 0).insert(db)
                try SessionThread(id: groupId, variant: .group, creationDateTimestamp: 0).insert(db)
                try SessionThread(id: communityId, variant: .community, creationDateTimestamp: 0).insert(db)
            }
        }

        func record(_ count: Int, in threadVariant: SessionThread.Variant) async throws {
            try await mockStorage.write { db in
                (0..<count).forEach { _ in
                    Interaction.recordSentMessageForSeedBanner(db, threadVariant: threadVariant, using: dependencies)
                }
            }
        }

        func recordedCount() async throws -> Int? {
            return try await mockStorage.read { db in db[.seedBannerSentMessageCount] }
        }

        func store(_ count: Int, in threadId: String, variant: Interaction.Variant = .standardOutgoing) async throws {
            try await mockStorage.write { (db: ObservingDatabase) -> Void in
                let existingCount: Int = try Interaction.fetchCount(db)

                for index in 0..<count {
                    let timestampMs: Int64 = Int64(1000 + existingCount + index)
                    let interaction: Interaction = Interaction(
                        serverHash: nil,
                        messageUuid: nil,
                        threadId: threadId,
                        authorId: contactId,
                        variant: variant,
                        body: "Test",
                        timestampMs: timestampMs,
                        receivedAtTimestampMs: timestampMs,
                        wasRead: true,
                        hasMention: false,
                        expiresInSeconds: nil,
                        expiresStartedAtMs: nil,
                        linkPreviewUrl: nil,
                        openGroupServerMessageId: nil,
                        openGroupWhisper: false,
                        openGroupWhisperMods: false,
                        openGroupWhisperTo: nil,
                        state: .sent,
                        recipientReadTimestampMs: nil,
                        mostRecentFailureText: nil,
                        proMessageFeatures: SessionPro.MessageFeatures.none,
                        proProfileFeatures: SessionPro.ProfileFeatures.none
                    )
                    _ = try interaction.inserted(db)
                }
            }
        }

        func hasReachedThreshold() async throws -> Bool {
            return try await mockStorage.read { db in try Interaction.hasReachedSeedBannerThreshold(db) }
        }

        func hasReachedAppReviewThreshold() async throws -> Bool {
            return try await mockStorage.read { db in try Interaction.hasReachedAppReviewThreshold(db) }
        }

        func mockHasRequestedAppReview() async throws {
            try await mockUserDefaults
                .when { $0.bool(forKey: UserDefaults.BoolKey.didShowAppReviewPrompt.rawValue) }
                .thenReturn(true)
        }

        // MARK: - Interaction
        describe("Interaction") {
            // MARK: -- when recording a sent message for the recovery password banner
            context("when recording a sent message for the recovery password banner") {
                // MARK: ---- counts messages sent outside communities
                it("counts messages sent outside communities") {
                    try await record(1, in: .contact)
                    try await record(1, in: .group)
                    try await record(1, in: .legacyGroup)

                    await expect { try await recordedCount() }.to(equal(3))
                }

                // MARK: ---- does not count community messages
                it("does not count community messages") {
                    try await record(1, in: .community)

                    await expect { try await recordedCount() }.to(beNil())
                }

                // MARK: ---- keeps counting past the banner threshold
                it("keeps counting past the banner threshold") {
                    try await record(Interaction.seedBannerSentMessageThreshold + 2, in: .contact)

                    await expect { try await recordedCount() }.to(equal(Interaction.seedBannerSentMessageThreshold + 2))
                }

                // MARK: ---- stops counting at the app review threshold
                it("stops counting at the app review threshold") {
                    try await record(Interaction.appReviewSentMessageThreshold + 2, in: .contact)

                    await expect { try await recordedCount() }.to(equal(Interaction.appReviewSentMessageThreshold))
                }

                // MARK: ---- keeps counting once the banner has been earned until the app review has been requested
                it("keeps counting once the banner has been earned until the app review has been requested") {
                    try await mockLibSessionCache.when { $0.get(.hasReachedSeedBannerThreshold) }.thenReturn(true)

                    try await record(1, in: .contact)

                    await expect { try await recordedCount() }.to(equal(1))
                }

                // MARK: ---- keeps counting once the app review has been requested until the banner has been earned
                it("keeps counting once the app review has been requested until the banner has been earned") {
                    try await mockHasRequestedAppReview()

                    try await record(1, in: .contact)

                    await expect { try await recordedCount() }.to(equal(1))
                }

                // MARK: ---- does not count once the banner has been earned and the app review has been requested
                it("does not count once the banner has been earned and the app review has been requested") {
                    try await mockLibSessionCache.when { $0.get(.hasReachedSeedBannerThreshold) }.thenReturn(true)
                    try await mockHasRequestedAppReview()

                    try await record(1, in: .contact)

                    await expect { try await recordedCount() }.to(beNil())
                }

                // MARK: ---- keeps counting after the recovery password has been viewed
                it("keeps counting after the recovery password has been viewed") {
                    try await mockLibSessionCache.when { $0.get(.hasViewedSeed) }.thenReturn(true)

                    try await record(1, in: .contact)

                    await expect { try await recordedCount() }.to(equal(1))
                }
            }

            // MARK: -- when checking the recovery password banner threshold
            context("when checking the recovery password banner threshold") {
                // MARK: ---- is not reached for a new account
                it("is not reached for a new account") {
                    await expect { try await hasReachedThreshold() }.to(beFalse())
                }

                // MARK: ---- is reached by recorded sends when the messages are no longer stored
                ///
                /// Disappearing messages, or deleting as you go, can mean the messages are never all stored at once
                it("is reached by recorded sends when the messages are no longer stored") {
                    try await record(Interaction.seedBannerSentMessageThreshold, in: .contact)

                    await expect { try await hasReachedThreshold() }.to(beTrue())
                }

                // MARK: ---- is reached by stored sent messages
                ///
                /// Messages sent before the count was recorded are only covered by what is stored
                it("is reached by stored sent messages") {
                    try await store(3, in: contactId)
                    try await store(2, in: groupId)

                    await expect { try await hasReachedThreshold() }.to(beTrue())
                }

                // MARK: ---- ignores stored community and incoming messages
                it("ignores stored community and incoming messages") {
                    try await store(Interaction.seedBannerSentMessageThreshold, in: communityId)
                    try await store(Interaction.seedBannerSentMessageThreshold, in: contactId, variant: .standardIncoming)

                    await expect { try await hasReachedThreshold() }.to(beFalse())
                }

                // MARK: ---- does not add recorded and stored messages together
                ///
                /// A message that was sent after the update is both recorded and stored, so adding the two would count it twice
                it("does not add recorded and stored messages together") {
                    try await record(3, in: .contact)
                    try await store(2, in: contactId)

                    await expect { try await hasReachedThreshold() }.to(beFalse())
                }
            }

            // MARK: -- when checking the app review threshold
            context("when checking the app review threshold") {
                // MARK: ---- is higher than the recovery password banner threshold
                it("is higher than the recovery password banner threshold") {
                    expect(Interaction.appReviewSentMessageThreshold).to(equal(10))
                    expect(Interaction.seedBannerSentMessageThreshold).to(equal(5))
                }

                // MARK: ---- is not reached when only the banner threshold is reached
                it("is not reached when only the banner threshold is reached") {
                    try await record(Interaction.seedBannerSentMessageThreshold, in: .contact)
                    try await store(Interaction.seedBannerSentMessageThreshold, in: contactId)

                    await expect { try await hasReachedThreshold() }.to(beTrue())
                    await expect { try await hasReachedAppReviewThreshold() }.to(beFalse())
                }

                // MARK: ---- is reached by recorded sends
                it("is reached by recorded sends") {
                    try await record(Interaction.appReviewSentMessageThreshold, in: .contact)

                    await expect { try await hasReachedAppReviewThreshold() }.to(beTrue())
                }

                // MARK: ---- is reached by stored sent messages
                it("is reached by stored sent messages") {
                    try await store(6, in: contactId)
                    try await store(4, in: groupId)

                    await expect { try await hasReachedAppReviewThreshold() }.to(beTrue())
                }

                // MARK: ---- ignores stored community and incoming messages
                it("ignores stored community and incoming messages") {
                    try await store(Interaction.appReviewSentMessageThreshold, in: communityId)
                    try await store(Interaction.appReviewSentMessageThreshold, in: contactId, variant: .standardIncoming)

                    await expect { try await hasReachedAppReviewThreshold() }.to(beFalse())
                }
            }
        }
    }
}

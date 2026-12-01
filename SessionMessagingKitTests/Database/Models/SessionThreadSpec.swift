// Copyright © 2026 Session Technology Foundation. All rights reserved.

import Foundation
import GRDB
import SessionUtilitiesKit
import TestUtilities

import Quick
import Nimble

@testable import SessionMessagingKit

class SessionThreadSpec: AsyncSpec {
    override class func spec() {
        // MARK: Configuration

        @TestState var dependencies: TestDependencies! = TestDependencies { dependencies in
            dependencies.dateNow = Date(timeIntervalSince1970: 1234567890)
        }
        @TestState var mockStorage: Storage! = try! Storage.createForTesting(using: dependencies)
        @TestState var mockGeneralCache: MockGeneralCache! = .create(using: dependencies)
        @TestState var mockLibSessionCache: MockLibSessionCache! = .create(using: dependencies)

        let userSessionId: SessionId = SessionId(.standard, hex: TestConstants.publicKey)
        let contactId: String = "05\(String(repeating: "1", count: 64))"

        func insertDraft(shouldBeVisible: Bool) async throws {
            try await mockStorage.write { db in
                try SessionThread(
                    id: contactId,
                    variant: .contact,
                    creationDateTimestamp: 1234567890,
                    shouldBeVisible: shouldBeVisible,
                    isDraft: true
                ).insert(db)
            }
        }

        func insertInteraction() async throws {
            try await mockStorage.write { db in
                _ = try Interaction(
                    threadId: contactId,
                    threadVariant: .contact,
                    authorId: contactId,
                    variant: .standardIncoming,
                    body: "Test",
                    timestampMs: 1234567890000,
                    using: dependencies
                ).inserted(db)
            }
        }

        func fetchThread() async throws -> SessionThread? {
            return try await mockStorage.read { db in try SessionThread.fetchOne(db, id: contactId) }
        }

        func interactionCount() async throws -> Int {
            return try await mockStorage.read { db in
                try Interaction.filter(Interaction.Columns.threadId == contactId).fetchCount(db)
            }
        }

        func deleteDraft() async throws {
            try await mockStorage.write { db in
                try SessionThread.deleteOrLeave(
                    db,
                    type: .deleteContactConversationIfDraft,
                    threadId: contactId,
                    threadVariant: .contact,
                    using: dependencies
                )
            }
        }

        beforeEach {
            dependencies.set(cache: .general, to: mockGeneralCache)
            try await mockGeneralCache.when { $0.sessionId }.thenReturn(userSessionId)
            try await mockGeneralCache
                .when { $0.ed25519SecretKey }
                .thenReturn(Array(Data(hex: TestConstants.edSecretKey)))

            dependencies.set(cache: .libSession, to: mockLibSessionCache)
            try await mockLibSessionCache.defaultInitialSetup()

            dependencies.set(singleton: .storage, to: mockStorage)
            try await mockStorage.perform(migrations: SNMessagingKit.migrations)
        }

        // MARK: - a SessionThread
        describe("a SessionThread") {
            // MARK: -- when upserting as a draft
            context("when upserting as a draft") {
                // MARK: ---- is not a draft if libSession already has the conversation visible
                it("is not a draft if libSession already has the conversation visible") {
                    try await mockLibSessionCache
                        .when { $0.pinnedPriority(threadId: .any, threadVariant: .any, openGroupUrlInfo: .any) }
                        .thenReturn(LibSession.visiblePriority)

                    try await mockStorage.write { db in
                        try SessionThread.upsert(
                            db,
                            id: contactId,
                            variant: .contact,
                            values: SessionThread.TargetValues(
                                shouldBeVisible: .useLibSession,
                                isDraft: .useExistingOrSetTo(true)
                            ),
                            using: dependencies
                        )
                    }

                    let thread: SessionThread? = try await fetchThread()
                    expect(thread?.shouldBeVisible).to(beTrue())
                    expect(thread?.isDraft).to(beFalse())
                }

                // MARK: ---- is a draft if libSession has the conversation hidden
                it("is a draft if libSession has the conversation hidden") {
                    try await mockStorage.write { db in
                        try SessionThread.upsert(
                            db,
                            id: contactId,
                            variant: .contact,
                            values: SessionThread.TargetValues(
                                shouldBeVisible: .useLibSession,
                                isDraft: .useExistingOrSetTo(true)
                            ),
                            using: dependencies
                        )
                    }

                    let thread: SessionThread? = try await fetchThread()
                    expect(thread?.shouldBeVisible).to(beFalse())
                    expect(thread?.isDraft).to(beTrue())
                }
            }

            // MARK: -- when a draft becomes visible
            context("when a draft becomes visible") {
                // MARK: ---- stops being a draft
                it("stops being a draft") {
                    try await insertDraft(shouldBeVisible: false)

                    /// Mirrors a config change from a linked device making the conversation visible
                    try await mockStorage.write { db in
                        try SessionThread.upsert(
                            db,
                            id: contactId,
                            variant: .contact,
                            values: SessionThread.TargetValues(
                                shouldBeVisible: .setTo(true),
                                pinnedPriority: .setTo(LibSession.visiblePriority)
                            ),
                            using: dependencies
                        )
                    }

                    let thread: SessionThread? = try await fetchThread()
                    expect(thread?.shouldBeVisible).to(beTrue())
                    expect(thread?.isDraft).to(beFalse())
                }
            }

            // MARK: -- when receiving a message
            context("when receiving a message") {
                // MARK: ---- clears the draft flag of a conversation which is already visible
                it("clears the draft flag of a conversation which is already visible") {
                    try await insertDraft(shouldBeVisible: true)

                    let message: VisibleMessage = VisibleMessage(text: "Test")
                    message.sender = contactId

                    try await mockStorage.write { db in
                        try MessageReceiver.postHandleMessage(
                            db,
                            threadId: contactId,
                            threadVariant: .contact,
                            message: message,
                            insertedInteractionInfo: nil,
                            using: dependencies
                        )
                    }

                    let thread: SessionThread? = try await fetchThread()
                    expect(thread?.shouldBeVisible).to(beTrue())
                    expect(thread?.isDraft).to(beFalse())
                }
            }

            // MARK: -- when deleting a draft
            context("when deleting a draft") {
                beforeEach {
                    try await mockStorage.write { db in
                        try Contact(
                            id: contactId,
                            isApproved: true,
                            currentUserSessionId: userSessionId
                        ).insert(db)
                    }
                }

                // MARK: ---- deletes an empty hidden draft
                it("deletes an empty hidden draft") {
                    try await insertDraft(shouldBeVisible: false)
                    try await deleteDraft()

                    let thread: SessionThread? = try await fetchThread()
                    expect(thread).to(beNil())
                }

                // MARK: ---- keeps a draft which has messages
                it("keeps a draft which has messages") {
                    try await insertDraft(shouldBeVisible: false)
                    try await insertInteraction()
                    try await deleteDraft()

                    let thread: SessionThread? = try await fetchThread()
                    expect(thread).toNot(beNil())
                    let count: Int = try await interactionCount()
                    expect(count).to(equal(1))
                }

                // MARK: ---- keeps a draft which is visible
                it("keeps a draft which is visible") {
                    try await insertDraft(shouldBeVisible: true)
                    try await deleteDraft()

                    let thread: SessionThread? = try await fetchThread()
                    expect(thread).toNot(beNil())
                }

                // MARK: ---- keeps a conversation which is not a draft
                it("keeps a conversation which is not a draft") {
                    try await mockStorage.write { db in
                        try SessionThread(
                            id: contactId,
                            variant: .contact,
                            creationDateTimestamp: 1234567890,
                            shouldBeVisible: false,
                            isDraft: false
                        ).insert(db)
                    }
                    try await deleteDraft()

                    let thread: SessionThread? = try await fetchThread()
                    expect(thread).toNot(beNil())
                }

                // MARK: ---- never deletes the contact or changes libSession
                it("never deletes the contact or changes libSession") {
                    try await insertDraft(shouldBeVisible: false)
                    try await deleteDraft()

                    let contactExists: Bool = try await mockStorage.read { db in
                        try Contact.exists(db, id: contactId)
                    }
                    expect(contactExists).to(beTrue())
                    await mockLibSessionCache
                        .verify { try $0.performAndPushChange(.any, for: .any, sessionId: .any, change: { _ in }) }
                        .wasNotCalled()
                }
            }
        }
    }
}

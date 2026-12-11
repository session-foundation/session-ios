// Copyright © 2026 Session Technology Foundation. All rights reserved.

import Foundation
import GRDB
import SessionUtilitiesKit
import TestUtilities

import Quick
import Nimble

@testable import SessionMessagingKit

class InteractionDeletionSpec: AsyncSpec {
    override class func spec() {
        // MARK: Configuration

        @TestState var dependencies: TestDependencies! = TestDependencies { dependencies in
            dependencies.dateNow = Date(timeIntervalSince1970: 1234567890)
        }
        @TestState var mockStorage: Storage! = try! Storage.createForTesting(using: dependencies)
        @TestState var mockLibSessionCache: MockLibSessionCache! = .create(using: dependencies)

        /// The ids deliberately don't overlap the album indexes (`0...2`) so a check which compares the wrong column can't pass
        /// by coincidence
        let albumInteractionId: Int64 = 100
        let otherInteractionId: Int64 = 101
        let albumAttachmentIds: [String] = ["album0", "album1", "album2"]

        func createInteraction(id: Int64) -> Interaction {
            return Interaction(
                id: id,
                serverHash: nil,
                messageUuid: nil,
                threadId: "Test1",
                authorId: "Test",
                variant: .standardIncoming,
                body: nil,
                timestampMs: (1234567890 + id),
                receivedAtTimestampMs: (1234567890 + id),
                wasRead: false,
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
                proMessageFeatures: .none,
                proProfileFeatures: .none
            )
        }

        func createAttachment(id: String) -> Attachment {
            return Attachment(
                id: id,
                variant: .standard,
                state: .downloaded,
                contentType: "image/jpeg",
                byteCount: 200,
                downloadUrl: "http://localhost/\(id)"
            )
        }

        func interactionIds() async throws -> Set<Int64> {
            return try await mockStorage.read { db in
                try Interaction.select(.id).asRequest(of: Int64.self).fetchSet(db)
            }
        }

        func remainingAttachmentIds(for interactionId: Int64) async throws -> [String] {
            return try await mockStorage.read { db in
                try InteractionAttachment
                    .select(.attachmentId)
                    .filter(InteractionAttachment.Columns.interactionId == interactionId)
                    .order(InteractionAttachment.Columns.albumIndex)
                    .asRequest(of: String.self)
                    .fetchAll(db)
            }
        }

        beforeEach {
            dependencies.set(cache: .libSession, to: mockLibSessionCache)
            try await mockLibSessionCache.defaultInitialSetup()

            dependencies.set(singleton: .storage, to: mockStorage)
            try await mockStorage.perform(migrations: SNMessagingKit.migrations)
            try await mockStorage.write { db in
                try SessionThread.upsert(
                    db,
                    id: "Test1",
                    variant: .contact,
                    values: SessionThread.TargetValues(
                        creationDateTimestamp: .setTo(1234567890),
                        shouldBeVisible: .setTo(false)
                    ),
                    using: dependencies
                )

                /// A three item album plus a message without attachments
                _ = try createInteraction(id: albumInteractionId).inserted(db)
                _ = try createInteraction(id: otherInteractionId).inserted(db)

                try albumAttachmentIds.enumerated().forEach { index, attachmentId in
                    try createAttachment(id: attachmentId).insert(db)
                    try InteractionAttachment(
                        albumIndex: index,
                        interactionId: albumInteractionId,
                        attachmentId: attachmentId
                    ).insert(db)
                }
            }
        }

        // MARK: - an Interaction
        describe("an Interaction") {
            // MARK: -- when deleting with a hasAttachments filter
            context("when deleting with a hasAttachments filter") {
                // MARK: ---- keeps an album which still has attachments after one item is removed
                it("keeps an album which still has attachments after one item is removed") {
                    /// Mirrors deleting a single album item from the media viewer
                    try await mockStorage.write { db in
                        _ = try Attachment.filter(id: albumAttachmentIds[0]).deleteAll(db)

                        try Interaction.deleteWhere(
                            db,
                            .filter(Interaction.Columns.id == albumInteractionId),
                            .hasAttachments(false)
                        )
                    }

                    let remainingInteractionIds: Set<Int64> = try await interactionIds()
                    let remainingAlbumAttachmentIds: [String] = try await remainingAttachmentIds(for: albumInteractionId)
                    expect(remainingInteractionIds).to(contain(albumInteractionId))
                    expect(remainingAlbumAttachmentIds).to(equal([albumAttachmentIds[1], albumAttachmentIds[2]]))
                }

                // MARK: ---- deletes an album once its last item is removed
                it("deletes an album once its last item is removed") {
                    try await mockStorage.write { db in
                        _ = try Attachment.filter(ids: albumAttachmentIds).deleteAll(db)

                        try Interaction.deleteWhere(
                            db,
                            .filter(Interaction.Columns.id == albumInteractionId),
                            .hasAttachments(false)
                        )
                    }

                    let remainingInteractionIds: Set<Int64> = try await interactionIds()
                    expect(remainingInteractionIds).to(equal([otherInteractionId]))
                }

                // MARK: ---- only deletes the messages without attachments when filtering for none
                it("only deletes the messages without attachments when filtering for none") {
                    try await mockStorage.write { db in
                        try Interaction.deleteWhere(
                            db,
                            .filter([albumInteractionId, otherInteractionId].contains(Interaction.Columns.id)),
                            .hasAttachments(false)
                        )
                    }

                    let remainingInteractionIds: Set<Int64> = try await interactionIds()
                    expect(remainingInteractionIds).to(equal([albumInteractionId]))
                }

                // MARK: ---- only deletes the messages with attachments when filtering for some
                it("only deletes the messages with attachments when filtering for some") {
                    try await mockStorage.write { db in
                        try Interaction.deleteWhere(
                            db,
                            .filter([albumInteractionId, otherInteractionId].contains(Interaction.Columns.id)),
                            .hasAttachments(true)
                        )
                    }

                    let remainingInteractionIds: Set<Int64> = try await interactionIds()
                    expect(remainingInteractionIds).to(equal([otherInteractionId]))
                }
            }
        }
    }
}

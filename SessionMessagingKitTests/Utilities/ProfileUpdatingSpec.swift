// Copyright © 2026 Session Technology Foundation. All rights reserved.

import Foundation
import GRDB
import SessionUtil
import SessionUtilitiesKit
import TestUtilities

import Quick
import Nimble

@testable import SessionNetworkingKit
@testable import SessionMessagingKit

/// Covers what a contact's profile update writes into the contacts config when it carries a display picture that has not
/// been downloaded yet.
///
/// Linked devices compare the config's `profile_updated` timestamp with the one in each incoming message, and some of them
/// refuse a message whose timestamp is not strictly newer. If the config pairs the new timestamp with the old picture, those
/// devices refuse the message that carries the new picture and never show it.
class ProfileUpdatingSpec: AsyncSpec {
    override class func spec() {
        // MARK: Configuration

        let contactId: String = "05\(String(repeating: "1", count: 64))"
        let oldUrl: String = "http://filev2.getsession.org/file/old"
        let oldKey: Data = Data(repeating: 1, count: DisplayPictureManager.encryptionKeySize)
        let newUrl: String = "http://filev2.getsession.org/file/new"
        let newKey: Data = Data(repeating: 2, count: DisplayPictureManager.encryptionKeySize)
        let oldTimestamp: TimeInterval = 1234567000
        let newTimestamp: TimeInterval = 1234567800
        let animatedAvatarProState: Profile.ProState = Profile.ProState(
            profileFeatures: .animatedAvatar,
            expiryUnixTimestampSeconds: 2000000000,
            revocationTagHex: "00"
        )

        @TestState var dependencies: TestDependencies! = TestDependencies { dependencies in
            dependencies.dateNow = Date(timeIntervalSince1970: 1234567890)
            dependencies.forceSynchronous = true
        }
        @TestState var mockGeneralCache: MockGeneralCache! = .create(using: dependencies)
        @TestState var mockStorage: Storage! = try! Storage.createForTesting(using: dependencies)
        @TestState var mockJobRunner: MockJobRunner! = .create(using: dependencies)
        @TestState var mockFileManager: MockFileManager! = .create(using: dependencies)
        @TestState var mockImageDataManager: MockImageDataManager! = .create(using: dependencies)
        @TestState var mockLibSessionCache: MockLibSessionCache! = .create(using: dependencies)
        @TestState var contactsConf: UnsafeMutablePointer<config_object>!

        /// Returns the contact's entry in the contacts config as linked devices would read it.
        func configEntry() -> (url: String?, key: Data?, timestamp: Int64) {
            var cContactId: [CChar] = contactId.cString(using: .utf8)!
            var contact: contacts_contact = contacts_contact()

            guard contacts_get(contactsConf, &contact, &cContactId) else { return (nil, nil, 0) }

            let url: String? = contact.get(\.profile_pic.url, nullIfEmpty: true)

            return (url, (url == nil ? nil : contact.get(\.profile_pic.key)), contact.profile_updated)
        }

        beforeEach {
            dependencies.set(cache: .general, to: mockGeneralCache)
            try await mockGeneralCache.defaultInitialSetup()

            dependencies.set(singleton: .jobRunner, to: mockJobRunner)
            try await mockJobRunner
                .when { $0.add(.any, job: .any, initialDependencies: .any) }
                .thenReturn(nil)

            dependencies.set(singleton: .imageDataManager, to: mockImageDataManager)
            try await mockImageDataManager
                .when { await $0.removeImage(identifier: .any) }
                .thenReturn(())

            /// Only the old picture is on disk, so the new one still has to be downloaded
            dependencies.set(singleton: .fileManager, to: mockFileManager)
            try await mockFileManager.defaultInitialSetup()
            let oldPath: String = try dependencies[singleton: .displayPictureManager].path(for: oldUrl)
            try await mockFileManager.when { $0.fileExists(atPath: oldPath) }.thenReturn(true)

            dependencies.set(singleton: .storage, to: mockStorage)
            try await mockStorage.perform(migrations: SNMessagingKit.migrations)
            try await mockStorage.write { db in
                try Identity(variant: .x25519PublicKey, data: Data(hex: TestConstants.publicKey)).insert(db)
                try Identity(variant: .x25519PrivateKey, data: Data(hex: TestConstants.privateKey)).insert(db)
                try Identity(variant: .ed25519PublicKey, data: Data(hex: TestConstants.edPublicKey)).insert(db)
                try Identity(variant: .ed25519SecretKey, data: Data(hex: TestConstants.edSecretKey)).insert(db)

                try Contact(
                    id: contactId,
                    isApproved: true,
                    currentUserSessionId: SessionId(.standard, hex: TestConstants.publicKey)
                ).insert(db)
                try Profile(
                    id: contactId,
                    name: "Alice",
                    nickname: nil,
                    displayPictureUrl: oldUrl,
                    displayPictureEncryptionKey: oldKey,
                    profileLastUpdated: oldTimestamp,
                    blocksCommunityMessageRequests: nil,
                    proFeatures: .none,
                    proExpiryUnixTimestampSeconds: 0,
                    proRevocationTagHex: nil
                ).insert(db)
            }

            /// The contacts config starts out matching the database
            var secretKey: [UInt8] = Array(Data(hex: TestConstants.edSecretKey))
            _ = contacts_init(&contactsConf, &secretKey, nil, 0, nil)
            var cContactId: [CChar] = contactId.cString(using: .utf8)!
            var contact: contacts_contact = contacts_contact()
            expect(contacts_get_or_construct(contactsConf, &contact, &cContactId)).to(beTrue())
            contact.set(\.name, to: "Alice")
            contact.set(\.profile_pic.url, to: oldUrl)
            contact.set(\.profile_pic.key, to: oldKey)
            contact.set(\.profile_updated, to: Int64(oldTimestamp))
            contact.approved = true

            /// The contact is hidden so that a config merge does not create a conversation, which these specs don't need
            contact.priority = LibSession.hiddenPriority
            contacts_set(contactsConf, &contact)

            dependencies.set(cache: .libSession, to: mockLibSessionCache)
            try await mockLibSessionCache.defaultInitialSetup(configs: [.contacts: .contacts(contactsConf)])

            /// Return no profile from the cache so the update reads the stored profile from the database
            await mockLibSessionCache.removeMocksFor {
                $0.profile(contactId: .any, threadId: .any, threadVariant: .any, visibleMessage: .any)
            }
            try await mockLibSessionCache
                .when { $0.profile(contactId: .any, threadId: .any, threadVariant: .any, visibleMessage: .any) }
                .thenReturn(nil)
        }

        // MARK: - a contact profile update
        describe("a contact profile update") {
            // MARK: -- with a new display picture that has not been downloaded
            context("with a new display picture that has not been downloaded") {
                // MARK: ---- pushes the new picture with the new timestamp when the pro state also changes
                it("pushes the new picture with the new timestamp when the pro state also changes") {
                    try await mockStorage.write { db in
                        try Profile.updateIfNeeded(
                            db,
                            publicKey: contactId,
                            displayNameUpdate: .contactUpdate("Alice"),
                            displayPictureUpdate: .contactUpdateTo(url: newUrl, key: newKey),
                            proUpdate: .contactUpdate(animatedAvatarProState),
                            profileUpdateTimestamp: newTimestamp,
                            currentUserSessionIds: ["05\(TestConstants.publicKey)"],
                            using: dependencies
                        )
                    }

                    let entry = configEntry()
                    expect(entry.timestamp).to(equal(Int64(newTimestamp)))
                    expect(entry.url).to(equal(newUrl))
                    expect(entry.key).to(equal(newKey))
                }

                // MARK: ---- pushes the new picture with the new timestamp when the name also changes
                it("pushes the new picture with the new timestamp when the name also changes") {
                    try await mockStorage.write { db in
                        try Profile.updateIfNeeded(
                            db,
                            publicKey: contactId,
                            displayNameUpdate: .contactUpdate("Alice 2"),
                            displayPictureUpdate: .contactUpdateTo(url: newUrl, key: newKey),
                            profileUpdateTimestamp: newTimestamp,
                            currentUserSessionIds: ["05\(TestConstants.publicKey)"],
                            using: dependencies
                        )
                    }

                    let entry = configEntry()
                    expect(entry.timestamp).to(equal(Int64(newTimestamp)))
                    expect(entry.url).to(equal(newUrl))
                    expect(entry.key).to(equal(newKey))
                }

                // MARK: ---- pushes the new picture with the new timestamp when nothing else changes
                it("pushes the new picture with the new timestamp when nothing else changes") {
                    try await mockStorage.write { db in
                        try Profile.updateIfNeeded(
                            db,
                            publicKey: contactId,
                            displayNameUpdate: .contactUpdate("Alice"),
                            displayPictureUpdate: .contactUpdateTo(url: newUrl, key: newKey),
                            profileUpdateTimestamp: newTimestamp,
                            currentUserSessionIds: ["05\(TestConstants.publicKey)"],
                            using: dependencies
                        )
                    }

                    let entry = configEntry()
                    expect(entry.timestamp).to(equal(Int64(newTimestamp)))
                    expect(entry.url).to(equal(newUrl))
                    expect(entry.key).to(equal(newKey))
                }

                // MARK: ---- stores the new picture and schedules its download
                it("stores the new picture and schedules its download") {
                    try await mockStorage.write { db in
                        try Profile.updateIfNeeded(
                            db,
                            publicKey: contactId,
                            displayNameUpdate: .contactUpdate("Alice"),
                            displayPictureUpdate: .contactUpdateTo(url: newUrl, key: newKey),
                            proUpdate: .contactUpdate(animatedAvatarProState),
                            profileUpdateTimestamp: newTimestamp,
                            currentUserSessionIds: ["05\(TestConstants.publicKey)"],
                            using: dependencies
                        )
                    }

                    let profile: Profile? = try await mockStorage.read { db in try Profile.fetchOne(db, id: contactId) }
                    expect(profile?.displayPictureUrl).to(equal(newUrl))
                    expect(profile?.displayPictureEncryptionKey).to(equal(newKey))
                    expect(profile?.profileLastUpdated).to(equal(newTimestamp))
                    await mockJobRunner
                        .verify {
                            $0.add(
                                .any,
                                job: Job(
                                    variant: .displayPictureDownload,
                                    uniqueKey: DisplayPictureDownloadJob.generateUniqueKey(id: contactId, url: newUrl),
                                    details: DisplayPictureDownloadJob.Details(
                                        target: .profile(id: contactId, url: newUrl, encryptionKey: newKey),
                                        timestamp: newTimestamp
                                    )
                                ),
                                initialDependencies: []
                            )
                        }
                        .wasCalled(exactly: 1)
                }

                // MARK: ---- leaves the stored picture alone when the key is invalid
                it("leaves the stored picture alone when the key is invalid") {
                    try await mockStorage.write { db in
                        try Profile.updateIfNeeded(
                            db,
                            publicKey: contactId,
                            displayNameUpdate: .contactUpdate("Alice 2"),
                            displayPictureUpdate: .contactUpdateTo(url: newUrl, key: Data([1, 2, 3])),
                            profileUpdateTimestamp: newTimestamp,
                            currentUserSessionIds: ["05\(TestConstants.publicKey)"],
                            using: dependencies
                        )
                    }

                    let entry = configEntry()
                    expect(entry.url).to(equal(oldUrl))
                    expect(entry.key).to(equal(oldKey))
                }
            }

            // MARK: -- from a contacts config merge
            context("from a contacts config merge") {
                // MARK: ---- keeps the merged picture with the merged timestamp
                it("keeps the merged picture with the merged timestamp") {
                    /// Another device has pushed the new name, picture and timestamp together, and this device has not
                    /// downloaded the picture yet
                    var cContactId: [CChar] = contactId.cString(using: .utf8)!
                    var contact: contacts_contact = contacts_contact()
                    expect(contacts_get(contactsConf, &contact, &cContactId)).to(beTrue())
                    contact.set(\.name, to: "Alice 2")
                    contact.set(\.profile_pic.url, to: newUrl)
                    contact.set(\.profile_pic.key, to: newKey)
                    contact.set(\.profile_updated, to: Int64(newTimestamp))
                    contacts_set(contactsConf, &contact)
                    try await mockLibSessionCache.when { $0.configNeedsDump(.any) }.thenReturn(true)
                    try await mockLibSessionCache.when { $0.proProofMetadata(threadId: .any) }.thenReturn(nil)

                    try await mockStorage.write { db in
                        try mockLibSessionCache.handleContactsUpdate(
                            db,
                            in: .contacts(contactsConf),
                            oldState: [:]
                        )
                    }

                    let entry = configEntry()
                    expect(entry.timestamp).to(equal(Int64(newTimestamp)))
                    expect(entry.url).to(equal(newUrl))
                    expect(entry.key).to(equal(newKey))
                }
            }
        }
    }
}

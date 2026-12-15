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

class LibSessionContactsSpec: AsyncSpec {
    override class func spec() {
        // MARK: Configuration

        let contactId: String = "05\(String(repeating: "1", count: 64))"
        let currentUserRevocationTagHex: String = String(repeating: "aa", count: 32)
        let contactRevocationTagHex: String = String(repeating: "bb", count: 32)
        let storedRevocationTagHex: String = String(repeating: "cc", count: 32)
        let contactExpirySeconds: UInt64 = 1234999999

        @TestState var dependencies: TestDependencies! = TestDependencies { dependencies in
            dependencies.dateNow = Date(timeIntervalSince1970: 1234567890)
            dependencies.forceSynchronous = true
        }
        @TestState var mockGeneralCache: MockGeneralCache! = .create(using: dependencies)
        @TestState var mockStorage: Storage! = try! Storage.createForTesting(using: dependencies)
        @TestState var mockLibSessionCache: MockLibSessionCache! = .create(using: dependencies)
        @TestState var contactsConf: UnsafeMutablePointer<config_object>!
        @TestState var convoInfoVolatileConf: UnsafeMutablePointer<config_object>!

        beforeEach {
            dependencies.set(cache: .general, to: mockGeneralCache)
            try await mockGeneralCache.defaultInitialSetup()

            dependencies.set(singleton: .storage, to: mockStorage)
            try await mockStorage.perform(migrations: SNMessagingKit.migrations)

            var secretKey: [UInt8] = Array(Data(hex: TestConstants.edSecretKey))
            _ = contacts_init(&contactsConf, &secretKey, nil, 0, nil)
            _ = convo_info_volatile_init(&convoInfoVolatileConf, &secretKey, nil, 0, nil)

            dependencies.set(cache: .libSession, to: mockLibSessionCache)
            try await mockLibSessionCache.defaultInitialSetup(
                configs: [.convoInfoVolatile: .convoInfoVolatile(convoInfoVolatileConf)]
            )
            try await mockLibSessionCache.when { $0.configNeedsDump(.any) }.thenReturn(true)

            /// The contact is hidden so the handler doesn't create a conversation for it, which these tests don't need
            var cContactId: [CChar] = contactId.cString(using: .utf8)!
            var contact: contacts_contact = contacts_contact()
            expect(contacts_get_or_construct(contactsConf, &contact, &cContactId)).to(beTrue())
            contact.set(\.name, to: "Contact")
            contact.profile_updated = 1234567800
            contact.profile_bitset = session_protocol_pro_profile_bitset(
                data: SessionPro.ProfileFeatures.proBadge.rawValue
            )
            contact.priority = LibSession.hiddenPriority
            contacts_set(contactsConf, &contact)
        }

        func mockCurrentUserRevocationTag(_ revocationTagHex: String?) async throws {
            try await mockLibSessionCache
                .when { $0.profile(contactId: .any, threadId: .any, threadVariant: .any, visibleMessage: .any) }
                .thenReturn(
                    Profile(
                        id: "05\(TestConstants.publicKey)",
                        name: "CurrentUser",
                        nickname: nil,
                        displayPictureUrl: nil,
                        displayPictureEncryptionKey: nil,
                        profileLastUpdated: nil,
                        blocksCommunityMessageRequests: nil,
                        proFeatures: .proBadge,
                        proExpiryUnixTimestampSeconds: 1300000000,
                        proRevocationTagHex: revocationTagHex
                    )
                )
        }

        func handleContactsUpdate() async throws {
            try await mockStorage.write { db in
                try mockLibSessionCache.handleContactsUpdate(
                    db,
                    in: .contacts(contactsConf),
                    oldState: [:]
                )
            }
        }

        // MARK: - LibSessionContacts
        describe("LibSessionContacts") {
            // MARK: -- when handling a CONTACTS update
            context("when handling a CONTACTS update") {
                // MARK: ---- stores the contact's own Pro proof rather than the current user's
                it("stores the contact's own Pro proof rather than the current user's") {
                    try await mockCurrentUserRevocationTag(currentUserRevocationTagHex)
                    try await mockLibSessionCache
                        .when { $0.proProofMetadata(threadId: .any) }
                        .thenReturn(
                            LibSession.ProProofMetadata(
                                revocationTagHex: contactRevocationTagHex,
                                expiryUnixTimestampSeconds: contactExpirySeconds
                            )
                        )

                    try await handleContactsUpdate()

                    let profile: Profile? = try await mockStorage.read { db in try Profile.fetchOne(db, id: contactId) }
                    expect(profile?.proRevocationTagHex).to(equal(contactRevocationTagHex))
                    expect(profile?.proExpiryUnixTimestampSeconds).to(equal(contactExpirySeconds))
                    expect(profile?.proFeatures).to(equal(.proBadge))

                    /// The stored proof is written back to the contact's conversation entry, which other devices sync
                    var cContactId: [CChar] = contactId.cString(using: .utf8)!
                    var oneToOne: convo_info_volatile_1to1 = convo_info_volatile_1to1()
                    expect(convo_info_volatile_get_1to1(convoInfoVolatileConf, &oneToOne, &cContactId)).to(beTrue())
                    expect(oneToOne.getHex(\.pro_revocation_tag)).to(equal(contactRevocationTagHex))
                }

                // MARK: ---- applies the contact's Pro proof when the current user has none
                it("applies the contact's Pro proof when the current user has none") {
                    try await mockCurrentUserRevocationTag(nil)
                    try await mockLibSessionCache
                        .when { $0.proProofMetadata(threadId: .any) }
                        .thenReturn(
                            LibSession.ProProofMetadata(
                                revocationTagHex: contactRevocationTagHex,
                                expiryUnixTimestampSeconds: contactExpirySeconds
                            )
                        )

                    try await handleContactsUpdate()

                    let profile: Profile? = try await mockStorage.read { db in try Profile.fetchOne(db, id: contactId) }
                    expect(profile?.proRevocationTagHex).to(equal(contactRevocationTagHex))
                    expect(profile?.proExpiryUnixTimestampSeconds).to(equal(contactExpirySeconds))
                    expect(profile?.proFeatures).to(equal(.proBadge))
                }

                // MARK: ---- keeps the stored Pro proof when the contact's conversation entry has none
                it("keeps the stored Pro proof when the contact's conversation entry has none") {
                    try await mockCurrentUserRevocationTag(currentUserRevocationTagHex)
                    try await mockLibSessionCache.when { $0.proProofMetadata(threadId: .any) }.thenReturn(nil)
                    try await mockStorage.write { db in
                        try Profile(
                            id: contactId,
                            name: "Contact",
                            nickname: nil,
                            displayPictureUrl: nil,
                            displayPictureEncryptionKey: nil,
                            profileLastUpdated: 1234567000,
                            blocksCommunityMessageRequests: nil,
                            proFeatures: .proBadge,
                            proExpiryUnixTimestampSeconds: contactExpirySeconds,
                            proRevocationTagHex: storedRevocationTagHex
                        ).insert(db)
                    }

                    try await handleContactsUpdate()

                    let profile: Profile? = try await mockStorage.read { db in try Profile.fetchOne(db, id: contactId) }
                    expect(profile?.proRevocationTagHex).to(equal(storedRevocationTagHex))
                    expect(profile?.proExpiryUnixTimestampSeconds).to(equal(contactExpirySeconds))
                }
            }
        }
    }
}

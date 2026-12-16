// Copyright © 2026 Rangeproof Pty Ltd. All rights reserved.

import Foundation
import GRDB
import SessionUtil
import SessionUtilitiesKit
import TestUtilities

import Quick
import Nimble

@testable import SessionNetworkingKit
@testable import SessionMessagingKit

class LibSessionGroupMembersSpec: AsyncSpec {
    override class func spec() {
        // MARK: Configuration
        
        @TestState var dependencies: TestDependencies! = TestDependencies { dependencies in
            dependencies.dateNow = Date(timeIntervalSince1970: 1234567890)
            dependencies.forceSynchronous = true
        }
        @TestState var mockGeneralCache: MockGeneralCache! = .create(using: dependencies)
        @TestState var mockStorage: Storage! = try! Storage.createForTesting(using: dependencies)
        @TestState var mockNetwork: MockNetwork! = .create(using: dependencies)
        @TestState var mockJobRunner: MockJobRunner! = .create(using: dependencies)
        @TestState var createGroupOutput: LibSession.CreatedGroupInfo!
        @TestState var mockLibSessionCache: MockLibSessionCache! = .create(using: dependencies)
        
        beforeEach {
            dependencies.set(cache: .general, to: mockGeneralCache)
            try await mockGeneralCache.defaultInitialSetup()
            
            dependencies.set(singleton: .network, to: mockNetwork)
            try await mockNetwork.defaultInitialSetup(using: dependencies)
            await mockNetwork.removeRequestMocks()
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
                .thenReturn(MockNetwork.response(data: Data([1, 2, 3])))
            
            dependencies.set(singleton: .storage, to: mockStorage)
            try await mockStorage.perform(migrations: SNMessagingKit.migrations)
            try await mockStorage.write { db in
                try Identity(variant: .x25519PublicKey, data: Data(hex: TestConstants.publicKey)).insert(db)
                try Identity(variant: .x25519PrivateKey, data: Data(hex: TestConstants.privateKey)).insert(db)
                try Identity(variant: .ed25519PublicKey, data: Data(hex: TestConstants.edPublicKey)).insert(db)
                try Identity(variant: .ed25519SecretKey, data: Data(hex: TestConstants.edSecretKey)).insert(db)
                
                createGroupOutput = try LibSession.createGroup(
                   db,
                   name: "TestGroup",
                   description: nil,
                   displayPictureUrl: nil,
                   displayPictureEncryptionKey: nil,
                   members: [],
                   using: dependencies
                )
            }
            
            dependencies.set(singleton: .jobRunner, to: mockJobRunner)
            try await mockJobRunner
                .when { $0.add(.any, job: .any, initialDependencies: .any) }
                .thenReturn(nil)
            try await mockJobRunner
                .when { await $0.jobsMatching(filters: .any) }
                .thenReturn([:])
            
            dependencies.set(cache: .libSession, to: mockLibSessionCache)
            var conf: UnsafeMutablePointer<config_object>!
            var secretKey: [UInt8] = Array(Data(hex: TestConstants.edSecretKey))
            _ = user_groups_init(&conf, &secretKey, nil, 0, nil)
            
            try await mockLibSessionCache.defaultInitialSetup(
                configs: [
                    .userGroups: .userGroups(conf),
                    .groupInfo: createGroupOutput.groupState[.groupInfo],
                    .groupMembers: createGroupOutput.groupState[.groupMembers],
                    .groupKeys: createGroupOutput.groupState[.groupKeys]
                ]
            )
        }
        
        // MARK: - LibSessionGroupMembers
        describe("LibSessionGroupMembers") {
            // MARK: -- when handling a GROUP_MEMBERS update
            context("when handling a GROUP_MEMBERS update") {
                @TestState var latestGroup: ClosedGroup?
                
                beforeEach {
                    try await mockStorage.write { db in
                        try SessionThread.upsert(
                            db,
                            id: createGroupOutput.group.threadId,
                            variant: .group,
                            values: SessionThread.TargetValues(
                                creationDateTimestamp: .setTo(1234567890),
                                shouldBeVisible: .setTo(true)
                            ),
                            using: dependencies
                        )
                        try createGroupOutput.group.insert(db)
                        try createGroupOutput.members.forEach { try $0.insert(db) }
                    }
                    try await mockLibSessionCache.when { $0.configNeedsDump(.any) }.thenReturn(true)
                    createGroupOutput.groupState[.groupMembers]?.conf.map {
                        var cMemberId: [CChar] = "05\(TestConstants.publicKey)".cString(using: .utf8)!
                        var member: config_group_member = config_group_member()
                        expect(groups_members_get_or_construct($0, &member, &cMemberId)).to(beTrue())
                        
                        member.admin = true
                        member.invited = 0
                        member.promoted = 0
                        groups_members_set($0, &member)
                    }
                }
                
                // MARK: ---- does nothing if there are no changes
                it("does nothing if there are no changes") {
                    try await mockLibSessionCache.when { $0.configNeedsDump(.any) }.thenReturn(false)
                    
                    try await mockStorage.write { db in
                        try mockLibSessionCache.handleGroupMembersUpdate(
                            db,
                            in: createGroupOutput.groupState[.groupMembers],
                            groupSessionId: SessionId(.group, hex: createGroupOutput.group.threadId),
                            serverTimestampMs: 1234567891000
                        )
                    }
                    
                    latestGroup = try await mockStorage.read { db in
                        try ClosedGroup.fetchOne(db, id: createGroupOutput.group.threadId)
                    }
                    expect(createGroupOutput.groupState[.groupMembers]).toNot(beNil())
                    expect(createGroupOutput.group).to(equal(latestGroup))
                }
                
                // MARK: ---- throws if the config is invalid
                it("throws if the config is invalid") {
                    await expect {
                        try await mockStorage.write { db in
                            try mockLibSessionCache.handleGroupMembersUpdate(
                                db,
                                in: createGroupOutput.groupState[.groupInfo]!,
                                groupSessionId: createGroupOutput.groupSessionId,
                                serverTimestampMs: 1234567891000
                            )
                        }
                    }
                    .to(throwError())
                }
                
                // MARK: ---- updates a standard member entry to an accepted admin
                it("updates a standard member entry to an accepted admin") {
                    try await mockStorage.write { db in
                        try GroupMember(
                            groupId: createGroupOutput.groupSessionId.hexString,
                            profileId: "05\(TestConstants.publicKey)",
                            role: .standard,
                            roleStatus: .accepted,
                            isHidden: false
                        ).upsert(db)
                    }

                    try await mockStorage.write { db in
                        try mockLibSessionCache.handleGroupMembersUpdate(
                            db,
                            in: createGroupOutput.groupState[.groupMembers],
                            groupSessionId: createGroupOutput.groupSessionId,
                            serverTimestampMs: 1234567891000
                        )
                    }

                    let members: [GroupMember] = try await mockStorage.read { db in try GroupMember.fetchAll(db) }
                    expect(members.count).to(equal(1))
                    expect(members.first?.role).to(equal(.admin))
                    expect(members.first?.roleStatus).to(equal(.accepted))
                }

                // MARK: ---- updates a failed admin entry to an accepted admin
                it("updates a failed admin entry to an accepted admin") {
                    try await mockStorage.write { db in
                        try GroupMember(
                            groupId: createGroupOutput.groupSessionId.hexString,
                            profileId: "05\(TestConstants.publicKey)",
                            role: .admin,
                            roleStatus: .failed,
                            isHidden: false
                        ).upsert(db)
                    }

                    try await mockStorage.write { db in
                        try mockLibSessionCache.handleGroupMembersUpdate(
                            db,
                            in: createGroupOutput.groupState[.groupMembers],
                            groupSessionId: createGroupOutput.groupSessionId,
                            serverTimestampMs: 1234567891000
                        )
                    }

                    let members: [GroupMember] = try await mockStorage.read { db in try GroupMember.fetchAll(db) }
                    expect(members.count).to(equal(1))
                    expect(members.first?.role).to(equal(.admin))
                    expect(members.first?.roleStatus).to(equal(.accepted))
                }

                // MARK: ---- updates a pending admin entry to an accepted admin
                it("updates a pending admin entry to an accepted admin") {
                    try await mockStorage.write { db in
                        try GroupMember(
                            groupId: createGroupOutput.groupSessionId.hexString,
                            profileId: "05\(TestConstants.publicKey)",
                            role: .admin,
                            roleStatus: .pending,
                            isHidden: false
                        ).upsert(db)
                    }

                    try await mockStorage.write { db in
                        try mockLibSessionCache.handleGroupMembersUpdate(
                            db,
                            in: createGroupOutput.groupState[.groupMembers],
                            groupSessionId: createGroupOutput.groupSessionId,
                            serverTimestampMs: 1234567891000
                        )
                    }

                    let members: [GroupMember] = try await mockStorage.read { db in try GroupMember.fetchAll(db) }
                    expect(members.count).to(equal(1))
                    expect(members.first?.role).to(equal(.admin))
                    expect(members.first?.roleStatus).to(equal(.accepted))
                }
            }
            
            // MARK: -- when calculating a group's member limit
            context("when calculating a group's member limit") {
                // MARK: ---- uses the pre-Pro limit while Session Pro is disabled
                it("uses the pre-Pro limit while Session Pro is disabled") {
                    let status: LibSession.GroupMemberLimit? = LibSession.groupMemberLimit(
                        info: createGroupOutput.groupState[.groupInfo]?.conf,
                        members: createGroupOutput.groupState[.groupMembers]?.conf,
                        inputs: TestProof.inputs(proEnabled: false)
                    )
                    
                    expect(status?.limit).to(equal(100))
                    expect(status?.isPro).to(beFalse())
                }
                
                // MARK: ---- uses the standard limit for a group without a Pro admin
                it("uses the standard limit for a group without a Pro admin") {
                    let status: LibSession.GroupMemberLimit? = LibSession.groupMemberLimit(
                        info: createGroupOutput.groupState[.groupInfo]?.conf,
                        members: createGroupOutput.groupState[.groupMembers]?.conf,
                        inputs: TestProof.inputs()
                    )
                    
                    expect(status?.limit).to(equal(50))
                    expect(status?.isPro).to(beFalse())
                    expect(status?.proUntilTimestampSeconds).to(beNil())
                }
                
                // MARK: ---- counts the creator as a member
                it("counts the creator as a member") {
                    let status: LibSession.GroupMemberLimit? = LibSession.groupMemberLimit(
                        info: createGroupOutput.groupState[.groupInfo]?.conf,
                        members: createGroupOutput.groupState[.groupMembers]?.conf,
                        inputs: TestProof.inputs()
                    )
                    
                    expect(status?.count).to(equal(1))
                    expect(status?.room).to(equal(49))
                }
                
                // MARK: ---- verifies proofs with the Pro backend key the client is configured with
                ///
                /// A developer backend signs proofs with its own key, so a group upgraded with one has to be checked against that
                it("verifies proofs with the Pro backend key the client is configured with") {
                    dependencies[feature: .customProBackend] = Network.SessionPro.Custom(
                        url: "http://localhost:1234",
                        pubkey: TestProof.backend.publicKey.toHexString()
                    )
                    
                    expect(LibSession.GroupMemberLimit.Inputs(using: dependencies).backendPubkey)
                        .to(equal(TestProof.backend.publicKey))
                }
                
                // MARK: ---- verifies proofs with the production Pro backend key by default
                it("verifies proofs with the production Pro backend key by default") {
                    expect(LibSession.GroupMemberLimit.Inputs(using: dependencies).backendPubkey)
                        .to(equal(Array(Data(hex: Network.SessionPro.defaultEdPublicKey))))
                }
                
                // MARK: ---- returns nil if the backend key is invalid
                it("returns nil if the backend key is invalid") {
                    let status: LibSession.GroupMemberLimit? = LibSession.groupMemberLimit(
                        info: createGroupOutput.groupState[.groupInfo]?.conf,
                        members: createGroupOutput.groupState[.groupMembers]?.conf,
                        inputs: LibSession.GroupMemberLimit.Inputs(
                            proEnabled: true,
                            nowTimestampSeconds: 1234567890,
                            revocations: [],
                            backendPubkey: [1, 2, 3]
                        )
                    )
                    
                    expect(status).to(beNil())
                }
                
                // MARK: ---- uses the Pro limit while an admin's proof is valid
                it("uses the Pro limit while an admin's proof is valid") {
                    try LibSession.setAdminProProof(
                        in: createGroupOutput.groupState[.groupInfo]?.conf,
                        sessionId: "05\(TestConstants.publicKey)",
                        credential: TestProof.credential()
                    )
                    
                    let status: LibSession.GroupMemberLimit? = LibSession.groupMemberLimit(
                        info: createGroupOutput.groupState[.groupInfo]?.conf,
                        members: createGroupOutput.groupState[.groupMembers]?.conf,
                        inputs: TestProof.inputs()
                    )
                    
                    expect(status?.limit).to(equal(300))
                    expect(status?.isPro).to(beTrue())
                    expect(status?.proUntilTimestampSeconds).to(equal(Int64(TestProof.expiry)))
                }
                
                // MARK: ---- never reports Pro while Session Pro is disabled
                it("never reports Pro while Session Pro is disabled") {
                    try LibSession.setAdminProProof(
                        in: createGroupOutput.groupState[.groupInfo]?.conf,
                        sessionId: "05\(TestConstants.publicKey)",
                        credential: TestProof.credential()
                    )
                    
                    let status: LibSession.GroupMemberLimit? = LibSession.groupMemberLimit(
                        info: createGroupOutput.groupState[.groupInfo]?.conf,
                        members: createGroupOutput.groupState[.groupMembers]?.conf,
                        inputs: TestProof.inputs(proEnabled: false)
                    )
                    
                    expect(status?.limit).to(equal(100))
                    expect(status?.isPro).to(beFalse())
                    expect(status?.proUntilTimestampSeconds).to(beNil())
                }
                
                // MARK: ---- stops being Pro once the admin's proof expires
                it("stops being Pro once the admin's proof expires") {
                    try LibSession.setAdminProProof(
                        in: createGroupOutput.groupState[.groupInfo]?.conf,
                        sessionId: "05\(TestConstants.publicKey)",
                        credential: TestProof.credential()
                    )
                    
                    let status: LibSession.GroupMemberLimit? = LibSession.groupMemberLimit(
                        info: createGroupOutput.groupState[.groupInfo]?.conf,
                        members: createGroupOutput.groupState[.groupMembers]?.conf,
                        inputs: TestProof.inputs(now: Int64(TestProof.expiry + 1))
                    )
                    
                    expect(status?.limit).to(equal(50))
                    expect(status?.isPro).to(beFalse())
                }
                
                // MARK: ---- stops being Pro once the admin's proof is revoked
                it("stops being Pro once the admin's proof is revoked") {
                    try LibSession.setAdminProProof(
                        in: createGroupOutput.groupState[.groupInfo]?.conf,
                        sessionId: "05\(TestConstants.publicKey)",
                        credential: TestProof.credential()
                    )
                    
                    let status: LibSession.GroupMemberLimit? = LibSession.groupMemberLimit(
                        info: createGroupOutput.groupState[.groupInfo]?.conf,
                        members: createGroupOutput.groupState[.groupMembers]?.conf,
                        inputs: TestProof.inputs(
                            revocations: [TestProof.revocation(tag: TestProof.tag, effectiveTimestampSeconds: 1234567800)]
                        )
                    )
                    
                    expect(status?.limit).to(equal(50))
                    expect(status?.isPro).to(beFalse())
                }
                
                // MARK: ---- ignores a revocation which hasn't taken effect yet
                it("ignores a revocation which hasn't taken effect yet") {
                    try LibSession.setAdminProProof(
                        in: createGroupOutput.groupState[.groupInfo]?.conf,
                        sessionId: "05\(TestConstants.publicKey)",
                        credential: TestProof.credential()
                    )
                    
                    let status: LibSession.GroupMemberLimit? = LibSession.groupMemberLimit(
                        info: createGroupOutput.groupState[.groupInfo]?.conf,
                        members: createGroupOutput.groupState[.groupMembers]?.conf,
                        inputs: TestProof.inputs(
                            revocations: [TestProof.revocation(tag: TestProof.tag, effectiveTimestampSeconds: 1234567950)]
                        )
                    )
                    
                    expect(status?.isPro).to(beTrue())
                    expect(status?.proUntilTimestampSeconds).to(equal(1234567949))
                }
                
                // MARK: ---- ignores a proof signed by a different backend
                it("ignores a proof signed by a different backend") {
                    try LibSession.setAdminProProof(
                        in: createGroupOutput.groupState[.groupInfo]?.conf,
                        sessionId: "05\(TestConstants.publicKey)",
                        credential: TestProof.credential(backend: TestProof.keyPair(seed: 9))
                    )
                    
                    let status: LibSession.GroupMemberLimit? = LibSession.groupMemberLimit(
                        info: createGroupOutput.groupState[.groupInfo]?.conf,
                        members: createGroupOutput.groupState[.groupMembers]?.conf,
                        inputs: TestProof.inputs()
                    )
                    
                    expect(status?.isPro).to(beFalse())
                }
                
                // MARK: ---- reads back the stored proof
                it("reads back the stored proof") {
                    let credential: LibSession.AdminProCredential = TestProof.credential()
                    try LibSession.setAdminProProof(
                        in: createGroupOutput.groupState[.groupInfo]?.conf,
                        sessionId: "05\(TestConstants.publicKey)",
                        credential: credential
                    )
                    
                    expect(
                        LibSession.storedAdminProProof(
                            in: createGroupOutput.groupState[.groupInfo]?.conf,
                            sessionId: "05\(TestConstants.publicKey)"
                        )
                    ).to(equal(credential.proof))
                }
            }
            
            // MARK: -- when checking whether members can be added
            context("when checking whether members can be added") {
                // MARK: ---- allows additions up to the limit
                it("allows additions up to the limit") {
                    let status: LibSession.GroupMemberLimit = LibSession.GroupMemberLimit(
                        count: 48,
                        limit: 50,
                        isPro: false,
                        proUntilTimestampSeconds: nil
                    )
                    
                    expect(status.canAdd(0)).to(beTrue())
                    expect(status.canAdd(2)).to(beTrue())
                    expect(status.canAdd(3)).to(beFalse())
                }
                
                // MARK: ---- refuses any addition to a group over its limit
                it("refuses any addition to a group over its limit") {
                    let status: LibSession.GroupMemberLimit = LibSession.GroupMemberLimit(
                        count: 127,
                        limit: 50,
                        isPro: false,
                        proUntilTimestampSeconds: nil
                    )
                    
                    expect(status.room).to(equal(0))
                    expect(status.canAdd(1)).to(beFalse())
                }
                
                // MARK: ---- refuses an addition which would take the group over its limit
                it("refuses an addition which would take the group over its limit") {
                    var change: ((LibSession.Config?) throws -> Void)?
                    try await mockLibSessionCache
                        .when { try $0.performAndPushChange(.any, for: .any, sessionId: .any, change: { _ in }) }
                        .then { args in change = (args[test: 3] as? (LibSession.Config?) throws -> Void) }
                        .thenReturn(())
                    
                    try await mockStorage.write { db in
                        try LibSession.addMembers(
                            db,
                            groupSessionId: createGroupOutput.groupSessionId,
                            members: (0..<100).map { index in ("05" + String(format: "%064x", index + 1), nil) },
                            allowAccessToHistoricMessages: false,
                            using: dependencies
                        )
                    }
                    
                    var thrownError: Error?
                    do { try change?(createGroupOutput.groupState[.groupMembers]) } catch { thrownError = error }
                    
                    expect(change).toNot(beNil())
                    expect(thrownError.map { "\($0)" }).to(equal("\(LibSessionError.groupMemberLimitReached)"))
                }
                
                // MARK: ---- allows an addition which fits the limit
                it("allows an addition which fits the limit") {
                    var change: ((LibSession.Config?) throws -> Void)?
                    try await mockLibSessionCache
                        .when { try $0.performAndPushChange(.any, for: .any, sessionId: .any, change: { _ in }) }
                        .then { args in change = (args[test: 3] as? (LibSession.Config?) throws -> Void) }
                        .thenReturn(())
                    
                    try await mockStorage.write { db in
                        try LibSession.addMembers(
                            db,
                            groupSessionId: createGroupOutput.groupSessionId,
                            members: (0..<99).map { index in ("05" + String(format: "%064x", index + 1), nil) },
                            allowAccessToHistoricMessages: false,
                            using: dependencies
                        )
                    }
                    
                    var thrownError: Error?
                    do { try change?(createGroupOutput.groupState[.groupMembers]) } catch { thrownError = error }
                    
                    expect(change).toNot(beNil())
                    expect(thrownError).to(beNil())
                }
                
                // MARK: ---- counts new ids and members marked for removal as newly counting
                it("counts new ids and members marked for removal as newly counting") {
                    let conf: UnsafeMutablePointer<config_object>? = createGroupOutput.groupState[.groupMembers]?.conf
                    let existingId: String = "05\(TestConstants.publicKey)"
                    let removedId: String = "05" + String(repeating: "1", count: 64)
                    let newId: String = "05" + String(repeating: "2", count: 64)
                    var cRemovedId: [CChar] = removedId.cString(using: .utf8)!
                    var member: config_group_member = config_group_member()
                    expect(groups_members_get_or_construct(conf, &member, &cRemovedId)).to(beTrue())
                    groups_members_set(conf, &member)
                    groups_members_set_removed(conf, &cRemovedId, false)
                    
                    expect(try LibSession.countOfNewlyCountingMembers(in: conf, memberIds: [existingId])).to(equal(0))
                    expect(try LibSession.countOfNewlyCountingMembers(in: conf, memberIds: [newId])).to(equal(1))
                    expect(try LibSession.countOfNewlyCountingMembers(in: conf, memberIds: [removedId])).to(equal(1))
                    expect(try LibSession.countOfNewlyCountingMembers(in: conf, memberIds: [existingId, removedId, newId]))
                        .to(equal(2))
                }
            }
            
            // MARK: -- when determining how full a group is
            context("when determining how full a group is") {
                // MARK: ---- is nearly full only in the last fifth of the limit
                it("is nearly full only in the last fifth of the limit") {
                    expect(LibSession.GroupMemberLimit.capacity(total: 40, limit: 50)).to(equal(.normal))
                    expect(LibSession.GroupMemberLimit.capacity(total: 41, limit: 50)).to(equal(.nearlyFull))
                    expect(LibSession.GroupMemberLimit.capacity(total: 49, limit: 50)).to(equal(.nearlyFull))
                    expect(LibSession.GroupMemberLimit.capacity(total: 80, limit: 100)).to(equal(.normal))
                    expect(LibSession.GroupMemberLimit.capacity(total: 81, limit: 100)).to(equal(.nearlyFull))
                    expect(LibSession.GroupMemberLimit.capacity(total: 240, limit: 300)).to(equal(.normal))
                    expect(LibSession.GroupMemberLimit.capacity(total: 241, limit: 300)).to(equal(.nearlyFull))
                }
                
                // MARK: ---- is full at or over the limit
                it("is full at or over the limit") {
                    expect(LibSession.GroupMemberLimit.capacity(total: 50, limit: 50)).to(equal(.full))
                    expect(LibSession.GroupMemberLimit.capacity(total: 127, limit: 50)).to(equal(.full))
                    expect(LibSession.GroupMemberLimit.capacity(total: 0, limit: 0)).to(equal(.full))
                }
            }
            
            // MARK: -- when determining what the add button does
            context("when determining what the add button does") {
                @TestState var status: LibSession.GroupMemberLimit! = LibSession.GroupMemberLimit(
                    count: 45,
                    limit: 50,
                    isPro: false,
                    proUntilTimestampSeconds: nil
                )
                
                // MARK: ---- does nothing when nothing is selected
                it("does nothing when nothing is selected") {
                    expect(status.addAction(selectedCount: 0, canRaiseLimit: true, renew: false)).to(equal(.nothingSelected))
                }
                
                // MARK: ---- adds a selection which fits
                it("adds a selection which fits") {
                    expect(status.addAction(selectedCount: 5, canRaiseLimit: true, renew: false)).to(equal(.add))
                }
                
                // MARK: ---- offers Pro when it would fit the selection
                it("offers Pro when it would fit the selection") {
                    expect(status.addAction(selectedCount: 6, canRaiseLimit: true, renew: false))
                        .to(equal(.upgrade(renew: false)))
                    expect(status.addAction(selectedCount: 255, canRaiseLimit: true, renew: true))
                        .to(equal(.upgrade(renew: true)))
                }
                
                // MARK: ---- states the overflow when Pro can't raise the limit
                it("states the overflow when Pro can't raise the limit") {
                    expect(status.addAction(selectedCount: 8, canRaiseLimit: false, renew: false))
                        .to(equal(.overLimit(over: 3, room: 5)))
                }
                
                // MARK: ---- states the overflow when even the Pro limit wouldn't fit the selection
                it("states the overflow when even the Pro limit wouldn't fit the selection") {
                    expect(status.addAction(selectedCount: 256, canRaiseLimit: true, renew: false))
                        .to(equal(.overLimit(over: 251, room: 5)))
                }
            }
            
            // MARK: -- when continuing an invite after the Pro purchase screen
            context("when continuing an invite after the Pro purchase screen") {
                @TestState var status: LibSession.GroupMemberLimit! = LibSession.GroupMemberLimit(
                    count: 50,
                    limit: 50,
                    isPro: false,
                    proUntilTimestampSeconds: nil
                )
                
                // MARK: ---- upgrades the group and then invites once the admin has a usable proof
                it("upgrades the group and then invites once the admin has a usable proof") {
                    expect(
                        status.inviteAfterPurchaseScreen(selectedCount: 9, proEnabled: true, hasUsableProof: true, planIsActive: true)
                    ).to(equal(.upgradeThenInvite))
                }
                
                // MARK: ---- keeps the selection while the admin's proof isn't usable yet
                it("keeps the selection while the admin's proof isn't usable yet") {
                    expect(
                        status.inviteAfterPurchaseScreen(selectedCount: 9, proEnabled: true, hasUsableProof: false, planIsActive: true)
                    ).to(equal(.proLoading))
                }
                
                // MARK: ---- does nothing when the admin didn't buy Session Pro
                it("does nothing when the admin didn't buy Session Pro") {
                    expect(
                        status.inviteAfterPurchaseScreen(selectedCount: 9, proEnabled: true, hasUsableProof: false, planIsActive: false)
                    ).to(beNil())
                }
                
                // MARK: ---- does nothing when even the Pro limit wouldn't fit the selection
                it("does nothing when even the Pro limit wouldn't fit the selection") {
                    expect(
                        status.inviteAfterPurchaseScreen(selectedCount: 251, proEnabled: true, hasUsableProof: true, planIsActive: true)
                    ).to(beNil())
                }
                
                // MARK: ---- does nothing while Session Pro is disabled
                it("does nothing while Session Pro is disabled") {
                    expect(
                        status.inviteAfterPurchaseScreen(selectedCount: 9, proEnabled: false, hasUsableProof: true, planIsActive: true)
                    ).to(beNil())
                }
                
                // MARK: ---- invites a selection which fits
                it("invites a selection which fits") {
                    let roomy: LibSession.GroupMemberLimit = LibSession.GroupMemberLimit(
                        count: 40,
                        limit: 50,
                        isPro: false,
                        proUntilTimestampSeconds: nil
                    )
                    
                    expect(
                        roomy.inviteAfterPurchaseScreen(selectedCount: 9, proEnabled: true, hasUsableProof: false, planIsActive: false)
                    ).to(equal(.invite))
                    expect(
                        roomy.inviteAfterPurchaseScreen(selectedCount: 0, proEnabled: true, hasUsableProof: true, planIsActive: true)
                    ).to(beNil())
                }
            }
            
            // MARK: -- when determining whether Pro would raise the limit
            context("when determining whether Pro would raise the limit") {
                @TestState var status: LibSession.GroupMemberLimit! = LibSession.GroupMemberLimit(
                    count: 50,
                    limit: 50,
                    isPro: false,
                    proUntilTimestampSeconds: nil
                )
                
                // MARK: ---- is true for an admin without an active plan
                it("is true for an admin without an active plan") {
                    expect(status.canRaiseLimit(isAdmin: true, proEnabled: true, planIsActive: false)).to(beTrue())
                }
                
                // MARK: ---- is false for a member who isn't an admin
                it("is false for a member who isn't an admin") {
                    expect(status.canRaiseLimit(isAdmin: false, proEnabled: true, planIsActive: false)).to(beFalse())
                }
                
                // MARK: ---- is false while Session Pro is disabled
                it("is false while Session Pro is disabled") {
                    expect(status.canRaiseLimit(isAdmin: true, proEnabled: false, planIsActive: false)).to(beFalse())
                }
                
                // MARK: ---- is false for an admin whose plan is active
                it("is false for an admin whose plan is active") {
                    expect(status.canRaiseLimit(isAdmin: true, proEnabled: true, planIsActive: true)).to(beFalse())
                }
                
                // MARK: ---- is false for a group already at the Pro limit
                it("is false for a group already at the Pro limit") {
                    let proStatus: LibSession.GroupMemberLimit = LibSession.GroupMemberLimit(
                        count: 300,
                        limit: 300,
                        isPro: true,
                        proUntilTimestampSeconds: 1234567990
                    )
                    
                    expect(proStatus.canRaiseLimit(isAdmin: true, proEnabled: true, planIsActive: false)).to(beFalse())
                }
            }
            
            // MARK: -- when creating a group
            context("when creating a group") {
                // MARK: ---- uses the pre-Pro limit while Session Pro is disabled
                it("uses the pre-Pro limit while Session Pro is disabled") {
                    let status: LibSession.GroupMemberLimit = .forNewGroup(
                        selectedCount: 60,
                        proEnabled: false,
                        hasUsableProof: true,
                        planIsActive: true
                    )
                    
                    expect(status.count).to(equal(1))
                    expect(status.limit).to(equal(100))
                    expect(status.isPro).to(beFalse())
                }
                
                // MARK: ---- uses the standard limit for a creator without Pro
                it("uses the standard limit for a creator without Pro") {
                    let status: LibSession.GroupMemberLimit = .forNewGroup(
                        selectedCount: 60,
                        proEnabled: true,
                        hasUsableProof: false,
                        planIsActive: false
                    )
                    
                    expect(status.limit).to(equal(50))
                    expect(status.isPro).to(beFalse())
                }
                
                // MARK: ---- only makes a Pro group once a Pro creator selects past the standard limit
                it("only makes a Pro group once a Pro creator selects past the standard limit") {
                    let fitting: LibSession.GroupMemberLimit = .forNewGroup(
                        selectedCount: 49,
                        proEnabled: true,
                        hasUsableProof: true,
                        planIsActive: true
                    )
                    let over: LibSession.GroupMemberLimit = .forNewGroup(
                        selectedCount: 50,
                        proEnabled: true,
                        hasUsableProof: true,
                        planIsActive: true
                    )
                    
                    expect(fitting.limit).to(equal(50))
                    expect(fitting.isPro).to(beFalse())
                    expect(over.limit).to(equal(300))
                    expect(over.isPro).to(beTrue())
                }
                
                // MARK: ---- shows a Pro creator the standard limit until their selection needs Pro
                it("shows a Pro creator the standard limit until their selection needs Pro") {
                    let limits: [Int] = [0, 1, 48, 49, 50, 299].map { selectedCount in
                        LibSession.GroupMemberLimit.forNewGroup(
                            selectedCount: selectedCount,
                            proEnabled: true,
                            hasUsableProof: true,
                            planIsActive: true
                        ).limit
                    }
                    let createPro: LibSession.GroupMemberLimit = .forNewGroup(
                        selectedCount: 50,
                        proEnabled: true,
                        hasUsableProof: true,
                        planIsActive: true
                    )
                    
                    expect(limits).to(equal([50, 50, 50, 50, 300, 300]))
                    expect(createPro.addAction(selectedCount: 50, canRaiseLimit: false, renew: false)).to(equal(.add))
                }
                
                // MARK: ---- shows a Pro creator the hint until their selection needs Pro
                it("shows a Pro creator the hint until their selection needs Pro") {
                    let notes: [LibSession.GroupMemberLimit.NewGroupProNote?] = [0, 1, 30, 49].map { selectedCount in
                        LibSession.GroupMemberLimit.noteForNewGroup(
                            selectedCount: selectedCount,
                            proEnabled: true,
                            hasUsableProof: true,
                            planIsActive: true
                        )
                    }
                    
                    expect(notes).to(equal([LibSession.GroupMemberLimit.NewGroupProNote?](repeating: .hint(limit: 50), count: 4)))
                }
                
                // MARK: ---- shows a Pro creator the visibility line once their selection needs Pro
                it("shows a Pro creator the visibility line once their selection needs Pro") {
                    let notes: [LibSession.GroupMemberLimit.NewGroupProNote?] = [50, 150, 299].map { selectedCount in
                        LibSession.GroupMemberLimit.noteForNewGroup(
                            selectedCount: selectedCount,
                            proEnabled: true,
                            hasUsableProof: true,
                            planIsActive: true
                        )
                    }
                    
                    expect(notes).to(equal([LibSession.GroupMemberLimit.NewGroupProNote?](repeating: .visibility, count: 3)))
                }
                
                // MARK: ---- shows a Pro creator no note once their selection is over the Pro limit
                it("shows a Pro creator no note once their selection is over the Pro limit") {
                    expect(
                        LibSession.GroupMemberLimit.noteForNewGroup(
                            selectedCount: 300,
                            proEnabled: true,
                            hasUsableProof: true,
                            planIsActive: true
                        )
                    ).to(beNil())
                }
                
                // MARK: ---- shows a creator without Pro no note
                it("shows a creator without Pro no note") {
                    let notes: [LibSession.GroupMemberLimit.NewGroupProNote?] = [0, 30, 49, 50, 60].map { selectedCount in
                        LibSession.GroupMemberLimit.noteForNewGroup(
                            selectedCount: selectedCount,
                            proEnabled: true,
                            hasUsableProof: false,
                            planIsActive: false
                        )
                    }
                    
                    expect(notes.compactMap { $0 }).to(beEmpty())
                }
                
                // MARK: ---- shows no note while Session Pro is disabled
                it("shows no note while Session Pro is disabled") {
                    let notes: [LibSession.GroupMemberLimit.NewGroupProNote?] = [0, 30, 60].map { selectedCount in
                        LibSession.GroupMemberLimit.noteForNewGroup(
                            selectedCount: selectedCount,
                            proEnabled: false,
                            hasUsableProof: true,
                            planIsActive: true
                        )
                    }
                    
                    expect(notes.compactMap { $0 }).to(beEmpty())
                }
                
                // MARK: ---- makes a Pro group for a creator whose plan is active while their proof loads
                it("makes a Pro group for a creator whose plan is active while their proof loads") {
                    let fitting: LibSession.GroupMemberLimit = .forNewGroup(
                        selectedCount: 49,
                        proEnabled: true,
                        hasUsableProof: false,
                        planIsActive: true
                    )
                    let over: LibSession.GroupMemberLimit = .forNewGroup(
                        selectedCount: 50,
                        proEnabled: true,
                        hasUsableProof: false,
                        planIsActive: true
                    )
                    
                    expect(fitting.limit).to(equal(50))
                    expect(fitting.isPro).to(beFalse())
                    expect(over.limit).to(equal(300))
                    expect(over.isPro).to(beTrue())
                    expect(over.addAction(selectedCount: 50, canRaiseLimit: false, renew: false)).to(equal(.add))
                }
                
                // MARK: ---- makes a Pro group for a creator with a usable proof whose plan doesn't read active
                it("makes a Pro group for a creator with a usable proof whose plan doesn't read active") {
                    let status: LibSession.GroupMemberLimit = .forNewGroup(
                        selectedCount: 50,
                        proEnabled: true,
                        hasUsableProof: true,
                        planIsActive: false
                    )
                    
                    expect(status.limit).to(equal(300))
                    expect(status.isPro).to(beTrue())
                }
                
                // MARK: ---- shows a creator whose plan is active while their proof loads the hint until their selection needs Pro
                it("shows a creator whose plan is active while their proof loads the hint until their selection needs Pro") {
                    let notes: [LibSession.GroupMemberLimit.NewGroupProNote?] = [0, 1, 30, 49].map { selectedCount in
                        LibSession.GroupMemberLimit.noteForNewGroup(
                            selectedCount: selectedCount,
                            proEnabled: true,
                            hasUsableProof: false,
                            planIsActive: true
                        )
                    }
                    
                    expect(notes).to(equal([LibSession.GroupMemberLimit.NewGroupProNote?](repeating: .hint(limit: 50), count: 4)))
                }
                
                // MARK: ---- shows a creator whose plan is active while their proof loads the visibility line once their selection needs Pro
                it("shows a creator whose plan is active while their proof loads the visibility line once their selection needs Pro") {
                    let notes: [LibSession.GroupMemberLimit.NewGroupProNote?] = [50, 150, 299, 300].map { selectedCount in
                        LibSession.GroupMemberLimit.noteForNewGroup(
                            selectedCount: selectedCount,
                            proEnabled: true,
                            hasUsableProof: false,
                            planIsActive: true
                        )
                    }
                    
                    expect(notes).to(equal([.visibility, .visibility, .visibility, nil]))
                }
                
                // MARK: ---- shows a creator with a usable proof whose plan doesn't read active the same notes
                it("shows a creator with a usable proof whose plan doesn't read active the same notes") {
                    let notes: [LibSession.GroupMemberLimit.NewGroupProNote?] = [30, 50].map { selectedCount in
                        LibSession.GroupMemberLimit.noteForNewGroup(
                            selectedCount: selectedCount,
                            proEnabled: true,
                            hasUsableProof: true,
                            planIsActive: false
                        )
                    }
                    
                    expect(notes).to(equal([.hint(limit: 50), .visibility]))
                }
                
                // MARK: ---- shows a creator whose plan is active no note while Session Pro is disabled
                it("shows a creator whose plan is active no note while Session Pro is disabled") {
                    let notes: [LibSession.GroupMemberLimit.NewGroupProNote?] = [0, 30, 60].map { selectedCount in
                        LibSession.GroupMemberLimit.noteForNewGroup(
                            selectedCount: selectedCount,
                            proEnabled: false,
                            hasUsableProof: false,
                            planIsActive: true
                        )
                    }
                    
                    expect(notes.compactMap { $0 }).to(beEmpty())
                }
                
                // MARK: ---- refuses more members than the limit allows
                it("refuses more members than the limit allows") {
                    await expect {
                        try await mockStorage.write { db in
                            _ = try LibSession.createGroup(
                                db,
                                name: "TestGroup",
                                description: nil,
                                displayPictureUrl: nil,
                                displayPictureEncryptionKey: nil,
                                members: (0..<100).map { index in
                                    ("05" + String(format: "%064x", index + 1), nil)
                                },
                                using: dependencies
                            )
                        }
                    }.to(throwError { error in
                        expect("\(error)").to(equal("\(LibSessionError.groupMemberLimitReached)"))
                    })
                }
                
                // MARK: ---- allows members up to the limit
                it("allows members up to the limit") {
                    let output: LibSession.CreatedGroupInfo? = try await mockStorage.write { db in
                        try LibSession.createGroup(
                            db,
                            name: "TestGroup",
                            description: nil,
                            displayPictureUrl: nil,
                            displayPictureEncryptionKey: nil,
                            members: (0..<99).map { index in
                                ("05" + String(format: "%064x", index + 1), nil)
                            },
                            using: dependencies
                        )
                    }
                    
                    expect(output?.members.count).to(equal(100))
                }
                
                // MARK: ---- stores the creator's proof when given one
                it("stores the creator's proof when given one") {
                    let credential: LibSession.AdminProCredential = TestProof.credential()
                    let output: LibSession.CreatedGroupInfo? = try await mockStorage.write { db in
                        try LibSession.createGroup(
                            db,
                            name: "TestGroup",
                            description: nil,
                            displayPictureUrl: nil,
                            displayPictureEncryptionKey: nil,
                            members: [("05" + String(repeating: "1", count: 64), nil)],
                            adminProCredential: credential,
                            using: dependencies
                        )
                    }
                    
                    expect(
                        LibSession.storedAdminProProof(
                            in: output?.groupState[.groupInfo]?.conf,
                            sessionId: "05\(TestConstants.publicKey)"
                        )
                    ).to(equal(credential.proof))
                }
            }
            
            // MARK: -- when refreshing an admin's proof
            context("when refreshing an admin's proof") {
                @TestState var oldCredential: LibSession.AdminProCredential! = TestProof.credential()
                @TestState var newCredential: LibSession.AdminProCredential! = TestProof.credential(expiry: 1234569990)
                
                func storeOwnProof(_ credential: LibSession.AdminProCredential) throws {
                    try LibSession.setAdminProProof(
                        in: createGroupOutput.groupState[.groupInfo]?.conf,
                        sessionId: "05\(TestConstants.publicKey)",
                        credential: credential
                    )
                }
                
                func updates(
                    credential: LibSession.AdminProCredential?,
                    planReadsActive: Bool = false,
                    planIsInGracePeriod: Bool = false,
                    inputs: LibSession.GroupMemberLimit.Inputs = TestProof.inputs()
                ) -> [SessionId: LibSession.AdminProProofUpdate] {
                    return LibSession.adminProProofUpdates(
                        groupSessionIds: [createGroupOutput.groupSessionId],
                        credential: credential,
                        planReadsActive: planReadsActive,
                        planIsInGracePeriod: planIsInGracePeriod,
                        inputs: inputs,
                        using: dependencies
                    )
                }
                
                beforeEach {
                    try await mockLibSessionCache.when { $0.isAdmin(groupSessionId: .any) }.thenReturn(true)
                }
                
                // MARK: ---- never adds a proof the admin hasn't stored
                it("never adds a proof the admin hasn't stored") {
                    expect(updates(credential: newCredential)).to(beEmpty())
                    expect(updates(credential: nil)).to(beEmpty())
                }
                
                // MARK: ---- does nothing when the stored proof is current
                it("does nothing when the stored proof is current") {
                    try storeOwnProof(newCredential)
                    
                    expect(updates(credential: newCredential)).to(beEmpty())
                }
                
                // MARK: ---- replaces a stored proof with a renewed one
                it("replaces a stored proof with a renewed one") {
                    try storeOwnProof(oldCredential)
                    
                    expect(updates(credential: newCredential))
                        .to(equal([createGroupOutput.groupSessionId: .write(newCredential)]))
                }
                
                // MARK: ---- replaces an expired proof with a renewed one rather than erasing it
                it("replaces an expired proof with a renewed one rather than erasing it") {
                    try storeOwnProof(oldCredential)
                    
                    expect(updates(credential: newCredential, inputs: TestProof.inputs(now: Int64(TestProof.expiry + 1))))
                        .to(equal([createGroupOutput.groupSessionId: .write(newCredential)]))
                }
                
                // MARK: ---- doesn't replace a valid proof with one which expires no later
                it("doesn't replace a valid proof with one which expires no later") {
                    try storeOwnProof(newCredential)
                    
                    expect(updates(credential: oldCredential)).to(beEmpty())
                }
                
                // MARK: ---- erases an expired proof when there is none to replace it
                it("erases an expired proof when there is none to replace it") {
                    try storeOwnProof(oldCredential)
                    
                    expect(updates(credential: nil, inputs: TestProof.inputs(now: Int64(TestProof.expiry + 1))))
                        .to(equal([createGroupOutput.groupSessionId: .erase]))
                }
                
                // MARK: ---- erases a revoked proof when there is none to replace it
                it("erases a revoked proof when there is none to replace it") {
                    try storeOwnProof(oldCredential)
                    
                    expect(
                        updates(
                            credential: nil,
                            inputs: TestProof.inputs(
                                revocations: [TestProof.revocation(tag: TestProof.tag, effectiveTimestampSeconds: 1234567890)]
                            )
                        )
                    ).to(equal([createGroupOutput.groupSessionId: .erase]))
                }
                
                // MARK: ---- keeps a lapsed proof while the user's plan reads active
                it("keeps a lapsed proof while the user's plan reads active") {
                    try storeOwnProof(oldCredential)
                    
                    expect(
                        updates(
                            credential: nil,
                            planReadsActive: true,
                            inputs: TestProof.inputs(now: Int64(TestProof.expiry + 1))
                        )
                    ).to(beEmpty())
                }
                
                // MARK: ---- keeps an expired proof while the user's plan is in its grace period
                it("keeps an expired proof while the user's plan is in its grace period") {
                    try storeOwnProof(oldCredential)
                    
                    let planExpiry: UInt64 = (TestProof.expiry + 10)
                    let now: Int64 = Int64(planExpiry + 1)
                    let planIsInGracePeriod: Bool = LibSession.proPlanIsInGracePeriod(
                        accessExpirySeconds: planExpiry,
                        gracePeriodSeconds: (3 * 24 * 60 * 60),
                        nowSeconds: now
                    )
                    
                    expect(planIsInGracePeriod).to(beTrue())
                    expect(
                        updates(
                            credential: nil,
                            planIsInGracePeriod: planIsInGracePeriod,
                            inputs: TestProof.inputs(now: now)
                        )
                    ).to(beEmpty())
                }
                
                // MARK: ---- erases an expired proof once the user's grace period is over
                it("erases an expired proof once the user's grace period is over") {
                    try storeOwnProof(oldCredential)
                    
                    let planExpiry: UInt64 = (TestProof.expiry + 10)
                    let gracePeriod: UInt64 = (3 * 24 * 60 * 60)
                    let now: Int64 = Int64(planExpiry + gracePeriod)
                    let planIsInGracePeriod: Bool = LibSession.proPlanIsInGracePeriod(
                        accessExpirySeconds: planExpiry,
                        gracePeriodSeconds: gracePeriod,
                        nowSeconds: now
                    )
                    
                    expect(planIsInGracePeriod).to(beFalse())
                    expect(
                        updates(
                            credential: nil,
                            planIsInGracePeriod: planIsInGracePeriod,
                            inputs: TestProof.inputs(now: now)
                        )
                    ).to(equal([createGroupOutput.groupSessionId: .erase]))
                }
                
                // MARK: ---- has no grace period before the plan's expiry or without one
                it("has no grace period before the plan's expiry or without one") {
                    let planExpiry: UInt64 = (TestProof.expiry + 10)
                    
                    expect(
                        LibSession.proPlanIsInGracePeriod(
                            accessExpirySeconds: planExpiry,
                            gracePeriodSeconds: 60,
                            nowSeconds: Int64(planExpiry - 1)
                        )
                    ).to(beFalse())
                    expect(
                        LibSession.proPlanIsInGracePeriod(
                            accessExpirySeconds: planExpiry,
                            gracePeriodSeconds: 0,
                            nowSeconds: Int64(planExpiry)
                        )
                    ).to(beFalse())
                    expect(
                        LibSession.proPlanIsInGracePeriod(
                            accessExpirySeconds: 0,
                            gracePeriodSeconds: 60,
                            nowSeconds: 30
                        )
                    ).to(beFalse())
                }
                
                // MARK: ---- keeps a valid proof when the user has none
                it("keeps a valid proof when the user has none") {
                    try storeOwnProof(oldCredential)
                    
                    expect(updates(credential: nil)).to(beEmpty())
                }
                
                // MARK: ---- skips groups where the user isn't an admin
                it("skips groups where the user isn't an admin") {
                    try await mockLibSessionCache.when { $0.isAdmin(groupSessionId: .any) }.thenReturn(false)
                    try storeOwnProof(oldCredential)
                    
                    expect(updates(credential: newCredential)).to(beEmpty())
                    expect(updates(credential: nil, inputs: TestProof.inputs(now: Int64(TestProof.expiry + 1))))
                        .to(beEmpty())
                }
                
                // MARK: ---- erases the entry when applying an erase
                it("erases the entry when applying an erase") {
                    try storeOwnProof(oldCredential)
                    
                    try await mockStorage.write { db in
                        LibSession.applyAdminProProofUpdates(
                            db,
                            updates: [createGroupOutput.groupSessionId: .erase],
                            using: dependencies
                        )
                    }
                    
                    expect(
                        LibSession.storedAdminProProof(
                            in: createGroupOutput.groupState[.groupInfo]?.conf,
                            sessionId: "05\(TestConstants.publicKey)"
                        )
                    ).to(beNil())
                }
                
                // MARK: ---- stores the new proof when applying a write
                it("stores the new proof when applying a write") {
                    try storeOwnProof(oldCredential)
                    
                    try await mockStorage.write { db in
                        LibSession.applyAdminProProofUpdates(
                            db,
                            updates: [createGroupOutput.groupSessionId: .write(newCredential)],
                            using: dependencies
                        )
                    }
                    
                    expect(
                        LibSession.storedAdminProProof(
                            in: createGroupOutput.groupState[.groupInfo]?.conf,
                            sessionId: "05\(TestConstants.publicKey)"
                        )
                    ).to(equal(newCredential.proof))
                }
            }
            
            // MARK: -- when counting the groups the user has upgraded
            context("when counting the groups the user has upgraded") {
                beforeEach {
                    try await mockLibSessionCache.when { $0.isAdmin(groupSessionId: .any) }.thenReturn(true)
                    try LibSession.setAdminProProof(
                        in: createGroupOutput.groupState[.groupInfo]?.conf,
                        sessionId: "05\(TestConstants.publicKey)",
                        credential: TestProof.credential()
                    )
                }
                
                // MARK: ---- counts a group holding the user's valid proof
                it("counts a group holding the user's valid proof") {
                    expect(
                        LibSession.numberOfGroupsUpgradedByCurrentUser(
                            groupSessionIds: [createGroupOutput.groupSessionId],
                            inputs: TestProof.inputs(),
                            using: dependencies
                        )
                    ).to(equal(1))
                }
                
                // MARK: ---- doesn't count a group once the user's proof has expired
                it("doesn't count a group once the user's proof has expired") {
                    expect(
                        LibSession.numberOfGroupsUpgradedByCurrentUser(
                            groupSessionIds: [createGroupOutput.groupSessionId],
                            inputs: TestProof.inputs(now: Int64(TestProof.expiry + 1)),
                            using: dependencies
                        )
                    ).to(equal(0))
                }
                
                // MARK: ---- doesn't count a group once the user's proof has been revoked
                it("doesn't count a group once the user's proof has been revoked") {
                    expect(
                        LibSession.numberOfGroupsUpgradedByCurrentUser(
                            groupSessionIds: [createGroupOutput.groupSessionId],
                            inputs: TestProof.inputs(
                                revocations: [TestProof.revocation(tag: TestProof.tag, effectiveTimestampSeconds: 1234567890)]
                            ),
                            using: dependencies
                        )
                    ).to(equal(0))
                }
                
                // MARK: ---- doesn't count a proof signed by a different backend
                it("doesn't count a proof signed by a different backend") {
                    try LibSession.setAdminProProof(
                        in: createGroupOutput.groupState[.groupInfo]?.conf,
                        sessionId: "05\(TestConstants.publicKey)",
                        credential: TestProof.credential(backend: TestProof.keyPair(seed: 9))
                    )
                    
                    expect(
                        LibSession.numberOfGroupsUpgradedByCurrentUser(
                            groupSessionIds: [createGroupOutput.groupSessionId],
                            inputs: TestProof.inputs(),
                            using: dependencies
                        )
                    ).to(equal(0))
                }
                
                // MARK: ---- doesn't count a group the user is no longer an admin of
                it("doesn't count a group the user is no longer an admin of") {
                    try await mockLibSessionCache.when { $0.isAdmin(groupSessionId: .any) }.thenReturn(false)
                    
                    expect(
                        LibSession.numberOfGroupsUpgradedByCurrentUser(
                            groupSessionIds: [createGroupOutput.groupSessionId],
                            inputs: TestProof.inputs(),
                            using: dependencies
                        )
                    ).to(equal(0))
                }
                
                // MARK: ---- counts nothing while Session Pro is disabled
                it("counts nothing while Session Pro is disabled") {
                    expect(
                        LibSession.numberOfGroupsUpgradedByCurrentUser(
                            groupSessionIds: [createGroupOutput.groupSessionId],
                            inputs: TestProof.inputs(proEnabled: false),
                            using: dependencies
                        )
                    ).to(equal(0))
                }
            }
            
            // MARK: -- when removing the user's proof from a group
            context("when removing the user's proof from a group") {
                // MARK: ---- erases the user's entry
                it("erases the user's entry") {
                    try LibSession.setAdminProProof(
                        in: createGroupOutput.groupState[.groupInfo]?.conf,
                        sessionId: "05\(TestConstants.publicKey)",
                        credential: TestProof.credential()
                    )
                    
                    let didErase: Bool = try await mockStorage.write { db in
                        try LibSession.eraseOwnAdminProProof(
                            db,
                            groupSessionId: createGroupOutput.groupSessionId,
                            in: mockLibSessionCache,
                            userSessionId: SessionId(.standard, hex: TestConstants.publicKey)
                        )
                    }
                    
                    expect(didErase).to(beTrue())
                    expect(
                        LibSession.storedAdminProProof(
                            in: createGroupOutput.groupState[.groupInfo]?.conf,
                            sessionId: "05\(TestConstants.publicKey)"
                        )
                    ).to(beNil())
                }
                
                // MARK: ---- does nothing when the user has no entry
                it("does nothing when the user has no entry") {
                    let didErase: Bool = try await mockStorage.write { db in
                        try LibSession.eraseOwnAdminProProof(
                            db,
                            groupSessionId: createGroupOutput.groupSessionId,
                            in: mockLibSessionCache,
                            userSessionId: SessionId(.standard, hex: TestConstants.publicKey)
                        )
                    }
                    
                    expect(didErase).to(beFalse())
                }
            }
        }
    }
}

// MARK: - Convenience

private extension LibSession.Config {
    var conf: UnsafeMutablePointer<config_object>? {
        switch self {
            case .userProfile(let conf), .contacts(let conf),
                .convoInfoVolatile(let conf), .userGroups(let conf),
                .groupInfo(let conf), .groupMembers(let conf):
                return conf
            default: return nil
        }
    }
}

// MARK: - TestProof

/// Builds Session Pro proofs signed by a test backend key, which is passed to libSession in place of the real one
private enum TestProof {
    static let tag: [UInt8] = [UInt8](repeating: 3, count: 32)
    static let expiry: UInt64 = 1234567990
    static let backend: KeyPair = keyPair(seed: 1)
    static let rotating: KeyPair = keyPair(seed: 2)
    
    static func keyPair(seed: UInt8) -> KeyPair {
        var seedBytes: [UInt8] = [UInt8](repeating: seed, count: 32)
        var publicKey: [UInt8] = [UInt8](repeating: 0, count: 32)
        var secretKey: [UInt8] = [UInt8](repeating: 0, count: 64)
        _ = session_ed25519_key_pair_seed(&seedBytes, &publicKey, &secretKey)
        
        return KeyPair(publicKey: publicKey, secretKey: secretKey)
    }
    
    static func credential(
        backend: KeyPair = TestProof.backend,
        expiry: UInt64 = TestProof.expiry
    ) -> LibSession.AdminProCredential {
        /// The message the backend signs, as libSession builds it to verify a proof
        var message: [UInt8] = Array("ProProof_v0_____".utf8) + tag + rotating.publicKey + Array("\(expiry)".utf8)
        var secretKey: [UInt8] = backend.secretKey
        var signature: [UInt8] = [UInt8](repeating: 0, count: 64)
        _ = session_ed25519_sign(&secretKey, &message, message.count, &signature)
        
        return LibSession.AdminProCredential(
            proof: Network.SessionPro.ProProof(
                revocationTag: tag,
                rotatingPubkey: rotating.publicKey,
                expiryUnixTimestampSeconds: expiry,
                signature: signature
            ),
            rotatingKeyPair: rotating
        )!
    }
    
    static func inputs(
        proEnabled: Bool = true,
        now: Int64 = 1234567890,
        revocations: [RevocationItem] = []
    ) -> LibSession.GroupMemberLimit.Inputs {
        return LibSession.GroupMemberLimit.Inputs(
            proEnabled: proEnabled,
            nowTimestampSeconds: now,
            revocations: revocations,
            backendPubkey: backend.publicKey
        )
    }
    
    static func revocation(tag: [UInt8], effectiveTimestampSeconds: Int64) -> RevocationItem {
        return tag.withUnsafeBufferPointer { buffer in
            RevocationItem(
                session_pro_backend_pro_revocation_item(
                    revocation_tag: buffer.baseAddress,
                    effective_ts: effectiveTimestampSeconds
                )
            )
        }
    }
}

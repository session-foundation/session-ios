// Copyright © 2023 Rangeproof Pty Ltd. All rights reserved.

import UIKit
import GRDB
import SessionUIKit
import SessionNetworkingKit
import SessionUtil
import SessionUtilitiesKit

// MARK: - Group Domains

public extension LibSession.Crypto.Domain {
    static var kickedMessage: LibSession.Crypto.Domain = "SessionGroupKickedMessage"   // stringlint:ignore
}

// MARK: - Convenience

internal extension LibSessionCacheType {
    @discardableResult func createAndLoadGroupState(
        groupSessionId: SessionId,
        userED25519SecretKey: [UInt8],
        groupIdentityPrivateKey: Data?
    ) throws -> [ConfigDump.Variant: LibSession.Config] {
        let groupState: [ConfigDump.Variant: LibSession.Config] = try LibSession.createGroupState(
            groupSessionId: groupSessionId,
            userED25519SecretKey: userED25519SecretKey,
            groupIdentityPrivateKey: groupIdentityPrivateKey
        )
        
        guard groupState[.groupKeys] != nil && groupState[.groupInfo] != nil && groupState[.groupMembers] != nil else {
            Log.error(.libSession, "Group config objects were null")
            throw LibSessionError.unableToCreateConfigObject(groupSessionId.hexString)
        }
        
        groupState.forEach { variant, config in
            setConfig(for: variant, sessionId: groupSessionId, to: config)
        }
        
        return groupState
    }
}

internal extension LibSession {
    typealias CreatedGroupInfo = (
        groupSessionId: SessionId,
        identityKeyPair: KeyPair,
        groupState: [ConfigDump.Variant: Config],
        group: ClosedGroup,
        members: [GroupMember]
    )
    
    static func createGroup(
        _ db: ObservingDatabase,
        name: String,
        description: String?,
        displayPictureUrl: String?,
        displayPictureEncryptionKey: Data?,
        members: [(id: String, profile: Profile?)],
        adminProCredential: AdminProCredential? = nil,
        using dependencies: Dependencies
    ) throws -> CreatedGroupInfo {
        guard
            let groupIdentityKeyPair: KeyPair = dependencies[singleton: .crypto].generate(.ed25519KeyPair()),
            !dependencies[cache: .general].ed25519SecretKey.isEmpty
        else { throw CryptoError.missingUserSecretKey }
        
        // Prep the relevant details (reduce the members to ensure we don't accidentally insert duplicates)
        let groupSessionId: SessionId = SessionId(.group, publicKey: groupIdentityKeyPair.publicKey)
        let creationTimestamp: TimeInterval = TimeInterval(dependencies.networkOffsetTimestampMs() / 1000)
        let userSessionId: SessionId = dependencies[cache: .general].sessionId
        let currentUserProfile: Profile = dependencies.mutate(cache: .libSession) { $0.profile }
        
        // Create the new config objects
        let groupState: [ConfigDump.Variant: Config] = try createGroupState(
            groupSessionId: groupSessionId,
            userED25519SecretKey: dependencies[cache: .general].ed25519SecretKey,
            groupIdentityPrivateKey: Data(groupIdentityKeyPair.secretKey)
        )
        
        // Extract the conf objects from the state to load in the initial data
        guard case .groupKeys(let groupKeysConf, let groupInfoConf, let groupMembersConf) = groupState[.groupKeys] else {
            Log.error(.libSession, "Group config objects were null")
            throw LibSessionError.unableToCreateConfigObject(groupSessionId.hexString)
        }
        
        // Set the initial values in the confs
        var cName: [CChar] = try name.cString(using: .utf8) ?? { throw LibSessionError.invalidCConversion }()
        groups_info_set_name(groupInfoConf, &cName)
        groups_info_set_created(groupInfoConf, Int64(floor(creationTimestamp)))
        
        if let groupDescription: String = description {
            var cDesc: [CChar] = try groupDescription.cString(using: .utf8) ?? { throw LibSessionError.invalidCConversion }()
            groups_info_set_description(groupInfoConf, &cDesc)
        }
        
        if
            let displayPictureUrl: String = displayPictureUrl,
            let displayPictureEncryptionKey: Data = displayPictureEncryptionKey
        {
            var displayPic: user_profile_pic = user_profile_pic()
            displayPic.set(\.url, to: displayPictureUrl)
            displayPic.set(\.key, to: displayPictureEncryptionKey)
            groups_info_set_pic(groupInfoConf, displayPic)
        }
        
        // Throw if there was an error setting up the group info
        try LibSessionError.throwIfNeeded(groupInfoConf)
        
        // Load in the initial admin & members
        struct MemberInfo: Hashable {
            let id: String
            let isAdmin: Bool
            let profile: Profile?
        }
        
        func addMember(_ memberInfo: MemberInfo) throws {
            var member: config_group_member = config_group_member()
            member.set(\.session_id, to: memberInfo.id)
            member.set(\.name, to: (memberInfo.profile?.name ?? ""))
            member.set(\.admin, to: memberInfo.isAdmin)
            member.set(\.invited, to: (memberInfo.isAdmin ? 0 : 1))  // Admins can't be in the invited state
            
            if
                let picUrl: String = memberInfo.profile?.displayPictureUrl,
                let picKey: Data = memberInfo.profile?.displayPictureEncryptionKey,
                !picUrl.isEmpty,
                picKey.count == DisplayPictureManager.encryptionKeySize
            {
                member.set(\.profile_pic.url, to: picUrl)
                member.set(\.profile_pic.key, to: picKey)
            }
            
            groups_members_set(groupMembersConf, &member)
            try LibSessionError.throwIfNeeded(groupMembersConf)
        }
        
        let otherMembers: Set<MemberInfo> = members
            .filter { $0.id != userSessionId.hexString }
            .map { id, profile in MemberInfo(id: id, isAdmin: false, profile: profile) }
            .asSet()
        
        /// The creator is added and their proof stored before anyone else, because a proof only counts once its owner is an admin
        /// of the group, and the limit has to be checked before the other members are added
        try addMember(MemberInfo(id: userSessionId.hexString, isAdmin: true, profile: currentUserProfile))
        
        if let credential: AdminProCredential = adminProCredential {
            try setAdminProProof(in: groupInfoConf, sessionId: userSessionId.hexString, credential: credential)
        }
        
        guard
            let status: GroupMemberLimit = groupMemberLimit(
                info: groupInfoConf,
                members: groupMembersConf,
                inputs: GroupMemberLimit.Inputs(using: dependencies)
            ),
            status.canAdd(otherMembers.count)
        else { throw LibSessionError.groupMemberLimitReached }
        
        try otherMembers.forEach { try addMember($0) }
        

        // Now that the members have been loaded we need to trigger the initial key generation for the group
        var pushResult: UnsafePointer<UInt8>? = nil
        var pushResultLen: Int = 0
        guard groups_keys_rekey(groupKeysConf, groupInfoConf, groupMembersConf, &pushResult, &pushResultLen) else {
            throw LibSessionError.failedToRekeyGroup
        }
        
        // Now that everything has been populated correctly we can load the state into memory
        dependencies.mutate(cache: .libSession) { cache in
            groupState.forEach { variant, config in
                cache.setConfig(for: variant, sessionId: groupSessionId, to: config)
            }
        }
        
        return (
            groupSessionId,
            groupIdentityKeyPair,
            groupState,
            ClosedGroup(
                threadId: groupSessionId.hexString,
                name: name,
                formationTimestamp: creationTimestamp,
                displayPictureUrl: displayPictureUrl,
                displayPictureEncryptionKey: displayPictureEncryptionKey,
                shouldPoll: true,
                groupIdentityPrivateKey: Data(groupIdentityKeyPair.secretKey),
                invited: false
            ),
            members
                .filter { $0.id != userSessionId.hexString }
                .map { memberId, info -> GroupMember in
                    GroupMember(
                        groupId: groupSessionId.hexString,
                        profileId: memberId,
                        role: .standard,
                        roleStatus: .pending,
                        isHidden: false
                    )
                }
                .appending(
                    GroupMember(
                        groupId: groupSessionId.hexString,
                        profileId: userSessionId.hexString,
                        role: .admin,
                        roleStatus: .accepted,
                        isHidden: false
                    )
                )
        )
    }
    
    static func createGroupState(
        groupSessionId: SessionId,
        userED25519SecretKey: [UInt8],
        groupIdentityPrivateKey: Data?
    ) throws -> [ConfigDump.Variant: LibSession.Config] {
        guard userED25519SecretKey.count >= 32 else { throw CryptoError.missingUserSecretKey }
        
        var secretKey: [UInt8] = userED25519SecretKey
        var groupIdentityPublicKey: [UInt8] = groupSessionId.publicKey
        
        // Create the new config objects
        var groupKeysConf: UnsafeMutablePointer<config_group_keys>? = nil
        var groupInfoConf: UnsafeMutablePointer<config_object>? = nil
        var groupMembersConf: UnsafeMutablePointer<config_object>? = nil
        var error: [CChar] = [CChar](repeating: 0, count: 256)
        
        // It looks like C doesn't deal will passing pointers to null variables well so we need
        // to explicitly pass 'nil' for the admin key in this case
        switch groupIdentityPrivateKey {
            case .some(let privateKeyData):
                var groupIdentityPrivateKey: [UInt8] = Array(privateKeyData)
                
                try groups_info_init(
                    &groupInfoConf,
                    &groupIdentityPublicKey,
                    &groupIdentityPrivateKey,
                    nil,
                    0,
                    &error
                ).orThrow(error: error, groupSessionId: groupSessionId)
                try groups_members_init(
                    &groupMembersConf,
                    &groupIdentityPublicKey,
                    &groupIdentityPrivateKey,
                    nil,
                    0,
                    &error
                ).orThrow(error: error, groupSessionId: groupSessionId)
                
                try groups_keys_init(
                    &groupKeysConf,
                    &secretKey,
                    &groupIdentityPublicKey,
                    &groupIdentityPrivateKey,
                    groupInfoConf,
                    groupMembersConf,
                    nil,
                    0,
                    &error
                ).orThrow(error: error, groupSessionId: groupSessionId)
                
            case .none:
                try groups_info_init(
                    &groupInfoConf,
                    &groupIdentityPublicKey,
                    nil,
                    nil,
                    0,
                    &error
                ).orThrow(error: error, groupSessionId: groupSessionId)
                try groups_members_init(
                    &groupMembersConf,
                    &groupIdentityPublicKey,
                    nil,
                    nil,
                    0,
                    &error
                ).orThrow(error: error, groupSessionId: groupSessionId)
                
                try groups_keys_init(
                    &groupKeysConf,
                    &secretKey,
                    &groupIdentityPublicKey,
                    nil,
                    groupInfoConf,
                    groupMembersConf,
                    nil,
                    0,
                    &error
                ).orThrow(error: error, groupSessionId: groupSessionId)
        }
        
        guard
            let keysConf: UnsafeMutablePointer<config_group_keys> = groupKeysConf,
            let infoConf: UnsafeMutablePointer<config_object> = groupInfoConf,
            let membersConf: UnsafeMutablePointer<config_object> = groupMembersConf
        else {
            Log.error(.libSession, "Group config objects were null")
            throw LibSessionError.unableToCreateConfigObject(groupSessionId.hexString)
        }
        
        // Define the config state map and load it into memory
        let groupState: [ConfigDump.Variant: LibSession.Config] = [
            .groupKeys: .groupKeys(keysConf, info: infoConf, members: membersConf),
            .groupInfo: .groupInfo(infoConf),
            .groupMembers: .groupMembers(membersConf),
        ]
        
        return groupState
    }
    
    static func removeGroupStateIfNeeded(
        _ db: ObservingDatabase,
        groupSessionId: SessionId,
        using dependencies: Dependencies
    ) {
        dependencies.mutate(cache: .libSession) { cache in
            cache.removeConfigs(for: groupSessionId)
        }

        _ = try? ConfigDump
            .filter(ConfigDump.Columns.sessionId == groupSessionId.hexString)
            .deleteAll(db)

        /// Also remove the replicated config dumps from the extension cache so the notification extension can't keep
        /// loading (and decrypting with) group config state that the main app has just removed - if it did the two would
        /// diverge and the extension could decrypt/notify for messages the main app can no longer read (a root cause of
        /// group messages appearing in a notification but being lost from the conversation)
        db.afterCommit { [extensionHelper = dependencies[singleton: .extensionHelper]] in
            extensionHelper.removeConfigDumps(for: groupSessionId)
        }
    }
    
    static func saveCreatedGroup(
        _ db: ObservingDatabase,
        group: ClosedGroup,
        groupState: [ConfigDump.Variant: Config],
        using dependencies: Dependencies
    ) throws {
        // Create and save dumps for the configs
        try dependencies.mutate(cache: .libSession) { cache in
            try groupState.forEach { variant, config in
                let dump: ConfigDump? = try cache.createDump(
                    config: config,
                    for: variant,
                    sessionId: SessionId(.group, hex: group.id),
                    timestampMs: Int64(floor(group.formationTimestamp * 1000))
                )
                
                try dump?.upsert(db)
                Task.detached(priority: .medium) { [extensionHelper = dependencies[singleton: .extensionHelper]] in
                    extensionHelper.replicate(dump: dump)
                }
            }
        }
        
        // Add the new group to the USER_GROUPS config message
        try LibSession.add(
            db,
            groupSessionId: group.id,
            groupIdentityPrivateKey: group.groupIdentityPrivateKey,
            name: group.name,
            authData: group.authData,
            joinedAt: group.formationTimestamp,
            invited: (group.invited == true),
            using: dependencies
        )
    }
}

internal extension LibSessionCacheType {
    func removeGroupStateIfNeeded(
        _ db: ObservingDatabase,
        groupSessionId: SessionId
    ) {
        removeConfigs(for: groupSessionId)
        
        _ = try? ConfigDump
            .filter(ConfigDump.Columns.sessionId == groupSessionId.hexString)
            .deleteAll(db)
    }
}

private extension Int32 {
    func orThrow(error: [CChar], groupSessionId: SessionId) throws {
        guard self != 0 else { return }
        
        Log.error(.libSession, "Unable to create group config objects: \(String(cString: error))")
        throw LibSessionError.unableToCreateConfigObject(groupSessionId.hexString)
    }
}

// MARK: - C Conformance

extension config_group_member: @retroactive CAccessible & CMutable {}

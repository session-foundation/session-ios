// Copyright © 2023 Rangeproof Pty Ltd. All rights reserved.

import Foundation
import GRDB
import SessionUtil
import SessionNetworkingKit
import SessionUtilitiesKit

// MARK: - Size Restrictions

public extension LibSession {
    static var sizeMaxGroupDescriptionBytes: Int { GROUP_INFO_DESCRIPTION_MAX_LENGTH }
    static var sizeMaxGroupDescriptionCharacters: Int { 200 }
    
    static func isTooLong(groupDescription: String) -> Bool {
        return (
            groupDescription.bytes.count > LibSession.sizeMaxGroupDescriptionBytes ||
            groupDescription.count > LibSession.sizeMaxGroupDescriptionCharacters
        )
    }
}

// MARK: - Group Info Handling

internal extension LibSession {
    static let columnsRelatedToGroupInfo: [ColumnExpression] = [
        ClosedGroup.Columns.name,
        ClosedGroup.Columns.groupDescription,
        ClosedGroup.Columns.displayPictureUrl,
        ClosedGroup.Columns.displayPictureEncryptionKey,
        DisappearingMessagesConfiguration.Columns.isEnabled,
        DisappearingMessagesConfiguration.Columns.type,
        DisappearingMessagesConfiguration.Columns.durationSeconds
    ]
}

// MARK: - Incoming Changes

private struct InteractionInfo: Codable, FetchableRecord {
    public typealias Columns = CodingKeys
    public enum CodingKeys: String, CodingKey, ColumnExpression {
        case id
        case serverHash
    }
    
    let id: Int64
    let serverHash: String?
}

internal extension LibSessionCacheType {
    func handleGroupInfoUpdate(
        _ db: ObservingDatabase,
        in config: LibSession.Config?,
        groupSessionId: SessionId
    ) throws {
        guard configNeedsDump(config) else { return }
        guard case .groupInfo(let conf) = config else {
            throw LibSessionError.invalidConfigObject(wanted: .groupInfo, got: config)
        }
        
        // If the group is destroyed then mark the group as destroyed in the USER_GROUPS config and remove
        // the group data (want to keep the group itself around because the UX of conversations randomly
        // disappearing isn't great) - no other changes matter and this can't be reversed
        guard !groups_info_is_destroyed(conf) else {
            try markAsDestroyed(db, groupSessionIds: [groupSessionId.hexString], using: dependencies)
            
            try ClosedGroup.removeData(
                db,
                threadIds: [groupSessionId.hexString],
                dataToRemove: [
                    .poller, .pushNotifications, .messages, .members,
                    .authDetails, .libSessionState
                ],
                using: dependencies
            )
            
            /// Notify of being marked as destroyed
            db.addConversationEvent(
                id: groupSessionId.hexString,
                variant: .group,
                type: .updated(.markedAsDestroyed)
            )
            return
        }

        // A group must have a name so if this is null then it's invalid and can be ignored
        guard let groupNamePtr: UnsafePointer<CChar> = groups_info_get_name(conf) else { return }

        let groupDescPtr: UnsafePointer<CChar>? = groups_info_get_description(conf)
        let groupName: String = String(cString: groupNamePtr)
        let groupDesc: String? = groupDescPtr.map { String(cString: $0) }
        let formationTimestamp: TimeInterval = TimeInterval(groups_info_get_created(conf))
        
        // The `displayPic.key` can contain junk data so if the `displayPictureUrl` is null then just
        // set the `displayPictureKey` to null as well
        let displayPic: user_profile_pic = groups_info_get_pic(conf)
        let displayPictureUrl: String? = displayPic.get(\.url, nullIfEmpty: true)
        let displayPictureKey: Data? = (displayPictureUrl == nil ? nil : displayPic.get(\.key, nullIfEmpty: true))

        // Update the group name
        let existingGroup: ClosedGroup? = try? ClosedGroup
            .filter(id: groupSessionId.hexString)
            .fetchOne(db)
        let needsDisplayPictureUpdate: Bool = (
            existingGroup?.displayPictureUrl != displayPictureUrl ||
            existingGroup?.displayPictureEncryptionKey != displayPictureKey
        )

        let groupChanges: [ConfigColumnAssignment] = [
            ((existingGroup?.name == groupName) ? nil :
                ClosedGroup.Columns.name.set(to: groupName)
            ),
            ((existingGroup?.groupDescription == groupDesc) ? nil :
                ClosedGroup.Columns.groupDescription.set(to: groupDesc)
            ),
            // Only update the 'formationTimestamp' if we don't have one (don't want to override the 'joinedAt'
            // timestamp with the groups creation timestamp
            (formationTimestamp < (existingGroup?.formationTimestamp ?? 0) ? nil :
                ClosedGroup.Columns.formationTimestamp.set(to: formationTimestamp)
            ),
            // If we are removing the display picture do so here
            (!needsDisplayPictureUpdate || displayPictureUrl != nil ? nil :
                ClosedGroup.Columns.displayPictureUrl.set(to: nil)
            ),
            (!needsDisplayPictureUpdate || displayPictureUrl != nil ? nil :
                ClosedGroup.Columns.displayPictureEncryptionKey.set(to: nil)
            )
        ].compactMap { $0 }

        if !groupChanges.isEmpty {
            try ClosedGroup
                .filter(id: groupSessionId.hexString)
                .updateAllAndConfig(
                    db,
                    groupChanges,
                    using: dependencies
                )
        }
        
        // Emit events
        if existingGroup?.name != groupName {
            db.addConversationEvent(
                id: groupSessionId.hexString,
                variant: .group,
                type: .updated(.displayName(groupName))
            )
        }
        
        if existingGroup?.groupDescription != groupDesc {
            db.addConversationEvent(
                id: groupSessionId.hexString,
                variant: .group,
                type: .updated(.description(groupDesc))
            )
        }
        
        /// The admins' Pro proofs live in this config but aren't stored in the database, so any change could affect the group's
        /// member limit or Pro status
        db.addConversationEvent(
            id: groupSessionId.hexString,
            variant: .group,
            type: .updated(.proStatus)
        )

        // If we have a display picture then start downloading it
        if needsDisplayPictureUpdate, let url: String = displayPictureUrl, let key: Data = displayPictureKey {
            dependencies[singleton: .jobRunner].add(
                db,
                job: Job(
                    variant: .displayPictureDownload,
                    uniqueKey: DisplayPictureDownloadJob.generateUniqueKey(id: groupSessionId, url: url),
                    details: DisplayPictureDownloadJob.Details(
                        target: .group(id: groupSessionId.hexString, url: url, encryptionKey: key),
                        timestamp: (dependencies.networkOffsetTimestampMs() / 1000)
                    )
                )
            )
        }

        // Update the disappearing messages configuration
        let targetExpiry: Int32 = groups_info_get_expiry_timer(conf)
        let localConfig: DisappearingMessagesConfiguration = try DisappearingMessagesConfiguration
            .fetchOne(db, id: groupSessionId.hexString)
            .defaulting(to: DisappearingMessagesConfiguration.defaultWith(groupSessionId.hexString))
        let updatedConfig: DisappearingMessagesConfiguration = DisappearingMessagesConfiguration
            .defaultWith(groupSessionId.hexString)
            .with(
                isEnabled: (targetExpiry > 0),
                durationSeconds: TimeInterval(targetExpiry),
                type: .disappearAfterSend
            )
        
        if localConfig != updatedConfig {
            try updatedConfig
                .upserted(db)
                .clearUnrelatedControlMessages(
                    db,
                    threadVariant: .group,
                    using: dependencies
                )
        }
        
        // Check if the user is an admin in the group
        var messageHashesToDelete: Set<String> = []
        let isAdmin: Bool = isAdmin(groupSessionId: groupSessionId)

        // If there is a `delete_before` setting then delete all messages before the provided timestamp
        let deleteBeforeTimestamp: Int64 = groups_info_get_delete_before(conf)
        
        if deleteBeforeTimestamp > 0 {
            let interactionInfo: [InteractionInfo] = (try? Interaction
                .filter(Interaction.Columns.threadId == groupSessionId.hexString)
                .filter(Interaction.Columns.timestampMs < (TimeInterval(deleteBeforeTimestamp) * 1000))
                .select(.id, .serverHash)
                .asRequest(of: InteractionInfo.self)
                .fetchAll(db))
                .defaulting(to: [])
            let interactionIdsToRemove: Set<Int64> = Set(interactionInfo.map { $0.id })
            let reactionHashes: Set<String> = try Reaction
                .filter(interactionIdsToRemove.contains(Reaction.Columns.interactionId))
                .filter(Reaction.Columns.serverHash != nil)
                .select(.serverHash)
                .asRequest(of: String.self)
                .fetchSet(db)
            
            try Interaction.markAsDeleted(
                db,
                threadId: groupSessionId.hexString,
                threadVariant: .group,
                interactionIds: Set(interactionIdsToRemove),
                options: [.local, .network],
                using: dependencies
            )
            
            if !interactionInfo.isEmpty {
                Log.info(.libSession, "Deleted \(interactionInfo.count) message(s) from \(groupSessionId.hexString) due to 'delete_before' value.")
            }
            
            if isAdmin {
                messageHashesToDelete.insert(contentsOf: Set(interactionInfo.compactMap { $0.serverHash }))
                messageHashesToDelete.insert(contentsOf: reactionHashes)
            }
        }
        
        // If there is a `attach_delete_before` setting then delete all messages that have attachments before
        // the provided timestamp and schedule a garbage collection job
        let attachDeleteBeforeTimestamp: Int64 = groups_info_get_attach_delete_before(conf)
        
        if attachDeleteBeforeTimestamp > 0 {
            let interactionInfo: [Interaction.VariantInfo] = (try? SessionThread
                .interactionInfoWithAttachments(
                    threadId: groupSessionId.hexString,
                    beforeTimestampMs: Int64(floor(TimeInterval(attachDeleteBeforeTimestamp) * 1000)),
                    attachmentVariants: [.standard]
                )
                .fetchAll(db))
                .defaulting(to: [])
            let interactionIdsToRemove: Set<Int64> = Set(interactionInfo.map { $0.id })
            let reactionHashes: Set<String> = try Reaction
                .filter(interactionIdsToRemove.contains(Reaction.Columns.interactionId))
                .filter(Reaction.Columns.serverHash != nil)
                .select(.serverHash)
                .asRequest(of: String.self)
                .fetchSet(db)
            
            try Interaction.markAsDeleted(
                db,
                threadId: groupSessionId.hexString,
                threadVariant: .group,
                interactionIds: Set(interactionIdsToRemove),
                options: [.local, .network],
                using: dependencies
            )
            
            if !interactionInfo.isEmpty {
                Log.info(.libSession, "Deleted \(interactionInfo.count) message(s) with attachments from \(groupSessionId.hexString) due to 'attach_delete_before' value.")
                
                // Schedule a grabage collection job to clean up any now-orphaned attachment files
                dependencies[singleton: .jobRunner].add(
                    db,
                    job: Job(
                        variant: .garbageCollection,
                        details: GarbageCollectionJob.Details(
                            typesToCollect: [.orphanedAttachments, .orphanedAttachmentFiles],
                            manuallyTriggered: true
                        )
                    )
                )
            }
            
            if isAdmin {
                messageHashesToDelete.insert(contentsOf: Set(interactionInfo.compactMap { $0.serverHash }))
                messageHashesToDelete.insert(contentsOf: reactionHashes)
            }
        }
        
        /// If the current user is a group admin and there are message hashes which should be deleted then send a fire-and-forget API
        /// call to delete the messages from the swarm
        if
            isAdmin &&
            !messageHashesToDelete.isEmpty,
            let authMethod: AuthenticationMethod = try? Authentication.with(
                swarmPublicKey: groupSessionId.hexString,
                using: dependencies
            )
        {
            Task(priority: .low) { [dependencies] in
                try? await Network.StorageServer
                    .preparedDeleteMessages(
                        serverHashes: Array(messageHashesToDelete),
                        requireSuccessfulDeletion: false,
                        handlePotentialDeletedOrInvalidHash: SnodeReceivedMessageInfo
                            .handlePotentialDeletedOrInvalidHash(potentiallyInvalidHashes:using:),
                        authMethod: authMethod,
                        using: dependencies
                    )
                    .send(using: dependencies)
            }
        }
    }
}

// MARK: - Outgoing Changes

internal extension LibSession {
    static func updatingGroupInfo<T>(
        _ db: ObservingDatabase,
        _ updated: [T],
        using dependencies: Dependencies
    ) throws -> [T] {
        guard let updatedGroups: [ClosedGroup] = updated as? [ClosedGroup] else { throw StorageError.generic }
        
        // Exclude legacy groups as they aren't managed via LibSession and groups where the current user isn't an
        // admin (non-admins can't update `GroupInfo` anyway)
        let targetGroups: [ClosedGroup] = updatedGroups
            .filter { (try? SessionId(from: $0.id))?.prefix == .group }
            .filter { group in
                dependencies.mutate(cache: .libSession, { cache in
                    cache.isAdmin(groupSessionId: SessionId(.group, hex: group.id))
                })
            }
        
        // If we only updated the current user contact then no need to continue
        guard !targetGroups.isEmpty else { return updated }
        
        // Loop through each of the groups and update their settings
        try targetGroups.forEach { group in
            try dependencies.mutate(cache: .libSession) { cache in
                let groupSessionId: SessionId = SessionId(.group, hex: group.threadId)
                
                /// Don't update the group info if the current user isn't an admin (doing so would throw which would revert this database
                /// transaction)
                guard cache.isAdmin(groupSessionId: groupSessionId) else { return }
                
                try cache.performAndPushChange(db, for: .groupInfo, sessionId: groupSessionId) { config in
                    guard case .groupInfo(let conf) = config else {
                        throw LibSessionError.invalidConfigObject(wanted: .groupInfo, got: config)
                    }
                    guard
                        var cGroupName: [CChar] = group.name.cString(using: .utf8),
                        var cGroupDesc: [CChar] = (group.groupDescription ?? "").cString(using: .utf8)
                    else { throw LibSessionError.invalidCConversion }
                    
                    /// Update the name
                    ///
                    /// **Note:** We indentionally only update the `GROUP_INFO` and not the `USER_GROUPS` as once the
                    /// group is synced between devices we want to rely on the proper group config to get display info
                    let currentGroupName: String? = groups_info_get_name(conf)
                        .map { String(cString: $0) }
                    let currentGroupDesc: String? = groups_info_get_description(conf)
                        .map { String(cString: $0) }
                    groups_info_set_name(conf, &cGroupName)
                    groups_info_set_description(conf, &cGroupDesc)
                    
                    if currentGroupName != group.name {
                        db.addConversationEvent(
                            id: group.threadId,
                            variant: .group,
                            type: .updated(.displayName(group.name))
                        )
                    }
                    
                    if currentGroupDesc != group.groupDescription {
                        db.addConversationEvent(
                            id: group.threadId,
                            variant: .group,
                            type: .updated(.description(group.groupDescription))
                        )
                    }
                    
                    // Either assign the updated display pic, or sent a blank pic (to remove the current one)
                    var displayPic: user_profile_pic = user_profile_pic()
                    displayPic.set(\.url, to: group.displayPictureUrl)
                    displayPic.set(\.key, to: group.displayPictureEncryptionKey)
                    groups_info_set_pic(conf, displayPic)
                }
            }
        }
        
        return updated
    }
    
    static func updatingDisappearingConfigsGroups<T>(
        _ db: ObservingDatabase,
        _ updated: [T],
        using dependencies: Dependencies
    ) throws -> [T] {
        guard let updatedDisappearingConfigs: [DisappearingMessagesConfiguration] = updated as? [DisappearingMessagesConfiguration] else { throw StorageError.generic }
        
        // Filter out any disappearing config changes not related to updated groups and groups where
        // the current user isn't an admin (non-admins can't update `GroupInfo` anyway)
        let targetUpdatedConfigs: [DisappearingMessagesConfiguration] = updatedDisappearingConfigs
            .filter { (try? SessionId.Prefix(from: $0.id)) == .group }
            .filter { group in
                dependencies.mutate(cache: .libSession, { cache in
                    cache.isAdmin(groupSessionId: SessionId(.group, hex: group.id))
                })
            }
        
        guard !targetUpdatedConfigs.isEmpty else { return updated }
        
        // We should only sync disappearing messages configs which are associated to existing groups
        let existingGroupIds: [String] = (try? ClosedGroup
            .filter(ids: targetUpdatedConfigs.map { $0.id })
            .select(.threadId)
            .asRequest(of: String.self)
            .fetchAll(db))
            .defaulting(to: [])
        
        // If none of the disappearing messages configs are associated with existing groups then ignore
        // the changes (no need to do a config sync)
        guard !existingGroupIds.isEmpty else { return updated }
        
        // Loop through each of the groups and update their settings
        try existingGroupIds
            .compactMap { groupId in targetUpdatedConfigs.first(where: { $0.id == groupId }).map { (groupId, $0) } }
            .forEach { groupId, updatedConfig in
                try dependencies.mutate(cache: .libSession) { cache in
                    try cache.performAndPushChange(db, for: .groupInfo, sessionId: SessionId(.group, hex: groupId)) { config in
                        guard case .groupInfo(let conf) = config else {
                            throw LibSessionError.invalidConfigObject(wanted: .groupInfo, got: config)
                        }
                        
                        groups_info_set_expiry_timer(conf, Int32(updatedConfig.durationSeconds))
                    }
                }
            }
        
        return updated
    }
}

// MARK: - External Outgoing Changes

public extension LibSession {
    static func update(
        _ db: ObservingDatabase,
        groupSessionId: SessionId,
        disappearingConfig: DisappearingMessagesConfiguration?,
        using dependencies: Dependencies
    ) throws {
        try dependencies.mutate(cache: .libSession) { cache in
            try cache.performAndPushChange(db, for: .groupInfo, sessionId: groupSessionId) { config in
                guard case .groupInfo(let conf) = config else {
                    throw LibSessionError.invalidConfigObject(wanted: .groupInfo, got: config)
                }
                
                if let config: DisappearingMessagesConfiguration = disappearingConfig {
                    groups_info_set_expiry_timer(conf, Int32(config.durationSeconds))
                }
            }
        }
    }
    
    static func deleteMessagesBefore(
        _ db: ObservingDatabase,
        groupSessionId: SessionId,
        timestamp: TimeInterval,
        using dependencies: Dependencies
    ) throws {
        try dependencies.mutate(cache: .libSession) { cache in
            try cache.performAndPushChange(db, for: .groupInfo, sessionId: groupSessionId) { config in
                guard case .groupInfo(let conf) = config else {
                    throw LibSessionError.invalidConfigObject(wanted: .groupInfo, got: config)
                }
                
                // Do nothing if the timestamp isn't newer than the current value
                guard Int64(timestamp) > groups_info_get_delete_before(conf) else { return }
                
                groups_info_set_delete_before(conf, Int64(timestamp))
            }
        }
    }
    
    static func deleteAttachmentsBefore(
        _ db: ObservingDatabase,
        groupSessionId: SessionId,
        timestamp: TimeInterval,
        using dependencies: Dependencies
    ) throws {
        try dependencies.mutate(cache: .libSession) { cache in
            try cache.performAndPushChange(db, for: .groupInfo, sessionId: groupSessionId) { config in
                guard case .groupInfo(let conf) = config else {
                    throw LibSessionError.invalidConfigObject(wanted: .groupInfo, got: config)
                }
                
                // Do nothing if the timestamp isn't newer than the current value
                guard Int64(timestamp) > groups_info_get_attach_delete_before(conf) else { return }
                
                groups_info_set_attach_delete_before(conf, Int64(timestamp))
            }
        }
    }
}

public extension LibSessionCacheType {
    func deleteGroupForEveryone(_ db: ObservingDatabase, groupSessionId: SessionId) throws {
        try performAndPushChange(db, for: .groupInfo, sessionId: groupSessionId) { config in
            guard case .groupInfo(let conf) = config else {
                throw LibSessionError.invalidConfigObject(wanted: .groupInfo, got: config)
            }
            
            groups_info_destroy_group(conf)
        }
    }
}

// MARK: - State Access

public extension LibSession.Cache {
    func groupDeleteBefore(groupSessionId: SessionId) -> TimeInterval? {
        guard case .groupInfo(let conf) = config(for: .groupInfo, sessionId: groupSessionId) else { return nil }
        
        return TimeInterval(groups_info_get_delete_before(conf))
    }
    
    func groupDeleteAttachmentsBefore(groupSessionId: SessionId) -> TimeInterval? {
        guard case .groupInfo(let conf) = config(for: .groupInfo, sessionId: groupSessionId) else { return nil }
        
        return TimeInterval(groups_info_get_attach_delete_before(conf))
    }
}

// MARK: - Admin Pro Proofs

public extension LibSession {
    /// The current user's Session Pro proof together with the private half of its rotating key, which is what an admin needs to
    /// store their proof in a group
    struct AdminProCredential: Sendable, Equatable {
        public let proof: Network.SessionPro.ProProof
        let rotatingSecretKey: [UInt8]
        
        public init?(proof: Network.SessionPro.ProProof?, rotatingKeyPair: KeyPair?) {
            /// The group entry carries a signature by the rotating key, so a key pair which doesn't belong to the proof would store an
            /// entry that every device rejects
            guard
                let proof: Network.SessionPro.ProProof = proof,
                let rotatingKeyPair: KeyPair = rotatingKeyPair,
                rotatingKeyPair.secretKey.count == 64,
                rotatingKeyPair.publicKey == proof.rotatingPubkey
            else { return nil }
            
            self.proof = proof
            self.rotatingSecretKey = rotatingKeyPair.secretKey
        }
        
        /// Returns the current user's credential, or `nil` unless they currently have access to Session Pro through a valid proof
        public static func current(using dependencies: Dependencies) -> AdminProCredential? {
            let manager: SessionProManagerType = dependencies[singleton: .sessionProManager]
            
            guard manager.currentUserHasProAccess else { return nil }
            
            return AdminProCredential(
                proof: manager.currentUserCurrentProState.proof,
                rotatingKeyPair: manager.currentUserCurrentRotatingKeyPair
            )
        }
    }
    
    /// Returns the proof stored in the group's info config for `sessionId`, without verifying it
    static func storedAdminProProof(
        in conf: UnsafeMutablePointer<config_object>?,
        sessionId: String
    ) -> Network.SessionPro.ProProof? {
        guard var cSessionId: [CChar] = sessionId.cString(using: .utf8) else { return nil }
        
        var entry: groups_info_admin_pro_proof = groups_info_admin_pro_proof()
        
        guard groups_info_get_admin_pro_proof(conf, &cSessionId, &entry) else { return nil }
        
        return Network.SessionPro.ProProof(entry.proof)
    }
    
    /// Stores `credential` as the proof for `sessionId` in the group's info config
    ///
    /// libSession leaves the config unchanged when the stored entry is identical, so this doesn't cause a push in that case.
    static func setAdminProProof(
        in conf: UnsafeMutablePointer<config_object>?,
        sessionId: String,
        credential: AdminProCredential
    ) throws {
        var cSessionId: [CChar] = try sessionId.cString(using: .utf8) ?? { throw LibSessionError.invalidCConversion }()
        var cProof: session_protocol_pro_proof = credential.proof.libSessionValue
        var rotatingSecretKey: [UInt8] = credential.rotatingSecretKey
        
        guard groups_info_set_admin_pro_proof(conf, &cSessionId, &cProof, &rotatingSecretKey) else {
            throw (LibSessionError(conf) ?? LibSessionError.failedToSaveValueToConfig)
        }
    }
    
    /// Upgrades a group by storing the current user's proof in it, which raises its member limit while the proof stays valid
    static func upgradeGroupWithAdminProProof(
        _ db: ObservingDatabase,
        groupSessionId: SessionId,
        credential: AdminProCredential,
        using dependencies: Dependencies
    ) throws {
        let userSessionId: SessionId = dependencies[cache: .general].sessionId
        
        try dependencies.mutate(cache: .libSession) { cache in
            try cache.performAndPushChange(db, for: .groupInfo, sessionId: groupSessionId) { config in
                guard case .groupInfo(let conf) = config else {
                    throw LibSessionError.invalidConfigObject(wanted: .groupInfo, got: config)
                }
                
                try setAdminProProof(in: conf, sessionId: userSessionId.hexString, credential: credential)
            }
        }
        
        db.addConversationEvent(
            id: groupSessionId.hexString,
            variant: .group,
            type: .updated(.proStatus)
        )
    }
    
    static func eraseOwnAdminProProof(
        _ db: ObservingDatabase,
        groupSessionId: SessionId,
        using dependencies: Dependencies
    ) throws {
        let userSessionId: SessionId = dependencies[cache: .general].sessionId
        
        try dependencies.mutate(cache: .libSession) { cache in
            try eraseOwnAdminProProof(db, groupSessionId: groupSessionId, in: cache, userSessionId: userSessionId)
        }
    }
    
    /// Returns whether the current user has a proof of their own stored in the group, valid or not
    static func hasOwnAdminProProof(groupSessionId: SessionId, using dependencies: Dependencies) -> Bool {
        let userSessionId: SessionId = dependencies[cache: .general].sessionId
        
        return dependencies.mutate(cache: .libSession) { cache in
            guard case .groupInfo(let conf) = cache.config(for: .groupInfo, sessionId: groupSessionId) else { return false }
            
            return (storedAdminProProof(in: conf, sessionId: userSessionId.hexString) != nil)
        }
    }
    
    /// What to do with the proof entry the current user stored in a group they have upgraded
    enum AdminProProofUpdate: Sendable, Equatable {
        /// Replace the entry with this credential's proof
        case write(AdminProCredential)
        
        /// Erase the entry
        case erase
    }
    
    /// Returns what to do with the entry the current user stored in a group, or `nil` to leave it as it is
    ///
    /// Only an entry which already exists is touched: storing a proof shows every member that the admin has Session Pro, so the
    /// first entry is only ever written by an explicit upgrade.
    ///
    /// - `write`: `current` replaces the entry once the stored proof has lapsed (expired or revoked), or when `current` expires
    ///   later, as after a renewal. A valid entry isn't replaced by a proof which expires no later: the hourly catch-up sees the same
    ///   proof every time, and a device which hasn't synced a renewal yet holds an older one.
    /// - `erase`: the stored proof has lapsed and there is no usable proof to put in its place. It no longer makes the group Pro,
    ///   but it still shows every member that the admin had Session Pro. While the user's plan reads active the renewed proof is
    ///   on its way, and the refresh which follows it writes it here, so the entry is kept for it. It is also kept during the plan's
    ///   grace period, as Pro features stay on until the grace period ends.
    static func adminProProofUpdate(
        stored: Network.SessionPro.ProProof?,
        storedIsValid: Bool,
        current: AdminProCredential?,
        planReadsActive: Bool,
        planIsInGracePeriod: Bool
    ) -> AdminProProofUpdate? {
        guard let stored: Network.SessionPro.ProProof = stored else { return nil }
        
        if
            let current: AdminProCredential = current,
            current.proof != stored,
            (!storedIsValid || current.proof.expiryUnixTimestampSeconds > stored.expiryUnixTimestampSeconds)
        {
            return .write(current)
        }
        
        return (storedIsValid || planReadsActive || planIsInGracePeriod ? nil : .erase)
    }
    
    /// Returns whether the user's plan is in its grace period: past its access expiry, but before its coverage ends at the expiry plus
    /// the grace period
    ///
    /// The plan status is inferred from the user config until the Pro backend is asked, and that reads expired from the access expiry
    /// onwards, so the grace period has to be checked on its own.
    static func proPlanIsInGracePeriod(
        accessExpirySeconds: UInt64,
        gracePeriodSeconds: UInt64,
        nowSeconds: Int64
    ) -> Bool {
        guard accessExpirySeconds > 0, nowSeconds >= 0 else { return false }
        
        let coverageEndSeconds: UInt64 = SessionPro.coverageEndSeconds(
            expirySeconds: accessExpirySeconds,
            gracePeriodSeconds: gracePeriodSeconds
        )
        
        return (UInt64(nowSeconds) >= accessExpirySeconds && UInt64(nowSeconds) < coverageEndSeconds)
    }
    
    /// Returns what to do with the current user's entry in each of the given groups where they are an admin and it needs changing
    static func adminProProofUpdates(
        groupSessionIds: Set<SessionId>,
        credential: AdminProCredential?,
        planReadsActive: Bool,
        planIsInGracePeriod: Bool,
        inputs: GroupMemberLimit.Inputs,
        using dependencies: Dependencies
    ) -> [SessionId: AdminProProofUpdate] {
        let userSessionId: SessionId = dependencies[cache: .general].sessionId
        
        return dependencies.mutate(cache: .libSession) { cache in
            groupSessionIds.reduce(into: [:]) { result, groupSessionId in
                guard
                    groupSessionId.prefix == .group,
                    cache.isAdmin(groupSessionId: groupSessionId),
                    case .groupInfo(let conf) = cache.config(for: .groupInfo, sessionId: groupSessionId)
                else { return }
                
                let stored: Network.SessionPro.ProProof? = storedAdminProProof(in: conf, sessionId: userSessionId.hexString)
                
                result[groupSessionId] = adminProProofUpdate(
                    stored: stored,
                    storedIsValid: (stored.map { isAdminProProofValid($0, inputs: inputs) } ?? false),
                    current: credential,
                    planReadsActive: planReadsActive,
                    planIsInGracePeriod: planIsInGracePeriod
                )
            }
        }
    }
    
    /// Applies updates which should come from `adminProProofUpdates`
    ///
    /// These are info config changes only, so no rekey is needed.
    static func applyAdminProProofUpdates(
        _ db: ObservingDatabase,
        updates: [SessionId: AdminProProofUpdate],
        using dependencies: Dependencies
    ) {
        let userSessionId: SessionId = dependencies[cache: .general].sessionId
        
        updates.forEach { groupSessionId, update in
            do {
                try dependencies.mutate(cache: .libSession) { cache in
                    switch update {
                        case .erase:
                            try eraseOwnAdminProProof(db, groupSessionId: groupSessionId, in: cache, userSessionId: userSessionId)
                            
                        case .write(let credential):
                            try cache.performAndPushChange(db, for: .groupInfo, sessionId: groupSessionId) { config in
                                guard case .groupInfo(let conf) = config else {
                                    throw LibSessionError.invalidConfigObject(wanted: .groupInfo, got: config)
                                }
                                
                                try setAdminProProof(in: conf, sessionId: userSessionId.hexString, credential: credential)
                            }
                            
                            db.addConversationEvent(
                                id: groupSessionId.hexString,
                                variant: .group,
                                type: .updated(.proStatus)
                            )
                    }
                }
            }
            catch {
                Log.warn(.libSession, "Failed to update admin Pro proof in \(groupSessionId.hexString) due to error: \(error)")
            }
        }
    }
    
    /// Erases the current user's proof from the group so that members no longer see that they have Session Pro, returning whether
    /// one was stored
    ///
    /// The group stays Pro if another admin's proof is stored, and no member is removed if it goes back over its limit.
    @discardableResult static func eraseOwnAdminProProof(
        _ db: ObservingDatabase,
        groupSessionId: SessionId,
        in cache: LibSessionCacheType,
        userSessionId: SessionId
    ) throws -> Bool {
        /// Checked first so that a group without an entry doesn't get a push for nothing
        guard
            case .groupInfo(let currentConf) = cache.config(for: .groupInfo, sessionId: groupSessionId),
            storedAdminProProof(in: currentConf, sessionId: userSessionId.hexString) != nil
        else { return false }
        
        try cache.performAndPushChange(db, for: .groupInfo, sessionId: groupSessionId) { config in
            guard case .groupInfo(let conf) = config else {
                throw LibSessionError.invalidConfigObject(wanted: .groupInfo, got: config)
            }
            
            var cSessionId: [CChar] = try userSessionId.hexString.cString(using: .utf8) ?? {
                throw LibSessionError.invalidCConversion
            }()
            
            guard groups_info_erase_admin_pro_proof(conf, &cSessionId) else {
                throw (LibSessionError(conf) ?? LibSessionError.failedToSaveValueToConfig)
            }
        }
        
        db.addConversationEvent(
            id: groupSessionId.hexString,
            variant: .group,
            type: .updated(.proStatus)
        )
        return true
    }
    
    /// Keeps the current user's proof entry current in the given groups (or every group they administer if `nil`)
    ///
    /// This is called when the user's own proof is renewed, and as a catch-up when a group's config TTLs are extended, so an
    /// upgraded group stays Pro for as long as the admin does and an entry which has lapsed doesn't stay behind (see
    /// `adminProProofUpdate` for the rules).
    static func refreshAdminProProofsIfNeeded(
        groupSessionIds: Set<SessionId>? = nil,
        using dependencies: Dependencies
    ) async {
        guard dependencies[feature: .sessionProEnabled] else { return }
        
        let credential: AdminProCredential? = AdminProCredential.current(using: dependencies)
        let planReadsActive: Bool = dependencies[singleton: .sessionProManager].currentUserProPlanIsActive
        let inputs: GroupMemberLimit.Inputs = GroupMemberLimit.Inputs(using: dependencies)
        
        /// The access expiry and grace period are read from the user config, rather than from the Pro state, because the Pro state
        /// only has them once the Pro backend has been asked since launch
        let (accessExpirySeconds, gracePeriodSeconds): (UInt64, UInt64) = dependencies.mutate(cache: .libSession) {
            ($0.proAccessExpiryTimestampSeconds, $0.proGracePeriodSeconds)
        }
        let planIsInGracePeriod: Bool = proPlanIsInGracePeriod(
            accessExpirySeconds: accessExpirySeconds,
            gracePeriodSeconds: gracePeriodSeconds,
            nowSeconds: inputs.nowTimestampSeconds
        )
        
        do {
            let candidateIds: Set<SessionId> = try await {
                if let groupSessionIds: Set<SessionId> = groupSessionIds { return groupSessionIds }
                
                return try await dependencies[singleton: .storage].read { db in
                    try ClosedGroup
                        .filter(ClosedGroup.Columns.groupIdentityPrivateKey != nil)
                        .select(.threadId)
                        .asRequest(of: String.self)
                        .fetchSet(db)
                        .compactMap { try? SessionId(from: $0) }
                        .asSet()
                }
            }()
            
            /// Most polls have nothing to change, so the check happens before opening a write transaction
            let updates: [SessionId: AdminProProofUpdate] = adminProProofUpdates(
                groupSessionIds: candidateIds,
                credential: credential,
                planReadsActive: planReadsActive,
                planIsInGracePeriod: planIsInGracePeriod,
                inputs: inputs,
                using: dependencies
            )
            
            guard !updates.isEmpty else { return }
            
            try await dependencies[singleton: .storage].write { db in
                applyAdminProProofUpdates(db, updates: updates, using: dependencies)
            }
        }
        catch {
            Log.warn(.libSession, "Failed to refresh admin Pro proofs due to error: \(error)")
        }
    }
    
    /// Returns whether `proof` currently makes a group Pro: it is signed by the backend, hasn't expired and hasn't been revoked
    ///
    /// The binding signature isn't checked because this is only used for proofs the current user stored themselves.
    static func isAdminProProofValid(
        _ proof: Network.SessionPro.ProProof,
        inputs: GroupMemberLimit.Inputs
    ) -> Bool {
        guard
            inputs.proEnabled,
            inputs.backendPubkey.count == 32,
            Int64(clamping: proof.expiryUnixTimestampSeconds) >= inputs.nowTimestampSeconds
        else { return false }
        
        var cProof: session_protocol_pro_proof = proof.libSessionValue
        var backendPubkey: [UInt8] = inputs.backendPubkey
        let status: SESSION_PROTOCOL_PRO_STATUS = session_protocol_pro_proof_status(
            &cProof,
            &backendPubkey,
            backendPubkey.count,
            inputs.nowTimestampSeconds,
            nil
        )
        
        guard status == SESSION_PROTOCOL_PRO_STATUS_VALID else { return false }
        
        /// A revocation applies from its effective time, matching how libSession treats it when working out the member limit
        return !inputs.revocations.contains { item in
            item.revocationTag == proof.revocationTag &&
            Int64(clamping: item.effectiveTimestampSeconds) <= inputs.nowTimestampSeconds
        }
    }
    
    /// Returns how many of the given groups the current user is upgrading: they are still an admin and their own proof stored in the
    /// group is still valid
    ///
    /// A stored proof which has expired or been revoked no longer makes the group Pro, so that group isn't counted even though its
    /// entry is still there.
    static func numberOfGroupsUpgradedByCurrentUser(
        groupSessionIds: Set<SessionId>,
        inputs: GroupMemberLimit.Inputs,
        using dependencies: Dependencies
    ) -> Int {
        let userSessionId: SessionId = dependencies[cache: .general].sessionId
        
        return dependencies.mutate(cache: .libSession) { cache in
            groupSessionIds
                .filter { groupSessionId in
                    guard
                        groupSessionId.prefix == .group,
                        cache.isAdmin(groupSessionId: groupSessionId),
                        case .groupInfo(let conf) = cache.config(for: .groupInfo, sessionId: groupSessionId),
                        let proof: Network.SessionPro.ProProof = storedAdminProProof(
                            in: conf,
                            sessionId: userSessionId.hexString
                        )
                    else { return false }
                    
                    return isAdminProProofValid(proof, inputs: inputs)
                }
                .count
        }
    }
}

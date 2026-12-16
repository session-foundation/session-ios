// Copyright © 2023 Rangeproof Pty Ltd. All rights reserved.

import Foundation
import GRDB
import SessionUtil
import SessionNetworkingKit
import SessionUtilitiesKit

// MARK: - Member Limits

public extension LibSession {
    /// The most members a group can have while Session Pro is disabled
    static var preProGroupMemberLimit: Int { Int(SESSION_PROTOCOL_PRE_PRO_GROUP_MEMBER_LIMIT) }
    
    /// The most members a group can have when Session Pro is enabled and none of its admins has a valid Pro proof stored in it
    static var standardGroupMemberLimit: Int { Int(SESSION_PROTOCOL_STANDARD_GROUP_MEMBER_LIMIT) }
    
    /// The most members a group can have when at least one of its admins has a valid Pro proof stored in it
    static var proGroupMemberLimit: Int { Int(SESSION_PROTOCOL_PRO_GROUP_MEMBER_LIMIT) }
    
    /// The size of a group, how many members it may have and whether it is Pro, as `groups_member_limit` reports them
    struct GroupMemberLimit: Sendable, Equatable, Hashable {
        /// How full a group would be, used to colour member counts and progress bars
        public enum Capacity: Sendable, Equatable {
            /// At most 80% of the limit is taken
            case normal
            
            /// More than 80% of the limit is taken but there is still room
            case nearlyFull
            
            /// The group is at or over its limit
            case full
        }
        
        /// What the button which adds the selected contacts to a group (or creates it) should do
        public enum AddAction: Sendable, Equatable {
            /// Nothing is selected
            case nothingSelected
            
            /// The selection fits, so the contacts can be added
            case add
            
            /// The selection doesn't fit, but buying or renewing Session Pro would raise the limit enough to fit it
            case upgrade(renew: Bool)
            
            /// The selection is `over` members past the limit and nothing the user can buy would make it fit; there is `room` for
            /// that many more members
            case overLimit(over: Int, room: Int)
        }
        
        /// The number of members that count toward the limit, which leaves out members marked for removal
        public let count: Int
        
        /// The most members the group may have; a group can be over its limit (eg. after its last Pro admin's proof expired)
        public let limit: Int
        
        /// Whether at least one admin has a valid Session Pro proof stored in the group, which is never the case while Session Pro is
        /// disabled
        public let isPro: Bool
        
        /// The last unix timestamp (in seconds) at which the group is still Pro, or `nil` if it isn't Pro
        ///
        /// The group stops being Pro at this point without any config change, so anything showing `isPro` needs to be refreshed
        /// once it passes
        public let proUntilTimestampSeconds: Int64?
        
        /// How many more members can be added before the group reaches its limit
        public var room: Int { max(0, limit - count) }
        
        public init(count: Int, limit: Int, isPro: Bool, proUntilTimestampSeconds: Int64?) {
            self.count = count
            self.limit = limit
            self.isPro = isPro
            self.proUntilTimestampSeconds = proUntilTimestampSeconds
        }
        
        /// libSession always gives the status for a client with Session Pro enabled, so while it is disabled the group gets the
        /// pre-Pro limit and is never Pro; this is the one place that decides it for every caller
        init(_ status: groups_member_limit_status, proEnabled: Bool) {
            guard proEnabled else {
                self.count = Int(status.count)
                self.limit = LibSession.preProGroupMemberLimit
                self.isPro = false
                self.proUntilTimestampSeconds = nil
                return
            }
            
            self.count = Int(status.count)
            self.limit = Int(status.limit)
            self.isPro = status.pro
            self.proUntilTimestampSeconds = (status.pro ? status.pro_until_ts : nil)
        }
        
        /// Returns whether `n` more members can be added to the group without exceeding its limit
        ///
        /// `n` must count every session id that will count toward the limit after the addition but doesn't now (which includes
        /// a member marked for removal who is being added back) and leave out members who already count.
        public func canAdd(_ n: Int) -> Bool {
            guard n >= 0 else { return true }
            
            var cStatus: groups_member_limit_status = groups_member_limit_status(
                count: count,
                limit: limit,
                pro: isPro,
                pro_until_ts: (proUntilTimestampSeconds ?? 0)
            )
            
            return groups_member_limit_can_add(&cStatus, n)
        }
        
        /// Returns how full the group would be with `total` members
        public static func capacity(total: Int, limit: Int) -> Capacity {
            guard limit > 0, total < limit else { return .full }
            
            /// Compared in whole numbers so that, for example, 40 of 50 is still `normal` and 41 of 50 is `nearlyFull`
            return ((total * 5) > (limit * 4) ? .nearlyFull : .normal)
        }
        
        /// Returns what the button which adds `selectedCount` newly counting members should do
        ///
        /// - Parameters:
        ///   - selectedCount: The number of selected contacts who will newly count toward the limit
        ///   - canRaiseLimit: Whether buying or renewing Session Pro would raise this group's limit, which is only the case for an
        ///   admin while Session Pro is enabled, the group isn't Pro and the admin's plan doesn't read active (an upsell must never be
        ///   shown to someone who already pays for Pro)
        ///   - renew: Whether the user's own Pro has expired, so the upsell should offer a renewal
        public func addAction(selectedCount: Int, canRaiseLimit: Bool, renew: Bool) -> AddAction {
            guard selectedCount > 0 else { return .nothingSelected }
            guard !canAdd(selectedCount) else { return .add }
            
            /// Only offer the upsell if the Pro limit would actually fit the selection, otherwise buying Pro wouldn't help
            if canRaiseLimit && (count + selectedCount) <= LibSession.proGroupMemberLimit {
                return .upgrade(renew: renew)
            }
            
            return .overLimit(over: ((count + selectedCount) - limit), room: room)
        }
        
        /// Returns whether a creator gets a Pro group by selecting more members than a standard group allows
        ///
        /// A creator whose plan reads active but whose proof isn't usable yet (eg. while it is being fetched) counts too, so the
        /// create screen doesn't change what it offers while the proof loads; creating the Pro group still waits for the proof.
        private static func isProCreator(proEnabled: Bool, hasUsableProof: Bool, planIsActive: Bool) -> Bool {
            return (proEnabled && (hasUsableProof || planIsActive))
        }
        
        /// Returns the status a group created now with `selectedCount` other members would have
        ///
        /// A creator with Session Pro who selects more members than a standard group allows gets a Pro group, because their proof
        /// is stored in it as it is created (see `MessageSender.createGroup`).
        public static func forNewGroup(
            selectedCount: Int,
            proEnabled: Bool,
            hasUsableProof: Bool,
            planIsActive: Bool
        ) -> GroupMemberLimit {
            let standardLimit: Int = (proEnabled ? LibSession.standardGroupMemberLimit : LibSession.preProGroupMemberLimit)
            
            /// The creator is the group's first member
            let isPro: Bool = (
                isProCreator(proEnabled: proEnabled, hasUsableProof: hasUsableProof, planIsActive: planIsActive) &&
                (1 + selectedCount) > standardLimit
            )
            
            return GroupMemberLimit(
                count: 1,
                limit: (isPro ? LibSession.proGroupMemberLimit : standardLimit),
                isPro: isPro,
                proUntilTimestampSeconds: nil
            )
        }
        
        /// What the invite picker does with its selection once the purchase screen the larger-groups CTA led to closes
        public enum InviteAfterPurchaseScreen: Sendable, Equatable {
            /// The selection fits, so the contacts are added
            case invite
            
            /// The admin now has a usable proof, so they are asked to confirm upgrading the group, after which the contacts are added
            case upgradeThenInvite
            
            /// The admin's plan reads active but their proof isn't usable yet, so they are told their Pro status is still being
            /// checked and the selection is kept
            case proLoading
        }
        
        /// Returns what the invite picker does with a selection of `selectedCount` contacts once the purchase screen the
        /// larger-groups CTA led to closes, or `nil` to leave the selection as it is
        ///
        /// The admin may have bought Session Pro there, and the selection only got that far because it didn't fit, so with a usable
        /// proof the group is upgraded (after the usual confirmation, as upgrading shows every member that the admin has Session
        /// Pro) and the selection added. Only admins reach the picker, so the caller doesn't need to check for one.
        public func inviteAfterPurchaseScreen(
            selectedCount: Int,
            proEnabled: Bool,
            hasUsableProof: Bool,
            planIsActive: Bool
        ) -> InviteAfterPurchaseScreen? {
            guard selectedCount > 0 else { return nil }
            guard !canAdd(selectedCount) else { return .invite }
            guard
                proEnabled,
                !isPro,
                (count + selectedCount) <= LibSession.proGroupMemberLimit,
                (hasUsableProof || planIsActive)
            else { return nil }
            
            return (hasUsableProof ? .upgradeThenInvite : .proLoading)
        }
        
        /// Returns whether buying or renewing Session Pro would raise this group's limit for the current user
        ///
        /// Upgrading a group needs an admin, and an upsell must never be shown to someone whose plan already reads active (even if
        /// their proof hasn't been refreshed yet).
        public func canRaiseLimit(isAdmin: Bool, proEnabled: Bool, planIsActive: Bool) -> Bool {
            return (
                isAdmin &&
                proEnabled &&
                !planIsActive &&
                limit < LibSession.proGroupMemberLimit
            )
        }
        
        /// The line of small text shown above the create button for a creator with Session Pro
        public enum NewGroupProNote: Sendable, Equatable {
            /// The group would be a standard one, so the creator is told that selecting more than `limit` members makes it Pro
            case hint(limit: Int)
            
            /// The group would be Pro, so the creator is told that its members will see that they have Session Pro
            case visibility
        }
        
        /// Returns the note shown above the create button for a group created now with `selectedCount` other members, or `nil`
        /// if there is none
        ///
        /// Only a creator who would get a Pro group past the standard limit sees a note, and only while the selection can be
        /// created (an over-limit selection already explains itself on the disabled button).
        public static func noteForNewGroup(
            selectedCount: Int,
            proEnabled: Bool,
            hasUsableProof: Bool,
            planIsActive: Bool
        ) -> NewGroupProNote? {
            guard isProCreator(proEnabled: proEnabled, hasUsableProof: hasUsableProof, planIsActive: planIsActive) else {
                return nil
            }
            
            let status: GroupMemberLimit = forNewGroup(
                selectedCount: selectedCount,
                proEnabled: proEnabled,
                hasUsableProof: hasUsableProof,
                planIsActive: planIsActive
            )
            
            guard status.canAdd(selectedCount) else { return nil }
            
            return (status.isPro ? .visibility : .hint(limit: status.limit))
        }
        
        /// The inputs to `groups_member_limit` which don't come from the group's configs
        public struct Inputs: Sendable {
            /// Whether Session Pro is enabled in this client, which libSession leaves to the caller
            let proEnabled: Bool
            let nowTimestampSeconds: Int64
            let revocations: [RevocationItem]
            let backendPubkey: [UInt8]
            
            public init(
                proEnabled: Bool,
                nowTimestampSeconds: Int64,
                revocations: [RevocationItem],
                backendPubkey: [UInt8]
            ) {
                self.proEnabled = proEnabled
                self.nowTimestampSeconds = nowTimestampSeconds
                self.revocations = revocations
                self.backendPubkey = backendPubkey
            }
            
            /// Reads the inputs from the current Pro state and the network-adjusted clock
            ///
            /// The revocation list only affects whether the group is Pro, which nothing shows while Session Pro is disabled, so the
            /// `sessionProManager` is only consulted when it is enabled.
            public init(using dependencies: Dependencies) {
                self.proEnabled = dependencies[feature: .sessionProEnabled]
                self.nowTimestampSeconds = (dependencies.networkOffsetTimestampMs() / 1000)
                self.revocations = (!self.proEnabled ? [] :
                    dependencies[singleton: .sessionProManager].revocationList
                )
                self.backendPubkey = Array(Data(hex: Network.SessionPro.edPublicKey(using: dependencies)))
            }
        }
    }
    
    /// Returns the group's member count, member limit and Pro status, or `nil` if libSession rejected the inputs
    static func groupMemberLimit(
        info: UnsafeMutablePointer<config_object>?,
        members: UnsafeMutablePointer<config_object>?,
        inputs: GroupMemberLimit.Inputs
    ) -> GroupMemberLimit? {
        guard inputs.backendPubkey.count == 32 else { return nil }
        
        /// libSession reads each revocation tag through a pointer, so the tags are packed into one buffer which stays alive for the
        /// whole call
        let revocations: [RevocationItem] = inputs.revocations.filter { $0.revocationTag.count == 32 }
        let tagBytes: [UInt8] = revocations.flatMap { $0.revocationTag }
        var status: groups_member_limit_status = groups_member_limit_status()
        
        let succeeded: Bool = tagBytes.withUnsafeBufferPointer { tagBuffer in
            var cRevocations: [session_pro_backend_pro_revocation_item] = revocations
                .enumerated()
                .map { index, item in
                    session_pro_backend_pro_revocation_item(
                        revocation_tag: tagBuffer.baseAddress.map { $0 + (index * 32) },
                        effective_ts: Int64(clamping: item.effectiveTimestampSeconds)
                    )
                }
            
            return inputs.backendPubkey.withUnsafeBufferPointer { pubkeyBuffer in
                groups_member_limit(
                    info,
                    members,
                    inputs.nowTimestampSeconds,
                    &cRevocations,
                    cRevocations.count,
                    pubkeyBuffer.baseAddress,
                    &status
                )
            }
        }
        
        guard succeeded else { return nil }
        
        return GroupMemberLimit(status, proEnabled: inputs.proEnabled)
    }
}

public extension LibSession.GroupMemberLimit {
    /// Returns a task which tells observers of the group to re-read its status once its Pro status lapses, or `nil` if it isn't Pro
    ///
    /// A group stops being Pro when its last valid proof expires or its revocation takes effect, which changes no config, so a screen
    /// showing the status has to schedule its own refresh. The caller owns the task and should cancel it when it is replaced.
    func scheduleProStatusRefresh(
        groupSessionId: String,
        using dependencies: Dependencies
    ) -> Task<Void, Never>? {
        guard isPro, let proUntilTimestampSeconds: Int64 = proUntilTimestampSeconds else { return nil }
        
        /// The group is still Pro during `proUntilTimestampSeconds` itself, so the refresh waits until the second after it
        let nowSeconds: Int64 = (dependencies.networkOffsetTimestampMs() / 1000)
        let delaySeconds: Int64 = max(0, (proUntilTimestampSeconds + 1) - nowSeconds)
        
        return Task(priority: .utility) {
            do { try await Task.sleep(for: .seconds(Int(delaySeconds))) }
            catch { return }
            
            await dependencies.notify(
                events: [
                    ObservedEvent(
                        key: .conversationUpdated(groupSessionId),
                        value: ConversationEvent(id: groupSessionId, variant: .group, change: .proStatus)
                    )
                ]
            )
        }
    }
}

public extension LibSessionCacheType {
    /// Returns the member count, member limit and Pro status of a group whose configs are loaded, or `nil` if they aren't
    func groupMemberLimit(
        groupSessionId: SessionId,
        inputs: LibSession.GroupMemberLimit.Inputs
    ) -> LibSession.GroupMemberLimit? {
        guard
            case .groupInfo(let info) = config(for: .groupInfo, sessionId: groupSessionId),
            case .groupMembers(let members) = config(for: .groupMembers, sessionId: groupSessionId)
        else { return nil }
        
        return LibSession.groupMemberLimit(info: info, members: members, inputs: inputs)
    }
}

// MARK: - Group Members Handling

internal extension LibSession {
    static let columnsRelatedToGroupMembers: [ColumnExpression] = [
        GroupMember.Columns.role,
        GroupMember.Columns.roleStatus
    ]
}

// MARK: - Incoming Changes

internal extension LibSessionCacheType {
    func handleGroupMembersUpdate(
        _ db: ObservingDatabase,
        in config: LibSession.Config?,
        groupSessionId: SessionId,
        serverTimestampMs: Int64
    ) throws {
        guard configNeedsDump(config) else { return }
        guard case .groupMembers(let conf) = config else {
            throw LibSessionError.invalidConfigObject(wanted: .groupMembers, got: config)
        }
        
        // Get the two member sets
        let updatedMembers: Set<GroupMember> = try LibSession.extractMembers(from: conf, groupSessionId: groupSessionId)
        let existingMembers: Set<GroupMember> = (try? GroupMember
            .filter(GroupMember.Columns.groupId == groupSessionId.hexString)
            .fetchSet(db))
            .defaulting(to: [])
        let updatedStandardMemberIds: Set<String> = updatedMembers
            .filter { $0.role == .standard }
            .map { $0.profileId }
            .asSet()
        let updatedAdminMemberIds: Set<String> = updatedMembers
            .filter { $0.role == .admin }
            .map { $0.profileId }
            .asSet()

        // Add in any new members and remove any removed members
        let newMembers: Set<GroupMember> = updatedMembers.subtracting(existingMembers)
        let removedMembers: Set<GroupMember> = existingMembers.subtracting(updatedMembers)
        try newMembers.forEach { try $0.upsert(db) }
        
        try GroupMember
            .filter(GroupMember.Columns.groupId == groupSessionId.hexString)
            .filter(
                (
                    GroupMember.Columns.role == GroupMember.Role.standard &&
                    !updatedStandardMemberIds.contains(GroupMember.Columns.profileId)
                ) || (
                    GroupMember.Columns.role == GroupMember.Role.admin &&
                    !updatedAdminMemberIds.contains(GroupMember.Columns.profileId)
                )
            )
            .deleteAll(db)
        
        // Notify of any member/role changes
        newMembers.forEach { member in
            db.addGroupMemberEvent(
                profileId: member.profileId,
                threadId: groupSessionId.hexString,
                type: .created
            )
        }
        
        removedMembers.forEach { member in
            db.addGroupMemberEvent(
                profileId: member.profileId,
                threadId: groupSessionId.hexString,
                type: .deleted
            )
        }
        
        updatedMembers.forEach { member in
            guard
                let existingMember: GroupMember = existingMembers.first(where: { $0.profileId == member.profileId }), (
                    existingMember.role != member.role ||
                    existingMember.roleStatus != member.roleStatus
                )
            else { return }
            
            db.addGroupMemberEvent(
                profileId: member.profileId,
                threadId: groupSessionId.hexString,
                type: .updated(.role(role: member.role, status: member.roleStatus))
            )
        }
        
        /// The member count and which admins' proofs count both come from this config, so the group's member limit or Pro status
        /// may have changed
        db.addConversationEvent(
            id: groupSessionId.hexString,
            variant: .group,
            type: .updated(.proStatus)
        )
        
        // Schedule a job to process the removals
        if (try? LibSession.extractPendingRemovals(from: conf, groupSessionId: groupSessionId))?.isEmpty == false {
            dependencies[singleton: .jobRunner].add(
                db,
                job: Job(
                    variant: .processPendingGroupMemberRemovals,
                    threadId: groupSessionId.hexString,
                    details: ProcessPendingGroupMemberRemovalsJob.Details(
                        changeTimestampMs: serverTimestampMs
                    )
                )
            )
        }
        
        // If the current user is an admin but doesn't have the correct member state then update it now
        let maybeCurrentMember: GroupMember? = updatedMembers
            .first { member in member.profileId == userSessionId.hexString }
        let currentMemberHasAdminKey: Bool = isAdmin(groupSessionId: groupSessionId)
        
        if
            let currentMember: GroupMember = maybeCurrentMember,
            currentMemberHasAdminKey && (
                currentMember.role != .admin ||
                currentMember.roleStatus != .accepted
            )
        {
            try GroupMember
                .filter(GroupMember.Columns.profileId == userSessionId.hexString)
                .filter(GroupMember.Columns.groupId == groupSessionId.hexString)
                .updateAllAndConfig(
                    db,
                    [
                        (currentMember.role == .admin ? nil :
                            GroupMember.Columns.role.set(to: GroupMember.Role.admin)
                        ),
                        (currentMember.roleStatus == .accepted ? nil :
                            GroupMember.Columns.roleStatus.set(to: GroupMember.RoleStatus.accepted)
                        ),
                    ].compactMap { $0 },
                    using: dependencies
                )
            try LibSession.updateMemberStatus(
                memberId: userSessionId.hexString,
                role: .admin,
                status: .accepted,
                in: config
            )
            db.addGroupMemberEvent(
                profileId: userSessionId.hexString,
                threadId: groupSessionId.hexString,
                type: .updated(.role(role: .admin, status: .accepted))
            )
        }
        
        // If there were members then also extract and update the profile information for the members
        // if we don't have newer data locally
        guard !updatedMembers.isEmpty else { return }
        
        let groupProfiles: Set<Profile>? = try? LibSession.extractProfiles(
            from: conf,
            groupSessionId: groupSessionId
        )
        
        groupProfiles?.forEach { profile in
            try? Profile.updateIfNeeded(
                db,
                publicKey: profile.id,
                displayNameUpdate: .contactUpdate(profile.name),
                displayPictureUpdate: .contactUpdateTo(profile, fallback: .none),
                proUpdate: .none,    /// Syncing group member pro state is not supported (changes come from contacts or messages)
                profileUpdateTimestamp: profile.profileLastUpdated,
                currentUserSessionIds: [userSessionId.hexString],
                using: dependencies
            )
        }
    }
}

// MARK: - Outgoing Changes

internal extension LibSession {
    static func getMembers(
        groupSessionId: SessionId,
        using dependencies: Dependencies
    ) throws -> Set<GroupMember> {
        return try dependencies.mutate(cache: .libSession) { cache in
            guard let config: LibSession.Config = cache.config(for: .groupMembers, sessionId: groupSessionId) else {
                throw LibSessionError.invalidConfigObject(wanted: .groupMembers, got: nil)
            }
            guard case .groupMembers(let conf) = config else {
                throw LibSessionError.invalidConfigObject(wanted: .groupMembers, got: config)
            }
            
            return try extractMembers(
                from: conf,
                groupSessionId: groupSessionId
            )
        } ?? { throw LibSessionError.failedToRetrieveConfigData }()
    }
    
    static func getPendingMemberRemovals(
        groupSessionId: SessionId,
        using dependencies: Dependencies
    ) throws -> [String: GROUP_MEMBER_STATUS] {
        return try dependencies.mutate(cache: .libSession) { cache in
            guard let config: LibSession.Config = cache.config(for: .groupMembers, sessionId: groupSessionId) else {
                throw LibSessionError.invalidConfigObject(wanted: .groupMembers, got: nil)
            }
            guard case .groupMembers(let conf) = config else {
                throw LibSessionError.invalidConfigObject(wanted: .groupMembers, got: config)
            }
            
            return try extractPendingRemovals(
                from: conf,
                groupSessionId: groupSessionId
            )
        } ?? { throw LibSessionError.failedToRetrieveConfigData }()
    }
    
    static func addMembers(
        _ db: ObservingDatabase,
        groupSessionId: SessionId,
        members: [(id: String, profile: Profile?)],
        allowAccessToHistoricMessages: Bool,
        using dependencies: Dependencies
    ) throws {
        let limitInputs: GroupMemberLimit.Inputs = GroupMemberLimit.Inputs(using: dependencies)
        
        try dependencies.mutate(cache: .libSession) { cache in
            try cache.performAndPushChange(db, for: .groupMembers, sessionId: groupSessionId) { config in
                guard case .groupMembers(let conf) = config else {
                    throw LibSessionError.invalidConfigObject(wanted: .groupMembers, got: config)
                }
                
                /// The whole addition is refused if it doesn't fit, rather than adding as many as fit
                ///
                /// There is no status if the group's info config isn't loaded, and the addition isn't blocked on that
                if
                    let status: GroupMemberLimit = cache.groupMemberLimit(
                        groupSessionId: groupSessionId,
                        inputs: limitInputs
                    ),
                    !status.canAdd(
                        try LibSession.countOfNewlyCountingMembers(
                            in: conf,
                            memberIds: members.map { $0.id }.asSet()
                        )
                    )
                {
                    throw LibSessionError.groupMemberLimitReached
                }
                
                try members.forEach { memberId, profile in
                    var cMemberId: [CChar] = try memberId.cString(using: .utf8) ?? { throw LibSessionError.invalidCConversion }()
                    var member: config_group_member = config_group_member()
                    
                    guard groups_members_get_or_construct(conf, &member, &cMemberId) else {
                        throw LibSessionError(
                            conf,
                            fallbackError: .getOrConstructFailedUnexpectedly,
                            logMessage: "Failed to add member to group: \(groupSessionId), error"
                        )
                    }
                    
                    // Don't override the existing name with an empty one
                    if let memberName: String = profile?.name, !memberName.isEmpty {
                        member.set(\.name, to: memberName)
                    }
                    
                    if
                        let picUrl: String = profile?.displayPictureUrl,
                        let picKey: Data = profile?.displayPictureEncryptionKey,
                        !picUrl.isEmpty,
                        picKey.count == DisplayPictureManager.encryptionKeySize
                    {
                        member.set(\.profile_pic.url, to: picUrl)
                        member.set(\.profile_pic.key, to: picKey)
                    }
                    
                    member.set(\.supplement, to: allowAccessToHistoricMessages)
                    groups_members_set(conf, &member)
                    try LibSessionError.throwIfNeeded(conf)
                }
            }
        }
        
        /// The member count shown against the group's limit comes from this config rather than the database
        db.addConversationEvent(id: groupSessionId.hexString, variant: .group, type: .updated(.proStatus))
    }
    
    static func updateMemberStatus(
        _ db: ObservingDatabase,
        groupSessionId: SessionId,
        memberId: String,
        role: GroupMember.Role,
        status: GroupMember.RoleStatus,
        profile: Profile?,
        using dependencies: Dependencies
    ) throws {
        try dependencies.mutate(cache: .libSession) { cache in
            try cache.performAndPushChange(db, for: .groupMembers, sessionId: groupSessionId) { config in
                try LibSession.updateMemberStatus(memberId: memberId, role: role, status: status, in: config)
                try LibSession.updateMemberProfile(memberId: memberId, profile: profile, in: config)
            }
        }
    }
    
    static func updateMemberStatus(
        memberId: String,
        role: GroupMember.Role,
        status: GroupMember.RoleStatus,
        in config: Config?
    ) throws {
        guard case .groupMembers(let conf) = config else {
            throw LibSessionError.invalidConfigObject(wanted: .groupMembers, got: config)
        }
        
        // Only update members if they already exist in the group
        var cMemberId: [CChar] = try memberId.cString(using: .utf8) ?? { throw LibSessionError.invalidCConversion }()
        
        // Update the role and status to match
        switch (role, status) {
            case (.admin, .accepted): groups_members_set_promotion_accepted(conf, &cMemberId)
            case (.admin, .failed): groups_members_set_promotion_failed(conf, &cMemberId)
            case (.admin, .pending): groups_members_set_promotion_sent(conf, &cMemberId)
            case (.admin, .notSentYet), (.admin, .sending): groups_members_set_promoted(conf, &cMemberId)
            
            case (_, .accepted): groups_members_set_invite_accepted(conf, &cMemberId)
            case (_, .failed): groups_members_set_invite_failed(conf, &cMemberId)
            case (_, .pending): groups_members_set_invite_sent(conf, &cMemberId)
            case (_, .notSentYet), (_, .sending): groups_members_set_invite_not_sent(conf, &cMemberId)
            case (_, .pendingRemoval), (_, .unknown): break // Unknown or permanent states
        }
        
        try LibSessionError.throwIfNeeded(conf)
    }
    
    static func updateMemberProfile(
        _ db: ObservingDatabase,
        groupSessionId: SessionId,
        memberId: String,
        profile: Profile?,
        using dependencies: Dependencies
    ) throws {
        try dependencies.mutate(cache: .libSession) { cache in
            try cache.performAndPushChange(db, for: .groupMembers, sessionId: groupSessionId) { config in
                try LibSession.updateMemberProfile(memberId: memberId, profile: profile, in: config)
            }
        }
    }
    
    static func updateMemberProfile(
        memberId: String,
        profile: Profile?,
        in config: Config?
    ) throws {
        guard let profile: Profile = profile else { return }
        guard case .groupMembers(let conf) = config else {
            throw LibSessionError.invalidConfigObject(wanted: .groupMembers, got: config)
        }
        
        // Only update members if they already exist in the group
        var cMemberId: [CChar] = try memberId.cString(using: .utf8) ?? { throw LibSessionError.invalidCConversion }()
        var groupMember: config_group_member = config_group_member()
        
        // If the member doesn't exist then do nothing
        guard groups_members_get(conf, &groupMember, &cMemberId) else { return }
        
        groupMember.set(\.name, to: profile.name)
        
        if profile.displayPictureUrl != nil && profile.displayPictureEncryptionKey != nil {
            groupMember.set(\.profile_pic.url, to: profile.displayPictureUrl)
            groupMember.set(\.profile_pic.key, to: profile.displayPictureEncryptionKey)
        }
        
        groups_members_set(conf, &groupMember)
        try? LibSessionError.throwIfNeeded(conf)
    }
    
    static func flagMembersForRemoval(
        _ db: ObservingDatabase,
        groupSessionId: SessionId,
        memberIds: Set<String>,
        removeMessages: Bool,
        using dependencies: Dependencies
    ) throws {
        try dependencies.mutate(cache: .libSession) { cache in
            try cache.performAndPushChange(db, for: .groupMembers, sessionId: groupSessionId) { config in
                guard case .groupMembers(let conf) = config else {
                    throw LibSessionError.invalidConfigObject(wanted: .groupMembers, got: config)
                }
                
                try memberIds.forEach { memberId in
                    // Only update members if they already exist in the group
                    var cMemberId: [CChar] = try memberId.cString(using: .utf8) ?? { throw LibSessionError.invalidCConversion }()
                    groups_members_set_removed(conf, &cMemberId, removeMessages)
                    try LibSessionError.throwIfNeeded(conf)
                }
            }
        }
        
        /// The member count shown against the group's limit comes from this config rather than the database
        db.addConversationEvent(id: groupSessionId.hexString, variant: .group, type: .updated(.proStatus))
    }
    
    static func removeMembers(
        _ db: ObservingDatabase,
        groupSessionId: SessionId,
        memberIds: Set<String>,
        using dependencies: Dependencies
    ) throws {
        try dependencies.mutate(cache: .libSession) { cache in
            try cache.performAndPushChange(db, for: .groupMembers, sessionId: groupSessionId) { config in
                guard case .groupMembers(let conf) = config else {
                    throw LibSessionError.invalidConfigObject(wanted: .groupMembers, got: config)
                }
                
                try memberIds.forEach { memberId in
                    var cMemberId: [CChar] = try memberId.cString(using: .utf8) ?? { throw LibSessionError.invalidCConversion }()
                    
                    groups_members_erase(conf, &cMemberId)
                }
            }
        }
        
        /// The member count shown against the group's limit comes from this config rather than the database
        db.addConversationEvent(id: groupSessionId.hexString, variant: .group, type: .updated(.proStatus))
    }
    
    static func updatingGroupMembers<T>(
        _ db: ObservingDatabase,
        _ updated: [T],
        using dependencies: Dependencies
    ) throws -> [T] {
        guard let updatedMembers: [GroupMember] = updated as? [GroupMember] else { throw StorageError.generic }
        
        // Exclude legacy groups as they aren't managed via SessionUtil and groups where the current user
        // isn't an admin (non-admins can't update `GroupMembers` anyway)
        let targetMembers: [GroupMember] = updatedMembers
            .filter { (try? SessionId(from: $0.groupId))?.prefix == .group }
            .filter { member in
                dependencies.mutate(cache: .libSession, { cache in
                    cache.isAdmin(groupSessionId: SessionId(.group, hex: member.groupId))
                })
            }
        
        // If we only updated the current user contact then no need to continue
        guard
            !targetMembers.isEmpty,
            let groupSessionId: SessionId = targetMembers.first.map({ try? SessionId(from: $0.groupId) }),
            groupSessionId.prefix == .group
        else { return updated }
        
        // Loop through each of the groups and update their settings
        try targetMembers.forEach { member in
            try dependencies.mutate(cache: .libSession) { cache in
                try cache.performAndPushChange(db, for: .groupMembers, sessionId: groupSessionId) { config in
                    try LibSession.updateMemberStatus(
                        memberId: member.profileId,
                        role: member.role,
                        status: member.roleStatus,
                        in: config
                    )
                }
            }
        }
        
        return updated
    }
}

// MARK: - MemberData

private struct MemberData {
    let memberId: String
    let profile: Profile?
    let admin: Bool
    let invited: Int32
    let promoted: Int32
}

// MARK: - Convenience

internal extension LibSession {
    static func isSupplementalMember(
        groupSessionId: SessionId,
        memberId: String,
        using dependencies: Dependencies
    ) -> Bool {
        return dependencies.mutate(cache: .libSession) { cache in
            var member: config_group_member = config_group_member()
            
            guard
                let cMemberId: [CChar] = memberId.cString(using: .utf8),
                let config: Config = cache.config(for: .groupMembers, sessionId: groupSessionId),
                case .groupMembers(let conf) = config,
                groups_members_get(conf, &member, cMemberId)
            else { return false }
            
            return member.supplement
        }
    }
    
    /// Returns how many of `memberIds` would newly count toward the group's member limit if they were added, which is every id that
    /// isn't a member yet and every member marked for removal
    static func countOfNewlyCountingMembers(
        in conf: UnsafeMutablePointer<config_object>?,
        memberIds: Set<String>
    ) throws -> Int {
        return try memberIds.filter { memberId in
            var cMemberId: [CChar] = try memberId.cString(using: .utf8) ?? { throw LibSessionError.invalidCConversion }()
            var member: config_group_member = config_group_member()
            
            guard groups_members_get(conf, &member, &cMemberId) else { return true }
            
            return groups_members_get_status(conf, &member).isRemoveStatus
        }.count
    }
    
    static func extractMembers(
        from conf: UnsafeMutablePointer<config_object>?,
        groupSessionId: SessionId
    ) throws -> Set<GroupMember> {
        var infiniteLoopGuard: Int = 0
        var result: [GroupMember] = []
        var member: config_group_member = config_group_member()
        let membersIterator: UnsafeMutablePointer<groups_members_iterator> = groups_members_iterator_new(conf)
        
        while !groups_members_iterator_done(membersIterator, &member) {
            try LibSession.checkLoopLimitReached(&infiniteLoopGuard, for: .groupMembers)
            let status: GROUP_MEMBER_STATUS = groups_members_get_status(conf, &member)
            
            // Ignore members pending removal
            guard !status.isRemoveStatus else {
                groups_members_iterator_advance(membersIterator)
                continue
            }
            
            result.append(
                GroupMember(
                    groupId: groupSessionId.hexString,
                    profileId: member.get(\.session_id),
                    role: (status.isAdmin(member.get(\.admin)) ? .admin : .standard),
                    roleStatus: status.roleStatus,
                    isHidden: false
                )
            )
            
            groups_members_iterator_advance(membersIterator)
        }
        groups_members_iterator_free(membersIterator) // Need to free the iterator
        
        return result.asSet()
    }
    
    static func extractPendingRemovals(
        from conf: UnsafeMutablePointer<config_object>?,
        groupSessionId: SessionId
    ) throws -> [String: GROUP_MEMBER_STATUS] {
        var infiniteLoopGuard: Int = 0
        var result: [String: GROUP_MEMBER_STATUS] = [:]
        var member: config_group_member = config_group_member()
        let membersIterator: UnsafeMutablePointer<groups_members_iterator> = groups_members_iterator_new(conf)
        
        while !groups_members_iterator_done(membersIterator, &member) {
            try LibSession.checkLoopLimitReached(&infiniteLoopGuard, for: .groupMembers)
            let status: GROUP_MEMBER_STATUS = groups_members_get_status(conf, &member)
            
            guard status.isRemoveStatus else {
                groups_members_iterator_advance(membersIterator)
                continue
            }
            
            result[member.get(\.session_id)] = status
            groups_members_iterator_advance(membersIterator)
        }
        groups_members_iterator_free(membersIterator) // Need to free the iterator
        
        return result
    }
    
    static func extractProfiles(
        from conf: UnsafeMutablePointer<config_object>?,
        groupSessionId: SessionId
    ) throws -> Set<Profile> {
        var infiniteLoopGuard: Int = 0
        var result: [Profile] = []
        var member: config_group_member = config_group_member()
        let membersIterator: UnsafeMutablePointer<groups_members_iterator> = groups_members_iterator_new(conf)
        
        while !groups_members_iterator_done(membersIterator, &member) {
            try LibSession.checkLoopLimitReached(&infiniteLoopGuard, for: .groupMembers)
            
            // Ignore members pending removal
            guard member.removed == 0 else {
                groups_members_iterator_advance(membersIterator)
                continue
            }
            
            result.append(
                Profile.with(
                    id: member.get(\.session_id),
                    name: member.get(\.name),
                    nickname: nil,
                    displayPictureUrl: member.get(\.profile_pic.url, nullIfEmpty: true),
                    displayPictureEncryptionKey: (member.get(\.profile_pic.url, nullIfEmpty: true) == nil ? nil :
                        member.get(\.profile_pic.key)
                    ),
                    profileLastUpdated: TimeInterval(member.profile_updated)
                )
            )
            
            groups_members_iterator_advance(membersIterator)
        }
        groups_members_iterator_free(membersIterator) // Need to free the iterator
        
        return result.asSet()
    }
}

fileprivate extension GROUP_MEMBER_STATUS {
    func isAdmin(_ memberAdminFlag: Bool) -> Bool {
        switch self {
            case GROUP_MEMBER_STATUS_PROMOTION_UNKNOWN, GROUP_MEMBER_STATUS_PROMOTION_NOT_SENT,
                GROUP_MEMBER_STATUS_PROMOTION_FAILED, GROUP_MEMBER_STATUS_PROMOTION_SENT,
                GROUP_MEMBER_STATUS_PROMOTION_ACCEPTED:
                return true
                
            default: return memberAdminFlag
        }
    }
    
    var roleStatus: GroupMember.RoleStatus {
        switch self {
            case GROUP_MEMBER_STATUS_INVITE_NOT_SENT, GROUP_MEMBER_STATUS_PROMOTION_NOT_SENT:
                return .notSentYet
                
            case GROUP_MEMBER_STATUS_INVITE_SENDING, GROUP_MEMBER_STATUS_PROMOTION_SENDING:
                return .sending
            
            case GROUP_MEMBER_STATUS_INVITE_ACCEPTED, GROUP_MEMBER_STATUS_PROMOTION_ACCEPTED:
                return .accepted
                
            case GROUP_MEMBER_STATUS_INVITE_FAILED, GROUP_MEMBER_STATUS_PROMOTION_FAILED:
                return .failed
            
            case GROUP_MEMBER_STATUS_INVITE_SENT, GROUP_MEMBER_STATUS_PROMOTION_SENT:
                return .pending
                
            case GROUP_MEMBER_STATUS_REMOVED, GROUP_MEMBER_STATUS_REMOVED_MEMBER_AND_MESSAGES,
                GROUP_MEMBER_STATUS_REMOVED_UNKNOWN:
                return .pendingRemoval
                
            case GROUP_MEMBER_STATUS_INVITE_UNKNOWN, GROUP_MEMBER_STATUS_PROMOTION_UNKNOWN:
                return .unknown
            
            // Default to "accepted" as that's what the `libSession.groups.member.status()` function does
            default: return .accepted
        }
    }
    
    var isRemoveStatus: Bool {
        switch self {
            case GROUP_MEMBER_STATUS_REMOVED, GROUP_MEMBER_STATUS_REMOVED_UNKNOWN,
                GROUP_MEMBER_STATUS_REMOVED_MEMBER_AND_MESSAGES:
                return true
                
            default: return false
        }
    }
}

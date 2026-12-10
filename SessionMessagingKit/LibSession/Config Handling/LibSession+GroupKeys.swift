// Copyright © 2023 Rangeproof Pty Ltd. All rights reserved.

import Foundation
import GRDB
import SessionUtil
import SessionUtilitiesKit

// MARK: - Size Restrictions

public extension LibSession {
    static var sizeAuthDataBytes: Int { 100 }
    static var sizeSubaccountBytes: Int { 36 }
    static var sizeSubaccountSigBytes: Int { 64 }
    static var sizeSubaccountSignatureBytes: Int { 64 }
}

// MARK: - Group Keys Handling

internal extension LibSession {
    /// `libSession` manages keys entirely so there is no need for a DB presence
    static let columnsRelatedToGroupKeys: [ColumnExpression] = []
}

// MARK: - Incoming Changes

internal extension LibSessionCacheType {
    func handleGroupKeysUpdate(
        _ db: ObservingDatabase,
        in config: LibSession.Config?,
        groupSessionId: SessionId
    ) throws {
        guard case .groupKeys = config else {
            throw LibSessionError.invalidConfigObject(wanted: .groupKeys, got: config)
        }
        
        /// If the group had been flagged as "expired" (because it got no config messages when initially polling) then receiving a config
        /// message means the group is no longer expired, so update it's state
        let groupFlaggedAsExpired: Bool = (try? ClosedGroup
            .filter(id: groupSessionId.hexString)
            .select(.expired)
            .asRequest(of: Bool.self)
            .fetchOne(db))
            .defaulting(to: false)
        
        if groupFlaggedAsExpired {
            try ClosedGroup
                .filter(id: groupSessionId.hexString)
                .updateAllAndConfig(
                    db,
                    ClosedGroup.Columns.expired.set(to: false),
                    using: dependencies
                )
        }

        /// A merge never rekeys, even when libSession asks for a rekey after it. The rekey encrypts the new key to this device's
        /// members view, and the members message that came with these keys messages may not have merged yet. The poll acts on
        /// the request once it has taken in everything it fetched (see `SwarmPollerType.rekeyIfKeysNeedIt`).
    }
}

internal extension LibSession {
    /// Returns whether libSession asks this device to rekey the group
    ///
    /// libSession asks only an admin. It asks when two rekeys collided at the same generation, and when the supplementals
    /// against the newest generation outweigh a full rekey message and no rekey is pending.
    static func groupKeysNeedRekey(groupSessionId: SessionId, using dependencies: Dependencies) -> Bool {
        return dependencies.mutate(cache: .libSession) { cache in
            guard case .groupKeys(let conf, _, _) = cache.config(for: .groupKeys, sessionId: groupSessionId) else {
                return false
            }

            return groups_keys_needs_rekey(conf)
        }
    }

    /// Returns whether this device has made a rekey whose keys message it has not loaded back from the swarm yet
    ///
    /// libSession has a pending keys message for the config push only in that time.
    static func groupKeysRekeyIsPending(groupSessionId: SessionId, using dependencies: Dependencies) -> Bool {
        return dependencies.mutate(cache: .libSession) { cache in
            groupKeysRekeyIsPending(groupSessionId: groupSessionId, in: cache)
        }
    }

    /// Returns whether this device has made a rekey whose keys message it has not loaded back from the swarm yet, for a
    /// caller that already holds the cache
    static func groupKeysRekeyIsPending(groupSessionId: SessionId, in cache: LibSessionCacheType) -> Bool {
        return (cache.config(for: .groupKeys, sessionId: groupSessionId)?.needsPush == true)
    }
}

// MARK: - Outgoing Changes

public extension LibSession.Cache {
    func loadAdminKey(
        groupIdentitySeed: Data,
        groupSessionId: SessionId
    ) throws {
        guard let config: LibSession.Config = config(for: .groupKeys, sessionId: groupSessionId) else {
            throw LibSessionError.invalidConfigObject(wanted: .groupKeys, got: nil)
        }
        guard case .groupKeys(let conf, let infoConf, let membersConf) = config else {
            throw LibSessionError.invalidConfigObject(wanted: .groupKeys, got: config)
        }
        
        var identitySeed: [UInt8] = Array(groupIdentitySeed)
        groups_keys_load_admin_key(conf, &identitySeed, infoConf, membersConf)
        try LibSessionError.throwIfNeeded(conf)
    }
}

internal extension LibSession {
    static func rekey(
        _ db: ObservingDatabase,
        groupSessionId: SessionId,
        using dependencies: Dependencies
    ) throws {
        try dependencies.mutate(cache: .libSession) { cache in
            try cache.performAndPushChange(db, for: .groupKeys, sessionId: groupSessionId) { config in
                guard case .groupKeys(let conf, let infoConf, let membersConf) = config else {
                    throw LibSessionError.invalidConfigObject(wanted: .groupKeys, got: config)
                }
                
                // Performing a `rekey` returns the updated key data which we don't use directly, this updated
                // key will now be returned by `groups_keys_pending_config` which the `ConfigurationSyncJob` uses
                // when generating pending changes for group keys so we don't need to push it directly
                var pushResult: UnsafePointer<UInt8>? = nil
                var pushResultLen: Int = 0
                guard groups_keys_rekey(conf, infoConf, membersConf, &pushResult, &pushResultLen) else {
                    throw LibSessionError.failedToRekeyGroup
                }
            }
        }
    }
    
    static func keySupplement(
        _ db: ObservingDatabase,
        groupSessionId: SessionId,
        memberIds: Set<String>,
        using dependencies: Dependencies
    ) throws -> Data {
        return try dependencies.mutate(cache: .libSession) { cache in
            guard let config: LibSession.Config = cache.config(for: .groupKeys, sessionId: groupSessionId) else {
                throw LibSessionError.invalidConfigObject(wanted: .groupKeys, got: nil)
            }
            guard case .groupKeys(let conf, _, _) = config else {
                throw LibSessionError.invalidConfigObject(wanted: .groupKeys, got: config)
            }
            
            return try memberIds.withUnsafeCStrArray { cMemberIds in
                /// Performing a `key_supplement` returns the supplemental key changes, since our state doesn't care about the
                /// `GROUP_KEYS` needed for other members this change won't result in the `GROUP_KEYS` config going into a pending
                /// state or the `ConfigurationSyncJob` getting triggered so return the data so that the caller can push it directly
                var cSupplementData: UnsafeMutablePointer<UInt8>!
                var cSupplementDataLen: Int = 0
                
                guard
                    groups_keys_key_supplement(conf, cMemberIds.baseAddress, cMemberIds.count, &cSupplementData, &cSupplementDataLen),
                    let cSupplementData: UnsafeMutablePointer<UInt8> = cSupplementData
                else { throw LibSessionError.failedToKeySupplementGroup }
                
                // Must free on success
                let supplementData: Data = Data(
                    bytes: cSupplementData,
                    count: cSupplementDataLen
                )
                free(UnsafeMutableRawPointer(mutating: cSupplementData))
                
                return supplementData
            }
        }
    }
    
    static func loadAdminKey(
        _ db: ObservingDatabase,
        groupIdentitySeed: Data,
        groupSessionId: SessionId,
        using dependencies: Dependencies
    ) throws {
        try dependencies.mutate(cache: .libSession) { cache in
            /// Disable the admin check because we are about to convert the user to being an admin and it's guaranteed to fail
            try cache.withCustomBehaviour(.skipGroupAdminCheck, for: groupSessionId) {
                try cache.performAndPushChange(db, for: .groupKeys, sessionId: groupSessionId) { _ in
                    try cache.loadAdminKey(groupIdentitySeed: groupIdentitySeed, groupSessionId: groupSessionId)
                }
            }
        }
    }
    
    static func numKeys(
        groupSessionId: SessionId,
        using dependencies: Dependencies
    ) throws -> Int {
        return try dependencies.mutate(cache: .libSession) { cache in
            guard let config: LibSession.Config = cache.config(for: .groupKeys, sessionId: groupSessionId) else {
                throw LibSessionError.invalidConfigObject(wanted: .groupKeys, got: nil)
            }
            guard case .groupKeys(let conf, _, _) = config else {
                throw LibSessionError.invalidConfigObject(wanted: .groupKeys, got: config)
            }
            
            return Int(groups_keys_size(conf))
        }
    }
    
    static func currentGeneration(
        groupSessionId: SessionId,
        using dependencies: Dependencies
    ) throws -> Int {
        return try dependencies.mutate(cache: .libSession) { cache in
            guard let config: LibSession.Config = cache.config(for: .groupKeys, sessionId: groupSessionId) else {
                throw LibSessionError.invalidConfigObject(wanted: .groupKeys, got: nil)
            }
            guard case .groupKeys(let conf, _, _) = config else {
                throw LibSessionError.invalidConfigObject(wanted: .groupKeys, got: config)
            }
            
            return Int(groups_keys_current_generation(conf))
        }
    }
}

// MARK: - State Accses

public extension LibSession.Cache {
    func latestGroupKey(groupSessionId: SessionId) throws -> [UInt8] {
        guard let config: LibSession.Config = config(for: .groupKeys, sessionId: groupSessionId) else {
            throw LibSessionError.invalidConfigObject(wanted: .groupKeys, got: nil)
        }
        guard case .groupKeys(let conf, _, _) = config else {
            throw LibSessionError.invalidConfigObject(wanted: .groupKeys, got: config)
        }
        
        let result: span_u8 = groups_keys_group_enc_key(conf);
        
        guard result.size > 0 else { throw CryptoError.invalidKey }
        
        return Array(UnsafeBufferPointer(start: result.data, count: result.size))
    }
    
    func allActiveGroupKeys(groupSessionId: SessionId) throws -> [[UInt8]] {
        guard let config: LibSession.Config = config(for: .groupKeys, sessionId: groupSessionId) else {
            throw LibSessionError.invalidConfigObject(wanted: .groupKeys, got: nil)
        }
        guard case .groupKeys(let conf, _, _) = config else {
            throw LibSessionError.invalidConfigObject(wanted: .groupKeys, got: config)
        }
        
        /// Get the number of active keys first, if there aren't any then no need to allocate anything
        let activeKeys: Int = groups_keys_size(conf)
        
        guard activeKeys > 0 else { return [] }
        
        let destBuffer = UnsafeMutableBufferPointer<span_u8>.allocate(capacity: activeKeys)
        defer { destBuffer.deallocate() }
        
        destBuffer.initialize(repeating: span_u8())
        
        let numKeys: Int = groups_keys_get_keys(conf, 0, destBuffer.baseAddress, activeKeys)
        var keys: [[UInt8]] = []
        keys.reserveCapacity(numKeys)
        
        for i in 0..<numKeys {
            let span: span_u8 = destBuffer[i]
            
            guard let data = span.data else { continue }
            
            let keyBytes: [UInt8] = Array(UnsafeBufferPointer(start: data, count: span.size))
            keys.append(keyBytes)
        }
        
        return keys
    }
    
    func isAdmin(groupSessionId: SessionId) -> Bool {
        guard case .groupKeys(let conf, _, _) = config(for: .groupKeys, sessionId: groupSessionId) else {
            return false
        }
        
        return groups_keys_is_admin(conf)
    }
}

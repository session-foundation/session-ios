// Copyright © 2025 Rangeproof Pty Ltd. All rights reserved.

import Foundation
import GRDB
import SessionNetworkingKit
import SessionUtilitiesKit

// MARK: - Singleton

public extension Singleton {
    static let extensionHelper: SingletonConfig<ExtensionHelperType> = Dependencies.create(
        identifier: "extensionHelper",
        // TODO: [Database Relocation] Might be good to add a mechanism to check if we can access the AppGroup and, if not, create a NoopExtensionHelper (to better support side-loading the app)
        createInstance: { dependencies, _ in ExtensionHelper(using: dependencies) }
    )
}

// MARK: - KeychainStorage

// stringlint:ignore_contents
public extension KeychainStorage.DataKey {
    static let extensionEncryptionKey: Self = "ExtensionEncryptionKeyKey"
}

// MARK: - Log.Category

private extension Log.Category {
    static let cat: Log.Category = .create("ExtensionHelper", defaultLevel: .info)
}

// MARK: - ExtensionHelper

public class ExtensionHelper: ExtensionHelperType {
    // stringlint:ignore_start
    private lazy var cacheDirectoryPath: String = "\(dependencies[singleton: .fileManager].appSharedDataDirectoryPath)/extensionCache"
    private lazy var metadataPath: String = "\(cacheDirectoryPath)/metadata"
    private lazy var conversationsPath: String = "\(cacheDirectoryPath)/conversations"
    private lazy var notificationSettingsPath: String = "\(cacheDirectoryPath)/notificationSettings"
    private let conversationConfigDir: String = "config"
    private let conversationReadDir: String = "read"
    private let conversationUnreadDir: String = "unread"
    private let conversationDedupeDir: String = "dedupe"
    private let conversationMessageRequestStub: String = "messageRequest"
    private let encryptionKeyLength: Int = 32
    // stringlint:ignore_stop
    
    private let dependencies: Dependencies

    /// Several entry points can start a load at once - the app launching, the scene becoming active, and a notification tap going through
    /// `waitUntilMessagesAreLoaded` (which bypasses `SceneDelegate.scheduleLoadMessages` entirely, so its task cancellation
    /// cannot serialise them). Concurrent runs enumerate, decrypt and import the same files, which doubles the work and makes the
    /// import logs read as though twice as many messages arrived
    @ThreadSafeObject private var currentLoadMessagesTask: Task<Void, Error>?

    // MARK: - Initialization
    
    init(using dependencies: Dependencies) {
        self.dependencies = dependencies
    }
    
    // MARK: - File Management
    
    // stringlint:ignore_contents
    private func conversationPath(_ threadId: String) -> String? {
        guard
            let hash: [UInt8] = dependencies[singleton: .crypto].generate(
                .hash(message: Array("ConvoIdSalt-\(threadId)".utf8))
            )
        else { return nil }
        
        return URL(fileURLWithPath: conversationsPath)
            .appendingPathComponent(hash.toHexString())
            .path
    }
    
    private func write(data: Data, to path: String, modifiedDate: Date? = nil) throws {
        /// Load in the data and `encKey` and reset the `encKey` as soon as the function ends
        guard
            var encKey: [UInt8] = (try? dependencies[singleton: .keychain]
                .getOrGenerateEncryptionKey(
                    forKey: .extensionEncryptionKey,
                    length: encryptionKeyLength,
                    cat: .cat
                )).map({ Array($0) })
        else { throw ExtensionHelperError.noEncryptionKey }
        defer { encKey.resetBytes(in: 0..<encKey.count) }
        
        /// Generate the `ciphertext`
        let ciphertext: Data = try dependencies[singleton: .crypto].tryGenerate(
            .ciphertextWithXChaCha20(
                plaintext: data,
                encKey: encKey
            )
        )
        
        /// Write the data to a temporary file first, then remove any existing file and move the temporary file to the final path
        let tmpPath: String = dependencies[singleton: .fileManager].temporaryFilePath(fileExtension: nil)
        let parentDirectory: String = URL(fileURLWithPath: path)
            .deletingLastPathComponent()
            .path
        
        func attemptMove() throws {
            try dependencies[singleton: .fileManager].ensureDirectoryExists(at: parentDirectory)
            try dependencies[singleton: .fileManager].protectFileOrFolder(at: parentDirectory)
            try dependencies[singleton: .fileManager].write(data: ciphertext, toPath: tmpPath)
        }
        
        /// There is a race condition that could occur where the directory gets removed just before we try to write, in order to try to
        /// prevent that we will try to move the file, and if that fails we will try one more time
        do { try attemptMove() }
        catch {
            do {
                try attemptMove()
                Log.warn(.cat, "Attempting to recover from potential directory deletion race condition.")
            }
            catch {
                try? dependencies[singleton: .fileManager].removeItem(atPath: tmpPath)
                throw ExtensionHelperError.failedToWriteToFile(error)
            }
        }
        
        _ = try dependencies[singleton: .fileManager].replaceItem(atPath: path, withItemAtPath: tmpPath)
        
        /// Need to update the `fileProtectionType` of the written file because as of `iOS 26` it seems to retain the setting
        /// from the original storage directory instead if inheriting the setting of the current directory (and since we write to a temporary
        /// directory it defaults to having `complete` protection instead of `completeUntilFirstUserAuthentication`)
        try? dependencies[singleton: .fileManager].protectFileOrFolder(at: path)

        /// Moving the temporary file into place gives it a fresh modification date, so a caller-supplied date **must** be applied after
        /// the move rather than to the temporary file - applying it earlier is silently overwritten with the time of the write
        if let modifiedDate: Date = modifiedDate {
            try dependencies[singleton: .fileManager].setAttributes(
                [.modificationDate: modifiedDate],
                ofItemAtPath: path
            )
        }
    }
    
    private func read(from path: String, usingKey encKey: [UInt8]) throws -> Data {
        let ciphertext: Data
        
        do { ciphertext = try dependencies[singleton: .fileManager].contents(atPath: path) }
        catch {
            Log.error(.cat, "Failed to read contents of file due to error: \(error)")
            throw ExtensionHelperError.failedToReadFromFile
        }
        
        guard let plaintext: Data = dependencies[singleton: .crypto].generate(
            .plaintextWithXChaCha20(
                ciphertext: ciphertext,
                encKey: encKey
            )
        ) else {
            Log.error(.cat, "Failed to decrypt contents of file")
            throw ExtensionHelperError.failedToReadFromFile
        }
        
        return plaintext
    }
    
    /// Doesn't check `fileExists` first because a missing file already makes `attributesOfItem` throw, and this runs once per
    /// dedupe file on every push
    private func createdTimestamp(for path: String) -> TimeInterval? {
        return ((try? dependencies[singleton: .fileManager]
            .attributesOfItem(atPath: path)
            .getting(.creationDate) as? Date)?
            .timeIntervalSince1970)
    }
    
    public func lastModifiedTimestamp(for path: String) -> TimeInterval? {
        guard dependencies[singleton: .fileManager].fileExists(atPath: path) else { return nil }
        
        return ((try? dependencies[singleton: .fileManager]
            .attributesOfItem(atPath: path)
            .getting(.modificationDate) as? Date)?
            .timeIntervalSince1970)
    }
    
    public func deleteCache() {
        try? dependencies[singleton: .fileManager].removeItem(atPath: cacheDirectoryPath)
    }
    
    // MARK: - User Metadata
    
    public func saveUserMetadata(
        sessionId: SessionId,
        ed25519SecretKey: [UInt8],
        unreadCount: Int?
    ) throws {
        /// The file this replaces may hold the only copy of the user's key outside the database, so an empty key must never be
        /// written over it - there is no legitimate reason to, since removing the account deletes the whole cache instead
        guard !ed25519SecretKey.isEmpty else { throw ExtensionHelperError.noUserToSave }

        let metadata: UserMetadata = UserMetadata(
            sessionId: sessionId,
            ed25519SecretKey: ed25519SecretKey,
            unreadCount: (unreadCount ?? 0)
        )
        
        guard let metadataAsData: Data = try? JSONEncoder(using: dependencies).encode(metadata) else { return }
        
        try write(data: metadataAsData, to: metadataPath)
    }
    
    public func userMetadataExists() -> Bool {
        return dependencies[singleton: .fileManager].fileExists(atPath: metadataPath)
    }
    
    public func loadUserMetadata() -> UserMetadata? {
        /// Load in the data and `encKey` and reset the `encKey` as soon as the function ends
        guard var encKey: [UInt8] = (try? dependencies[singleton: .keychain].getOrGenerateEncryptionKey(
            forKey: .extensionEncryptionKey,
            length: encryptionKeyLength,
            cat: .cat
        )).map({ Array($0) }) else {
            Log.error(.cat, "Failed to retrieve encryption key when loading UserMetadata")
            return nil
        }
        defer { encKey.resetBytes(in: 0..<encKey.count) }
        guard let plaintext: Data = try? read(from: metadataPath, usingKey: encKey) else { return nil }
        
        do {
            return try JSONDecoder(using: dependencies)
                .decode(UserMetadata.self, from: plaintext)
        }
        catch {
            Log.error(.cat, "Failed to parse UserMetadata")
            return nil
        }
    }
    
    // MARK: - Deduping
    
    // stringlint:ignore_contents
    private func dedupeRecordPath(_ threadId: String, _ uniqueIdentifier: String) -> String? {
        return conversationPath(threadId).flatMap { dedupeRecordPath(conversationPath: $0, uniqueIdentifier) }
    }
    
    // stringlint:ignore_contents
    private func dedupeRecordPath(conversationPath: String, _ uniqueIdentifier: String) -> String? {
        guard
            let hash: [UInt8] = dependencies[singleton: .crypto].generate(
                .hash(message: Array("DedupeRecordSalt-\(uniqueIdentifier)".utf8))
            )
        else { return nil }
        
        return URL(fileURLWithPath: conversationPath)
            .appendingPathComponent(conversationDedupeDir)
            .appendingPathComponent(hash.toHexString())
            .path
    }
    
    // stringlint:ignore_contents
    private func lastClearedRecordPath(conversationPath: String) -> String? {
        guard
            let hash: [UInt8] = dependencies[singleton: .crypto].generate(
                .hash(message: Array("LastClearedSalt-\(conversationPath)".utf8))
            )
        else { return nil }
        
        return URL(fileURLWithPath: conversationPath)
            .appendingPathComponent(conversationDedupeDir)
            .appendingPathComponent(hash.toHexString())
            .path
    }
    
    /// Stops counting at `limit` because the callers only need to compare against a known number, and a conversation can hold
    /// far more dedupe records than that
    private func dedupeRecordCountSinceLastCleared(conversationPath: String, upTo limit: Int) -> Int {
        /// Using `lastModified` for the `lastClearedRecord` because if the file already existed when clearing then it's
        /// `created` timestamp wouldn't get updated
        let lastClearedPath: String? = lastClearedRecordPath(conversationPath: conversationPath)
        let lastClearedTimestamp: TimeInterval = lastClearedPath
            .map { lastModifiedTimestamp(for: $0) }
            .defaulting(to: 0)
        let dedupePath: String = URL(fileURLWithPath: conversationPath)
            .appendingPathComponent(conversationDedupeDir)
            .path
        
        let fileHashes: [String] = (try? dependencies[singleton: .fileManager]
            .contentsOfDirectory(atPath: dedupePath))
            .defaulting(to: [])
        var count: Int = 0
        
        for fileHash in fileHashes where count < limit {
            let filePath: String = URL(fileURLWithPath: dedupePath).appendingPathComponent(fileHash).path
            
            /// Ignore the `lastClearedPath` since it doesn't represent a message and add a `100 millisecond` buffer
            /// to account for different write times of the separate files
            guard
                filePath != lastClearedPath,
                let fileCreatedTimestamp: TimeInterval = createdTimestamp(for: filePath),
                fileCreatedTimestamp >= (lastClearedTimestamp - 0.1)
            else { continue }
            
            count += 1
        }
        
        return count
    }
    
    public func hasDedupeRecordSinceLastCleared(threadId: String) -> Bool {
        guard let conversationPath: String = conversationPath(threadId) else { return false }
        
        return (dedupeRecordCountSinceLastCleared(conversationPath: conversationPath, upTo: 1) > 0)
    }
    
    public func dedupeRecordExists(threadId: String, uniqueIdentifier: String) -> Bool {
        guard let path: String = dedupeRecordPath(threadId, uniqueIdentifier) else { return false }
        
        return dependencies[singleton: .fileManager].fileExists(atPath: path)
    }
    
    public func createDedupeRecord(threadId: String, uniqueIdentifier: String) throws {
        guard let path: String = dedupeRecordPath(threadId, uniqueIdentifier) else {
            throw ExtensionHelperError.failedToStoreDedupeRecord
        }
        
        try write(data: Data(), to: path)
    }
    
    public func removeDedupeRecord(threadId: String, uniqueIdentifier: String) throws {
        guard let path: String = dedupeRecordPath(threadId, uniqueIdentifier) else {
            throw ExtensionHelperError.failedToRemoveDedupeRecord
        }
        
        try removeDedupeRecord(atPath: path)
    }
    
    private func removeDedupeRecord(atPath path: String) throws {
        try dependencies[singleton: .fileManager].removeItem(atPath: path)
        
        /// The extension writes records into this directory from its own process, so checking it's empty and then removing it could
        /// delete a record written in between - and enumerating it while it changes has crashed inside CoreServices
        let parentDirectory: String = URL(fileURLWithPath: path)
            .deletingLastPathComponent()
            .path
        
        dependencies[singleton: .fileManager].removeDirectoryIfEmpty(atPath: parentDirectory)
    }
    
    public func upsertLastClearedRecord(threadId: String) throws {
        guard
            let conversationPath: String = conversationPath(threadId),
            let path: String = lastClearedRecordPath(conversationPath: conversationPath)
        else { throw ExtensionHelperError.failedToUpdateLastClearedRecord }
        
        try write(data: Data(), to: path)
    }
    
    // MARK: - Config Dumps
    
    // stringlint:ignore_contents
    private func dumpFilePath(for sessionId: SessionId, variant: ConfigDump.Variant) -> String? {
        guard
            let conversationPath: String = conversationPath(sessionId.hexString),
            let hash: [UInt8] = dependencies[singleton: .crypto].generate(
                .hash(message: Array("DumpSalt-\(variant)".utf8))
            )
        else { return nil }
        
        return URL(fileURLWithPath: conversationPath)
            .appendingPathComponent("dumps")
            .appendingPathComponent(hash.toHexString())
            .path
    }
    
    public func lastUpdatedTimestamp(
        for sessionId: SessionId,
        variant: ConfigDump.Variant
    ) -> TimeInterval {
        guard let path: String = dumpFilePath(for: sessionId, variant: variant) else { return 0 }
        
        return lastModifiedTimestamp(for: path).defaulting(to: 0)
    }
    
    public func replicate(dump: ConfigDump?, replaceExisting: Bool) {
        guard
            let dump: ConfigDump = dump,
            let path: String = dumpFilePath(for: dump.sessionId, variant: dump.variant)
        else { return }
        
        /// Only continue if we want to replace an existing dump, or one doesn't exist
        guard
            replaceExisting ||
            !dependencies[singleton: .fileManager].fileExists(atPath: path)
        else { return }
        
        /// The replica's modification date is how both this process and the notification extension recover *when the config last
        /// changed* - the extension has no database access so `ConfigDump.timestampMs` is unreachable there, and
        /// `seedDumpTimestampsFromDisk` reads the date back in its place. `throwIfMessageOutdated` then discards messages
        /// sent before it, so the date has to carry the dump's own timestamp rather than the time we happen to write the file:
        /// stamping the write time makes a rewrite which changes no config (eg. the self-healing replication) retroactively
        /// classify already-received messages as outdated and silently drop them
        let dumpTimestamp: TimeInterval = (TimeInterval(dump.timestampMs) / 1000)

        /// Write the dump data to disk
        do {
            try write(
                data: dump.data,
                to: path,
                modifiedDate: Date(timeIntervalSince1970: dumpTimestamp)
            )

            dependencies.mutate(cache: .libSession) { cache in
                cache.updateCachedDumpTimestamp(
                    sessionId: dump.sessionId,
                    variant: dump.variant,
                    timestamp: dumpTimestamp
                )
            }
        }
        catch { Log.error(.cat, "Failed to replicate \(dump.variant) dump for \(dump.sessionId.hexString) due to error: \(error).") }
    }
    
    // stringlint:ignore_contents
    public func removeConfigDumps(for sessionId: SessionId) {
        guard let conversationPath: String = conversationPath(sessionId.hexString) else { return }

        /// Remove the replicated config dumps for the conversation so the notification extension can't keep loading
        /// config state (eg. group keys) that the main app has removed - if it did the two would diverge and the
        /// extension could decrypt/notify for messages the main app can no longer read
        let dumpsPath: String = URL(fileURLWithPath: conversationPath)
            .appendingPathComponent("dumps")
            .path

        try? dependencies[singleton: .fileManager].removeItem(atPath: dumpsPath)
    }

    public func replicateAllConfigDumpsIfNeeded(
        userSessionId: SessionId,
        allDumpSessionIds: Set<SessionId>
    ) async {
        struct ReplicatedDumpInfo {
            struct DumpState {
                let variant: ConfigDump.Variant
                let filePathGenerated: Bool
                let fileExists: Bool
                let correctFileProtectionType: Bool
            }
            
            let sessionId: SessionId
            let states: [DumpState]
        }
        
        /// In order to ensure the dump replication process is as robust as possible we want a self-healing mechanism to restore
        /// any dumps which have somehow been lost of failed to replicate
        ///
        /// If a single dump is missing from the expected set for that `SessionId` then we re-replicate the entire set just in case the
        /// state is somehow invalid
        let missingReplicatedDumpInfo: [ReplicatedDumpInfo] = [(userSessionId, ConfigDump.Variant.userVariants)]
            .appending(
                contentsOf: allDumpSessionIds
                    .filter { $0 != userSessionId }
                    .map { ($0, ConfigDump.Variant.groupVariants) }
            )
            .reduce(into: []) { result, next in
                result.append(
                    ReplicatedDumpInfo(
                        sessionId: next.0,
                        states: next.1.map { variant in
                            let maybePath: String? = dumpFilePath(for: next.0, variant: variant)
                            let maybeFileExists: Bool? = maybePath.map {
                                dependencies[singleton: .fileManager].fileExists(atPath: $0)
                            }
                            let fileProtectionType: FileProtectionType? = maybePath.map { path in
                                #if targetEnvironment(simulator)
                                /// The simulator doesn't have a secure enclave so just return the correct type to prevent
                                /// unneeded re-replication
                                return .completeUntilFirstUserAuthentication
                                #else
                                guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else {
                                    return nil
                                }
                                
                                return (attributes[.protectionKey] as? FileProtectionType)
                                #endif
                            }
                            
                            return ReplicatedDumpInfo.DumpState(
                                variant: variant,
                                filePathGenerated: (maybePath != nil),
                                fileExists: (maybeFileExists ?? false),
                                correctFileProtectionType: (fileProtectionType == .completeUntilFirstUserAuthentication)
                            )
                        }
                    )
                )
            }
            .filter { info in
                info.states.contains(where: {
                    !$0.filePathGenerated ||
                    !$0.fileExists ||
                    !$0.correctFileProtectionType
                })
            }
        
        /// No need to read from the database if there are no missing dumps
        guard !missingReplicatedDumpInfo.isEmpty else { return }
        
        /// Load the config dumps from the database
        let missingDumpIds: Set<String> = Set(missingReplicatedDumpInfo.map { $0.sessionId.hexString })
        let dumps: [ConfigDump] = ((try? await dependencies[singleton: .storage].read { db in
            try ConfigDump
                .filter(missingDumpIds.contains(ConfigDump.Columns.publicKey))
                .fetchAll(db)
        }) ?? [])

        /// A variant with no dump in the database has nothing to replicate, and that is a normal state rather than a fault - a config which
        /// has never been modified never produces one (eg. `userGroups` for a user who has never had a group or community). Those
        /// have to be excluded before anything below, because they can never be resolved: they would be reported as missing on every
        /// launch forever and, since one missing dump re-replicates the whole set, would rewrite every dump for that conversation each
        /// time
        let storedVariants: [String: Set<ConfigDump.Variant>] = dumps.reduce(into: [:]) { result, dump in
            result[dump.sessionId.hexString, default: []].insert(dump.variant)
        }
        let replicableDumpInfo: [ReplicatedDumpInfo] = missingReplicatedDumpInfo
            .map { info in
                ReplicatedDumpInfo(
                    sessionId: info.sessionId,
                    states: info.states.filter {
                        storedVariants[info.sessionId.hexString]?.contains($0.variant) == true
                    }
                )
            }
            .filter { info in
                info.states.contains(where: {
                    !$0.filePathGenerated ||
                    !$0.fileExists ||
                    !$0.correctFileProtectionType
                })
            }

        guard !replicableDumpInfo.isEmpty else { return }

        /// Add logs indicating the failures
        let formatter: ListFormatter = ListFormatter()
        replicableDumpInfo.forEach { info in
            if info.states.contains(where: { !$0.filePathGenerated }) {
                Log.warn(.cat, "Will replicate dumps for \(info.sessionId.hexString) due to failure to generate dump a file path.")
                return
            }
            
            let missingDumps: [ConfigDump.Variant] = info.states
                .filter { !$0.fileExists }
                .map { $0.variant }
            if !missingDumps.isEmpty {
                Log.warn(.cat, "Found missing replicated dumps (\(formatter.string(from: missingDumps) ?? "unknown")) for \(info.sessionId.hexString); triggering replication.")
            }
            
            let incorrectProtectionDumps: [ConfigDump.Variant] = info.states
                .filter { $0.fileExists && !$0.correctFileProtectionType }
                .map { $0.variant }
            if !incorrectProtectionDumps.isEmpty {
                Log.warn(.cat, "Found dumps with incorrect file protection type (\(formatter.string(from: incorrectProtectionDumps) ?? "unknown")) for \(info.sessionId.hexString); triggering replication.")
            }
        }
        
        /// Persist each dump to disk
        ///
        /// **Note:** Because it's likely that this function runs in the background it's possible that another thread could trigger
        /// a config update which would result in the dump getting replicated - if that occurs then we don't want to override what
        /// is likely a newer dump, but do need to replace what might be an invalid dump file (hence the timestamp check)
        ///
        /// A replica's modification date holds the timestamp of the dump it was written from, so comparing it against the timestamp
        /// of the row just fetched is what identifies a newer replica - an **equal** date must still be replaced, because that is how
        /// a dump with a missing file or the wrong `fileProtectionType` presents
        let sessionIdsToReplicate: Set<String> = Set(replicableDumpInfo.map { $0.sessionId.hexString })

        dumps
            .filter { sessionIdsToReplicate.contains($0.sessionId.hexString) }
            .forEach { dump in
                let dumpLastUpdated: TimeInterval = lastUpdatedTimestamp(
                    for: dump.sessionId,
                    variant: dump.variant
                )

                replicate(
                    dump: dump,
                    replaceExisting: (dumpLastUpdated <= (TimeInterval(dump.timestampMs) / 1000))
                )
            }
    }
    
    @discardableResult public func loadUserConfigState(
        into cache: LibSessionCacheType,
        userSessionId: SessionId,
        userEd25519SecretKey: [UInt8]
    ) -> Set<ConfigDump.Variant> {
        guard var encKey: [UInt8] = (try? dependencies[singleton: .keychain].getOrGenerateEncryptionKey(
            forKey: .extensionEncryptionKey,
            length: encryptionKeyLength,
            cat: .cat
        )).map({ Array($0) }) else {
            Log.error(.cat, "Failed to retrieve encryption key when loading user config state")
            return []
        }
        defer { encKey.resetBytes(in: 0..<encKey.count) }
        
        var loadedFromReplica: Set<ConfigDump.Variant> = []
        
        ConfigDump.Variant.userVariants
            .sorted { $0.loadOrder < $1.loadOrder }
            .forEach { variant in
                guard
                    let path: String = dumpFilePath(for: userSessionId, variant: variant),
                    /// A variant with no replica has simply never been dumped (eg. `userGroups` for a user with no groups or
                    /// communities) which the default state below handles - attempting the read would log a file-not-found error on
                    /// every notification for something whose absence is expected
                    dependencies[singleton: .fileManager].fileExists(atPath: path),
                    let dump: Data = try? read(from: path, usingKey: encKey),
                    let config: LibSession.Config = try? cache.loadState(
                        for: variant,
                        sessionId: userSessionId,
                        userEd25519SecretKey: userEd25519SecretKey,
                        groupEd25519SecretKey: nil,
                        cachedData: dump
                    )
                else {
                    /// If a file doesn't exist at the path then assume we don't have a config dump and just load in a default one
                    return cache.loadDefaultStateFor(
                        variant: variant,
                        sessionId: userSessionId,
                        userEd25519SecretKey: userEd25519SecretKey,
                        groupEd25519SecretKey: nil
                    )
                }
                
                cache.setConfig(for: variant, sessionId: userSessionId, to: config)
                loadedFromReplica.insert(variant)
            }
        
        return loadedFromReplica
    }
    
    public func loadGroupConfigStateIfNeeded(
        into cache: LibSessionCacheType,
        swarmPublicKey: String,
        userEd25519SecretKey: [UInt8]
    ) throws -> [ConfigDump.Variant: Bool] {
        guard
            let groupSessionId: SessionId = try? SessionId(from: swarmPublicKey),
            groupSessionId.prefix == .group
        else { return [:] }
        guard var encKey: [UInt8] = (try? dependencies[singleton: .keychain].getOrGenerateEncryptionKey(
            forKey: .extensionEncryptionKey,
            length: encryptionKeyLength,
            cat: .cat
        )).map({ Array($0) }) else {
            Log.error(.cat, "Failed to retrieve encryption key when loading group config state")
            throw ExtensionHelperError.noEncryptionKey
        }
        defer { encKey.resetBytes(in: 0..<encKey.count) }
        
        let groupEd25519SecretKey: [UInt8]? = cache.secretKey(groupSessionId: groupSessionId)
        var results: [ConfigDump.Variant: Bool] = [:]
        
        try ConfigDump.Variant.groupVariants
            .sorted { $0.loadOrder < $1.loadOrder }
            .forEach { variant in
                /// If a file doesn't exist at the path then assume we don't have a config dump and don't do anything (we wouldn't
                /// be able to handle a notification without a valid config anyway)
                guard
                    let path: String = dumpFilePath(for: groupSessionId, variant: variant),
                    let dump: Data = try? read(from: path, usingKey: encKey)
                else { return results[variant] = false }
                
                cache.setConfig(
                    for: variant,
                    sessionId: groupSessionId,
                    to: try cache.loadState(
                        for: variant,
                        sessionId: groupSessionId,
                        userEd25519SecretKey: userEd25519SecretKey,
                        groupEd25519SecretKey: groupEd25519SecretKey,
                        cachedData: dump
                    )
                )
                results[variant] = true
            }
        
        return results
    }
    
    // MARK: - Notification Settings
    
    private struct NotificationSettings: Codable {
        let threadId: String
        let mentionsOnly: Bool
        let mutedUntil: TimeInterval?
    }
    
    public func replicate(settings: [String: Preferences.NotificationSettings], replaceExisting: Bool) throws {
        /// Only continue if we want to replace an existing file, or one doesn't exist
        guard
            replaceExisting ||
            !dependencies[singleton: .fileManager].fileExists(atPath: notificationSettingsPath)
        else { return }
        
        /// Generate the data (we can exclude anything which has default settings as that would just be redudant data)
        let allSettings: [NotificationSettings] = settings
            .filter { _, value in
                value.mentionsOnly ||
                value.mutedUntil != nil
            }
            .map { key, value in
                NotificationSettings(
                    threadId: key,
                    mentionsOnly: value.mentionsOnly,
                    mutedUntil: value.mutedUntil
                )
            }
        
        guard let settingsAsData: Data = try? JSONEncoder(using: dependencies).encode(allSettings) else {
            return
        }
        
        try write(data: settingsAsData, to: notificationSettingsPath)
    }
    
    public func loadNotificationSettings(
        previewType: Preferences.NotificationPreviewType,
        sound: Preferences.Sound
    ) -> [String: Preferences.NotificationSettings]? {
        /// Load in the data and `encKey` and reset the `encKey` as soon as the function ends
        guard var encKey: [UInt8] = (try? dependencies[singleton: .keychain].getOrGenerateEncryptionKey(
            forKey: .extensionEncryptionKey,
            length: encryptionKeyLength,
            cat: .cat
        )).map({ Array($0) }) else {
            Log.error(.cat, "Failed to retrieve encryption key when loading notification settings")
            return nil
        }
        defer { encKey.resetBytes(in: 0..<encKey.count) }
        guard
            let plaintext: Data = try? read(from: notificationSettingsPath, usingKey: encKey),
            let allSettings: [NotificationSettings] = try? JSONDecoder(using: dependencies)
                .decode([NotificationSettings].self, from: plaintext)
        else { return nil }
        
        return allSettings.reduce(into: [:]) { result, settings in
            result[settings.threadId] = Preferences.NotificationSettings(
                previewType: previewType,
                sound: sound,
                mentionsOnly: settings.mentionsOnly,
                mutedUntil: settings.mutedUntil
            )
        }
    }
    
    // MARK: - Messages
    
    // stringlint:ignore_contents
    private func configMessagePath(_ threadId: String, _ uniqueIdentifier: String) -> String? {
        guard
            let conversationPath: String = conversationPath(threadId),
            let hash: [UInt8] = dependencies[singleton: .crypto].generate(
                .hash(message: Array("ConfigMessageSalt-\(uniqueIdentifier)".utf8))
            )
        else { return nil }
        
        return URL(fileURLWithPath: conversationPath)
            .appendingPathComponent(conversationConfigDir)
            .appendingPathComponent(hash.toHexString())
            .path
    }
    
    // stringlint:ignore_contents
    private func readMessagePath(_ threadId: String, _ uniqueIdentifier: String) -> String? {
        guard
            let conversationPath: String = conversationPath(threadId),
            let hash: [UInt8] = dependencies[singleton: .crypto].generate(
                .hash(message: Array("ReadMessageSalt-\(uniqueIdentifier)".utf8))
            )
        else { return nil }
        
        return URL(fileURLWithPath: conversationPath)
            .appendingPathComponent(conversationReadDir)
            .appendingPathComponent(hash.toHexString())
            .path
    }
    
    // stringlint:ignore_contents
    private func unreadMessagePath(_ threadId: String, _ uniqueIdentifier: String) -> String? {
        guard
            let conversationPath: String = conversationPath(threadId),
            let hash: [UInt8] = dependencies[singleton: .crypto].generate(
                .hash(message: Array("UnreadMessageSalt-\(uniqueIdentifier)".utf8))
            )
        else { return nil }
        
        return URL(fileURLWithPath: conversationPath)
            .appendingPathComponent(conversationUnreadDir)
            .appendingPathComponent(hash.toHexString())
            .path
    }
    
    // stringlint:ignore_contents
    private func messageRequestStubPath(_ conversationHash: String) -> String? {
        guard
            let messageRequestStubHash: [UInt8] = dependencies[singleton: .crypto].generate(
                .hash(message: Array(Data(hex: conversationHash)) + Array(conversationMessageRequestStub.utf8))
            )
        else { return nil }
        
        return URL(fileURLWithPath: conversationsPath)
            .appendingPathComponent(conversationHash)
            .appendingPathComponent(conversationUnreadDir)
            .appendingPathComponent(messageRequestStubHash.toHexString())
            .path
    }
    
    public func unreadMessageCount() -> Int? {
        do {
            let conversationHashes: [String] = try dependencies[singleton: .fileManager]
                .contentsOfDirectory(atPath: conversationsPath)
                .filter({ !$0.starts(with: ".") })   // stringlint:ignore
            
            return try conversationHashes.reduce(0) { (result: Int, conversationHash: String) -> Int in
                let unreadMessagePath: String = URL(fileURLWithPath: conversationsPath)
                    .appendingPathComponent(conversationHash)
                    .appendingPathComponent(conversationUnreadDir)
                    .path
                
                /// Ensure the `unreadMessagePath` exists before trying to count it's contents (if it doesn't then `contentsOfDirectory`
                /// will throw, but that case is actually a valid `0` result
                guard
                    dependencies[singleton: .fileManager].fileExists(atPath: unreadMessagePath),
                    let messageRequestStubPath: String = messageRequestStubPath(conversationHash)
                else { return result }
                
                /// Retrieve the full list of file hashes
                let unreadMessageHashes: [String] = try dependencies[singleton: .fileManager]
                    .contentsOfDirectory(atPath: unreadMessagePath)
                    .filter { !$0.starts(with: ".") }    // stringlint:ignore
                
                /// For message request conversations, only increment the unread count by 1, regardless of how many actual
                /// unread messages exist
                ///
                /// **Note:** Only increment if the user hasn't seen the message requests banner since this notification arrived. We
                /// determine this by checking if the number of unread message records equals the number of dedupe records created since
                /// the conversation was last cleared and `messageRequestStub` was created (When the app opens, these dedupe
                /// files are automatically removed which is why we need the convoluted logic)
                guard !dependencies[singleton: .fileManager].fileExists(atPath: messageRequestStubPath) else {
                    let dedupeRecordCount: Int = dedupeRecordCountSinceLastCleared(
                        conversationPath: URL(fileURLWithPath: conversationsPath)
                            .appendingPathComponent(conversationHash)
                            .path,
                        upTo: unreadMessageHashes.count
                    )
                    
                    /// If the number of dedupe records don't match the number of unread messages (minus 1 to account for the stub
                    /// file) then the user has seen the message requests banner since they received the PN for this message request
                    guard dedupeRecordCount == (unreadMessageHashes.count - 1) else {
                        return result
                    }
                    
                    /// OItherwise they haven't so this should increment the count by 1
                    return (result + 1)
                }
                
                /// Otherwise we just add the number of files
                return (result + unreadMessageHashes.count)
            }
        }
        catch { return nil }
    }
    
    public func saveMessage(
        _ message: Network.StorageServer.Message?,
        threadId: String,
        isUnread: Bool,
        isMessageRequest: Bool
    ) throws {
        guard
            let message: Network.StorageServer.Message = message,
            let messageAsData: Data = try? JSONEncoder(using: dependencies).encode(message),
            let targetPath: String = {
                switch (message.namespace.isConfigNamespace, isUnread) {
                    case (true, _): return configMessagePath(threadId, message.hash)
                    case (false, true): return unreadMessagePath(threadId, message.hash)
                    case (false, false): return readMessagePath(threadId, message.hash)
                }
            }()
        else { return }
        
        /// If this is an unread message for a message request then we need to write a file to indicate the conversation is a message
        /// request so we can correctly calculate the unread count (since message requests with unread messages only count a
        /// single message)
        if isUnread && isMessageRequest {
            let maybeStubPath: String? = conversationPath(threadId)
                .map { URL(fileURLWithPath: $0).lastPathComponent }
                .map { messageRequestStubPath($0) }
            
            if
                let stubPath: String = maybeStubPath,
                !dependencies[singleton: .fileManager].fileExists(atPath: stubPath)
            {
                try write(data: Data(), to: stubPath)
            }
        }
        
        try write(data: messageAsData, to: targetPath)
    }
    
    public func loadMessages() async throws {
        /// Every message needs the user's key to decrypt and the `libSession` state to be handled, and the app can become active
        /// well before startup has loaded them. A run before then would fail every message, so leave the files for the load which
        /// runs once startup completes
        ///
        /// **Note:** This has to be checked before joining or starting a run, so that a run in flight was always started with the
        /// user's state loaded - otherwise a caller which arrives once startup completes could join a run which is about to bail
        guard isUserStateLoaded() else {
            Log.info(.cat, "Deferring loading messages from extensions until the user state is loaded.")
            return
        }
        
        /// Join the run already in flight rather than starting a second one over the same files - a caller which awaits this needs the
        /// messages to actually be loaded when it returns (`waitUntilMessagesAreLoaded` gates opening a tapped notification on
        /// it), so this cannot just return early
        let task: Task<Void, Error> = _currentLoadMessagesTask.performUpdateAndMap { existingTask in
            switch existingTask {
                case .some(let existingTask): return (existingTask, existingTask)
                case .none:
                    let newTask: Task<Void, Error> = Task { [weak self] in
                        defer { self?._currentLoadMessagesTask.set(to: nil) }

                        try await self?.performLoadMessages()
                    }

                    return (newTask, newTask)
            }
        }

        try await task.value
    }

    private func isUserStateLoaded() -> Bool {
        let generalCache: ImmutableGeneralCacheType = dependencies[cache: .general]
        
        return (
            generalCache.userExists &&
            dependencies[cache: .libSession].userSessionId == generalCache.sessionId
        )
    }
    
    /// What happens to the file of a message which failed to import
    internal enum ImportRetry: Equatable {
        case none
        case keep
        
        /// Kept for the next load, but no longer counted towards the extension's unread badge, since the message may never become
        /// readable
        case keepAsRead
    }
    
    internal static func importRetry(
        for message: Network.StorageServer.Message,
        after error: Error,
        nowMs: Int64
    ) -> ImportRetry {
        switch error {
            /// These come from the state the app was in at the time (startup incomplete, or the database suspended part way through)
            /// rather than from the message, so the message is kept however long that lasts
            case CryptoError.missingUserSecretKey,
                StorageError.databaseSuspended,
                DatabaseError.SQLITE_ABORT,
                DatabaseError.SQLITE_INTERRUPT,
                is CancellationError:
                return .keep
            
            /// A group message can't be decrypted until the app has the group key it was sent with, which can arrive after the
            /// message (eg. when the app's group keys have fallen behind the extension's). A poll which fetched the message without
            /// the key has already moved past it, so this file may be the only copy. A message whose key never arrives is kept until
            /// it would have expired on the swarm
            ///
            /// **Note:** A group with no keys config at all isn't included - the extension decrypts with configs the app replicated
            /// for it, so in the app that means the user has left or been removed from the group, and no key is coming
            case MessageError.decodingFailed, CryptoError.invalidKey:
                guard
                    message.namespace == .groupMessages &&
                    message.expirationTimestampMs > nowMs
                else { return .none }
                
                return .keepAsRead
                
            default: return .none
        }
    }
    
    private func performLoadMessages() async throws {
        typealias MessageData = (namespace: Network.StorageServer.Namespace, messages: [Network.StorageServer.Message], lastHash: String?)
        typealias ConversationMessages = (
            conversationHash: String,
            swarmPublicKey: String,
            configMessages: [MessageData],
            standardMessages: [MessageData],
            standardMessageFiles: [String: (path: String, message: Network.StorageServer.Message)]
        )
        typealias StandardMessageFailures = (conversation: ConversationMessages, failureCount: Int, errors: [String: Error])
        
        try Task.checkCancellation()
        
        /// Retrieve all conversation file paths
        ///
        /// This will ignore any hidden files (just in case) and will also insert the current users conversation (ie. `Note to Self`) at
        /// the first position as that's where user config messages will be sotred
        let userSessionId: SessionId = dependencies[cache: .general].sessionId
        let currentUserConversationHash: String? = conversationPath(userSessionId.hexString)
            .map { URL(fileURLWithPath: $0).lastPathComponent }
        let conversationHashes: [String] = (try? dependencies[singleton: .fileManager]
            .contentsOfDirectory(atPath: conversationsPath)
            .filter { hash in
                !hash.starts(with: ".") &&    // stringlint:ignore
                hash != currentUserConversationHash
            })
            .defaulting(to: [])
            .inserting(currentUserConversationHash, at: 0)
        var processedFilePaths: Set<String> = []
        var successConfigCount: Int = 0
        var failureConfigCount: Int = 0
        var successStandardCount: Int = 0
        var failureStandardCount: Int = 0
        
        /// If there are no conversation hashes then we can just early out
        guard !conversationHashes.isEmpty else {
            Log.info(.cat, "No messages to load from extensions.")
            return
        }
        
        var encKey = Array(try dependencies[singleton: .keychain].getOrGenerateEncryptionKey(
            forKey: .extensionEncryptionKey,
            length: encryptionKeyLength,
            cat: .cat
        ))
        defer { encKey.resetBytes(in: 0..<encKey.count) }
        
        /// Process each conversation individually
        let allConversationMessages: [ConversationMessages] = conversationHashes.compactMap { conversationHash in
            /// Retrieve any config messages
            ///
            /// For config message changes we want to load in every config for a conversation and process them all at once
            /// to ensure that we don't miss any changes and ensure they are processed in the order they were received, if an
            /// error occurs then we want to just discard all of the config changes as otherwise we could end up in a weird state
            let configsPath: String = URL(fileURLWithPath: conversationsPath)
                .appendingPathComponent(conversationHash)
                .appendingPathComponent(conversationConfigDir)
                .path
            let configMessageHashes: [String] = (try? dependencies[singleton: .fileManager]
                .contentsOfDirectory(atPath: configsPath)
                .filter { !$0.starts(with: ".") })    // stringlint:ignore
                .defaulting(to: [])
            let sortedConfigMessages: [MessageData]? = {
                for hash in configMessageHashes {
                    let path: String = URL(fileURLWithPath: configsPath)
                        .appendingPathComponent(hash)
                        .path
                    processedFilePaths.insert(path)
                }
                
                do {
                    return try configMessageHashes
                        .reduce([Network.StorageServer.Namespace: [Network.StorageServer.Message]]()) { result, hash in
                            let path: String = URL(fileURLWithPath: configsPath)
                                .appendingPathComponent(hash)
                                .path
                            let plaintext: Data = try read(from: path, usingKey: encKey)
                            let message: Network.StorageServer.Message = try JSONDecoder(using: dependencies)
                                .decode(Network.StorageServer.Message.self, from: plaintext)
                            
                            return result.appending(message, toArrayOn: message.namespace)
                        }
                        .map { namespace, messages -> MessageData in (namespace, messages, nil) }
                        .sorted { lhs, rhs in lhs.namespace.processingOrder < rhs.namespace.processingOrder }
                }
                catch {
                    failureConfigCount += configMessageHashes.count
                    Log.error(.cat, "Discarding some config message changes due to error: \(error)")
                    return nil
                }
            }()
            
            /// Retrieve any standard messages
            ///
            /// Since there is no guarantee that we will have received a push notification for every message, or even that push
            /// notifications will be received in the correct order, we can just process standard messages individually
            let readMessagePath: String = URL(fileURLWithPath: conversationsPath)
                .appendingPathComponent(conversationHash)
                .appendingPathComponent(conversationReadDir)
                .path
            let unreadMessagePath: String = URL(fileURLWithPath: conversationsPath)
                .appendingPathComponent(conversationHash)
                .appendingPathComponent(conversationUnreadDir)
                .path
            let messageRequestStubPath: String? = messageRequestStubPath(conversationHash)
            let readMessageHashes: [String] = (try? dependencies[singleton: .fileManager]
                .contentsOfDirectory(atPath: readMessagePath)
                .filter { !$0.starts(with: ".") })    // stringlint:ignore
                .defaulting(to: [])
            let unreadMessageHashes: [String] = (try? dependencies[singleton: .fileManager]
                .contentsOfDirectory(atPath: unreadMessagePath)
                .filter {
                    !$0.starts(with: ".") &&    // stringlint:ignore
                    $0 != messageRequestStubPath.map { URL(fileURLWithPath: $0) }?.lastPathComponent
                })
                .defaulting(to: [])
            let allMessagePaths: [String] = (
                readMessageHashes.map { hash in
                    URL(fileURLWithPath: conversationsPath)
                        .appendingPathComponent(conversationHash)
                        .appendingPathComponent(conversationReadDir)
                        .appendingPathComponent(hash)
                        .path
                } +
                unreadMessageHashes.map { hash in
                    URL(fileURLWithPath: conversationsPath)
                        .appendingPathComponent(conversationHash)
                        .appendingPathComponent(conversationUnreadDir)
                        .appendingPathComponent(hash)
                        .path
                }
            )
            processedFilePaths.insert(contentsOf: Set(allMessagePaths))
            var standardMessageFiles: [String: (path: String, message: Network.StorageServer.Message)] = [:]
            
            /// We need to sort the messages as we don't know what order they were read from disk in and some messages (eg. a
            /// `VisibleMessage` and it's corresponding `UnsendRequest`) need to be processed in a particular order or they
            /// won't behave correctly, luckily the `Network.StorageServer.Message.timestampMs` is the "network offset"
            /// timestamp when the message was sent to the storage server (rather than the "sent timestamp" on the message,
            /// which for an `UnsendRequest` will match it's associate message) so we can just sort by that
            let sortedStandardMessages: [MessageData] = allMessagePaths
                .reduce([Network.StorageServer.Namespace: [Network.StorageServer.Message]]()) { result, path in
                    do {
                        let plaintext: Data = try read(from: path, usingKey: encKey)
                        let message: Network.StorageServer.Message = try JSONDecoder(using: dependencies)
                            .decode(Network.StorageServer.Message.self, from: plaintext)
                        standardMessageFiles[message.hash] = (path, message)
                        
                        return result.appending(message, toArrayOn: message.namespace)
                    }
                    catch {
                        failureStandardCount += 1
                        Log.error(.cat, "Discarding standard message due to error: \(error)")
                        return result
                    }
                }
                .map { namespace, messages -> MessageData in
                    (
                        namespace,
                        messages.sorted { $0.timestampMs < $1.timestampMs },
                        nil
                    )
                }
                .sorted { lhs, rhs in lhs.namespace.processingOrder < rhs.namespace.processingOrder }
            
            /// Extract `swarmPublicKey` (messages are processed per conversation so all have the same `swarmPublicKey`)
            guard
                let swarmPublicKey: String = (
                    sortedConfigMessages?.first?.messages.first?.swarmPublicKey ??
                    sortedStandardMessages.first?.messages.first?.swarmPublicKey
                )
            else { return nil }
            
            return ConversationMessages(
                conversationHash: conversationHash,
                swarmPublicKey: swarmPublicKey,
                configMessages: (sortedConfigMessages ?? []),
                standardMessages: sortedStandardMessages,
                standardMessageFiles: standardMessageFiles
            )
        }
        var standardMessageFailures: [StandardMessageFailures] = []
        
        /// Now that we've done all the File I/O and file decryption we can make any database changes needed
        if !allConversationMessages.isEmpty {
            try await dependencies[singleton: .storage].write { [dependencies] db in
                try allConversationMessages.forEach { conversation in
                    /// Process any config messages
                    if !conversation.configMessages.isEmpty {
                        try SwarmPoller.processPollResponse(
                            db,
                            cat: .cat,
                            source: .pushNotification,
                            swarmPublicKey: conversation.swarmPublicKey,
                            shouldStoreMessages: true,
                            ignoreDedupeFiles: true,
                            forceSynchronousProcessing: true,
                            sortedMessages: conversation.configMessages,
                            using: dependencies
                        )
                        successConfigCount += conversation.configMessages.reduce(0) { $0 + $1.messages.count }
                    }
                    
                    /// Process any standard messages
                    if !conversation.standardMessages.isEmpty {
                        let (_, _, result) = try SwarmPoller.processPollResponse(
                            db,
                            cat: .cat,
                            source: .pushNotification,
                            swarmPublicKey: conversation.swarmPublicKey,
                            shouldStoreMessages: true,
                            ignoreDedupeFiles: true,
                            forceSynchronousProcessing: true,
                            sortedMessages: conversation.standardMessages,
                            using: dependencies
                        )
                        successStandardCount += result.validMessageCount
                        
                        if result.validMessageCount != result.rawMessageCount {
                            failureStandardCount += (result.rawMessageCount - result.validMessageCount)
                            standardMessageFailures.append((
                                conversation,
                                (result.rawMessageCount - result.validMessageCount),
                                result.messageErrors
                            ))
                        }
                    }
                }
            }
        }
        
        /// The extension saved a dedupe record alongside each message, so one which failed here would otherwise be dropped as a
        /// duplicate when a poll fetches it again. The record is keyed by the conversation, which for a 1:1 message is the sender and
        /// can't be known without decrypting, but it lives in the same conversation directory as the file the message came from
        let nowMs: Int64 = Int64(dependencies.dateNow.timeIntervalSince1970 * 1000)
        
        standardMessageFailures.forEach { failure in
            let conversationPath: String = URL(fileURLWithPath: conversationsPath)
                .appendingPathComponent(failure.conversation.conversationHash)
                .path
            let retries: [String: (path: String, retry: ImportRetry, error: Error)] = failure.errors
                .reduce(into: [:]) { result, next in
                    guard let file = failure.conversation.standardMessageFiles[next.key] else { return }
                    
                    let retry: ImportRetry = ExtensionHelper.importRetry(for: file.message, after: next.value, nowMs: nowMs)
                    
                    guard retry != .none else { return }
                    
                    result[next.key] = (file.path, retry, next.value)
                }
            let retryPaths: [String] = retries.values.map { $0.path }
            
            failure.errors.keys.forEach { hash in
                guard let path: String = dedupeRecordPath(conversationPath: conversationPath, hash) else { return }
                
                try? removeDedupeRecord(atPath: path)
            }
            processedFilePaths.subtract(retryPaths)
            retries.values
                .filter { $0.retry == .keepAsRead }
                .forEach { moveToReadDirectory(conversationPath: conversationPath, unreadPath: $0.path) }
            
            if retryPaths.count < failure.failureCount {
                Log.error(.cat, "Discarding \(failure.failureCount - retryPaths.count) standard message(s) as they could not be processed.")
            }
            
            if !retryPaths.isEmpty {
                Log.warn(.cat, "Keeping \(retryPaths.count) standard message(s) to retry, as they could not be processed due to error(s): \(Set(retries.values.map { "\($0.error)" }).sorted().joined(separator: ", ")).")
            }
        }
        
        /// Messages are processed so we can remove the standard message files
        for filePath in processedFilePaths {
            try? dependencies[singleton: .fileManager].removeItem(atPath: filePath)
        }
        
        /// Clean up empty directories
        ///
        /// An unread directory which only contains the message request stub is treated as empty, so removing it also removes the stub.
        /// The stub only marks that the conversation's unread messages should count once towards the extension's unread badge, and
        /// once those messages have been loaded a stub left behind would keep counting the conversation forever. A stub next to a
        /// message which was kept to retry stays until that message is loaded
        conversationHashes.forEach { conversationHash in
            let configsPath: String = URL(fileURLWithPath: self.conversationsPath)
                .appendingPathComponent(conversationHash)
                .appendingPathComponent(self.conversationConfigDir)
                .path
            let readMessagePath: String = URL(fileURLWithPath: self.conversationsPath)
                .appendingPathComponent(conversationHash)
                .appendingPathComponent(self.conversationReadDir)
                .path
            let unreadMessagePath: String = URL(fileURLWithPath: self.conversationsPath)
                .appendingPathComponent(conversationHash)
                .appendingPathComponent(self.conversationUnreadDir)
                .path
            let messageRequestStubName: String? = messageRequestStubPath(conversationHash)
                .map { URL(fileURLWithPath: $0).lastPathComponent }
            let paths: [String] = [configsPath, readMessagePath, unreadMessagePath]
            
            paths.forEach { path in
                guard
                    let contents = try? dependencies[singleton: .fileManager].contentsOfDirectory(atPath: path),
                    contents
                        .filter({
                            !$0.starts(with: ".") &&    // stringlint:ignore
                            !(path == unreadMessagePath && $0 == messageRequestStubName)
                        })
                        .isEmpty
                else { return }
                
                try? dependencies[singleton: .fileManager].removeItem(atPath: path)
            }
        }
        
        Log.info(.cat, "Finished: Successfully processed \(successStandardCount)/\(successStandardCount + failureStandardCount) standard messages, \(successConfigCount)/\(successConfigCount + failureConfigCount) config messages.")
    }
    
    private func moveToReadDirectory(conversationPath: String, unreadPath: String) {
        let unreadDirectory: String = URL(fileURLWithPath: conversationPath).appendingPathComponent(conversationUnreadDir).path
        
        guard URL(fileURLWithPath: unreadPath).deletingLastPathComponent().path == unreadDirectory else { return }
        
        let readDirectory: String = URL(fileURLWithPath: conversationPath).appendingPathComponent(conversationReadDir).path
        let readPath: String = URL(fileURLWithPath: readDirectory)
            .appendingPathComponent(URL(fileURLWithPath: unreadPath).lastPathComponent)
            .path
        
        do {
            try dependencies[singleton: .fileManager].ensureDirectoryExists(at: readDirectory)
            try dependencies[singleton: .fileManager].protectFileOrFolder(at: readDirectory)
            try dependencies[singleton: .fileManager].moveItem(atPath: unreadPath, toPath: readPath)
        }
        catch { Log.warn(.cat, "Failed to stop counting a kept message as unread due to error: \(error)") }
    }
    
    @discardableResult public func waitUntilMessagesAreLoaded(timeout: DispatchTimeInterval) async -> Bool {
        return await withThrowingTaskGroup(of: Bool.self) { [weak self] group in
            group.addTask {
                try? await self?.loadMessages()
                return true
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                return false
            }
            
            let result = await group.nextResult()
            group.cancelAll()
            
            switch result {
                case .success(true): return true
                default: return false
            }
        }
    }
}

// MARK: - ExtensionHelper.UserMetadata

public extension ExtensionHelper {
    struct UserMetadata: Codable {
        public let sessionId: SessionId
        public let ed25519SecretKey: [UInt8]
        public let unreadCount: Int
    }
}

// MARK: - ExtensionHelperError

public enum ExtensionHelperError: Error, CustomStringConvertible {
    case noEncryptionKey
    case noUserToSave
    case failedToWriteToFile(Error)
    case failedToReadFromFile
    case failedToStoreDedupeRecord
    case failedToRemoveDedupeRecord
    case failedToUpdateLastClearedRecord
    
    // stringlint:ignore_contents
    public var description: String {
        switch self {
            case .noEncryptionKey: return "No encryption key available."
            case .noUserToSave: return "No user to save."
            case .failedToWriteToFile(let other): return "Failed to write to file (\(other))."
            case .failedToReadFromFile: return "Failed to read from file."
            case .failedToStoreDedupeRecord: return "Failed to store a record for message deduplication."
            case .failedToRemoveDedupeRecord: return "Failed to remove a record for message deduplication."
            case .failedToUpdateLastClearedRecord: return "Failed to update the last cleared record."
        }
    }
}

// MARK: - ExtensionHelperType

public protocol ExtensionHelperType {
    func deleteCache()
    
    // MARK: - User Metadata
    
    func saveUserMetadata(
        sessionId: SessionId,
        ed25519SecretKey: [UInt8],
        unreadCount: Int?
    ) throws
    func userMetadataExists() -> Bool
    func loadUserMetadata() -> ExtensionHelper.UserMetadata?
    
    // MARK: - Deduping
    
    func hasDedupeRecordSinceLastCleared(threadId: String) -> Bool
    func dedupeRecordExists(threadId: String, uniqueIdentifier: String) -> Bool
    func createDedupeRecord(threadId: String, uniqueIdentifier: String) throws
    func removeDedupeRecord(threadId: String, uniqueIdentifier: String) throws
    func upsertLastClearedRecord(threadId: String) throws
    
    // MARK: - Config Dumps
    
    func lastUpdatedTimestamp(for sessionId: SessionId, variant: ConfigDump.Variant) -> TimeInterval
    func replicate(dump: ConfigDump?, replaceExisting: Bool)
    func replicateAllConfigDumpsIfNeeded(userSessionId: SessionId, allDumpSessionIds: Set<SessionId>) async
    func removeConfigDumps(for sessionId: SessionId)
    /// Returns the variants which were loaded from a replica (any others are left in their default state)
    @discardableResult func loadUserConfigState(
        into cache: LibSessionCacheType,
        userSessionId: SessionId,
        userEd25519SecretKey: [UInt8]
    ) -> Set<ConfigDump.Variant>
    func loadGroupConfigStateIfNeeded(
        into cache: LibSessionCacheType,
        swarmPublicKey: String,
        userEd25519SecretKey: [UInt8]
    ) throws -> [ConfigDump.Variant: Bool]
    
    // MARK: - Notification Settings
    
    func replicate(settings: [String: Preferences.NotificationSettings], replaceExisting: Bool) throws
    func loadNotificationSettings(
        previewType: Preferences.NotificationPreviewType,
        sound: Preferences.Sound
    ) -> [String: Preferences.NotificationSettings]?
    
    // MARK: - Messages
    
    func unreadMessageCount() -> Int?
    func saveMessage(
        _ message: Network.StorageServer.Message?,
        threadId: String,
        isUnread: Bool,
        isMessageRequest: Bool
    ) throws
    func loadMessages() async throws
    @discardableResult func waitUntilMessagesAreLoaded(timeout: DispatchTimeInterval) async -> Bool
}

public extension ExtensionHelperType {
    func replicate(dump: ConfigDump?) { replicate(dump: dump, replaceExisting: true) }
}

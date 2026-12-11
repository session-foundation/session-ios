// Copyright © 2025 Rangeproof Pty Ltd. All rights reserved.

import Foundation
import GRDB
import SessionUtilitiesKit
import SessionNetworkingKit

// MARK: - Log.Category

private extension Log.Category {
    static let cat: Log.Category = .create("MessageDeduplication", defaultLevel: .info)
}

// MARK: - MessageDeduplication

public struct MessageDeduplication: Codable, FetchableRecord, PersistableRecord, TableRecord, ColumnExpressible {
    public static var databaseTableName: String { "messageDeduplication" }
    
    public typealias Columns = CodingKeys
    public enum CodingKeys: String, CodingKey, ColumnExpression {
        case threadId
        case uniqueIdentifier
        case expirationTimestampSeconds
        case shouldDeleteWhenDeletingThread
    }
    
    public let threadId: String
    public let uniqueIdentifier: String
    public let expirationTimestampSeconds: Int64?
    public let shouldDeleteWhenDeletingThread: Bool
}

// MARK: - Convenience

public extension MessageDeduplication {
    static func insert(
        _ db: ObservingDatabase,
        threadId: String,
        threadVariant: SessionThread.Variant?,
        uniqueIdentifier: String?,
        message: Message?,
        serverExpirationTimestamp: TimeInterval?,
        ignoreDedupeFiles: Bool,
        using dependencies: Dependencies
    ) throws {
        /// If we don't have a `uniqueIdentifier` then we can't dedupe the message
        guard let uniqueIdentifier: String = uniqueIdentifier else { return }
        
        /// If we aren't ignoring dedupe files then check to ensure they don't already exist (ie. a message was received as a push
        /// notification but doesn't yet exist in the database)
        if !ignoreDedupeFiles {
            /// Ensure this isn't a duplicate message received as a PN first
            try ensureMessageIsNotADuplicate(
                threadId: threadId,
                uniqueIdentifier: uniqueIdentifier,
                using: dependencies
            )
            
            /// We need additional dedupe logic if the message is a `CallMessage` as multiple messages can related to the same call
            try ensureCallMessageIsNotADuplicate(
                threadId: threadId,
                callMessage: message as? CallMessage,
                using: dependencies
            )
        }
        
        /// Add `(Network.StorageServer.Message.serverClockToleranceMs * 2)` to `expirationTimestampSeconds`
        /// in order to try to ensure that our deduplication record outlasts the message lifetime on the storage server
        let finalExpiryTimestampSeconds: Int64? = serverExpirationTimestamp
            .map { Int64($0) + ((Network.StorageServer.Message.serverClockToleranceMs * 2) / 1000) }
        
        /// When we delete a `contact` conversation we want to keep the dedupe records around because, if we don't, the
        /// conversation will just reappear (this isn't an issue for `legacyGroup` conversations because they no longer poll)
        ///
        /// For `community` conversations we only poll while the conversation exists and have a `seqNo` to poll from in order
        /// to prevent retrieving old messages
        ///
        /// Updated `group` conversations are a bit special because we want to delete _most_ records, but there are a few that
        /// can cause issues if we process them again so we hold on to those just in case
        let shouldDeleteWhenDeletingThread: Bool = {
            switch (threadVariant, message.map { Message.Variant(from: $0) }) {
                case (.contact, _): return false
                case (.community, _), (.legacyGroup, _): return true
                case (.group, .groupUpdateInvite), (.group, .groupUpdatePromote),
                    (.group, .groupUpdateMemberLeft), (.group, .groupUpdateInviteResponse):
                    return false
                case (.group, _): return true
                case (.none, .none), (.none, _): return false
            }
        }()
        
        /// Insert the `MessageDeduplication` record
        _ = try MessageDeduplication(
            threadId: threadId,
            uniqueIdentifier: uniqueIdentifier,
            expirationTimestampSeconds: finalExpiryTimestampSeconds,
            shouldDeleteWhenDeletingThread: shouldDeleteWhenDeletingThread
        ).insert(db)
        
        /// Insert & create special call-specific dedupe records
        try insertCallDedupeRecordsIfNeeded(
            db,
            threadId: threadId,
            callMessage: message as? CallMessage,
            expirationTimestampSeconds: finalExpiryTimestampSeconds,
            shouldDeleteWhenDeletingThread: shouldDeleteWhenDeletingThread,
            using: dependencies
        )
        
        /// Register the dedupe file to be written once this transaction commits
        ///
        /// The write is staged rather than queued: a dedupe file written for a message which was never stored (because its transaction
        /// rolled back) would make polls drop that message as a duplicate when it is fetched again. Staged writes only become visible to
        /// `processPendingWrites` when a transaction commits, so a flush running while this transaction is still open can't pick them up
        ///
        /// Only staged writes whose record exists after the commit are kept. GRDB doesn't notify transaction observers when SQLite rolls a
        /// transaction back itself (eg. a statement interrupted by a cancellation or a database suspension), so the rollback hook can't be
        /// relied on - that transaction's writes stay staged, and its hook stays registered and fires with the next transaction instead
        let batchFileWriter: MessageDeduplicationBatchFileWriterType = dependencies[singleton: .messageDeduplicationBatchFileWriter]
        let needsTransactionHook: Bool = batchFileWriter.addPendingWrite(
            threadId: threadId,
            uniqueIdentifier: uniqueIdentifier,
            callMessage: message as? CallMessage
        )
        
        /// One hook per transaction: GRDB checks every registered transaction observer on every statement, so one per record would make a
        /// large batch quadratic
        if needsTransactionHook {
            db.afterTransaction(
                onCommit: { db in batchFileWriter.commitStagedWrites(db) },
                onRollback: { batchFileWriter.discardStagedWrites() }
            )
        }

        db.afterCommit(dedupeId: BatchFileWriter.dedupeId) {
            Task(priority: .utility) {
                await dependencies[singleton: .messageDeduplicationBatchFileWriter].processPendingWrites()
            }
        }
    }
    
    static func removePendingWrite(
        threadId: String,
        uniqueIdentifier: String?,
        message: Message?,
        using dependencies: Dependencies
    ) {
        /// If we don't have a `uniqueIdentifier` then we can't dedupe the message
        guard let uniqueIdentifier: String = uniqueIdentifier else { return }
        
        dependencies[singleton: .messageDeduplicationBatchFileWriter].removePendingWrite(
            threadId: threadId,
            uniqueIdentifier: uniqueIdentifier,
            callMessage: message as? CallMessage
        )
    }
    
    static func deleteIfNeeded(
        _ db: ObservingDatabase,
        threadIds: [String],
        using dependencies: Dependencies
    ) throws {
        /// First update the rows to be considered expired (so they are garbage collected in case the file deletion fails for some reason)
        try MessageDeduplication
            .filter(threadIds.contains(MessageDeduplication.Columns.threadId))
            .filter(MessageDeduplication.Columns.shouldDeleteWhenDeletingThread == true)
            .updateAll(
                db,
                MessageDeduplication.Columns.expirationTimestampSeconds.set(to: 0)
            )
        
        /// Then fetch the records and delete them from the database
        let records: [MessageDeduplication] = try MessageDeduplication
            .filter(threadIds.contains(MessageDeduplication.Columns.threadId))
            .filter(MessageDeduplication.Columns.shouldDeleteWhenDeletingThread == true)
            .fetchAll(db)
        
        /// Kick off a task to do file I/O (don't want to block the database waiting for file operations to complete)
        Task { [extensionHelper = dependencies[singleton: .extensionHelper], storage = dependencies[singleton: .storage]] in
            /// Upsert the "Last Cleared" record (we do this first just in case there are a lot of message to process and it takes a long time)
            threadIds.forEach { threadId in
                do { try extensionHelper.upsertLastClearedRecord(threadId: threadId) }
                catch { Log.warn(.cat, "Failed to update the last cleared record for \(threadId).") }
            }
            
            /// Remove any dedupe record files that should be removed
            var deletedRecords: [MessageDeduplication] = []
            
            records.forEach { record in
                do {
                    try extensionHelper.removeDedupeRecord(
                        threadId: record.threadId,
                        uniqueIdentifier: record.uniqueIdentifier
                    )
                    
                    deletedRecords.append(record)
                }
                catch { Log.warn(.cat, "Failed to delete dedupe file record (will rely on garbage collection).") }
            }
            
            /// Only delete the `MessageDeduplication` records that had their dedupe files successfully removed (if doing
            /// so fails then garbage collection will clean up the file and the record)
            try? await storage.write { db in
                deletedRecords.forEach { record in
                    _ = try? MessageDeduplication
                        .filter(MessageDeduplication.Columns.threadId == record.threadId)
                        .filter(MessageDeduplication.Columns.uniqueIdentifier == record.uniqueIdentifier)
                        .deleteAll(db)
                }
            }
        }
    }
    
    static func createDedupeFile(
        threadId: String,
        uniqueIdentifier: String,
        using dependencies: Dependencies
    ) throws {
        try dependencies[singleton: .extensionHelper].createDedupeRecord(
            threadId: threadId,
            uniqueIdentifier: uniqueIdentifier
        )
    }
    
    static func ensureMessageIsNotADuplicate(
        _ processedMessage: ProcessedMessage,
        using dependencies: Dependencies
    ) throws {
        typealias Variant = _040_MessageDeduplicationTable.ControlMessageProcessRecordVariant
        try ensureMessageIsNotADuplicate(
            threadId: processedMessage.threadId,
            uniqueIdentifier: processedMessage.uniqueIdentifier,
            using: dependencies
        )
    }
    
    static func ensureMessageIsNotADuplicate(
        threadId: String,
        uniqueIdentifier: String,
        using dependencies: Dependencies
    ) throws {
        if dependencies[singleton: .extensionHelper].dedupeRecordExists(
            threadId: threadId,
            uniqueIdentifier: uniqueIdentifier
        ) {
            throw MessageError.duplicateMessage
        }
    }
}

// MARK: - CallMessage Convenience

public extension MessageDeduplication {
    private static func insertCallDedupeRecordsIfNeeded(
        _ db: ObservingDatabase,
        threadId: String,
        callMessage: CallMessage?,
        expirationTimestampSeconds: Int64?,
        shouldDeleteWhenDeletingThread: Bool,
        using dependencies: Dependencies
    ) throws {
        guard let callMessage: CallMessage = callMessage else { return }
        
        switch (callMessage.kind, callMessage.state) {
            /// If the call was ended, was missed or had a permission issue then reject all subsequent messages associated with the call
            case (.endCall, _), (_, .missed), (_, .permissionDenied), (_, .permissionDeniedMicrophone):
                _ = try MessageDeduplication(
                    threadId: threadId,
                    uniqueIdentifier: callMessage.uuid,
                    expirationTimestampSeconds: expirationTimestampSeconds,
                    shouldDeleteWhenDeletingThread: shouldDeleteWhenDeletingThread
                ).insert(db)
                
            /// We only want to handle a single `preOffer` so add a custom record for that
            case (.preOffer, _):
                _ = try MessageDeduplication(
                    threadId: threadId,
                    uniqueIdentifier: MessageDeduplication.callPreOfferDedupeIdentifier(
                        for: callMessage.uuid
                    ),
                    expirationTimestampSeconds: expirationTimestampSeconds,
                    shouldDeleteWhenDeletingThread: shouldDeleteWhenDeletingThread
                ).insert(db)
            
            /// For any other combinations we don't want to deduplicate messages (as they are needed to keep the call going)
            default: break
        }
    }
    
    static func createCallDedupeFilesIfNeeded(
        threadId: String,
        callMessage: CallMessage?,
        using dependencies: Dependencies
    ) throws {
        guard let callMessage: CallMessage = callMessage else { return }
        
        try createCallDedupeFilesIfNeeded(
            threadId: threadId,
            callUuid: callMessage.uuid,
            callKind: callMessage.kind,
            callState: callMessage.state,
            using: dependencies
        )
    }
    
    static func createCallDedupeFilesIfNeeded(
        threadId: String,
        callUuid: String?,
        callKind: CallMessage.Kind?,
        callState: CallMessage.MessageInfo.State?,
        using dependencies: Dependencies
    ) throws {
        guard let callUuid, let callKind else { return }
        
        switch (callKind, callState) {
            /// If the call was ended, was missed or had a permission issue then reject all subsequent messages associated with the call
            case (.endCall, _), (_, .missed), (_, .permissionDenied), (_, .permissionDeniedMicrophone):
                try dependencies[singleton: .extensionHelper].createDedupeRecord(
                    threadId: threadId,
                    uniqueIdentifier: callUuid
                )
                
            /// We only want to handle a single `preOffer` so add a custom record for that
            case (.preOffer, _):
                try dependencies[singleton: .extensionHelper].createDedupeRecord(
                    threadId: threadId,
                    uniqueIdentifier: MessageDeduplication.callPreOfferDedupeIdentifier(
                        for: callUuid
                    )
                )
            
            /// For any other combinations we don't want to deduplicate messages (as they are needed to keep the call going)
            default: break
        }
    }
    
    static func ensureCallMessageIsNotADuplicate(
        threadId: String,
        callMessage: CallMessage?,
        using dependencies: Dependencies
    ) throws {
        guard let callMessage: CallMessage = callMessage else { return }
        
        do {
            /// We only want to handle the `preOffer` message once
            if callMessage.kind == .preOffer {
                try MessageDeduplication.ensureMessageIsNotADuplicate(
                    threadId: threadId,
                    uniqueIdentifier: MessageDeduplication.callPreOfferDedupeIdentifier(
                        for: callMessage.uuid
                    ),
                    using: dependencies
                )
            }
            
            /// If a call has officially "ended" then we don't want to handle _any_ further messages related to it
            try MessageDeduplication.ensureMessageIsNotADuplicate(
                threadId: threadId,
                uniqueIdentifier: callMessage.uuid,
                using: dependencies
            )
        }
        catch { throw MessageError.duplicatedCall(callMessage.uuid) }
    }
}

// MARK: - ProcessedMessage Convenience

public extension MessageDeduplication {
    static func insert(
        _ db: ObservingDatabase,
        processedMessage: ProcessedMessage,
        ignoreDedupeFiles: Bool,
        using dependencies: Dependencies
    ) throws {
        /// We don't actually want to dedupe config messages as `libSession` will take care of that logic and if we do anything
        /// special then it could result in unexpected behaviours where config messages don't get merged correctly
        switch processedMessage {
            case .config: return
            case .standard(_, let threadVariant, let messageInfo, _):
                try insert(
                    db,
                    threadId: processedMessage.threadId,
                    threadVariant: threadVariant,
                    uniqueIdentifier: processedMessage.uniqueIdentifier,
                    message: messageInfo.message,
                    serverExpirationTimestamp: messageInfo.serverExpirationTimestamp,
                    ignoreDedupeFiles: ignoreDedupeFiles,
                    using: dependencies
                )
        }
    }
    
    static func createDedupeFile(
        _ processedMessage: ProcessedMessage,
        using dependencies: Dependencies
    ) throws {
        /// We don't actually want to dedupe config messages as `libSession` will take care of that logic and if we do anything
        /// special then it could result in unexpected behaviours where config messages don't get merged correctly
        switch processedMessage {
            case .config: return
            case .standard:
                try createDedupeFile(
                    threadId: processedMessage.threadId,
                    uniqueIdentifier: processedMessage.uniqueIdentifier,
                    using: dependencies
                )
        }
    }
    
    static func removePendingWrite(
        _ processedMessage: ProcessedMessage,
        using dependencies: Dependencies
    ) {
        switch processedMessage {
            case .config: return
            case .standard(_, _, let messageInfo, _):
                removePendingWrite(
                    threadId: processedMessage.threadId,
                    uniqueIdentifier: processedMessage.uniqueIdentifier,
                    message: messageInfo.message,
                    using: dependencies
                )
        }
    }
}

public extension MessageDeduplication {
    static func callPreOfferDedupeIdentifier(for uuid: String) -> String {
        return "\(uuid)-preOffer"
    }
}

// MARK: - MessageDeduplication BatchFileWriter

private extension MessageDeduplication {
    private struct PendingWrite: Equatable, Hashable {
        let threadId: String
        let uniqueIdentifier: String
        let callUuid: String?
        let callKind: CallMessage.Kind?
        let callState: CallMessage.MessageInfo.State?
        
        init(
            threadId: String,
            uniqueIdentifier: String,
            callMessage: CallMessage?
        ) {
            self.threadId = threadId
            self.uniqueIdentifier = uniqueIdentifier
            self.callUuid = callMessage?.uuid
            self.callKind = callMessage?.kind
            self.callState = callMessage?.state
        }
    }
    
    actor BatchFileWriter: MessageDeduplicationBatchFileWriterType {
        fileprivate static let dedupeId: String = "BatchFileWriteDedupeId" // stringlint:ignore
        
        private let dependencies: Dependencies
        nonisolated private let syncState: BatchFileWriterSyncState = BatchFileWriterSyncState()
        
        // MARK: - Initialiation
        
        init(using dependencies: Dependencies) {
            self.dependencies = dependencies
        }
        
        // MARK: - Functions
        
        /// Returns whether the calling transaction still needs to register the hook which commits (or discards) staged writes
        @discardableResult nonisolated public func addPendingWrite(
            threadId: String,
            uniqueIdentifier: String,
            callMessage: CallMessage?
        ) -> Bool {
            return syncState.addPendingWrite(
                PendingWrite(
                    threadId: threadId,
                    uniqueIdentifier: uniqueIdentifier,
                    callMessage: callMessage
                )
            )
        }
        
        nonisolated public func commitStagedWrites(_ db: Database) {
            syncState.commitStaged { pendingWrite in
                let noRecord: Bool? = try? MessageDeduplication
                    .filter(MessageDeduplication.Columns.threadId == pendingWrite.threadId)
                    .filter(MessageDeduplication.Columns.uniqueIdentifier == pendingWrite.uniqueIdentifier)
                    .isEmpty(db)
                
                return (noRecord == false)
            }
        }
        
        nonisolated public func discardStagedWrites() {
            syncState.discardStaged()
        }
        
        nonisolated public func removePendingWrite(
            threadId: String,
            uniqueIdentifier: String,
            callMessage: CallMessage?
        ) {
            syncState.removePendingWrite(
                PendingWrite(
                    threadId: threadId,
                    uniqueIdentifier: uniqueIdentifier,
                    callMessage: callMessage
                )
            )
        }
        
        public func processPendingWrites() async {
            let pendingWrites: Set<PendingWrite> = syncState.popAll()
            
            for pendingWrite in pendingWrites {
                do {
                    /// Create the replicated file in the 'AppGroup' so that the PN extension is able to dedupe messages
                    try MessageDeduplication.createDedupeFile(
                        threadId: pendingWrite.threadId,
                        uniqueIdentifier: pendingWrite.uniqueIdentifier,
                        using: dependencies
                    )
                    
                    /// Create the replicated file in the 'AppGroup' so that the PN extension is able to dedupe call messages
                    try createCallDedupeFilesIfNeeded(
                        threadId: pendingWrite.threadId,
                        callUuid: pendingWrite.callUuid,
                        callKind: pendingWrite.callKind,
                        callState: pendingWrite.callState,
                        using: dependencies
                    )
                }
                catch {
                    Log.warn(.cat, "Failed to write dedupe file for \(pendingWrite.threadId) due to error: \(error).")
                }
            }
            
        }
    }
    
    /// **Note:** A single staging set is enough because GRDB runs one write transaction at a time, and each process (app or
    /// extension) has its own instance
    private final class BatchFileWriterSyncState {
        private let lock: NSLock = NSLock()
        private var _stagedWrites: Set<PendingWrite> = []
        private var _pendingWrites: Set<PendingWrite> = []
        
        /// Whether a transaction hook which will commit or discard the staged writes is registered. It stays set until a hook runs,
        /// including a hook left behind by a transaction SQLite rolled back without GRDB noticing, which then runs with the next one
        private var _hasTransactionHook: Bool = false
        
        fileprivate func addPendingWrite(_ pendingWrite: PendingWrite) -> Bool {
            return lock.withLock {
                _stagedWrites.insert(pendingWrite)
                
                guard !_hasTransactionHook else { return false }
                
                _hasTransactionHook = true
                return true
            }
        }
        
        fileprivate func removePendingWrite(_ pendingWrite: PendingWrite) {
            lock.withLock {
                _stagedWrites.remove(pendingWrite)
                _pendingWrites.remove(pendingWrite)
            }
        }
        
        fileprivate func commitStaged(keeping wasCommitted: (PendingWrite) -> Bool) {
            lock.withLock {
                _pendingWrites.formUnion(_stagedWrites.filter(wasCommitted))
                _stagedWrites = []
                _hasTransactionHook = false
            }
        }
        
        fileprivate func discardStaged() {
            lock.withLock {
                _stagedWrites = []
                _hasTransactionHook = false
            }
        }
        
        fileprivate func popAll() -> Set<PendingWrite> {
            return lock.withLock {
                let result: Set<PendingWrite> = _pendingWrites
                _pendingWrites = []
                return result
            }
        }
    }
}

public extension Singleton {
    static let messageDeduplicationBatchFileWriter: SingletonConfig<MessageDeduplicationBatchFileWriterType> = Dependencies.create(
        identifier: "messageDeduplicationBatchFileWriter",
        createInstance: { dependencies, _ in MessageDeduplication.BatchFileWriter(using: dependencies) }
    )
}

// MARK: - MessageDeduplicationBatchFileWriterType

public protocol MessageDeduplicationBatchFileWriterType: Actor {
    @discardableResult nonisolated func addPendingWrite(
        threadId: String,
        uniqueIdentifier: String,
        callMessage: CallMessage?
    ) -> Bool
    nonisolated func removePendingWrite(
        threadId: String,
        uniqueIdentifier: String,
        callMessage: CallMessage?
    )
    nonisolated func commitStagedWrites(_ db: Database)
    nonisolated func discardStagedWrites()
    func processPendingWrites() async
}

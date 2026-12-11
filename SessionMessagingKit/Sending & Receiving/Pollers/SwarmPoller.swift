// Copyright © 2024 Rangeproof Pty Ltd. All rights reserved.

import Foundation
import Combine
import GRDB
import SessionNetworkingKit
import SessionUtilitiesKit

// MARK: - SwarmPollerType

public protocol SwarmPollerType: PollerType where PollResponse == SwarmPoller.PollResponse {
    var swarmDrainer: SwarmDrainer { get }
    var namespaces: [Network.StorageServer.Namespace] { get }
    var customAuthMethod: AuthenticationMethod? { get }
    var shouldStoreMessages: Bool { get }
    
    init(
        pollerName: String,
        destination: PollerDestination,
        swarmDrainStrategy: SwarmDrainer.Strategy,
        namespaces: [Network.StorageServer.Namespace],
        failureCount: Int,
        numConsecutiveEmptyPolls: Int,
        shouldStoreMessages: Bool,
        logStartAndStopCalls: Bool,
        customAuthMethod: AuthenticationMethod?,
        key: Dependencies.Key?,
        using dependencies: Dependencies
    )
}

// MARK: - SwarmPollerType Convenience

extension SwarmPollerType {
    public init(
        pollerName: String,
        destination: PollerDestination,
        swarmDrainStrategy: SwarmDrainer.Strategy,
        namespaces: [Network.StorageServer.Namespace],
        failureCount: Int = 0,
        numConsecutiveEmptyPolls: Int = 0,
        shouldStoreMessages: Bool,
        logStartAndStopCalls: Bool,
        key: Dependencies.Key?,
        using dependencies: Dependencies
    ) {
        self.init(
            pollerName: pollerName,
            destination: destination,
            swarmDrainStrategy: swarmDrainStrategy,
            namespaces: namespaces,
            failureCount: failureCount,
            numConsecutiveEmptyPolls: numConsecutiveEmptyPolls,
            shouldStoreMessages: shouldStoreMessages,
            logStartAndStopCalls: logStartAndStopCalls,
            customAuthMethod: nil,
            key: key,
            using: dependencies
        )
    }
    
    /// Polls based on it's configuration and processes any messages, returning an array of messages that were
    /// successfully processed
    ///
    /// **Note:** The returned messages will have already been processed by the `Poller`, they are only returned
    /// for cases where we need explicit/custom behaviours to occur (eg. Onboarding)
    public func poll(forceSynchronousProcessing: Bool) async throws -> PollResult<PollResponse> {
        /// Select the node to poll
        let swarm: Set<LibSession.Snode> = try await dependencies[singleton: .network]
            .getSwarm(for: destination.target, ignoreStrikeCount: false)
        await swarmDrainer.updateSwarmIfNeeded(swarm)
        let snode: LibSession.Snode = try await swarmDrainer.selectNextNode()
        
        /// Fetch the messages (refreshing the current config hashes)
        let authMethod: AuthenticationMethod = try (customAuthMethod ?? Authentication.with(
            swarmPublicKey: destination.target,
            using: dependencies
        ))
        let activeHashes: [String] = {
            /// If we don't have an account then there won't be any active hashes so don't bother trying to get them
            guard dependencies[cache: .general].userExists else { return [] }
            
            return dependencies.mutate(cache: .libSession) { cache in
                cache.activeHashes(for: destination.target)
            }
        }()
        /// Read before the cursors, so a reset that lands at any point after this - while the retrieve is in flight, or before
        /// the write that stores the new cursor - stops this poll storing one
        let cursorResetGeneration: UInt64 = dependencies[cache: .snodeCursorResets].generation(for: destination.target)
        let lastHashes: [Network.StorageServer.Namespace: String] = try await dependencies[singleton: .storage].read { [namespaces, dependencies] db in
            try namespaces.reduce(into: [:]) { result, namespace in
                result[namespace] = try SnodeReceivedMessageInfo.fetchLastNotExpired(
                    db,
                    for: snode,
                    namespace: namespace,
                    swarmPublicKey: try authMethod.swarmPublicKey,
                    using: dependencies
                )?.hash
            }
        }
        let response: Network.StorageServer.PollResponse = try await Network.StorageServer.poll(
            namespaces: namespaces,
            lastHashes: lastHashes,
            refreshingConfigHashes: activeHashes,
            updateExpiryDates: SnodeReceivedMessageInfo
                .updateExpirationDates(groupedExpiryResult:using:),
            from: snode,
            authMethod: authMethod,
            using: dependencies
        )
        
        /// Get all of the messages and sort them by their required `processingOrder`
        ///
        /// A held `groupKicked` message leaves its whole namespace out of this poll, because processing any message in it
        /// would store the namespace's cursor past the kick and the next poll would not fetch the kick again
        typealias MessageData = (namespace: Network.StorageServer.Namespace, messages: [Network.StorageServer.Message], lastHash: String?)
        let groupAccess: LibSessionMessage.GroupAccess = LibSessionMessage.GroupAccess(
            configResponses: namespaces.filter { $0.isConfigNamespace }.map { response[$0] }
        )
        let sortedMessages: [MessageData] = response
            .compactMap { namespace, result -> MessageData? in
                (result.data?.messages).map { (namespace, $0, result.data?.lastHash) }
            }
            .filter { [destination, dependencies] namespace, messages, _ in
                guard
                    namespace == .revokedRetrievableGroupMessages,
                    SwarmPoller.holdsGroupKicked(
                        messages,
                        swarmPublicKey: destination.target,
                        groupAccess: groupAccess,
                        using: dependencies
                    )
                else { return true }

                Log.info(.poller, "Holding a kicked message until a poll can tell whether the group can still be read.")
                return false
            }
            .sorted { lhs, rhs in lhs.namespace.processingOrder < rhs.namespace.processingOrder }
        let rawMessageCount: Int = sortedMessages.map { $0.messages.count }.reduce(0, +)
        
        /// No need to do anything if there are no messages
        guard rawMessageCount > 0 else {
            return PollResult(response: [])
        }
        
        /// Don't start processing a response for a poll which was cancelled while the request was in flight (eg. a background fetch
        /// running out of time), as it would only open a write transaction for the cancellation to roll back
        try Task.checkCancellation()

        /// Process the response
        let processedResponse: (configMessageJobs: [Job], standardMessageJobs: [Job], pollResult: PollResult<SwarmPoller.PollResponse>) = try await dependencies[singleton: .storage].write { [destination, shouldStoreMessages, dependencies] db in
            try SwarmPoller.processPollResponse(
                db,
                cat: .poller,
                source: .snode(snode),
                swarmPublicKey: destination.target,
                shouldStoreMessages: shouldStoreMessages,
                ignoreDedupeFiles: false,
                forceSynchronousProcessing: forceSynchronousProcessing,
                sortedMessages: sortedMessages,
                cursorResetGeneration: cursorResetGeneration,
                groupAccess: groupAccess,
                using: dependencies
            )
        }
        
        /// If we don't want to forcible process the response synchronously then just finish immediately
        guard forceSynchronousProcessing else { return processedResponse.pollResult }
        
        /// We want to try to handle the receive jobs immediately in the background
        await withThrowingTaskGroup(of: Void.self) { [dependencies] group in
            for job in processedResponse.configMessageJobs {
                group.addTask { [dependencies] in
                    /// **Note:** In the background we just want jobs to fail silently
                    _ = try? await ConfigMessageReceiveJob.run(job, using: dependencies)
                }
            }
        }
        await withThrowingTaskGroup(of: Void.self) { [dependencies] group in
            for job in processedResponse.standardMessageJobs {
                group.addTask { [dependencies] in
                    /// **Note:** In the background we just want jobs to fail silently
                    _ = try? await MessageReceiveJob.run(job, using: dependencies)
                }
            }
        }
        
        return processedResponse.pollResult
    }
}

public enum SwarmPoller {
    public typealias PollResponse = [ProcessedMessage]
    
    public enum PollSource: Equatable {
        case snode(LibSession.Snode)
        case pushNotification
    }
    
    @discardableResult public static func processPollResponse(
        _ db: ObservingDatabase,
        cat: Log.Category,
        source: PollSource,
        swarmPublicKey: String,
        shouldStoreMessages: Bool,
        ignoreDedupeFiles: Bool,
        forceSynchronousProcessing: Bool,
        sortedMessages: [(namespace: Network.StorageServer.Namespace, messages: [Network.StorageServer.Message], lastHash: String?)],
        cursorResetGeneration: UInt64? = nil,
        groupAccess: LibSessionMessage.GroupAccess = .unknown,
        using dependencies: Dependencies
    ) throws -> ([Job], [Job], PollResult<SwarmPoller.PollResponse>) {
        /// No need to do anything if there are no messages
        let rawMessageCount: Int = sortedMessages.map { $0.messages.count }.reduce(0, +)
        
        guard rawMessageCount > 0 else {
            return ([], [], PollResult(response: []))
        }
        
        /// Otherwise process the messages and add them to the queue for handling
        let lastHashes: [String] = sortedMessages.compactMap { $0.lastHash }
        let otherKnownHashes: [String] = sortedMessages
            .filter { $0.namespace.shouldFetchSinceLastHash }
            .compactMap { $0.messages.map { $0.hash } }
            .reduce([], +)
        var messageCount: Int = 0
        var invalidMessageCount: Int = 0
        var messageErrors: [String: Error] = [:]
        var finalProcessedMessages: [ProcessedMessage] = []
        var hadValidHashUpdate: Bool = false
        
        /// If the poll was successful we need to retrieve the `lastHash` values direct from the database again to ensure they
        /// still line up (if they have been reset in the database then we want to ignore the poll as it would invalidate whatever
        /// change modified the `lastHash` values potentially resulting in us not polling again from scratch even if we want to)
        let lastHashesAfterFetch: Set<String> = {
            switch source {
                case .pushNotification: return []
                case .snode(let snode):
                    return Set(sortedMessages.compactMap { namespace, _, _ in
                        try? SnodeReceivedMessageInfo
                            .fetchLastNotExpired(
                                db,
                                for: snode,
                                namespace: namespace,
                                swarmPublicKey: swarmPublicKey,
                                using: dependencies
                            )?
                            .hash
                    })
            }
        }()
        
        guard lastHashes.isEmpty || Set(lastHashes) == lastHashesAfterFetch else {
            return ([], [], PollResult(response: []))
        }

        /// The cursor is a position in what the node returned, so every hash is recorded whether or not its message could be used.
        /// The node returns the oldest messages after the cursor up to a size cap, so leaving out the ones that failed would park the
        /// cursor behind them: once enough of them fill the cap, every poll gets the same messages back and nothing newer arrives
        /// from that node until they expire. Anyone can store unauthenticated messages in the default namespace, so this can be done
        /// deliberately.
        ///
        /// Recorded in the order the node returned them, which is the order `fetchLastNotExpired` reads back, and only once the
        /// namespace has been handled: it all happens in the caller's write transaction, so if that fails or the app dies first the
        /// node offers the batch again.
        func recordCursor(for messages: [Network.StorageServer.Message]) {
            messages.forEach { message in
                if message.info?.storeUpdatedLastHash(db, unlessResetSince: cursorResetGeneration, using: dependencies) == true {
                    hadValidHashUpdate = true
                }
            }
        }

        /// Since the hashes are still accurate we can now process the messages
        let currentUserSessionId: SessionId = dependencies[cache: .general].sessionId
        let allProcessedMessages: [ProcessedMessage] = try sortedMessages
            .compactMap { namespace, messages, _ -> [ProcessedMessage]? in
                defer { recordCursor(for: messages) }

                let processedMessages: [ProcessedMessage] = try messages.compactMap { message -> ProcessedMessage? in
                    do {
                        let processedMessage: ProcessedMessage = try MessageReceiver.parse(
                            data: message.data,
                            origin: .swarm(
                                publicKey: swarmPublicKey,
                                namespace: message.namespace,
                                serverHash: message.hash,
                                serverTimestampMs: message.timestampMs,
                                serverExpirationTimestamp: TimeInterval(Double(message.expirationTimestampMs) / 1000)
                            ),
                            groupAccess: groupAccess,
                            using: dependencies
                        )

                        /// Insert the deduplication record (ignoring dedupe files if needed)
                        ///
                        /// **Note:** For the synchronous notification extension import path (`forceSynchronousProcessing`, ie. loading
                        /// messages saved by the notification extension) we defer this insert - for both standard **and** config messages -
                        /// so it can be performed within the same savepoint as the message handling below. This ensures we never commit a
                        /// dedupe record without successfully handling the message (which would otherwise permanently prevent it from being
                        /// reprocessed on a future poll). Asynchronously-handled messages (which retry via a persistent job if they fail) and
                        /// the normal synchronous poll handling still insert the record here
                        let willHandleSynchronouslyInSavepoint: Bool = (shouldStoreMessages && forceSynchronousProcessing)

                        if !willHandleSynchronouslyInSavepoint {
                            try MessageDeduplication.insert(
                                db,
                                processedMessage: processedMessage,
                                ignoreDedupeFiles: ignoreDedupeFiles,
                                using: dependencies
                            )
                        }

                        return processedMessage
                    }
                    catch {
                        guard !error.abortsPollProcessing else { throw error }

                        switch error {
                            /// Ignore duplicate & selfSend message errors (and don't bother logging them as there
                            /// will be a lot since we each service node duplicates messages)
                            case DatabaseError.SQLITE_CONSTRAINT_UNIQUE,
                                DatabaseError.SQLITE_CONSTRAINT,    /// Sometimes thrown for UNIQUE
                                MessageError.duplicateMessage,
                                MessageError.selfSend:
                                break
                            
                            default:
                                invalidMessageCount += 1
                                messageErrors[message.hash] = error
                                Log.error(cat, "Failed to deserialize envelope due to error: \(error).")

                                /// On the synchronous notification extension import path the message (and a dedupe file) will have
                                /// been saved by the extension; since we failed to process it here (eg. `CryptoError.invalidKey` when
                                /// the group keys haven't synced into the main app yet) we need to remove that dedupe record so a
                                /// subsequent poll can genuinely reprocess the message once it becomes decryptable - otherwise the
                                /// surviving dedupe file would make the poll drop it as a duplicate and the message would be lost
                                ///
                                /// **Note:** This only finds the record for groups, whose `threadId` matches the `swarmPublicKey`. A 1:1
                                /// record is keyed by the sender, which can't be known without decrypting, so it survives this and the
                                /// caller has to remove it, using `messageErrors` (`ExtensionHelper` knows which conversation each file
                                /// came from)
                                if forceSynchronousProcessing {
                                    try? dependencies[singleton: .extensionHelper].removeDedupeRecord(
                                        threadId: swarmPublicKey,
                                        uniqueIdentifier: message.hash
                                    )
                                }
                        }

                        return nil
                    }
                }
                
                /// If this message should be stored and should be handled synchronously then do so here before processing the next namespace
                guard
                    shouldStoreMessages &&
                    !processedMessages.isEmpty &&
                    (namespace.shouldHandleSynchronously || forceSynchronousProcessing)
                else { return processedMessages }
                
                var unhandledMessageCount: Int = 0
                
                if namespace.isConfigNamespace {
                    do {
                        /// Process config messages all at once in case they are multi-part messages
                        ///
                        /// For the synchronous notification extension import path (`forceSynchronousProcessing`) we perform the
                        /// deferred deduplication inserts and the config handling within a savepoint so they are atomic - otherwise a
                        /// failure would leave dedupe records behind without the config changes having been applied, permanently
                        /// preventing them from being reprocessed. For all other paths the dedupe records were already inserted above
                        /// so we just handle the messages
                        try db.inSavepoint {
                            if forceSynchronousProcessing {
                                try processedMessages.forEach { processedMessage in
                                    do {
                                        try MessageDeduplication.insert(
                                            db,
                                            processedMessage: processedMessage,
                                            ignoreDedupeFiles: ignoreDedupeFiles,
                                            using: dependencies
                                        )
                                    }
                                    catch {
                                        /// Tolerate duplicates (the record already exists so there's nothing more to insert - just cancel
                                        /// the pending file write) but let any other error roll the savepoint back
                                        switch error {
                                            case DatabaseError.SQLITE_CONSTRAINT_UNIQUE,
                                                DatabaseError.SQLITE_CONSTRAINT,    /// Sometimes thrown for UNIQUE
                                                MessageError.duplicateMessage,
                                                MessageError.selfSend:
                                                MessageDeduplication.removePendingWrite(processedMessage, using: dependencies)

                                            default: throw error
                                        }
                                    }
                                }
                            }

                            try dependencies.mutate(cache: .libSession) {
                                try $0.handleConfigMessages(
                                    db,
                                    swarmPublicKey: swarmPublicKey,
                                    messages: ConfigMessageReceiveJob
                                        .Details(messages: processedMessages)
                                        .messages
                                )
                            }

                            return .commit
                        }
                    }
                    catch {
                        /// The extension's dedupe files must survive an abandoned write (the messages will be fetched again), so only
                        /// cancel the pending writes of the dedupe inserts the savepoint rolled back
                        guard !error.abortsPollProcessing else {
                            if forceSynchronousProcessing {
                                processedMessages.forEach { MessageDeduplication.removePendingWrite($0, using: dependencies) }
                            }
                            throw error
                        }
                        
                        /// The savepoint rolled the merge back, so hand the messages to a `ConfigMessageReceiveJob`, as is already done
                        /// for the config namespaces that aren't merged during the poll, and let the cursor move past them. Holding the
                        /// cursor instead would let one message that can never merge park the namespace on that node until it expires,
                        /// and anyone who can store to the namespace (any member, for a group's keys) could store such a message. The
                        /// job is saved in this transaction so it survives the app dying, and it gets another attempt once this poll has
                        /// committed
                        dependencies[singleton: .jobRunner].add(
                            db,
                            job: Job(
                                variant: .configMessageReceive,
                                threadId: swarmPublicKey,
                                details: ConfigMessageReceiveJob.Details(messages: processedMessages)
                            )
                        )

                        /// If we deferred the dedupe inserts then the savepoint rolled them back so cancel their pending file writes too
                        ///
                        /// Cancelling the pending write only discards the record *this* run would have created - the extension saved its
                        /// own dedupe file when it received the message, so that has to be removed separately or the config message is
                        /// dropped as a duplicate on every future poll and never merges (for `groupKeys` that leaves the extension's
                        /// replica able to decrypt messages the main app cannot, which is the divergence behind #700)
                        if forceSynchronousProcessing {
                            processedMessages.forEach { processedMessage in
                                MessageDeduplication.removePendingWrite(processedMessage, using: dependencies)

                                try? dependencies[singleton: .extensionHelper].removeDedupeRecord(
                                    threadId: processedMessage.threadId,
                                    uniqueIdentifier: processedMessage.uniqueIdentifier
                                )
                            }
                        }

                        invalidMessageCount += 1
                        Log.error(cat, "Failed to handle processed config message in \(swarmPublicKey) due to error: \(error).")
                    }
                }
                else {
                    /// Individually process non-config messages
                    try processedMessages.forEach { processedMessage in
                        guard case .standard(let threadId, let threadVariant, let messageInfo, _) = processedMessage else {
                            return
                        }

                        do {
                            var insertedInteractionInfo: MessageReceiver.InsertedInteractionInfo?

                            /// Perform the deduplication insert and message handling within a savepoint so the two are atomic - if the
                            /// handling fails we must **not** leave a dedupe record behind as that would permanently prevent the
                            /// message from being reprocessed on a future poll (the dedupe insert was deferred above for exactly this
                            /// reason)
                            try db.inSavepoint {
                                try MessageDeduplication.insert(
                                    db,
                                    processedMessage: processedMessage,
                                    ignoreDedupeFiles: ignoreDedupeFiles,
                                    using: dependencies
                                )

                                insertedInteractionInfo = try MessageReceiver.handle(
                                    db,
                                    threadId: threadId,
                                    threadVariant: threadVariant,
                                    message: messageInfo.message,
                                    decodedMessage: messageInfo.decodedMessage,
                                    serverExpirationTimestamp: messageInfo.serverExpirationTimestamp,
                                    suppressNotifications: (source == .pushNotification),    /// Have already shown
                                    currentUserSessionIds: [currentUserSessionId.hexString], /// Swarm poller only has one
                                    wasValidatedOnReceipt: (source == .pushNotification),
                                    using: dependencies
                                )

                                return .commit
                            }

                            /// Notify about the received message (performed outside the savepoint as a notification failure shouldn't
                            /// roll back the successfully handled message)
                            MessageReceiver.prepareNotificationsForInsertedInteractions(
                                db,
                                insertedInteractionInfo: insertedInteractionInfo,
                                isMessageRequest: dependencies.mutate(cache: .libSession) { cache in
                                    cache.isMessageRequest(threadId: threadId, threadVariant: messageInfo.threadVariant)
                                },
                                using: dependencies
                            )
                        }
                        catch {
                            /// The savepoint rolled back the dedupe insert and any partial handling, but the pending dedupe file write is
                            /// registered outside the transaction scope so cancel it explicitly to keep the two consistent
                            MessageDeduplication.removePendingWrite(processedMessage, using: dependencies)

                            guard !error.abortsPollProcessing else { throw error }

                            switch error {
                                /// Ignore duplicate & selfSend message errors (the message was already handled previously so there's
                                /// nothing more to do)
                                case DatabaseError.SQLITE_CONSTRAINT_UNIQUE,
                                    DatabaseError.SQLITE_CONSTRAINT,    /// Sometimes thrown for UNIQUE
                                    MessageError.duplicateMessage,
                                    MessageError.selfSend:
                                    break

                                default:
                                    invalidMessageCount += 1
                                    unhandledMessageCount += 1
                                    messageErrors[processedMessage.uniqueIdentifier] = error
                                    Log.error(cat, "Failed to handle processed message in \(threadId) due to error: \(error).")

                                    /// The savepoint rolled back the message handling (and its deferred dedupe insert) but the extension
                                    /// may have saved a dedupe file for this message; remove it so a subsequent poll can reprocess the
                                    /// message rather than dropping it as a duplicate
                                    if forceSynchronousProcessing {
                                        try? dependencies[singleton: .extensionHelper].removeDedupeRecord(
                                            threadId: threadId,
                                            uniqueIdentifier: processedMessage.uniqueIdentifier
                                        )
                                    }
                            }
                        }
                    }
                }
                
                /// Make sure to add any synchronously processed messages to the `finalProcessedMessages` as otherwise
                /// they wouldn't be emitted by `receivedPollResponse`, also need to add the count to `messageCount` to
                /// ensure it's not incorrect
                finalProcessedMessages += processedMessages
                messageCount += (processedMessages.count - unhandledMessageCount)
                return nil
            }
            .flatMap { $0 }
        
        /// If we don't want to store the messages then no need to continue (don't want to create message receive jobs or mess with cached hashes)
        guard shouldStoreMessages && !forceSynchronousProcessing else {
            finalProcessedMessages += allProcessedMessages
            return (
                [],
                [],
                PollResult(
                    response: finalProcessedMessages,
                    rawMessageCount: rawMessageCount,
                    validMessageCount: messageCount,
                    invalidMessageCount: invalidMessageCount,
                    hadValidHashUpdate: hadValidHashUpdate,
                    messageErrors: messageErrors
                )
            )
        }
        
        /// Add a job to process the config messages first
        let configMessageJobs: [Job] = allProcessedMessages
            .filter { $0.isConfigMessage && !$0.namespace.shouldHandleSynchronously }
            .grouped { $0.threadId }
            .compactMap { threadId, threadMessages in
                messageCount += threadMessages.count
                finalProcessedMessages += threadMessages
                
                /// If we are force-polling then add to the `JobRunner` so they are persistent and will retry on the next app
                /// run if they fail but don't let them auto-start
                return dependencies[singleton: .jobRunner].add(
                    db,
                    job: Job(
                        variant: .configMessageReceive,
                        threadId: threadId,
                        details: ConfigMessageReceiveJob.Details(messages: threadMessages)
                    )
                )
            }
        let configJobIds: [Int64] = configMessageJobs.compactMap { $0.id }
        
        /// Add jobs for processing non-config messages which are dependant on the config message processing jobs
        let standardMessageJobs: [Job] = allProcessedMessages
            .filter { !$0.isConfigMessage && !$0.namespace.shouldHandleSynchronously }
            .grouped { $0.threadId }
            .compactMap { threadId, threadMessages in
                messageCount += threadMessages.count
                finalProcessedMessages += threadMessages
                
                /// If we are force-polling then add to the `JobRunner` so they are persistent but they won't run as the
                /// `JobRunner` only runs in the foreground (we add them so if they fail when being handled in the backgroud
                /// they can retry on the next app run)
                ///
                /// We also add a dependency on any config jobs because those should be handled before standard messages
                let job: Job? = dependencies[singleton: .jobRunner].add(
                    db,
                    job: Job(
                        variant: .messageReceive,
                        threadId: threadId,
                        details: MessageReceiveJob.Details(messages: threadMessages)
                    ),
                    initialDependencies: configJobIds.map { configJobId in
                        .job(otherJobId: configJobId)
                    }
                )
                
                return job
            }
        
        /// If the source was a snode then update the cached validity of the messages (for messages received via push notifications
        /// we want to receive them in a subsequent poll to ensure we have the correct `lastHash` value as they can be received
        /// out of order)
        switch source {
            case .pushNotification: break
            case .snode:
                do {
                    try SnodeReceivedMessageInfo.handlePotentialDeletedOrInvalidHash(
                        db,
                        potentiallyInvalidHashes: (sortedMessages.isEmpty && !hadValidHashUpdate ?
                            lastHashes :
                            []
                        ),
                        otherKnownValidHashes: otherKnownHashes
                    )
                }
                catch { Log.error(cat, "Failed to handle potential invalid/deleted hashes due to error: \(error).") }
        }
        
        return (
            configMessageJobs,
            standardMessageJobs,
            PollResult(
                response: finalProcessedMessages,
                rawMessageCount: rawMessageCount,
                validMessageCount: messageCount,
                invalidMessageCount: invalidMessageCount,
                hadValidHashUpdate: hadValidHashUpdate,
                messageErrors: messageErrors
            )
        )
    }
}

// MARK: - Convenience

private extension Error {
    /// Whether this error means the whole poll write is being abandoned rather than this one message failing: the write was
    /// cancelled (eg. a background fetch ran out of time), interrupted, or the database was suspended. Every later statement in
    /// the transaction fails the same way and the transaction is rolled back, so processing the remaining messages only holds
    /// the write lock for longer - which is what gets the app killed with `0xdead10cc` when it is suspended
    var abortsPollProcessing: Bool {
        switch self {
            case is CancellationError, DatabaseError.SQLITE_INTERRUPT, DatabaseError.SQLITE_ABORT: return true
            default: return false
        }
    }
}

// MARK: - Held kicks

internal extension SwarmPoller {
    /// Returns whether any of the revoked namespace's messages is a `groupKicked` message which has to wait for a poll
    /// that can show whether the user can still read the group
    static func holdsGroupKicked(
        _ messages: [Network.StorageServer.Message],
        swarmPublicKey: String,
        groupAccess: LibSessionMessage.GroupAccess,
        using dependencies: Dependencies
    ) -> Bool {
        /// A revoked access never holds a kick, so the messages are not decrypted in that case
        guard
            groupAccess != .revoked,
            let groupSessionId: SessionId = try? SessionId(from: swarmPublicKey),
            groupSessionId.prefix == .group
        else { return false }

        let userSessionId: SessionId = dependencies[cache: .general].sessionId

        return messages.contains { message in
            let kicks: [MessageReceiver.LibSessionMessageInfo] = ((try? MessageReceiver.decryptLibSessionMessage(
                threadId: swarmPublicKey,
                threadVariant: .group,
                message: LibSessionMessage(ciphertext: message.data),
                decodedMessage: .empty(sender: groupSessionId),
                using: dependencies
            )) ?? [])

            return kicks.contains { senderSessionId, domain, plaintext in
                guard domain == LibSession.Crypto.Domain.kickedMessage else { return false }

                let decision: LibSessionMessage.GroupKickedDecision? = try? LibSessionMessage.groupKickedDecision(
                    plaintext: plaintext,
                    userSessionId: userSessionId,
                    groupSessionId: senderSessionId,
                    serverTimestampMs: message.timestampMs,
                    groupAccess: groupAccess,
                    using: dependencies
                )

                return (decision == .hold)
            }
        }
    }
}

internal extension LibSessionMessage.GroupAccess {
    /// Creates the access shown by a poll's config namespace responses, which has one entry for each config namespace
    /// polled and is `nil` where the namespace got no response.
    ///
    /// One refused signature is enough to show that access was revoked, while any other failure only means the poll
    /// couldn't tell
    init(configResponses: [Network.StorageServer.PollResponse.Value?]) {
        let succeeded: (Network.StorageServer.PollResponse.Value?) -> Bool = { response in
            guard let response: Network.StorageServer.PollResponse.Value = response else { return false }

            return ((200..<300).contains(response.info.code) && response.data != nil)
        }

        if configResponses.contains(where: { $0?.info.code == 401 }) {
            self = .revoked
        }
        else if !configResponses.isEmpty && configResponses.allSatisfy(succeeded) {
            self = .granted
        }
        else {
            self = .unknown
        }
    }
}

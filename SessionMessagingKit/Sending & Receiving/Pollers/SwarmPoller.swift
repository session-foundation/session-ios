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
        let outcome: (result: PollResult<PollResponse>, detection: ConfigRecovery.DetectionReport, pollToken: ConfigRecovery.PollToken, sentConfigTtlExtension: Bool, configLeftForJob: Bool) = try await performPoll(
            forceSynchronousProcessing: forceSynchronousProcessing
        )
        
        /// An admin's proof stored in a group expires with the proof itself, so the hourly poll which extends the group's config TTLs
        /// also catches up any proof which was renewed while this device wasn't running (eg. on another of the user's devices), and
        /// takes out one which has lapsed
        if
            outcome.sentConfigTtlExtension,
            let groupSessionId: SessionId = try? SessionId(from: destination.target),
            groupSessionId.prefix == .group
        {
            await LibSession.refreshAdminProProofsIfNeeded(groupSessionIds: [groupSessionId], using: dependencies)
        }

        /// Both consumers are handed this poll's detection explicitly rather than reading it back out of a cache
        ///
        /// Storing a detection to be consumed later allows it to be picked up by a different poll, or dropped when nothing
        /// consumes it. Only a poll that sends the config TTL extension detects anything, about once an hour per swarm, so a
        /// hash that is still missing is reported again by the next one
        ///
        /// The verdict already accounts for a re-store: it is `expired` only when every keys hash is missing and this device
        /// holds no bytes to put back, so there is nothing to wait for and it applies straight away
        await ConfigRecovery.applyKeysVerdictIfNeeded(
            outcome.detection.keysVerdict,
            swarmPublicKey: destination.target,
            using: dependencies
        )

        /// Put back any config messages this node told us it no longer holds
        ///
        /// After the poll rather than inside it, because recovery must not run until our local state is known to be level, and
        /// the level mark this poll makes is only written once its response has been processed. Config messages the poll
        /// handed to a job may not have merged yet, which is why the report leaves out the configs they belong to
        await ConfigRecovery.recoverIfNeeded(
            outcome.detection,
            swarmPublicKey: destination.target,
            using: dependencies
        )

        /// Backfill any keys-message bytes we are missing
        ///
        /// **Deliberately not gated on `outcome.detection`.** Detection says the swarm has *lost* a hash; this fires when
        /// *we* lack bytes for a hash the swarm still has - the opposite condition, and one that stops being fixable the
        /// moment detection would notice it. Hanging this off the detection path would look correct and repair almost nothing.
        ///
        /// It also runs after the two consumers above rather than before: this poll's report was built from the byte set
        /// as it stood at the start, so anything captured now is for the next detection's report to use. That ordering is what
        /// makes this feed the ordinary re-store path rather than duplicate it
        ///
        /// It runs only on a poll that sent the config TTL extension, because that is the only poll that can detect anything,
        /// and the rekey below needs a failed backfill and a detection from the same poll. Left to its own hourly bar, the
        /// backfill drifts off the extension's hourly cooldown - one starts when the attempt does, the other when the extension
        /// succeeds - and the two stop landing on the same poll, so the rekey never gets its chance
        let backfill: ConfigRecovery.KeysBackfillOutcome = await {
            guard namespaces.contains(.configGroupKeys) else { return .notAttempted }
            guard outcome.sentConfigTtlExtension else { return .notAttempted }

            /// Before the backfill, so a hash this poll's detection saw on the swarm is asked for again in the same poll
            await ConfigRecovery.forgetStaleKeysBackfillGiveUps(
                outcome.detection,
                swarmPublicKey: destination.target,
                using: dependencies
            )

            /// Captured strongly on purpose - the closures are consumed inside this same `await`, so there is no retain
            /// cycle to break and a weak capture would only introduce a silent "returned nothing" path
            return await ConfigRecovery.backfillKeysIfNeeded(
                swarmPublicKey: destination.target,
                keysVerdict: outcome.detection.keysVerdict,
                /// The whole swarm, strikes included. A node that timed out on the last attempt has strikes for it, and
                /// leaving it out would turn "we did not hear from it" into "it was not there"
                swarm: {
                    Array(try await self.dependencies[singleton: .network].getSwarm(
                        for: self.destination.target,
                        ignoreStrikeCount: true
                    ))
                },
                fetchKeysMessages: { snode in try await self.fetchKeysMessagesFromScratch(from: snode) },
                using: dependencies
            )
        }()

        /// Force a rekey only when *nobody has it and it is gone*: this poll's backfill asked every member of the swarm and
        /// none had the bytes; and this poll's detection says the swarm has lost the keys. Those are two different facts and
        /// neither implies the other - `keysVerdict == .expired` alone would fire on a group that has simply never been
        /// looked at.
        ///
        /// Only this poll's backfill counts. An earlier failure bars the backfill for an hour, and in that hour a peer may
        /// have re-stored the keys message - so a poll whose backfill did not run has no evidence either way, and must not
        /// act on the last one that did
        /// Levelness as of *this* poll, not at any point this session. The plain predicate is set by a good poll and
        /// cleared only by a sticky withdrawal, so it stays true indefinitely. Right for the re-store, where staleness costs a
        /// redundant store; fail-open here at exactly the wrong moment, because a member added an hour ago with our last
        /// complete poll yesterday still reads true, and our `GroupMembers` view is stale by precisely the delta that produces
        /// the exclusion.
        ///
        /// A rekey encrypts the new key to this device's view of the members. Issued from a stale view it silently excludes
        /// anyone we have not merged yet - and this fires precisely on devices whose config state is known to be degraded, so
        /// the stale view is the expected case rather than the unlucky one
        if outcome.detection.keysVerdict == .expired, backfill == .failed {
            await ConfigRecovery.forceRekeyIfPossible(
                swarmPublicKey: destination.target,
                pollToken: outcome.pollToken,
                using: dependencies
            )
        }

        /// Last, so that a rekey libSession asks for after the backfill's merge goes through the same checks
        await rekeyIfKeysNeedIt(pollToken: outcome.pollToken, configLeftForJob: outcome.configLeftForJob)

        return outcome.result
    }

    /// Rekey the group when libSession asks for a rekey, once this device has taken in everything this poll fetched
    ///
    /// The rekey encrypts the new key to this device's members view. A member invited with access to history is added by a
    /// members message and given keys by a supplemental, and the supplemental can be the one that makes libSession ask. The
    /// poll that fetches the supplemental often fetches that members message too, and an ordinary poll merges keys messages
    /// itself but leaves members messages to a job, so a rekey made by the merge would leave out the very member it was
    /// asked for. So a poll rekeys only after the merges, and only when this poll left local state level with the swarm, by
    /// the same check the forced rekey uses.
    ///
    /// A poll that fails a check makes no rekey. libSession keeps asking until a rekey is made, so a later poll acts on it.
    private func rekeyIfKeysNeedIt(pollToken: ConfigRecovery.PollToken, configLeftForJob: Bool) async {
        guard
            let sessionId: SessionId = try? SessionId(from: destination.target),
            sessionId.prefix == .group
        else { return }

        /// A config message this poll left to a job has not merged yet, and it can be the members message the rekey needs
        guard !configLeftForJob else { return }

        guard await dependencies[singleton: .configRecovery].localStateIsLevelWithSwarm(
            swarmPublicKey: destination.target,
            asOf: pollToken
        ) else { return }

        guard LibSession.groupKeysNeedRekey(groupSessionId: sessionId, using: dependencies) else { return }

        /// libSession stops asking because of supplementals while this device's own rekey is pending, but it keeps asking
        /// because of a collision until that rekey loads back. Another rekey in that time would take the same generation and
        /// cause one more collision if the first was already on its way to the swarm. Once the pending rekey loads back,
        /// libSession asks again only if a rekey is still needed.
        guard !LibSession.groupKeysRekeyIsPending(groupSessionId: sessionId, using: dependencies) else { return }

        /// A job an earlier poll queued may still hold a members message, for instance one waiting to retry after failing
        let pendingConfigMerge: JobState? = await dependencies[singleton: .jobRunner].firstJobMatching(
            filters: JobRunner.Filters(
                include: [
                    .variant(.configMessageReceive),
                    .threadId(destination.target),
                    .executionPhase(.pending),
                    .executionPhase(.running)
                ]
            )
        )

        guard pendingConfigMerge == nil else { return }

        do {
            /// The rekey's keys message stays pending until it is loaded back from the swarm, and the config sync pushes it
            try await dependencies[singleton: .storage].write { [dependencies] db in
                try LibSession.rekey(db, groupSessionId: sessionId, using: dependencies)
            }
        }
        catch {
            Log.error(.poller, "Failed to rekey \(destination.target) due to error: \(error).")
        }
    }

    /// Re-read one node's whole keys namespace, deliberately without a `lastHash`
    ///
    /// There is no retrieve-by-hash API, so re-reading the namespace from scratch is the mechanism: passing our last hash
    /// would return only what has arrived since, which is precisely the set we already have bytes for. It stops for a hash once
    /// its bytes are captured or once the backfill gives up on it, so no migration flag or version check is needed to stop it
    /// running forever.
    ///
    /// The retrieve layer directly, never the poll's wrapper: this must not move the namespace's stored `lastHash`, which
    /// belongs to the poll that consumes messages in order
    private func fetchKeysMessagesFromScratch(
        from snode: LibSession.Snode
    ) async throws -> [ConfigMessageReceiveJob.Details.MessageInfo] {
        let authMethod: AuthenticationMethod = try Authentication.with(
            swarmPublicKey: destination.target,
            using: dependencies
        )
        let request: Network.PreparedRequest<Network.StorageServer.PreparedGetMessagesResponse> = try Network
            .StorageServer
            .preparedGetMessages(
                namespace: .configGroupKeys,
                snode: snode,
                lastHash: nil,
                authMethod: authMethod,
                using: dependencies
            )
        let response: Network.StorageServer.PreparedGetMessagesResponse = try await request.send(using: dependencies)

        return response.messages.map { message in
            ConfigMessageReceiveJob.Details.MessageInfo(
                namespace: .configGroupKeys,
                serverHash: message.hash,
                serverTimestampMs: message.timestampMs,
                data: message.data
            )
        }
    }

    private func performPoll(
        forceSynchronousProcessing: Bool
    ) async throws -> (result: PollResult<PollResponse>, detection: ConfigRecovery.DetectionReport, pollToken: ConfigRecovery.PollToken, sentConfigTtlExtension: Bool, configLeftForJob: Bool) {
        /// Open the poll before anything else runs, because the token has to name the poll that is about to happen
        ///
        /// Minting this at the end instead would produce a check that can never refuse. The token would name the poll
        /// that just finished, so a mark made during that poll would always equal it, and the rekey's freshness test would
        /// agree every time while looking exactly like a working guard
        let pollToken: ConfigRecovery.PollToken = await dependencies[singleton: .configRecovery]
            .beginPoll(swarmPublicKey: destination.target)

        /// A re-fetch still pending when the app last stopped is due on this swarm's first poll since
        await ConfigRecovery.restorePendingConfigRefetch(swarmPublicKey: destination.target, using: dependencies)

        let requestedConfigNamespaces: Set<Network.StorageServer.Namespace> = Set(namespaces.filter { $0.isConfigNamespace })

        /// After a failed merge, re-fetch the swarm's config messages from the start, because the one that failed is behind
        /// the cursor and no ordinary poll offers it again. Only the config namespaces are reset, so no chat message is
        /// fetched and processed twice. Done before the cursors are read, and before the reset generation is, so this poll
        /// fetches from the start and stores the new cursors.
        ///
        /// A poller that doesn't store messages merges nothing, so it never claims a re-fetch.
        let isConfigRefetch: Bool = await {
            guard shouldStoreMessages && !requestedConfigNamespaces.isEmpty else { return false }

            return await dependencies[singleton: .configRecovery].beginConfigRefetch(
                swarmPublicKey: destination.target,
                now: dependencies.dateNow,
                baseBackoff: ConfigRecovery.baseConfigRefetchBackoff,
                maxBackoff: ConfigRecovery.maxConfigRefetchBackoff
            )
        }()

        if isConfigRefetch {
            try await dependencies[singleton: .storage].write { [destination, dependencies] db in
                try requestedConfigNamespaces.forEach { namespace in
                    try SnodeReceivedMessageInfo.invalidateCursor(
                        db,
                        swarmPublicKey: destination.target,
                        namespace: namespace,
                        using: dependencies
                    )
                }
            }

            /// Saved as the attempt starts, so a relaunch during or after it keeps the count the deferrals double from
            await ConfigRecovery.savePendingConfigRefetch(swarmPublicKey: destination.target, using: dependencies)
        }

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
        /// Retrieved per config rather than as one flat set, because config expiry detection has to be able to say which
        /// config a missing hash belongs to - the keys config decides whether a group is expired, and is re-stored only from
        /// bytes this device retained rather than from its own push data
        let activeHashesByVariant: [ConfigDump.Variant: Set<String>] = {
            /// If we don't have an account then there won't be any active hashes so don't bother trying to get them
            guard dependencies[cache: .general].userExists else { return [:] }

            return dependencies.mutate(cache: .libSession) { cache in
                cache.activeHashesByVariant(for: destination.target)
            }
        }()

        /// Which `GroupKeys` hashes we hold the raw bytes for, and could therefore put back
        ///
        /// Read alongside the active hashes and for the same reason - it decides whether an all-keys-missing detection means
        /// "this group is expired" or "this device can repair it", and the two answers are not interchangeable
        let recoverableKeysHashes: Set<String> = {
            guard dependencies[cache: .general].userExists else { return [] }

            return dependencies.mutate(cache: .libSession) { cache in
                cache.recoverableKeysHashes(for: destination.target)
            }
        }()

        /// Merged only here, to build the request payload
        let activeHashes: [String] = activeHashesByVariant.values.reduce(into: []) { $0.append(contentsOf: $1) }

        /// Captured by the detection callback below and returned to `poll`, which hands it to the two things that act on it
        var detectionReport: ConfigRecovery.DetectionReport = .noDetection

        /// Whether this poll carried the config TTL extension, which a poll inside the extension's cooldown does not
        var sentConfigTtlExtension: Bool = false

        /// Whether a synchronous config merge took everything in, captured for the same reason - it is discovered inside a
        /// database write and applied afterwards, because the recovery store is an actor
        var configMergeWasComplete: Bool?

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
            onExpiryDetection: { [activeHashesByVariant, recoverableKeysHashes] detection, _ in
                detectionReport = ConfigRecovery.DetectionReport(
                    detection: detection,
                    activeHashesByVariant: activeHashesByVariant,
                    recoverableKeysHashes: recoverableKeysHashes
                )
            },
            onConfigTtlExtensionSent: { sentConfigTtlExtension = true },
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

        /// A config message this poll fetched is merged later by a job, unless its namespace merges inside the poll, so
        /// recovery can run before it has been taken in - and that message may supersede the very hash detection reported
        /// missing. Re-storing the hash then puts a superseded message back on the swarm, so those configs are left for the
        /// next detection to decide
        let configNamespacesMergedLater: Set<Network.StorageServer.Namespace> = Set(
            sortedMessages
                .filter { namespace, messages, _ in
                    namespace.isConfigNamespace &&
                    !namespace.shouldHandleSynchronously &&
                    !forceSynchronousProcessing &&
                    !isConfigRefetch &&
                    !messages.isEmpty
                }
                .map { $0.namespace }
        )
        detectionReport = detectionReport.withholdingRecovery(
            of: activeHashesByVariant
                .filter { variant, _ in configNamespacesMergedLater.contains(variant.namespace) }
                .reduce(into: []) { result, next in result.formUnion(next.value) }
        )
        
        /// If every config namespace we asked about answered and none of them had anything new, our local state is level with
        /// what this service node holds - which is what config recovery needs before it will re-store anything. It does
        /// not need a merge to have literally occurred, and waiting for one would mean recovery could never run for the
        /// devices that need it most: a device whose configs have expired gets *nothing* back from the swarm to merge.
        ///
        /// One node, not the swarm - and that is sufficient for two reasons, both load-bearing. We poll a single snode,
        /// so a peer could hold a newer config this one hasn't backfilled, and we would re-store while stale:
        ///
        /// 1. A stale re-store loses cleanly. It lands as its own message and loses to the higher-seqno one on merge,
        ///    because re-storing is *additive* rather than an overwrite - it cannot displace the newer state.
        /// 2. We cannot delete what we have not seen. The obsolete-hash set accompanying a re-store contains only hashes
        ///    our own config superseded, so an unmerged newer message is not a candidate for sweeping.
        ///
        /// If either ever stops holding, polling one node becomes a genuine correctness bug here and no test points at
        /// it - which is why they are written down rather than left as something a reader could re-derive.
        ///
        /// Note: This cannot be answered from the `expire` response instead. `expire` only reports on hashes we already
        /// hold, whereas levelness is precisely "is there something on the swarm we haven't merged" - unknowable from a
        /// liveness check on known hashes. `retrieve` is the only instrument that answers it.
        ///
        /// The "answered" half is not a formality. A failed retrieve returns no messages, so a poll whose sub-requests all
        /// errored is indistinguishable *by count* from a poll of a swarm that genuinely holds nothing. Keying off "no messages
        /// came back" alone would treat a total failure as proof we're up to date, which is the same hazard the precondition
        /// exists to prevent, just approached from the other side.
        ///
        /// A failed retrieve stays in the response without data, so that a group poll can read its status code. Only a
        /// namespace that returned data has answered
        let answeredNamespaces: Set<Network.StorageServer.Namespace> = Set(
            response.compactMap { namespace, result in (result.data == nil ? nil : namespace) }
        )

        /// Computed once and used by BOTH markers below, deliberately.
        ///
        /// There are two places this poll can conclude we are level - one for a poll that returned no config messages, one for
        /// a poll whose config messages all merged - and they are far enough apart in this function that they were not
        /// obviously the same decision. Only the first was gated on coverage, so a poll where one config namespace's retrieve
        /// failed *and* another returned a mergeable message took the second and marked the swarm level - claiming we are
        /// level with a swarm we did not fully hear back from. Sharing the value is what stops them drifting apart again
        let allConfigNamespacesAnswered: Bool = requestedConfigNamespaces.isSubset(of: answeredNamespaces)
        let configNamespacesReturnedNothing: Bool = !sortedMessages.contains(where: {
            $0.namespace.isConfigNamespace && !$0.messages.isEmpty
        })

        if allConfigNamespacesAnswered && configNamespacesReturnedNothing {
            await dependencies[singleton: .configRecovery]
                .markLocalStateLevelWithSwarm(swarmPublicKey: destination.target, token: pollToken)
        }

        /// No need to do anything if there are no messages
        guard rawMessageCount > 0 else {
            /// A re-fetch that every config namespace answered with nothing has taken in everything the swarm holds
            if isConfigRefetch && allConfigNamespacesAnswered {
                await ConfigRecovery.completeConfigRefetch(
                    swarmPublicKey: destination.target,
                    token: pollToken,
                    using: dependencies
                )
            }

            return (PollResult(response: []), detectionReport, pollToken, sentConfigTtlExtension, !configNamespacesMergedLater.isEmpty)
        }
        
        /// Don't start processing a response for a poll which was cancelled while the request was in flight (eg. a background fetch
        /// running out of time), as it would only open a write transaction for the cancellation to roll back
        try Task.checkCancellation()

        /// The write holds the database's lock for the whole batch, so cover it with a background task: without one iOS can suspend
        /// the app mid-write without running any expiration handler, which kills it with `0xdead10cc`. With one, the expiration
        /// handler suspends the database first, so the write rolls back and the batch is fetched again on the next poll
        let backgroundTask = SessionBackgroundTask.begin(
            label: "Process \(pollerName) response", // stringlint:ignore
            using: dependencies
        )
        defer { backgroundTask.end() }

        if dependencies[singleton: .appContext].isInBackground {
            Log.info(.poller, "\(pollerName) processing \(rawMessageCount) message(s) in the background (database: \(dependencies[singleton: .storage].syncState.state), call ongoing: \(dependencies[defaults: .appGroup, key: .isCallOngoing])).")
        }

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
                mergeConfigInPoll: isConfigRefetch,
                sortedMessages: sortedMessages,
                cursorResetGeneration: cursorResetGeneration,
                /// Once per config namespace merged here, so one incomplete merge has to survive a later complete one
                onConfigMergeOutcome: { configMergeWasComplete = ((configMergeWasComplete ?? true) && $0) },
                groupAccess: groupAccess,
                using: dependencies
            )
        }

        /// A merge which lost messages must not leave the swarm looking level. A config message which parsed but didn't merge
        /// has already had its `lastHash` advanced past it, so it will never be offered again - meaning the *next* poll returns
        /// no config messages and would otherwise read as "level with the swarm"
        switch configMergeWasComplete {
            case .none: break
            case .some(true):
                /// A complete merge of a partial answer is not levelness. Taking in everything we were given says nothing
                /// about the namespace whose retrieve failed, so this needs the same coverage gate as the marker above
                if allConfigNamespacesAnswered {
                    await dependencies[singleton: .configRecovery]
                        .markLocalStateLevelWithSwarm(swarmPublicKey: destination.target, token: pollToken)
                }

            case .some(false):
                await ConfigRecovery.markMergeIncomplete(swarmPublicKey: destination.target, using: dependencies)
        }

        /// A re-fetch merges every config namespace in this poll, so this is the whole of what the swarm holds. It ends the
        /// withdrawal only if every config namespace answered and either the merge reported taking everything in or there
        /// was nothing to merge. Otherwise the next attempt waits for the deferral this one set.
        ///
        /// No reported outcome is not a complete merge. Config messages always parse, so a re-fetch that returned some and
        /// reported no outcome had its response dropped, because a cursor changed while the retrieve was in flight, and
        /// merged none of it.
        if
            isConfigRefetch &&
            allConfigNamespacesAnswered &&
            (configMergeWasComplete == true || configNamespacesReturnedNothing)
        {
            await ConfigRecovery.completeConfigRefetch(
                swarmPublicKey: destination.target,
                token: pollToken,
                using: dependencies
            )
        }
        
        /// If we don't want to forcible process the response synchronously then just finish immediately
        guard forceSynchronousProcessing else {
            return (processedResponse.pollResult, detectionReport, pollToken, sentConfigTtlExtension, !configNamespacesMergedLater.isEmpty)
        }
        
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
        
        return (processedResponse.pollResult, detectionReport, pollToken, sentConfigTtlExtension, !configNamespacesMergedLater.isEmpty)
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
        mergeConfigInPoll: Bool = false,
        sortedMessages: [(namespace: Network.StorageServer.Namespace, messages: [Network.StorageServer.Message], lastHash: String?)],
        cursorResetGeneration: UInt64? = nil,
        onConfigMergeOutcome: ((Bool) -> Void)? = nil,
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
                ///
                /// `mergeConfigInPoll` merges every config namespace here, in processing order, so the caller learns whether the
                /// poll took in everything it fetched rather than leaving some of it to a job
                guard
                    shouldStoreMessages &&
                    !processedMessages.isEmpty &&
                    (
                        namespace.shouldHandleSynchronously ||
                        forceSynchronousProcessing ||
                        (mergeConfigInPoll && namespace.isConfigNamespace)
                    )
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

                            /// Reported out rather than applied here - config recovery's state lives on an actor, which this
                            /// synchronous database write cannot reach
                            ///
                            /// A keys message that libSession rejects does not throw here. The merge skips it, loads the rest and
                            /// does not count it as lost. As a result, one such message, which any member can store, cannot roll
                            /// back the other messages or withdraw recovery for the swarm.
                            let tookInEverything: Bool = try dependencies.mutate(cache: .libSession) {
                                try $0.handleConfigMessages(
                                    db,
                                    swarmPublicKey: swarmPublicKey,
                                    messages: ConfigMessageReceiveJob
                                        .Details(messages: processedMessages)
                                        .messages
                                )
                            }
                            onConfigMergeOutcome?(tookInEverything)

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

                        /// The `lastHash` for these messages moves past them, so no later poll will offer them again. The job above
                        /// retries them, but it can fail the same way, so the merge still counts as incomplete until the re-fetch
                        /// this starts reports taking everything in
                        onConfigMergeOutcome?(false)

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

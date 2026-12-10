// Copyright © 2026 Session Technology Foundation. All rights reserved.

import Foundation
import SessionNetworkingKit
import SessionUtilitiesKit

// MARK: - Log.Category

private extension Log.Category {
    static let cat: Log.Category = .create("ConfigRecovery", defaultLevel: .info)
}

// MARK: - ConfigRecovery

/// Puts config messages back on their swarm after they have expired from it
///
/// Config messages have a 30 day TTL which is refreshed whenever a device polls, so a user who goes quiet for 30 days has
/// their synced account state swept and restoring from seed gives them an empty account. Any device which is still logged in
/// holds a good config locally, though, and the TTL-extension response tells us when the swarm no longer has it - so it can
/// put it back.
///
/// This is safe because `libSession`'s config encryption is deterministic and the storage server derives a message's hash from
/// its ciphertext, so re-storing an unchanged config produces the same message hash it had before. It isn't a new message
/// competing with existing state, it's the same message going back where it was: no new seqno, no merge, no fork, and nothing
/// can be overwritten. Two devices recovering at once compute the same hash and the second is a no-op.
public enum ConfigRecovery {
    /// What a conclusive detection said about a group's keys config
    ///
    /// The keys config is the sole determinant of whether a group is "expired": it's the only one of the three whose
    /// absence is both unambiguous and unrepairable by the device that noticed. `GroupInfo`/`GroupMembers` absence drives
    /// recovery instead, and must not move this flag
    public enum KeysVerdict: Equatable {
        /// Every keys hash we asked about is gone, so only an admin rekey can repair the group
        case expired

        /// At least one keys hash survives
        case notExpired

        /// This detection says nothing about the group - either it wasn't conclusive, or the device holds no keys hashes
        /// at all, in which case the existing "no config messages in the first poll" check is the authority
        case noVerdict
    }

    /// What one poll's expiry detection found, handed straight from the poll to the two things that act on it
    ///
    /// Deliberately a parameter rather than cache state. Storing a detection and consuming it later allows a verdict to be
    /// picked up by the wrong poll, or silently dropped when nothing consumes it. The cost is cadence: detection rides on the
    /// config TTL extension, which a swarm is sent about once an hour, so a detection that cannot be acted on in its own poll
    /// waits for the next one. Configs expire over 30 days, so an hour is not worth the risk of acting on a stale report
    public struct DetectionReport {
        /// What this detection said about the group's keys config, if anything
        public let keysVerdict: KeysVerdict

        /// Missing hashes which are actually candidates for a re-store
        ///
        /// This now includes `GroupKeys` hashes when the device retained their bytes - libSession keeps each active keys
        /// message verbatim, and pushing it back unchanged needs no signature, so a member can repair a group's keys
        public let recoverableMissingHashes: Set<String>

        /// The `GroupKeys` hashes whose repair decides the group's expired flag, if any
        ///
        /// Held separately because the flag depends on the *outcome* for these specific hashes: while a repair is in flight
        /// the group is not flagged, but a repair that fails leaves the user unable to decrypt, so the flag has to be applied
        /// then.
        ///
        /// Empty whenever a keys hash survives on the swarm, even though the missing ones are still re-stored. A single
        /// surviving keys hash means the group is not expired, so no outcome of the repair can make it so - judging the flag on
        /// the repair there would raise the banner on a group whose members can all still decrypt
        public let keysHashesDecidingExpiry: Set<String>

        /// The keys hashes this detection found still on the swarm
        ///
        /// A hash the keys backfill has given up on is asked for again once it is seen here, so a later loss of it gets a
        /// fresh start rather than inheriting the old verdict
        public let keysHashesSeenPresent: Set<String>

        /// A detection that says nothing - the response couldn't answer, or nothing answered at all
        ///
        /// Note: Deliberately not called `none`; that shadows `Optional.none` at any use site where the contextual type is
        /// an optional, which is a silent mis-resolution rather than an error
        public static let noDetection: DetectionReport = DetectionReport(
            keysVerdict: .noVerdict,
            recoverableMissingHashes: []
        )

        public init(
            keysVerdict: KeysVerdict,
            recoverableMissingHashes: Set<String>,
            keysHashesDecidingExpiry: Set<String> = [],
            keysHashesSeenPresent: Set<String> = []
        ) {
            self.keysVerdict = keysVerdict
            self.recoverableMissingHashes = recoverableMissingHashes
            self.keysHashesDecidingExpiry = keysHashesDecidingExpiry
            self.keysHashesSeenPresent = keysHashesSeenPresent
        }

        public init(
            detection: Network.StorageServer.ConfigExpiryDetection,
            activeHashesByVariant: [ConfigDump.Variant: Set<String>],
            recoverableKeysHashes: Set<String> = []
        ) {
            /// Neither `unavailable` nor `inconclusive` may mark anything missing, and neither may move the expired flag -
            /// the former means the response couldn't answer the question, the latter that nothing answered at all
            guard case .checked(let missingHashes) = detection else {
                self = .noDetection
                return
            }

            let keysHashes: Set<String> = (activeHashesByVariant[.groupKeys] ?? [])
            let missingKeysHashes: Set<String> = missingHashes.intersection(keysHashes)

            /// A keys config is recoverable when this device retained the bytes of any missing keys hash
            ///
            /// Not all-or-nothing, and not grouped by generation. `active_key_messages()` is keyed by hash with no
            /// generation in it, so "is this generation complete" is not a question the API can answer - and the recovery
            /// action re-stores *every* retained message rather than a subset, which is strictly more than
            /// generation-completeness would ask for and therefore satisfies it regardless. Re-stores are byte-identical and
            /// idempotent, so the extra ones cost a `already` from the server and nothing else
            let keysAreRecoverable: Bool = !missingKeysHashes.isDisjoint(with: recoverableKeysHashes)

            let recoverableHashes: Set<String> = activeHashesByVariant
                .filter { variant, _ in variant != .groupKeys }
                .reduce(into: []) { result, next in result.formUnion(next.value) }

            self.keysVerdict = DetectionReport.keysVerdict(
                missingHashes: missingHashes,
                keysHashes: keysHashes,
                keysAreRecoverable: keysAreRecoverable
            )
            self.recoverableMissingHashes = missingHashes
                .intersection(recoverableHashes)
                .union(keysAreRecoverable ? missingKeysHashes : [])
            /// Only the hashes we hold bytes for - those are the ones a repair can actually put back, so they are the ones
            /// its success is judged against. Including a hash we cannot restore would make every partial repair read as a
            /// failure and re-flag a group we may well have fixed
            self.keysHashesDecidingExpiry = (
                keysAreRecoverable && keysHashes.isSubset(of: missingHashes) ?
                    missingKeysHashes.intersection(recoverableKeysHashes) :
                    []
            )
            self.keysHashesSeenPresent = keysHashes.subtracting(missingHashes)
        }

        /// This report with `hashes` no longer offered for a re-store; what it says about the keys config is unchanged
        public func withholdingRecovery(of hashes: Set<String>) -> DetectionReport {
            return DetectionReport(
                keysVerdict: keysVerdict,
                recoverableMissingHashes: recoverableMissingHashes.subtracting(hashes),
                keysHashesDecidingExpiry: keysHashesDecidingExpiry,
                keysHashesSeenPresent: keysHashesSeenPresent
            )
        }

        /// The group is expired iff every keys hash the device asked about is MISSING - a single surviving keys hash
        /// clears it
        ///
        /// A device legitimately holds several keys hashes at once (a generation is one rekey message plus N
        /// `key_supplement` messages), so "all" and "any" genuinely differ here
        private static func keysVerdict(
            missingHashes: Set<String>,
            keysHashes: Set<String>,
            keysAreRecoverable: Bool
        ) -> KeysVerdict {
            /// With no keys hashes there was nothing to ask about, so this detection says nothing about the group - the
            /// existing "no config messages in the first poll" check is what covers that case
            guard !keysHashes.isEmpty else { return .noVerdict }
            guard keysHashes.isSubset(of: missingHashes) else { return .notExpired }

            /// Every keys hash is gone - but if this device retained their bytes it can put them back, so the group is not
            /// expired, it is *being repaired*. The flag is deliberately left untouched rather than cleared: a later poll
            /// seeing the keys present clears it reactively, which is what makes it a "not available to you right now" signal
            /// rather than a sticky one
            return (keysAreRecoverable ? .noVerdict : .expired)
        }
    }

    /// The most swarms we will recover concurrently
    ///
    /// Recovery is not latency sensitive and the worst case (a long-offline device with every config expired) is also the case
    /// most likely to be on a poor connection, so there is nothing to gain from fanning this out.
    ///
    /// A swarm over the limit is refused, not queued: it holds nothing of the detection, so it is recovered from its next one,
    /// about an hour later
    private static let maxConcurrentSwarms: Int = 3

    /// The most sub-requests the storage server will accept in one batch
    ///
    /// `BATCH_REQUEST_MAX` (`request_handler.h:62`). Exceeding it rejects the whole batch rather than truncating it, and
    /// both the JSON and bt paths allow exactly this many - the JSON check is `> MAX` while the bt one is `>= MAX` evaluated
    /// before pushing each sub-request, so the two agree despite looking different
    private static let subRequestLimit: Int = 20

    /// How long a successfully-stored hash is barred from being stored again
    ///
    /// Bounded in time rather than scoped to the session. A session can outlive the 30-day config TTL - a backgrounded
    /// mobile client, or a desktop client which has no foreground gate and runs for weeks - and in that window a hash barred
    /// after a *successful* store can expire from the swarm a second time. A session-scoped bar then blocks the recovery that
    /// would put it back, and the excluded population is long-lived sessions, which is exactly where configs expire.
    ///
    /// One hour, because the bar only ever needed to outlast a burst of polls plus swarm replication lag - polls are
    /// seconds apart and replication is seconds to minutes - while staying far enough under the TTL that it cannot interact
    /// with re-expiry at all. An hour is ~100x the lag it has to cover and 1/720th of the TTL, so both margins are large; it
    /// also bounds the worst case at 24 re-stores per hash per day if a config somehow keeps expiring
    private static let barInterval: TimeInterval = (60 * 60)

    /// How long to defer the next round after a swarm's first failure, doubling per consecutive failure
    ///
    /// A retry also needs a fresh detection, which a swarm gets about once an hour, so a deferral shorter than that has no
    /// effect in practice - the backoff only starts to bite once the doubling passes the detection interval
    private static let baseFailureBackoff: TimeInterval = 60

    /// The longest a retry is ever deferred
    ///
    /// This bounds the interval, never the attempt count. Recovery must keep trying indefinitely - a client with no
    /// foreground gate stays open for days, so the growth exists to stop a persistently-failing swarm wasting requests, not
    /// to give up on it. Capping the interval rather than the count is what keeps this a deferral rather than a budget
    private static let maxFailureBackoff: TimeInterval = (30 * 60)

    /// How long to defer the next re-fetch of a swarm's config messages after a re-fetch that did not take everything in,
    /// doubling per consecutive attempt
    ///
    /// The first re-fetch after a failed merge is not deferred at all. Most merge failures are temporary, such as an info or
    /// members message encrypted with a key this device had not loaded yet, so the next poll usually takes everything in.
    static let baseConfigRefetchBackoff: TimeInterval = 60

    /// The longest a re-fetch of a swarm's config messages is ever deferred
    ///
    /// This bounds the interval, never the attempt count. A message that can never merge stops being fetched once it expires
    /// or is replaced, so the attempts end on their own.
    static let maxConfigRefetchBackoff: TimeInterval = (60 * 60)

    /// Returns how long to defer the next attempt after `attempts` consecutive ones, doubling from `base` and holding at `max`
    static func backoffInterval(attempts: Int, base: TimeInterval, max maxInterval: TimeInterval) -> TimeInterval {
        return min(base * pow(2, TimeInterval(Swift.max(attempts, 1) - 1)), maxInterval)
    }

    /// A period that starts at `start` and lasts `interval`, which every recovery bar, backoff and cooldown is kept as
    ///
    /// Judged by the time elapsed since it started rather than by comparing `now` to an end date, so a clock moved backwards
    /// reads as lapsed. An end date would keep the window shut for however far the clock moved - hours for a bar, days for
    /// the rekey cooldown - holding recovery off for a group that needs it, where letting it run early costs one redundant
    /// attempt
    struct Window {
        let start: Date
        let interval: TimeInterval

        func contains(_ now: Date) -> Bool {
            let elapsed: TimeInterval = now.timeIntervalSince(start)

            return (elapsed >= 0 && elapsed < interval)
        }
    }

    /// A swarm's pending re-fetch of its config messages: how many attempts have started, and how long the next one waits
    struct ConfigRefetch {
        var attempts: Int
        var deferral: Window?
    }

    /// Apply what the latest detection said about a group's keys config to its `expired` flag
    ///
    /// A keys config does have a recovery path, which is why the flag is not applied on sight. libSession retains each
    /// active keys message verbatim, so a device holding the bytes can push them back unchanged. Where that repair is
    /// available the verdict is `noVerdict` and the flag is left alone while it runs - a group being repaired is not a lost
    /// one - and `recoverIfNeeded` applies `expired` afterwards if the repair did not land. A device with no retained bytes
    /// gets the flag straight away, because for it there really is nothing to wait for.
    ///
    /// This only ever speaks when the device actually held keys hashes to ask about. When it held none, no expire request
    /// was sent, so detection is *structurally silent* rather than reassuring - and the existing "no config messages in the
    /// first poll" check in `GroupPoller.pollerDidStart` remains the authority for that case.
    public static func applyKeysVerdictIfNeeded(
        _ verdict: KeysVerdict,
        swarmPublicKey: String,
        using dependencies: Dependencies
    ) async {
        let expired: Bool

        switch verdict {
            case .noVerdict: return
            case .expired: expired = true
            case .notExpired: expired = false
        }

        do {
            let didChange: Bool = try await dependencies[singleton: .storage].write { db in
                let current: Bool? = try ClosedGroup
                    .filter(id: swarmPublicKey)
                    .select(.expired)
                    .asRequest(of: Bool.self)
                    .fetchOne(db)

                guard current != expired else { return false }

                try ClosedGroup
                    .filter(id: swarmPublicKey)
                    .updateAllAndConfig(
                        db,
                        ClosedGroup.Columns.expired.set(to: expired),
                        using: dependencies
                    )

                return true
            } ?? false

            guard didChange else { return }

            switch expired {
                case true: Log.error(.cat, "Every group keys config message has expired from the swarm for \(swarmPublicKey), flagging the group as expired.")
                case false: Log.info(.cat, "Group keys config messages are present for \(swarmPublicKey), clearing the expired flag.")
            }
        }
        catch {
            Log.error(.cat, "Failed to update the expired flag for \(swarmPublicKey) due to error: \(error).")
        }
    }

    /// What one keys backfill attempt established
    public enum KeysBackfillOutcome: Equatable {
        /// No attempt was made - every active keys hash already has bytes, or an earlier attempt still bars this one
        case notAttempted

        /// At least one node returned bytes for a hash we were missing
        case captured

        /// Every member of the swarm answered, and none of them returned bytes for any hash we were missing
        case failed

        /// Nothing was captured, but not every member answered - so the bytes may still be on a node we did not hear from
        case inconclusive
    }

    /// Backfill the raw bytes of keys messages this device holds a hash for but no bytes behind it
    ///
    /// Retention captures a keys message's bytes when it is loaded, so a group that loaded its keys before retention
    /// existed holds the key and the hash and nothing else. Re-loading the same message fixes that: `insert_key` takes its
    /// early return - already have this key - which is a no-op for key state, but still records the missing bytes and flags
    /// a dump. The merge that does nothing is exactly the merge that backfills.
    ///
    /// Run proactively, NOT from the detection path. Detection fires when the swarm has *lost* a hash; this fires when
    /// *we* lack bytes for a hash the swarm still has. By the time detection fires the message is gone and the window has
    /// closed, so a backfill hung off detection looks right and is nearly useless.
    ///
    /// This feeds recovery rather than replacing it. It restores the input; the ordinary re-store path does the work when
    /// a later poll finds those hashes missing.
    ///
    /// A hash every node has twice said it lacks, an interval apart, is given up on and not asked for again (see
    /// `KeysBackfillGiveUps`), except by an admin whose every keys hash is gone.
    ///
    /// Asks every member of the swarm in turn, stopping once nothing is missing. One node lacking the message says nothing
    /// about the others, and the outcome decides whether an admin may rekey - so `failed` needs an answer from every node
    /// `swarm` names. That list must not shed a node for failing to answer: a node that timed out last attempt is exactly the
    /// one whose answer is still missing, so it has to be asked again rather than dropped from the count
    ///
    /// - Parameters:
    ///   - keysVerdict: what this poll's detection said about the group's keys config
    ///   - swarm: the nodes to ask, in order - the whole swarm, including nodes with strikes against them
    ///   - fetchKeysMessages: one node's whole keys namespace, read without a `lastHash`
    @discardableResult public static func backfillKeysIfNeeded(
        swarmPublicKey: String,
        keysVerdict: KeysVerdict,
        swarm: () async throws -> [LibSession.Snode],
        fetchKeysMessages: (LibSession.Snode) async throws -> [ConfigMessageReceiveJob.Details.MessageInfo],
        using dependencies: Dependencies
    ) async -> KeysBackfillOutcome {
        /// Foreground only, like the re-store. A whole-swarm read is the costliest request this feature makes and the one
        /// most likely to be cut off part-way in a background window. Checked before the bar is claimed, so a background poll
        /// leaves the next foreground one free to run
        guard dependencies[singleton: .appContext].isAppForegroundAndActive else { return .notAttempted }

        /// The backfill runs only for a keys hash this device holds no bytes for. A hash whose bytes are already held needs
        /// nothing, and running anyway would read the whole swarm every hour for every healthy group.
        ///
        /// A hash whose bytes libSession dropped under its retention rules is left out as well, because libSession would drop
        /// the fetched bytes again as soon as the message loaded. It is left out before the give-ups are read, so it is never
        /// recorded as a failed attempt either.
        ///
        /// The list is read on every attempt rather than kept from an earlier one. A hash leaves it once this device holds a key
        /// for its generation, and by then the poll's cursor is past the message, so this backfill is the only way left to
        /// fetch its bytes.
        let bytesAbsent: Set<String> = dependencies.mutate(cache: .libSession) { cache in
            cache.activeHashesByVariant(for: swarmPublicKey)[.groupKeys, default: []]
                .subtracting(cache.recoverableKeysHashes(for: swarmPublicKey))
                .subtracting(cache.unretainedKeysHashes(for: swarmPublicKey))
        }

        guard !bytesAbsent.isEmpty else { return .notAttempted }

        /// An admin whose every keys hash is gone is the one device that can rekey, and the rekey acts only on a failed
        /// backfill from the same poll - so giving up there would leave the group with no keys and nobody to replace them
        let keepsAskingForEveryHash: Bool = (
            keysVerdict == .expired &&
            dependencies.mutate(cache: .libSession) { cache in
                (try? SessionId(from: swarmPublicKey)).map { cache.isAdmin(groupSessionId: $0) } == true
            }
        )
        var givenUp: Set<String> = []

        if !keepsAskingForEveryHash {
            givenUp = ((try? await dependencies[singleton: .storage].read { db in
                ConfigRecovery.keysBackfillGiveUps(db, swarmPublicKey: swarmPublicKey).givenUp
            }) ?? [])
        }

        let missingBytes: Set<String> = bytesAbsent.subtracting(givenUp)

        guard !missingBytes.isEmpty else { return .notAttempted }

        /// An hour, because the thing being bounded is a round of namespace reads for a group that is very likely to keep
        /// failing - and the repair it enables is not time-critical, since the keys have already been missing long enough to
        /// expire. Claimed before the fetch, so a group whose keys are genuinely gone is barred by having tried, and an
        /// inconclusive attempt is barred the same way, so an unreachable node is retried hourly rather than every poll
        guard
            await dependencies[singleton: .configRecovery].beginKeysBackfill(
                swarmPublicKey: swarmPublicKey,
                now: dependencies.dateNow,
                interval: ConfigRecovery.barInterval
            )
        else { return .notAttempted }

        let nodes: [LibSession.Snode]

        do { nodes = try await swarm() }
        catch {
            Log.warn(.cat, "Keys backfill for \(swarmPublicKey) could not get the swarm due to error: \(error).")
            return .inconclusive
        }

        var stillMissing: Set<String> = missingBytes
        var answered: Set<String> = []
        var everyNodeAnswered: Bool = true

        for node in nodes {
            do {
                let messages: [ConfigMessageReceiveJob.Details.MessageInfo] = try await fetchKeysMessages(node)
                answered.insert(node.ed25519PubkeyHex)

                guard !messages.isEmpty else { continue }

                /// The fetched messages go through the ordinary load path inside a database write. The write matters
                /// because retention lives in the config dump. A merge that captured the bytes in memory without persisting the
                /// dump would lose them on the next launch, and the backfill would appear to have worked when it had not.
                ///
                /// The merge skips a keys message that libSession rejects, and any member can store one. If the merge failed on it
                /// instead, the valid messages in the same response would stay unloaded and this node would count as unanswered.
                /// The backfill could then never fail, and an admin's rekey, which needs a failed backfill, could never run.
                _ = try await dependencies[singleton: .storage].write { db in
                    try dependencies.mutate(cache: .libSession) { cache in
                        try cache.handleConfigMessages(db, swarmPublicKey: swarmPublicKey, messages: messages)
                    }
                }

                stillMissing = dependencies.mutate(cache: .libSession) { cache in
                    stillMissing.subtracting(cache.recoverableKeysHashes(for: swarmPublicKey))
                }

                if stillMissing.isEmpty { break }
            }
            catch {
                /// A node that did not answer, or whose answer we could not take in, might hold the bytes
                everyNodeAnswered = false
                Log.warn(.cat, "Keys backfill for \(swarmPublicKey) got no answer from \(node.ed25519PubkeyHex) due to error: \(error).")
            }
        }

        guard stillMissing == missingBytes else {
            Log.info(.cat, "Keys backfill captured bytes for \(missingBytes.count - stillMissing.count) of \(missingBytes.count) hash(es) on \(swarmPublicKey).")
            return .captured
        }

        guard everyNodeAnswered, !answered.isEmpty else {
            Log.info(.cat, "Keys backfill for \(swarmPublicKey) captured nothing, but not every node answered.")
            return .inconclusive
        }

        Log.info(.cat, "Keys backfill for \(swarmPublicKey) found nothing on any of \(answered.count) node(s); \(missingBytes.count) hash(es) remain without bytes.")
        await ConfigRecovery.recordFailedKeysBackfill(of: missingBytes, swarmPublicKey: swarmPublicKey, using: dependencies)
        return .failed
    }

    /// Re-store any config messages this swarm has told us it no longer holds
    ///
    /// This is a no-op until the local state is known to be level with the swarm this session - which is what stops a
    /// long-offline device putting back state that has since been deliberately changed. A device that has seen everything the
    /// swarm holds re-stores the current result, which is correct by construction; the dangerous ordering is re-storing while
    /// the swarm still holds config we haven't taken in.
    ///
    /// Note: "level with the swarm" is the property, not "a merge happened" - a merge is only *one* way to reach it, and
    /// the case this feature exists for reaches it the other way. A device whose configs have expired gets nothing back from
    /// the swarm to merge, so requiring a literal merge would disable recovery for exactly those devices.
    public static func recoverIfNeeded(
        _ report: DetectionReport,
        swarmPublicKey: String,
        using dependencies: Dependencies
    ) async {
        /// Nothing this poll reported is a candidate, so there is nothing to act on. A hash which is still missing is reported
        /// again by the swarm's next detection, about an hour later - there is no state to carry forward here
        guard !report.recoverableMissingHashes.isEmpty else { return }

        /// Detection runs wherever polling runs, including the background, but acting on it does not - recovery is N extra
        /// store requests and the largest N coincides with the long-offline case most likely to be running in a constrained
        /// background window
        guard dependencies[singleton: .appContext].isAppForegroundAndActive else { return }

        /// Claim the swarm, which also applies the guards which don't need `libSession` (our state is level with the swarm,
        /// we aren't already recovering it, we aren't backing off, and there are hashes we haven't already tried)
        guard
            let candidateHashes: Set<String> = await dependencies[singleton: .configRecovery].beginRecovery(
                swarmPublicKey: swarmPublicKey,
                candidateHashes: report.recoverableMissingHashes,
                maxConcurrentSwarms: maxConcurrentSwarms,
                now: dependencies.dateNow
            )
        else { return }

        /// Hashes whose store failed and may therefore be attempted again later, subject to the backoff
        var retryableHashes: Set<String> = []

        /// Hashes whose config could not be inspected, so no store was attempted for them
        ///
        /// Kept apart from `retryableHashes` because the two differ in cost as well as eligibility. Both stay eligible, but only
        /// a failed store is an attempt - counting an inspection that threw would defer the swarm's next round over something
        /// the network never saw
        var uninspectedHashes: Set<String> = []

        /// Hashes actually written this round - any success resets the swarm's backoff growth
        var storedHashes: Set<String> = []

        /// Releasing the claim has to happen on every exit from here, and `defer` cannot `await` an actor - so it is
        /// factored into one local closure called at each return rather than duplicated inline. Missing one would leave the
        /// swarm claimed for the rest of the session, which is a silent "recovery stopped working" rather than an error
        let release: (Set<String>, Set<String>) async -> Void = { storedHashes, retryableHashes in
            await dependencies[singleton: .configRecovery].endRecovery(
                swarmPublicKey: swarmPublicKey,
                claimedHashes: candidateHashes,
                storedHashes: storedHashes,
                retryableHashes: retryableHashes,
                uninspectedHashes: uninspectedHashes,
                now: dependencies.dateNow,
                barInterval: ConfigRecovery.barInterval,
                baseBackoff: ConfigRecovery.baseFailureBackoff,
                maxBackoff: ConfigRecovery.maxFailureBackoff
            )
        }

        /// Apply the remaining guards, all of which need `libSession`: the config must be clean, the hash must still be one
        /// the device believes is current, the group must not be kicked or destroyed, and a keys config is re-stored only from
        /// bytes this device retained
        let inspection: LibSession.ConfigRecoveryInspection = dependencies.mutate(cache: .libSession) { cache in
            cache.configRecoveryData(swarmPublicKey: swarmPublicKey, missingHashes: candidateHashes)
        }
        let recoveryData: [LibSession.ConfigRecoveryData] = inspection.data

        /// A config we couldn't inspect has no verdict, so its hashes stay eligible - only a guard actually reaching a
        /// decision settles a hash
        uninspectedHashes = inspection.inspectionFailedHashes

        /// Anything else ruled out by a guard is barred rather than retried
        guard !recoveryData.isEmpty else {
            await release(storedHashes, retryableHashes)
            return
        }

        do {
            let authMethod: AuthenticationMethod = try Authentication.with(
                swarmPublicKey: swarmPublicKey,
                using: dependencies
            )
            let timestampMs: UInt64 = await dependencies.networkOffsetTimestampMs()

            /// Kept alongside its config so each store's own status can be checked afterwards
            ///
            /// The batch itself succeeding says nothing about the stores inside it - a `sequence` returns 200 while its
            /// sub-requests carry their own codes, so treating "didn't throw" as "stored" would bar every hash on a response
            /// where nothing was actually written
            typealias StoreRequest = (
                config: LibSession.ConfigRecoveryData,
                storedKeysHash: String?,
                request: any ErasedPreparedRequest
            )
            let storeRequests: [StoreRequest] = try recoveryData
                .flatMap { data -> [StoreRequest] in
                    try data.data.enumerated().map { index, part in
                        (
                            data,
                            (data.keysMessageHashes.indices.contains(index) ? data.keysMessageHashes[index] : nil),
                            try Network.StorageServer.preparedSendMessage(
                                request: Network.StorageServer.SendMessageRequest(
                                    recipient: swarmPublicKey,
                                    namespace: data.variant.namespace,
                                    data: part,
                                    ttl: data.variant.ttl,
                                    timestampMs: timestampMs,
                                    authMethod: authMethod
                                ),
                                using: dependencies
                            )
                        )
                    }
                }
            /// Split into batches the server will actually accept
            ///
            /// The storage server rejects a batch of more than `subRequestLimit` sub-requests outright - it does not
            /// truncate - so one oversized sequence loses every store in it, and it surfaces as a request failure rather than a
            /// size error. That matters more than it sounds: a single config can split into ~66 parts (`MAX_MULTIPART_SIZE` /
            /// `MAX_MESSAGE_SIZE`), so the accounts with the most to lose are exactly the ones whose recovery would be
            /// rejected wholesale.
            ///
            /// The delete is a separate request, not part of any batch - these chunks carry stores only. That is
            /// deliberate rather than incidental: a full batch of `subRequestLimit` stores plus a delete would be one
            /// sub-request over the limit, and the server rejects the whole batch, so folding the delete in would reintroduce
            /// the overflow this chunking exists to prevent - on exactly the config sets that are a multiple of the limit.
            /// Ordering is preserved by sending it after every batch has completed instead.
            ///
            /// Note: Derived from the limit, not from a concurrency cap. A limiter that happens to keep batches small is a
            /// coincidence rather than a bound, and stops being true the moment someone raises it
            /// **Nothing to send is not the same as everything landing, and the difference is silent.**
            ///
            /// With no batches the loop below never runs, so `failedVariants` stays empty - which makes every config read as
            /// landed, banks every hash as stored, and issues the sweep, all without a single request reaching the swarm.
            /// Striding to `max(count, 1)` would also prevent it, by forcing one empty `sequence` whose zero sub-responses fail
            /// everything back into retryable - but that relies on the failure path rather than saying what it means, and
            /// spends a request. Unreachable today, since `configRecoveryData` returns `nil` for a config with no push data and
            /// for keys with nothing retained, but the cost of being explicit is two lines
            guard !storeRequests.isEmpty else {
                retryableHashes.formUnion(
                    recoveryData.reduce(into: Set<String>()) { $0.formUnion($1.missingHashes) }
                )
                await release(storedHashes, retryableHashes)
                return
            }

            let storesPerBatch: Int = ConfigRecovery.subRequestLimit
            let batches: [[StoreRequest]] = stride(
                from: 0,
                to: storeRequests.count,
                by: storesPerBatch
            ).map { start in
                Array(storeRequests[start..<min(start + storesPerBatch, storeRequests.count)])
            }

            /// Accumulated across batches - a batch which fails must leave its own configs retryable without condemning
            /// the ones another batch stored successfully
            var failedVariants: Set<ConfigDump.Variant> = []

            /// This maps the hash each keys message was stored under to the hash that its landed store returned.
            var keysHashReplacements: [String: String] = [:]

            for batch in batches {
                let request: Network.PreparedRequest<Network.BatchResponse> = try Network.StorageServer.preparedSequence(
                    requests: batch.map { $0.request },
                    requireAllBatchResponses: false,
                    swarmPublicKey: swarmPublicKey,
                    overallTimeout: Network.defaultTimeout,
                    using: dependencies
                )

                do {
                    let response: Network.BatchResponse = try await request.send(using: dependencies)

                    /// Check each store's own status, not just that the batch came back
                    ///
                    /// A config counts as stored only if every one of its parts succeeded - a multipart config isn't
                    /// recovered until all its parts are back - so any part failing leaves the whole config retryable
                    let subResponses: [Any] = Array(response)

                    for (offset, element) in batch.enumerated() {
                        let subResponse: ErasedBatchSubResponse? = (
                            subResponses.count > offset ?
                                (subResponses[offset] as? ErasedBatchSubResponse) :
                                nil
                        )

                        guard
                            let subResponse: ErasedBatchSubResponse = subResponse,
                            200...299 ~= subResponse.code,
                            !subResponse.failedToParseBody
                        else {
                            failedVariants.insert(element.config.variant)
                            continue
                        }

                        /// The hash a keys store returned replaces the stored hash only when every node that stored the
                        /// message returned the same hash.
                        /// Detection reports a hash missing when any one node lacks it, so while the nodes disagree no single
                        /// hash would stop the re-store, and replacing would only change which nodes report it missing.
                        /// Keeping the stored hash costs at most one re-store per bar interval, and the first re-store after
                        /// the nodes agree makes the replacement.
                        if
                            let storedHash: String = element.storedKeysHash,
                            let returnedHash: String = (subResponse as? Network.BatchSubResponse<Network.StorageServer.SendMessagesResponse>)?
                                .body?
                                .hashReturnedByEveryNode
                        {
                            keysHashReplacements[storedHash] = returnedHash
                        }
                    }
                }
                catch {
                    /// Only this batch's configs are affected - the others may well have landed
                    failedVariants.formUnion(batch.map { $0.config.variant })
                    Log.error(.cat, "A recovery batch failed for \(swarmPublicKey) due to error: \(error).")
                }
            }

            if !keysHashReplacements.isEmpty {
                await ConfigRecovery.replaceKeysMessageHashes(
                    keysHashReplacements,
                    swarmPublicKey: swarmPublicKey,
                    timestampMs: Int64(timestampMs),
                    using: dependencies
                )
            }

            let landedRestores: [LibSession.ConfigRecoveryData] = recoveryData
                .filter { !failedVariants.contains($0.variant) }
            storedHashes = landedRestores.reduce(into: []) { $0.formUnion($1.missingHashes) }

            /// Delete the superseded hashes only for restores that fully landed, and only after the stores have run
            ///
            /// The obsolete hashes are the ones our own config superseded, and `push()` cleared `libSession`'s copy of them, so
            /// they have to be swept here or they linger. But a restore that did *not* land leaves the swarm still holding the
            /// state those hashes belong to, and deleting them then would remove data with nothing put back in its place.
            ///
            /// Note: No cross-round state is needed - the hashes are still in memory within this round. The delete is its
            /// own request issued after every store batch, so it does not count against the chunk budget - and must not be
            /// folded into one, which would push a full batch one sub-request over the server's limit
            let hashesToSweep: Set<String> = landedRestores.reduce(into: []) { $0.formUnion($1.obsoleteHashes) }

            if !hashesToSweep.isEmpty {
                do {
                    let deleteRequest: Network.PreparedRequest<[String: Bool]> = try Network.StorageServer
                        .preparedDeleteMessages(
                            serverHashes: Array(hashesToSweep),
                            requireSuccessfulDeletion: false,
                            handlePotentialDeletedOrInvalidHash: SnodeReceivedMessageInfo
                                .handlePotentialDeletedOrInvalidHash(potentiallyInvalidHashes:using:),
                            authMethod: authMethod,
                            using: dependencies
                        )
                    let _: [String: Bool] = try await deleteRequest.send(using: dependencies)
                }
                catch {
                    /// A failed sweep doesn't affect what was stored - the obsolete messages simply linger until their TTL,
                    /// which is the pre-existing behaviour rather than a regression
                    Log.warn(.cat, "Failed to delete \(hashesToSweep.count) superseded config hash(es) for \(swarmPublicKey) due to error: \(error).")
                }
            }

            /// Anything whose store didn't land stays eligible for a later attempt rather than spending it
            let failedHashes: Set<String> = recoveryData
                .filter { failedVariants.contains($0.variant) }
                .reduce(into: Set<String>()) { $0.formUnion($1.missingHashes) }
            retryableHashes.formUnion(failedHashes)

            switch retryableHashes.isEmpty {
                case true:
                    Log.info(.cat, "Re-stored \(recoveryData.count) expired config(s) for \(swarmPublicKey) (\(storedHashes.count) hash(es)).")

                case false:
                    Log.warn(.cat, "Re-stored \(storedHashes.count) of \(storedHashes.count + retryableHashes.count) expired config hash(es) for \(swarmPublicKey); the rest will be retried.")
            }
        }
        catch {
            /// Reached only if something *before* the batches threw - building the requests, or resolving auth. Each batch
            /// handles its own failure inline so one batch cannot condemn another's hashes.
            ///
            /// A failed store is not an attempt spent - these stay eligible so the next detection can try again, subject to
            /// the per-swarm backoff. Barring them here would withdraw recovery for a whole bar interval over a blip
            retryableHashes.formUnion(
                recoveryData.reduce(into: Set<String>()) { $0.formUnion($1.missingHashes) }
            )

            Log.error(.cat, "Failed to re-store expired config(s) for \(swarmPublicKey) due to error: \(error).")
        }

        /// Apply the outcome of a keys repair to the expired flag - both directions, and neither is optional
        ///
        /// The flag is withheld while a repair is in flight, because a group being repaired is not a lost one. Afterwards:
        ///
        /// - failed → flag it. Withholding on a failed repair leaves the user unable to decrypt with no signal at all. The
        ///   hashes stay retryable, so the next detection tries again under the usual backoff.
        /// - succeeded → clear it eagerly, and this is the part that cannot be left to the reactive path. That path
        ///   clears the flag when a keys message is successfully *handled*, but this device already holds the hash it just
        ///   put back and will never re-handle it. A peer that fetches it clears *their* flag; ours would stay set forever
        await ConfigRecovery.applyKeysVerdictIfNeeded(
            ConfigRecovery.keysRepairVerdict(report, claimedHashes: candidateHashes, storedHashes: storedHashes),
            swarmPublicKey: swarmPublicKey,
            using: dependencies
        )

        await release(storedHashes, retryableHashes)
    }

    /// Records the hash the storage server returned for each re-stored keys message in place of the hash it was stored
    /// under, and persists the keys config.
    ///
    /// Without this, a storage server that derives hashes differently would leave the stored hash active and missing from
    /// the swarm, and every detection would re-store the same bytes again.
    private static func replaceKeysMessageHashes(
        _ replacements: [String: String],
        swarmPublicKey: String,
        timestampMs: Int64,
        using dependencies: Dependencies
    ) async {
        do {
            try await dependencies[singleton: .storage].write { db in
                let dump: ConfigDump? = try dependencies.mutate(cache: .libSession) { cache in
                    try cache.replaceKeysMessageHashes(replacements, swarmPublicKey: swarmPublicKey, timestampMs: timestampMs)
                }

                guard let dump: ConfigDump = dump else { return }

                try dump.upsert(db)

                db.afterCommit {
                    Task.detached(priority: .medium) { [extensionHelper = dependencies[singleton: .extensionHelper]] in
                        extensionHelper.replicate(dump: dump)
                    }
                }
            }
        }
        catch {
            Log.warn(.cat, "Failed to record the hashes returned for \(replacements.count) re-stored keys message(s) on \(swarmPublicKey) due to error: \(error).")
        }
    }

    /// What one recovery round's keys repair says about the group's expired flag
    ///
    /// Judged only on the hashes this round claimed. A keys hash stored successfully is barred for `barInterval`, and a
    /// lagging node can keep reporting it missing for a while after - so it stays in the report but is never claimed, and
    /// judging against the report alone would call the repair a failure straight after it succeeded. A round that claimed
    /// none of them attempted no repair and says nothing
    static func keysRepairVerdict(
        _ report: DetectionReport,
        claimedHashes: Set<String>,
        storedHashes: Set<String>
    ) -> KeysVerdict {
        let judgedHashes: Set<String> = report.keysHashesDecidingExpiry.intersection(claimedHashes)

        guard !judgedHashes.isEmpty else { return .noVerdict }

        return (judgedHashes.isSubset(of: storedHashes) ? .notExpired : .expired)
    }
}

// MARK: - Giving up on a keys backfill

extension ConfigRecovery {
    /// The keys hashes a group's backfill has stopped asking the swarm for, and those one failed attempt away from it
    ///
    /// A hash every node has twice said it lacks is very likely gone for good. After a rekey, libSession keeps the previous
    /// generation's hashes active until a later generation arrives more than 60 days on, and nothing can put their messages
    /// back, so asking anyway costs a whole-swarm read every hour on every member's device for as long as that lasts.
    ///
    /// Persisted, unlike the rest of the recovery state, because an app relaunched more often than the backfill's bar would
    /// otherwise never get to two failures. That is safe because an entry only ever stops a fetch: nothing reads a given-up
    /// hash as evidence the keys are gone
    struct KeysBackfillGiveUps: Codable, Hashable {
        /// When each hash's first failed backfill happened, for hashes not yet given up on
        var firstFailures: [String: Date] = [:]

        /// Hashes the backfill no longer asks for
        var givenUp: Set<String> = []

        var isEmpty: Bool { firstFailures.isEmpty && givenUp.isEmpty }

        /// Count a failed backfill against each of `hashes`, giving up on any whose first failure was at least `interval` ago
        ///
        /// Two failures inside one interval count once. A relaunch clears the backfill's bar, so attempts can come minutes
        /// apart, and the second then says little the first didn't. A first failure dated after `now` means the clock moved
        /// backwards; it restarts from `now` rather than holding the count off for however far the clock moved
        mutating func recordFailure(of hashes: Set<String>, now: Date, interval: TimeInterval) {
            for hash in hashes where !givenUp.contains(hash) {
                guard let firstFailure: Date = firstFailures[hash], now >= firstFailure else {
                    firstFailures[hash] = now
                    continue
                }
                guard now.timeIntervalSince(firstFailure) >= interval else { continue }

                firstFailures.removeValue(forKey: hash)
                givenUp.insert(hash)
            }
        }

        /// Drop every entry for a hash that is no longer active, or that detection has just seen on the swarm
        mutating func forget(keepingOnly activeHashes: Set<String>, seenPresent: Set<String>) {
            let kept: Set<String> = activeHashes.subtracting(seenPresent)

            givenUp.formIntersection(kept)
            firstFailures = firstFailures.filter { hash, _ in kept.contains(hash) }
        }
    }

    static func keysBackfillGiveUps(_ db: ObservingDatabase, swarmPublicKey: String) -> KeysBackfillGiveUps {
        return (db[.keysBackfillGiveUps(swarmPublicKey)] ?? KeysBackfillGiveUps())
    }

    static func setKeysBackfillGiveUps(_ db: ObservingDatabase, swarmPublicKey: String, to giveUps: KeysBackfillGiveUps) {
        let value: KeysBackfillGiveUps? = (giveUps.isEmpty ? nil : giveUps)
        db[.keysBackfillGiveUps(swarmPublicKey)] = value
    }

    /// Called whenever the group's libSession state is removed - left, deleted, destroyed or kicked from
    static func removeKeysBackfillGiveUps(_ db: ObservingDatabase, swarmPublicKey: String) {
        setKeysBackfillGiveUps(db, swarmPublicKey: swarmPublicKey, to: KeysBackfillGiveUps())
    }

    static func recordFailedKeysBackfill(
        of hashes: Set<String>,
        swarmPublicKey: String,
        using dependencies: Dependencies
    ) async {
        let now: Date = dependencies.dateNow

        do {
            try await dependencies[singleton: .storage].write { db in
                var giveUps: KeysBackfillGiveUps = keysBackfillGiveUps(db, swarmPublicKey: swarmPublicKey)
                giveUps.recordFailure(of: hashes, now: now, interval: ConfigRecovery.barInterval)
                setKeysBackfillGiveUps(db, swarmPublicKey: swarmPublicKey, to: giveUps)
            }
        }
        catch {
            Log.warn(.cat, "Failed to record a failed keys backfill for \(swarmPublicKey) due to error: \(error).")
        }
    }

    /// Drop the give-ups this poll shows to be stale: hashes libSession no longer holds as active, and hashes this poll's
    /// detection saw on the swarm
    ///
    /// Not held to the foreground like the backfill. It touches only local state, and a detection is not kept for a later
    /// poll, so a background poll that sees a hash is the only chance to act on it
    static func forgetStaleKeysBackfillGiveUps(
        _ report: DetectionReport,
        swarmPublicKey: String,
        using dependencies: Dependencies
    ) async {
        let activeKeysHashes: Set<String> = dependencies.mutate(cache: .libSession) { cache in
            cache.activeHashesByVariant(for: swarmPublicKey)[.groupKeys, default: []]
        }

        do {
            try await dependencies[singleton: .storage].write { db in
                let current: KeysBackfillGiveUps = keysBackfillGiveUps(db, swarmPublicKey: swarmPublicKey)
                var updated: KeysBackfillGiveUps = current
                updated.forget(keepingOnly: activeKeysHashes, seenPresent: report.keysHashesSeenPresent)

                guard updated != current else { return }

                setKeysBackfillGiveUps(db, swarmPublicKey: swarmPublicKey, to: updated)
            }
        }
        catch {
            Log.warn(.cat, "Failed to update the keys backfill give-ups for \(swarmPublicKey) due to error: \(error).")
        }
    }
}

// MARK: - Pending Config Re-fetch

extension ConfigRecovery {
    /// A swarm's pending re-fetch as saved, so a relaunch keeps the swarm withdrawn
    ///
    /// Saved because the fetch cursors survive a relaunch. Without it the first poll after one would start past the message
    /// that failed to merge and read as level.
    struct SavedConfigRefetch: Codable, Hashable {
        let attempts: Int
    }

    static func savedConfigRefetch(_ db: ObservingDatabase, swarmPublicKey: String) -> SavedConfigRefetch? {
        return db[.pendingConfigRefetch(swarmPublicKey)]
    }

    /// Record a failed merge, withdrawing the swarm until a re-fetch takes everything in, and save the pending re-fetch
    static func markMergeIncomplete(swarmPublicKey: String, using dependencies: Dependencies) async {
        await dependencies[singleton: .configRecovery].markMergeIncompleteForSwarm(swarmPublicKey: swarmPublicKey)
        await savePendingConfigRefetch(swarmPublicKey: swarmPublicKey, using: dependencies)
    }

    /// Record a re-fetch that took everything in, and delete the saved re-fetch if that ended it
    static func completeConfigRefetch(swarmPublicKey: String, token: PollToken, using dependencies: Dependencies) async {
        await dependencies[singleton: .configRecovery].completeConfigRefetch(swarmPublicKey: swarmPublicKey, token: token)
        await savePendingConfigRefetch(swarmPublicKey: swarmPublicKey, using: dependencies)
    }

    /// Save the swarm's pending re-fetch as the recovery store holds it now, or delete the saved one if there is none
    static func savePendingConfigRefetch(swarmPublicKey: String, using dependencies: Dependencies) async {
        let attempts: Int? = await dependencies[singleton: .configRecovery]
            .pendingConfigRefetchAttempts(swarmPublicKey: swarmPublicKey)

        do {
            try await dependencies[singleton: .storage].write { db in
                db[.pendingConfigRefetch(swarmPublicKey)] = attempts.map { SavedConfigRefetch(attempts: $0) }
            }
        }
        catch {
            Log.warn(.cat, "Failed to save the pending config re-fetch for \(swarmPublicKey) due to error: \(error).")
        }
    }

    /// Load the swarm's saved re-fetch into the recovery store, once a session, before its first poll
    static func restorePendingConfigRefetch(swarmPublicKey: String, using dependencies: Dependencies) async {
        guard
            await dependencies[singleton: .configRecovery].claimConfigRefetchRestore(swarmPublicKey: swarmPublicKey)
        else { return }

        do {
            let saved: SavedConfigRefetch? = try await dependencies[singleton: .storage].read { db in
                savedConfigRefetch(db, swarmPublicKey: swarmPublicKey)
            }

            guard let saved: SavedConfigRefetch = saved else { return }

            await dependencies[singleton: .configRecovery]
                .restoreConfigRefetch(swarmPublicKey: swarmPublicKey, attempts: saved.attempts)
            Log.info(.cat, "Restored the pending config re-fetch for \(swarmPublicKey), so its next poll re-fetches its config messages.")
        }
        catch {
            Log.warn(.cat, "Failed to load the pending config re-fetch for \(swarmPublicKey) due to error: \(error).")
        }
    }

    /// Called whenever the group's libSession state is removed, so a group that is gone keeps no saved re-fetch
    static func removePendingConfigRefetch(_ db: ObservingDatabase, swarmPublicKey: String) {
        db[.pendingConfigRefetch(swarmPublicKey)] = Optional<SavedConfigRefetch>.none
    }
}

private extension KeyValueStore.DataKey {
    static func keysBackfillGiveUps(_ swarmPublicKey: String) -> KeyValueStore.DataKey {
        return KeyValueStore.DataKey("configRecoveryKeysBackfillGiveUps-\(swarmPublicKey)")
    }

    static func pendingConfigRefetch(_ swarmPublicKey: String) -> KeyValueStore.DataKey {
        return KeyValueStore.DataKey("configRecoveryPendingConfigRefetch-\(swarmPublicKey)")
    }
}

// MARK: - Singleton

public extension Singleton {
    static let configRecovery: SingletonConfig<ConfigRecoveryStoreType> = Dependencies.create(
        identifier: "configRecovery",
        createInstance: { _, _ in ConfigRecovery.Store() }
    )
}

public extension ConfigRecovery {
    /// Identifies one poll of one swarm, so a mark made during a poll can be told apart from a mark made earlier
    ///
    /// A distinct type rather than an `Int`, and only the store can mint one, so every token names a poll that really began
    struct PollToken: Equatable, Hashable {
        private let value: UInt64

        private init(value: UInt64) { self.value = value }

        fileprivate static let first: PollToken = PollToken(value: 1)
        fileprivate var next: PollToken { PollToken(value: value + 1) }
    }

    /// The cross-poll bookkeeping config recovery needs: which swarms are level, which are mid-recovery, which hashes are
    /// barred, and how far each swarm's next retry is deferred
    ///
    /// An `actor` rather than a lock-guarded cache, so the concurrency protection is the language's rather than
    /// hand-rolled. Everything a *single* poll discovers is passed as a parameter instead (see `DetectionReport`) - what
    /// remains here is only state that genuinely has to outlive one poll.
    ///
    /// Deliberately not persisted. The barred-hash entries are time-bounded so they expire on their own, and everything else
    /// describes this process's view of the swarm, which a relaunch should re-establish rather than inherit
    actor Store: ConfigRecoveryStoreType {
        /// When each hash was barred from another store attempt, and for how long
        ///
        /// Time-bounded, not session-scoped. A session can outlive the 30-day TTL, and in that window a hash barred after a
        /// successful store can expire again - a session-scoped bar would block the recovery that would put it back.
        ///
        /// Note: Not keyed by swarm - the storage server derives a message hash from the pubkey, namespace and
        /// ciphertext, so the same hash can't belong to two swarms
        private var hashBars: [String: Window] = [:]

        /// Swarms whose contents we have fully taken in, each stamped with the poll it happened in
        ///
        /// One field answers both questions, which is why it is a stamp rather than a flag. *Have we ever been level this
        /// session* is `!= nil`, and *were we level as of the poll now running* is `== that poll's token`. Held separately the
        /// two can drift, because nothing forces every site that records levelness to record it in both places.
        ///
        /// Only a poll writes it, and only when every config namespace it asked about answered. A merge outside a poll
        /// knows nothing about what the swarm holds beyond the messages it was handed, so it can withdraw levelness but never
        /// establish it
        private var swarmsLevelWithLocalState: [String: PollToken] = [:]

        /// The poll each swarm is currently in, minted at the start of that poll
        ///
        /// **Per swarm, and minted at the start.** A single global counter would let any other swarm's poll invalidate this
        /// swarm's mark, so the poll-scoped answer would go false moments after being made and the rekey would never fire -
        /// silent, because nothing errors. Minting at the *end* is worse: the token would name the poll that just finished, so
        /// a mark made during it would always match and the check would never refuse anything
        private var currentPollToken: [String: PollToken] = [:]

        /// Swarms where we are known to have failed to take a config message in
        ///
        /// No ordinary poll clears this, and none can. A config message which parses but fails to merge - skipped by
        /// the merge, or lost with the rest of its batch when the merge throws - has already
        /// had its `lastHash` advanced past it (that happens at parse time, before the merge), so the next poll won't return
        /// it - and a poll that returns no config messages is otherwise read as "we're level with the swarm". Without this,
        /// a lossy merge is corrected for exactly one poll and then silently becomes indistinguishable from a clean one.
        ///
        /// Only a poll that re-fetched the swarm's config messages from the start and took them all in clears it (see
        /// `configRefetches`), because only that poll has been offered the message that failed again
        private var swarmsWithIncompleteMerge: Set<String> = []

        /// The re-fetch of config messages each withdrawn swarm is waiting for
        ///
        /// A swarm in `swarmsWithIncompleteMerge` has one of these until a poll that re-fetched its config messages from the
        /// start takes all of them in. That is the only way back to level, because the message that failed to merge is behind
        /// the fetch cursor and nothing short of a re-fetch offers it again.
        private var configRefetches: [String: ConfigRefetch] = [:]

        /// Swarms whose saved re-fetch has been loaded this session
        ///
        /// Loaded before a swarm's first poll rather than at launch. Only a poll can make a swarm level, so a swarm not yet
        /// polled can't be read as level before its saved re-fetch is back.
        private var configRefetchRestoresClaimed: Set<String> = []

        /// Swarms with a recovery attempt in flight
        private var inProgress: Set<String> = []

        /// How long each swarm is deferred after a failure, from when it failed
        private var backoffs: [String: Window] = [:]

        /// Consecutive failed rounds per swarm, which sets how far the next retry is deferred
        private var consecutiveFailures: [String: Int] = [:]

        /// When each swarm was last re-polled for keys-message bytes it is missing, and for how long it is barred from another
        ///
        /// Separate from `hashBars`, deliberately. That map bars a hash from being *re-stored*, and reusing it here
        /// would bar the very hashes a successful backfill just made recoverable - so a backfill would block the re-store it
        /// exists to enable. Same one-hour interval, different subject
        private var keysBackfillBars: [String: Window] = [:]


        // MARK: - Functions

        public func beginKeysBackfill(swarmPublicKey: String, now: Date, interval: TimeInterval) -> Bool {
            if keysBackfillBars[swarmPublicKey]?.contains(now) == true { return false }

            /// Recorded before the fetch, not after it, so a swarm whose keys are genuinely gone is barred by the attempt
            /// rather than by its result. Recording on success only would leave exactly that group re-polling the namespace
            /// on every poll forever, which is the case this bar exists for
            keysBackfillBars[swarmPublicKey] = Window(start: now, interval: interval)
            keysBackfillBars = keysBackfillBars.filter { _, bar in bar.contains(now) }

            return true
        }


        public func beginPoll(swarmPublicKey: String) -> PollToken {
            let next: PollToken = (currentPollToken[swarmPublicKey]?.next ?? PollToken.first)
            currentPollToken[swarmPublicKey] = next

            return next
        }

        public func markLocalStateLevelWithSwarm(swarmPublicKey: String, token: PollToken) {
            swarmsLevelWithLocalState[swarmPublicKey] = token
        }

        public func markMergeIncompleteForSwarm(swarmPublicKey: String) {
            swarmsWithIncompleteMerge.insert(swarmPublicKey)

            /// A failure during or after a re-fetch keeps the deferral that re-fetch set, so the attempts keep doubling
            if configRefetches[swarmPublicKey] == nil {
                configRefetches[swarmPublicKey] = ConfigRefetch(attempts: 0, deferral: nil)
            }

            Log.warn(.cat, "Failed to take in every config message for \(swarmPublicKey), so its local state can't be treated as level with the swarm until a poll re-fetches its config messages and takes them all in.")
        }

        public func beginConfigRefetch(
            swarmPublicKey: String,
            now: Date,
            baseBackoff: TimeInterval,
            maxBackoff: TimeInterval
        ) -> Bool {
            guard
                var refetch: ConfigRefetch = configRefetches[swarmPublicKey],
                refetch.deferral?.contains(now) != true
            else { return false }

            /// Deferred as the attempt starts, so an attempt that ends without taking everything in, whether its merge failed
            /// or a retrieve did, waits before the next one
            refetch.attempts += 1
            refetch.deferral = Window(
                start: now,
                interval: ConfigRecovery.backoffInterval(attempts: refetch.attempts, base: baseBackoff, max: maxBackoff)
            )
            configRefetches[swarmPublicKey] = refetch

            return true
        }

        public func pendingConfigRefetchAttempts(swarmPublicKey: String) -> Int? {
            return configRefetches[swarmPublicKey]?.attempts
        }

        public func claimConfigRefetchRestore(swarmPublicKey: String) -> Bool {
            return configRefetchRestoresClaimed.insert(swarmPublicKey).inserted
        }

        public func restoreConfigRefetch(swarmPublicKey: String, attempts: Int) {
            swarmsWithIncompleteMerge.insert(swarmPublicKey)

            /// No deferral, so the first poll after a relaunch re-fetches. The attempts carry over, so the deferrals keep
            /// doubling from where they were
            var refetch: ConfigRefetch = (configRefetches[swarmPublicKey] ?? ConfigRefetch(attempts: 0, deferral: nil))
            refetch.attempts = max(refetch.attempts, attempts)
            configRefetches[swarmPublicKey] = refetch
        }

        public func completeConfigRefetch(swarmPublicKey: String, token: PollToken) {
            /// Only the poll that re-fetched can say it took everything in, and only while it is still the current poll
            guard
                configRefetches[swarmPublicKey] != nil,
                currentPollToken[swarmPublicKey] == token
            else { return }

            configRefetches.removeValue(forKey: swarmPublicKey)
            swarmsWithIncompleteMerge.remove(swarmPublicKey)
            swarmsLevelWithLocalState[swarmPublicKey] = token
            Log.info(.cat, "Re-fetched and took in every config message for \(swarmPublicKey), so its local state is level with the swarm again.")
        }

        public func localStateIsLevelWithSwarm(swarmPublicKey: String) -> Bool {
            /// A known-lossy merge disqualifies the swarm outright, however many clean polls follow it, until a re-fetch takes
            /// everything in - the message we failed to take in is behind the fetch cursor, so a later quiet poll is not
            /// evidence we caught up
            return (
                swarmsLevelWithLocalState[swarmPublicKey] != nil &&
                !swarmsWithIncompleteMerge.contains(swarmPublicKey)
            )
        }

        public func localStateIsLevelWithSwarm(swarmPublicKey: String, asOf token: PollToken) -> Bool {
            /// **The named poll must still be the current one.** Matching the stamp alone only asks "was the mark made in
            /// the poll you are naming" - which an old token satisfies, since the mark that poll left is still there. A caller
            /// holding a stale token would then be told it is level *now*, which is the staleness this exists to refuse
            guard currentPollToken[swarmPublicKey] == token else { return false }

            /// The lossy-merge disqualification applies here too. On this client the withdrawal is a second set rather
            /// than a deletion, so a swarm with an incomplete merge still holds a stamp - matching the token alone would let
            /// exactly the state the withdrawal exists to exclude satisfy the stricter question
            return (
                swarmsLevelWithLocalState[swarmPublicKey] == token &&
                !swarmsWithIncompleteMerge.contains(swarmPublicKey)
            )
        }

        public func hashesEligibleForRecovery(_ hashes: Set<String>, now: Date) -> Set<String> {
            return hashes.filter { hash in hashBars[hash]?.contains(now) != true }
        }

        public func beginRecovery(
            swarmPublicKey: String,
            candidateHashes: Set<String>,
            maxConcurrentSwarms: Int,
            now: Date
        ) -> Set<String>? {
            /// Our local state must be known to be level with this swarm - this is what prevents a long-offline device from
            /// re-storing state which has since been deliberately changed
            guard localStateIsLevelWithSwarm(swarmPublicKey: swarmPublicKey) else { return nil }
            guard !inProgress.contains(swarmPublicKey) else { return nil }
            guard inProgress.count < maxConcurrentSwarms else { return nil }

            if backoffs[swarmPublicKey]?.contains(now) == true { return nil }

            let eligibleHashes: Set<String> = hashesEligibleForRecovery(candidateHashes, now: now)

            guard !eligibleHashes.isEmpty else { return nil }

            inProgress.insert(swarmPublicKey)

            return eligibleHashes
        }

        public func endRecovery(
            swarmPublicKey: String,
            claimedHashes: Set<String>,
            storedHashes: Set<String>,
            retryableHashes: Set<String>,
            uninspectedHashes: Set<String>,
            now: Date,
            barInterval: TimeInterval,
            baseBackoff: TimeInterval,
            maxBackoff: TimeInterval
        ) {
            inProgress.remove(swarmPublicKey)

            /// A hash is barred for `barInterval` once it has been successfully stored, or once a guard has ruled it out.
            /// It is *not* barred by a store which failed - that is the one distinction here.
            ///
            /// Two properties, and it is worth being exact about which is which:
            ///
            /// - Bounded, not permanent. The bar stops repeated *detections* causing a re-push storm, which only ever
            ///   required outlasting a burst of polls. Making it last a whole session made it unbounded in time while the TTL
            ///   is not, so a hash could expire again behind its own bar - see `barInterval`.
            /// - Success and guard rejections only. A store which failed is not a re-store, so barring it would withdraw
            ///   recovery from a device with a genuinely expired config on the strength of one network blip. Retries are
            ///   bounded by the per-swarm backoff instead.
            ///
            /// Guard rejections are barred on the same clock, and that is not merely for symmetry: "nothing will change
            /// within the session" is the same session-scoped assumption the time-bound exists to correct. Over weeks a kicked
            /// group can be rejoined, a destroyed one replaced, and a dirty config settles and becomes clean. Re-examining a
            /// rejection is free - the guards reject before any network call - so there was never a cost justifying permanence
            claimedHashes.subtracting(retryableHashes).subtracting(uninspectedHashes).forEach { hash in
                hashBars[hash] = Window(start: now, interval: barInterval)
            }

            /// Drop entries whose bar has lapsed, so the map cannot grow without bound across a long session
            ///
            /// It would otherwise accumulate one entry per hash ever settled, and the hashes rotate - a re-pushed config
            /// occupies new ones - so this is genuine growth rather than the same keys being overwritten
            hashBars = hashBars.filter { _, bar in bar.contains(now) }

            /// Defer the next round when something is left to retry, doubling per consecutive failure up to the ceiling
            ///
            /// The growth is a deferral, not a cap - the interval is bounded, the number of attempts never is. Any
            /// successful store resets it, which can't loop indefinitely because a stored hash is barred for `barInterval`
            /// afterwards, so a success cannot immediately re-arm the reset it just caused
            guard !retryableHashes.isEmpty else {
                /// A round whose only outcome was an inspection that threw attempted nothing, so it moves the backoff in
                /// neither direction
                guard !storedHashes.isEmpty || uninspectedHashes.isEmpty else { return }

                consecutiveFailures.removeValue(forKey: swarmPublicKey)
                backoffs.removeValue(forKey: swarmPublicKey)
                return
            }

            switch storedHashes.isEmpty {
                case false: consecutiveFailures[swarmPublicKey] = 1
                case true: consecutiveFailures[swarmPublicKey] = ((consecutiveFailures[swarmPublicKey] ?? 0) + 1)
            }

            /// Double per consecutive failure, holding at the ceiling rather than ever running out - the interval is capped,
            /// the attempt count never is, which is what keeps this a deferral rather than a budget
            let interval: TimeInterval = ConfigRecovery.backoffInterval(
                attempts: (consecutiveFailures[swarmPublicKey] ?? 1),
                base: baseBackoff,
                max: maxBackoff
            )
            backoffs[swarmPublicKey] = Window(start: now, interval: interval)
        }
    }
}

// MARK: - ConfigRecoveryStoreType

/// Note: No immutable/mutable split - that pairing exists to stop unsynchronised mutation of a lock-guarded cache, and an
/// actor enforces the same thing at the language level
public protocol ConfigRecoveryStoreType: Actor {
    /// Whether our local state is known to be level with the given swarm
    func localStateIsLevelWithSwarm(swarmPublicKey: String) -> Bool

    /// Whether we became level with this swarm during the poll `token` identifies, as opposed to at any earlier point
    func localStateIsLevelWithSwarm(swarmPublicKey: String, asOf token: ConfigRecovery.PollToken) -> Bool

    /// Filters `hashes` down to those not currently barred
    func hashesEligibleForRecovery(_ hashes: Set<String>, now: Date) -> Set<String>

    /// Claim a keys-backfill attempt for the given swarm, returning `false` if one was made within `interval`
    ///
    /// Records the attempt as it grants it - a backfill that finds nothing must still bar, or a group whose keys really are
    /// gone re-polls forever
    func beginKeysBackfill(swarmPublicKey: String, now: Date, interval: TimeInterval) -> Bool

    /// Open a poll for this swarm, returning the token that identifies it
    func beginPoll(swarmPublicKey: String) -> ConfigRecovery.PollToken

    /// Record that our local state for the given swarm is level with what the swarm holds, as of the poll `token` identifies
    func markLocalStateLevelWithSwarm(swarmPublicKey: String, token: ConfigRecovery.PollToken)

    /// Record that we failed to take in a config message for the given swarm
    ///
    /// The swarm stays withdrawn until a poll that re-fetched its config messages from the start takes them all in, and that
    /// re-fetch is scheduled here. The message is behind the fetch cursor, so no ordinary poll can establish that we caught up.
    func markMergeIncompleteForSwarm(swarmPublicKey: String)

    /// Claim a re-fetch of the given swarm's config messages for the poll about to run, returning `false` if the swarm is not
    /// waiting for one or the last attempt's deferral has not passed
    ///
    /// Each attempt defers the next, doubling from `baseBackoff` up to `maxBackoff`. The first attempt after a failed merge
    /// is not deferred.
    func beginConfigRefetch(swarmPublicKey: String, now: Date, baseBackoff: TimeInterval, maxBackoff: TimeInterval) -> Bool

    /// Record that the poll `token` identifies re-fetched the given swarm's config messages from the start and took them all
    /// in, which makes the swarm level again as of that poll
    ///
    /// Does nothing unless the swarm was waiting for a re-fetch and `token` names its current poll.
    func completeConfigRefetch(swarmPublicKey: String, token: ConfigRecovery.PollToken)

    /// How many re-fetch attempts the given swarm's pending re-fetch has started, or `nil` if it isn't waiting for one
    func pendingConfigRefetchAttempts(swarmPublicKey: String) -> Int?

    /// Claim the one load of the given swarm's saved re-fetch this session, returning `false` once it has been claimed
    func claimConfigRefetchRestore(swarmPublicKey: String) -> Bool

    /// Withdraw the given swarm with a re-fetch due on its next poll, carrying over the attempts a saved re-fetch had started
    func restoreConfigRefetch(swarmPublicKey: String, attempts: Int)

    /// Claim the swarm for a recovery attempt, returning the hashes to attempt (or `nil` if a guard says not to)
    func beginRecovery(
        swarmPublicKey: String,
        candidateHashes: Set<String>,
        maxConcurrentSwarms: Int,
        now: Date
    ) -> Set<String>?

    /// Release the swarm after a recovery attempt
    ///
    /// Everything in `claimedHashes` is barred for `barInterval` except `retryableHashes`, whose store failed and so may be
    /// attempted again once the backoff has elapsed, and `uninspectedHashes`, which were never attempted and so stay eligible
    /// without deferring the swarm at all
    func endRecovery(
        swarmPublicKey: String,
        claimedHashes: Set<String>,
        storedHashes: Set<String>,
        retryableHashes: Set<String>,
        uninspectedHashes: Set<String>,
        now: Date,
        barInterval: TimeInterval,
        baseBackoff: TimeInterval,
        maxBackoff: TimeInterval
    )
}

// Copyright © 2026 Session Technology Foundation. All rights reserved.

import Foundation
import UIKit
import GRDB
import SessionUtil
import SessionUtilitiesKit
import TestUtilities

import Quick
import Nimble

@testable import SessionNetworkingKit
@testable import SessionMessagingKit

/// Covers the guards, the expired-group rule and the recovery action; the detection rule itself is in
/// `ConfigExpiryDetectionSpec`, and the "is our state level" decision is in `SwarmPollerSpec`, driven through the real poll
/// path
///
/// These tests exist because the logic is implemented independently on iOS, Android and Desktop rather than being shared in
/// `libSession`, so they are the only thing keeping the three consistent. Do not relax one to make it pass.
class ConfigRecoverySpec: AsyncSpec {
    override class func spec() {
        @TestState var fixture: ConfigRecoveryTestFixture!

        beforeEach {
            fixture = try await ConfigRecoveryTestFixture.create()
        }

        // MARK: - a DetectionReport
        ///
        /// A pure value derived from one poll's `expire` response. It is deliberately not cache state: storing a detection
        /// and consuming it later lets it be picked up by the wrong poll or dropped when nothing consumes it. A hash that is
        /// still missing is reported again by the swarm's next detection, about an hour later.
        describe("a DetectionReport") {
            // MARK: -- when the detection was conclusive
            context("when the detection was conclusive") {
                // MARK: ---- offers the missing hashes for recovery
                it("offers the missing hashes for recovery") {
                    let report: ConfigRecovery.DetectionReport = fixture.report(
                        missing: ["H1", "H2"],
                        activeHashesByVariant: [.userProfile: ["H1", "H2"]]
                    )

                    expect(report.recoverableMissingHashes).to(equal(["H1", "H2"]))
                }

                // MARK: ---- never offers a keys hash for recovery
                it("never offers a keys hash for recovery") {
                    /// A keys config can be *detected* as expired but never re-stored - `libSession` has no API to re-emit a
                    /// keys message it already holds - so its hashes must not reach the recovery queue at all
                    let report: ConfigRecovery.DetectionReport = fixture.report(
                        missing: ["K1", "I1"],
                        activeHashesByVariant: [.groupKeys: ["K1"], .groupInfo: ["I1"]]
                    )

                    expect(report.recoverableMissingHashes).to(equal(["I1"]))
                }
            }

            // MARK: -- when the detection was not conclusive
            context("when the detection was not conclusive") {
                // MARK: ---- offers nothing for an inconclusive result
                it("offers nothing for an inconclusive result") {
                    let report: ConfigRecovery.DetectionReport = ConfigRecovery.DetectionReport(
                        detection: .inconclusive,
                        activeHashesByVariant: [.userProfile: ["H1"]]
                    )

                    expect(report.recoverableMissingHashes).to(beEmpty())
                    expect(report.keysVerdict).to(equal(.noVerdict))
                }

                // MARK: ---- offers nothing for an unavailable result
                it("offers nothing for an unavailable result") {
                    let report: ConfigRecovery.DetectionReport = ConfigRecovery.DetectionReport(
                        detection: .unavailable,
                        activeHashesByVariant: [.userProfile: ["H1"]]
                    )

                    expect(report.recoverableMissingHashes).to(beEmpty())
                    expect(report.keysVerdict).to(equal(.noVerdict))
                }
            }

            // MARK: -- when deciding whether a group is expired
            context("when deciding whether a group is expired") {
                // MARK: ---- flags expired when every keys hash is missing
                it("flags expired when every keys hash is missing") {
                    let report: ConfigRecovery.DetectionReport = fixture.report(
                        missing: ["K1", "K2"],
                        activeHashesByVariant: [.groupKeys: ["K1", "K2"]]
                    )

                    expect(report.keysVerdict).to(equal(.expired))
                    expect(report.recoverableMissingHashes).to(beEmpty())
                }

                // MARK: ---- does not flag expired when one keys hash survives
                it("does not flag expired when one keys hash survives") {
                    /// Tested explicitly because with a single keys hash "all missing" and "any missing" coincide and the
                    /// difference is invisible - and several keys hashes is the normal case, since a generation is one rekey
                    /// message plus N `key_supplement` messages
                    let report: ConfigRecovery.DetectionReport = fixture.report(
                        missing: ["K1"],
                        activeHashesByVariant: [.groupKeys: ["K1", "K2"]]
                    )

                    expect(report.keysVerdict).to(equal(.notExpired))
                }

                // MARK: ---- leaves the flag alone when only groupInfo is missing
                it("leaves the flag alone when only groupInfo is missing") {
                    /// The keys config alone decides expiry; `groupInfo` absence drives recovery instead. This needs per-config
                    /// attribution - a flat union of the hashes could not tell these apart
                    let report: ConfigRecovery.DetectionReport = fixture.report(
                        missing: ["I1"],
                        activeHashesByVariant: [.groupKeys: ["K1"], .groupInfo: ["I1"]]
                    )

                    expect(report.keysVerdict).to(equal(.notExpired))
                    expect(report.recoverableMissingHashes).to(equal(["I1"]))
                }

                // MARK: ---- recovers the keys instead of flagging expired when the bytes are held
                it("recovers the keys instead of flagging expired when the bytes are held") {
                    /// A keys message is admin-signed and cannot be regenerated, but the retained bytes can be pushed back
                    /// unchanged - same hash, no signature needed - which is what lets a member repair a group.
                    ///
                    /// The fixture holds a `groupInfo` hash as well as the keys ones, deliberately. With keys hashes alone
                    /// and all of them missing, the empty-ask rule would be in play instead and this would be testing that
                    let report: ConfigRecovery.DetectionReport = ConfigRecovery.DetectionReport(
                        detection: .checked(missingHashes: ["K1", "K2"]),
                        activeHashesByVariant: [.groupKeys: ["K1", "K2"], .groupInfo: ["I1"]],
                        recoverableKeysHashes: ["K1", "K2"]
                    )

                    /// Not expired - the group is being repaired, not lost. The flag is left untouched rather than cleared,
                    /// so a later poll seeing the keys present clears it reactively
                    expect(report.keysVerdict).to(equal(.noVerdict))

                    /// And the keys hashes are offered for re-store - the plain expired verdict forbids that only when the
                    /// bytes are absent
                    expect(report.recoverableMissingHashes).to(equal(["K1", "K2"]))
                }

                // MARK: ---- still flags expired when no bytes are retained
                it("still flags expired when no bytes are retained") {
                    /// A group that loaded its keys before retention existed: active keys hashes, no bytes, so it cannot be
                    /// repaired by this device as it stands and the expired flag is the right answer *for this state*.
                    ///
                    /// Not a permanent verdict - re-loading the message backfills the bytes and moves the group into the
                    /// repairable case above. This test pins the no-bytes state, not the claim that the state is terminal.
                    ///
                    /// Pins the absence of BYTES, not of detection. The detection is identical to the repairable case's -
                    /// same missing set, same active hashes - so the only term that differs is retention. A fixture that
                    /// also broke the detection would be indistinguishable from the plain every-hash-missing case
                    let report: ConfigRecovery.DetectionReport = ConfigRecovery.DetectionReport(
                        detection: .checked(missingHashes: ["K1", "K2"]),
                        activeHashesByVariant: [.groupKeys: ["K1", "K2"], .groupInfo: ["I1"]],
                        recoverableKeysHashes: []
                    )

                    expect(report.keysVerdict).to(equal(.expired))
                    expect(report.recoverableMissingHashes).to(beEmpty())
                }

                // MARK: ---- retains and re-stores a supplemental, not just the rekey
                it("retains and re-stores a supplemental, not just the rekey") {
                    /// Pins that retention is hash-keyed, not generation-keyed. A generation is one rekey plus every
                    /// supplemental issued against it, but `active_key_messages()` carries no generation, so "is this
                    /// generation complete" is not a question this layer can ask. What it *can* pin is that a supplemental is
                    /// kept and offered on its own terms - which is the property that would break if someone "tidied" the
                    /// retention to be keyed by generation and kept only the rekey.
                    ///
                    /// Asserted as `equal` rather than `contain`: `contain` passes on an implementation that offers only one of
                    /// them, which is exactly the defect
                    let report: ConfigRecovery.DetectionReport = ConfigRecovery.DetectionReport(
                        detection: .checked(missingHashes: ["K-REKEY", "K-SUPPLEMENT"]),
                        activeHashesByVariant: [
                            .groupKeys: ["K-REKEY", "K-SUPPLEMENT"],
                            .groupInfo: ["I1"]
                        ],
                        recoverableKeysHashes: ["K-REKEY", "K-SUPPLEMENT"]
                    )

                    expect(report.recoverableMissingHashes).to(equal(["K-REKEY", "K-SUPPLEMENT"]))
                    expect(report.keysVerdict).to(equal(.noVerdict))
                }

                // MARK: ---- repairs with whatever bytes it holds rather than requiring all of them
                it("repairs with whatever bytes it holds rather than requiring all of them") {
                    /// Holding any of them is enough. Whether a *generation* is complete cannot be determined - the accessor
                    /// is hash-keyed - and the recovery action re-stores every retained message anyway, which is strictly more
                    /// than generation-completeness would ask. So the repair is attempted and the flag deferred while it runs
                    let report: ConfigRecovery.DetectionReport = ConfigRecovery.DetectionReport(
                        detection: .checked(missingHashes: ["K-REKEY", "K-SUPPLEMENT"]),
                        activeHashesByVariant: [
                            .groupKeys: ["K-REKEY", "K-SUPPLEMENT"],
                            .groupInfo: ["I1"]
                        ],
                        recoverableKeysHashes: ["K-REKEY"]
                    )

                    expect(report.keysVerdict).to(equal(.noVerdict))
                    expect(report.keysHashesDecidingExpiry).to(equal(["K-REKEY"]))
                }

                // MARK: ---- re-stores a missing keys hash without letting its repair raise the flag while another survives
                it("re-stores a missing keys hash without letting its repair raise the flag while another survives") {
                    /// One surviving keys hash means the group is not expired, whatever happens to the missing one. The missing
                    /// one is still worth putting back, but a failed repair of it must not raise the banner on a group whose
                    /// members can all still decrypt
                    let report: ConfigRecovery.DetectionReport = ConfigRecovery.DetectionReport(
                        detection: .checked(missingHashes: ["K-SUPPLEMENT"]),
                        activeHashesByVariant: [
                            .groupKeys: ["K-REKEY", "K-SUPPLEMENT"],
                            .groupInfo: ["I1"]
                        ],
                        recoverableKeysHashes: ["K-SUPPLEMENT"]
                    )

                    expect(report.keysVerdict).to(equal(.notExpired))
                    expect(report.recoverableMissingHashes).to(contain("K-SUPPLEMENT"))
                    expect(
                        ConfigRecovery.keysRepairVerdict(
                            report,
                            claimedHashes: ["K-SUPPLEMENT"],
                            storedHashes: []
                        )
                    ).to(equal(.noVerdict))
                }

                // MARK: ---- judges a keys repair only on the hashes the round claimed
                it("judges a keys repair only on the hashes the round claimed") {
                    /// A keys hash stored in an earlier round is barred for the bar interval, and a lagging node can keep
                    /// reporting it missing meanwhile. It is in the report but never claimed, so a round that repairs the
                    /// other hash must not read the barred one as a failure and re-flag the group it just fixed
                    let report: ConfigRecovery.DetectionReport = ConfigRecovery.DetectionReport(
                        detection: .checked(missingHashes: ["K-REKEY", "K-SUPPLEMENT"]),
                        activeHashesByVariant: [
                            .groupKeys: ["K-REKEY", "K-SUPPLEMENT"],
                            .groupInfo: ["I1"]
                        ],
                        recoverableKeysHashes: ["K-REKEY", "K-SUPPLEMENT"]
                    )

                    expect(
                        ConfigRecovery.keysRepairVerdict(
                            report,
                            claimedHashes: ["K-SUPPLEMENT"],
                            storedHashes: ["K-SUPPLEMENT"]
                        )
                    ).to(equal(.notExpired))

                    /// Still a failure when a claimed hash did not land, so the narrowing cannot hide a real one
                    expect(
                        ConfigRecovery.keysRepairVerdict(
                            report,
                            claimedHashes: ["K-SUPPLEMENT"],
                            storedHashes: []
                        )
                    ).to(equal(.expired))

                    /// And a round that claimed none of them attempted no repair, so it says nothing either way
                    expect(
                        ConfigRecovery.keysRepairVerdict(report, claimedHashes: ["I1"], storedHashes: ["I1"])
                    ).to(equal(.noVerdict))
                }

                // MARK: ---- defers to the first-poll check when the device holds no keys hashes
                it("defers to the first-poll check when the device holds no keys hashes") {
                    /// With no keys hashes there was nothing to ask about, so detection is *structurally silent* rather than
                    /// reassuring - the existing "no config messages in the first poll" check in `GroupPoller.pollerDidStart`
                    /// remains the authority.
                    ///
                    /// This is about which check holds AUTHORITY, not about the request - that is the empty-ask case, where
                    /// no expire sub-request is sent at all. Here a conclusive detection did come back and did report a
                    /// missing hash; the only thing that defers is the expired verdict.
                    ///
                    /// The bug it catches is a one-character one: "every keys hash we asked about is missing" implemented as a
                    /// subset test is vacuously true of the empty set, so a device holding no keys hashes flags the group
                    /// expired on the strength of a question it never asked
                    let activeHashesByVariant: [ConfigDump.Variant: Set<String>] = [.groupInfo: ["I1"]]

                    /// Assert the premise before the outcome - the case is "a device holding no keys hashes", so if the fixture
                    /// quietly held one this would be testing the info-only case instead
                    expect(activeHashesByVariant[.groupKeys]).to(beNil())

                    let report: ConfigRecovery.DetectionReport = fixture.report(
                        missing: ["I1"],
                        activeHashesByVariant: activeHashesByVariant
                    )

                    expect(report.keysVerdict).to(equal(.noVerdict))

                    /// Not the empty-ask case: the detection *was* conclusive and recovery still proceeds for the non-keys
                    /// config. Only the expired verdict defers
                    expect(report.recoverableMissingHashes).to(equal(["I1"]))

                    /// The reachability control - the same missing set reaches a real verdict the moment a keys hash exists to
                    /// ask about, so `noVerdict` above is a decision rather than an unreached code path
                    let withKeysHash: ConfigRecovery.DetectionReport = fixture.report(
                        missing: ["I1", "K1"],
                        activeHashesByVariant: [.groupInfo: ["I1"], .groupKeys: ["K1"]]
                    )

                    expect(withKeysHash.keysVerdict).to(equal(.expired))

                    /// The verdict is the whole of the behaviour here: `applyKeysVerdictIfNeeded` returns on `noVerdict`
                    /// before any write, so there is no flag to read back
                }
            }
        }

        // MARK: - the ConfigRecovery store
        describe("the ConfigRecovery store") {
            // MARK: -- when checking the level-with-swarm guard
            context("when checking the level-with-swarm guard") {
                // MARK: ---- refuses to recover before our state is known to be level
                it("refuses to recover before our state is known to be level") {
                    /// The hash is detected as missing, but recovery must not run - a device that re-stores before it has
                    /// seen what the swarm holds could put back state which has since been deliberately changed
                    await expect { await fixture.store.localStateIsLevelWithSwarm(swarmPublicKey: fixture.userSwarm) }
                        .to(beFalse())
                    await expect { await fixture.claim(["H2"]) }.to(beNil())
                }

                // MARK: ---- allows recovery once our state is level
                it("allows recovery once our state is level") {
                    await fixture.markLevel(fixture.userSwarm)

                    await expect { await fixture.claim(["H2"]) }.to(equal(["H2"]))
                }

                // MARK: ---- keeps a lossy merge disqualifying however many level marks follow it
                it("keeps a lossy merge disqualifying however many level marks follow it") {
                    /// The case a per-poll fix misses. A config message which parsed but failed to merge has already had its
                    /// `lastHash` advanced past it, so no ordinary poll offers it again - which means the very next poll returns
                    /// no config messages and marks the swarm level. Correcting only the poll where the failure happened leaves
                    /// the wrong state one poll later, indistinguishable from a clean history
                    await fixture.store.markMergeIncompleteForSwarm(swarmPublicKey: fixture.userSwarm)
                    await fixture.markLevel(fixture.userSwarm)

                    await expect { await fixture.store.localStateIsLevelWithSwarm(swarmPublicKey: fixture.userSwarm) }
                        .to(beFalse())
                    await expect { await fixture.claim(["H2"]) }.to(beNil())
                }

                // MARK: ---- schedules a re-fetch after a lossy merge, deferring each further attempt by a doubling delay up to the cap
                it("schedules a re-fetch after a lossy merge, deferring each further attempt by a doubling delay up to the cap") {
                    let base: TimeInterval = ConfigRecovery.baseConfigRefetchBackoff
                    let cap: TimeInterval = ConfigRecovery.maxConfigRefetchBackoff
                    let start: Date = fixture.dependencies.dateNow
                    func begin(at now: Date) async -> Bool {
                        await fixture.store.beginConfigRefetch(
                            swarmPublicKey: fixture.userSwarm,
                            now: now,
                            baseBackoff: base,
                            maxBackoff: cap
                        )
                    }

                    /// A swarm with no lossy merge has nothing to re-fetch
                    await expect { await begin(at: start) }.to(beFalse())

                    await fixture.store.markMergeIncompleteForSwarm(swarmPublicKey: fixture.userSwarm)

                    /// The first attempt is not deferred, and each attempt defers the next by twice as long as the last
                    await expect { await begin(at: start) }.to(beTrue())

                    var attemptStart: Date = start
                    var deferral: TimeInterval = base

                    while deferral < cap {
                        await expect { await begin(at: attemptStart.addingTimeInterval(deferral - 1)) }.to(beFalse())
                        attemptStart = attemptStart.addingTimeInterval(deferral)
                        await expect { await begin(at: attemptStart) }.to(beTrue())
                        deferral *= 2
                    }

                    /// Past the cap the deferral holds at the cap, and the attempts never run out
                    for _ in 0..<2 {
                        await expect { await begin(at: attemptStart.addingTimeInterval(cap - 1)) }.to(beFalse())
                        attemptStart = attemptStart.addingTimeInterval(cap)
                        await expect { await begin(at: attemptStart) }.to(beTrue())
                    }
                }

                // MARK: ---- makes the swarm level again only through the current poll's completed re-fetch
                it("makes the swarm level again only through the current poll's completed re-fetch") {
                    await fixture.store.markMergeIncompleteForSwarm(swarmPublicKey: fixture.userSwarm)

                    let refetchToken: ConfigRecovery.PollToken = await fixture.store.beginPoll(swarmPublicKey: fixture.userSwarm)
                    await expect {
                        await fixture.store.beginConfigRefetch(
                            swarmPublicKey: fixture.userSwarm,
                            now: fixture.dependencies.dateNow,
                            baseBackoff: ConfigRecovery.baseConfigRefetchBackoff,
                            maxBackoff: ConfigRecovery.maxConfigRefetchBackoff
                        )
                    }.to(beTrue())

                    /// A quiet answer to the re-fetch poll marks it level, but only the completed re-fetch ends the withdrawal
                    await fixture.store.markLocalStateLevelWithSwarm(swarmPublicKey: fixture.userSwarm, token: refetchToken)
                    await expect { await fixture.store.localStateIsLevelWithSwarm(swarmPublicKey: fixture.userSwarm) }
                        .to(beFalse())

                    /// A re-fetch poll that is no longer the current poll can't end it either
                    let laterToken: ConfigRecovery.PollToken = await fixture.store.beginPoll(swarmPublicKey: fixture.userSwarm)
                    await fixture.store.completeConfigRefetch(swarmPublicKey: fixture.userSwarm, token: refetchToken)
                    await expect { await fixture.store.localStateIsLevelWithSwarm(swarmPublicKey: fixture.userSwarm) }
                        .to(beFalse())

                    await fixture.store.completeConfigRefetch(swarmPublicKey: fixture.userSwarm, token: laterToken)
                    await expect { await fixture.store.localStateIsLevelWithSwarm(swarmPublicKey: fixture.userSwarm) }
                        .to(beTrue())
                    await expect {
                        await fixture.store.localStateIsLevelWithSwarm(swarmPublicKey: fixture.userSwarm, asOf: laterToken)
                    }.to(beTrue())

                    /// Nothing is left to re-fetch
                    await expect {
                        await fixture.store.beginConfigRefetch(
                            swarmPublicKey: fixture.userSwarm,
                            now: fixture.dependencies.dateNow.addingTimeInterval(ConfigRecovery.maxConfigRefetchBackoff),
                            baseBackoff: ConfigRecovery.baseConfigRefetchBackoff,
                            maxBackoff: ConfigRecovery.maxConfigRefetchBackoff
                        )
                    }.to(beFalse())
                }

                // MARK: ---- does not end the withdrawal when a deferral passes without a re-fetch
                it("does not end the withdrawal when a deferral passes without a re-fetch") {
                    await fixture.store.markMergeIncompleteForSwarm(swarmPublicKey: fixture.userSwarm)
                    _ = await fixture.store.beginConfigRefetch(
                        swarmPublicKey: fixture.userSwarm,
                        now: fixture.dependencies.dateNow,
                        baseBackoff: ConfigRecovery.baseConfigRefetchBackoff,
                        maxBackoff: ConfigRecovery.maxConfigRefetchBackoff
                    )

                    fixture.dependencies.dateNow = fixture.dependencies.dateNow
                        .addingTimeInterval(ConfigRecovery.maxConfigRefetchBackoff * 2)
                    await fixture.markLevel(fixture.userSwarm)

                    await expect { await fixture.store.localStateIsLevelWithSwarm(swarmPublicKey: fixture.userSwarm) }
                        .to(beFalse())
                    await expect { await fixture.claim(["H2"]) }.to(beNil())
                }

                // MARK: ---- keeps a lossy merge scoped to the swarm it happened on
                it("keeps a lossy merge scoped to the swarm it happened on") {
                    await fixture.markLevel(fixture.userSwarm)
                    await fixture.store.markMergeIncompleteForSwarm(swarmPublicKey: fixture.groupSwarm)

                    /// The positive half - the unaffected swarm still recovers, so this isn't disqualifying everything
                    await expect { await fixture.claim(["H1"]) }.to(equal(["H1"]))
                }

                // MARK: ---- does not let one swarm's clean poll satisfy another's precondition
                it("does not let one swarm's clean poll satisfy another's precondition") {
                    /// The precondition is *per swarm*, and a flat "we have polled successfully this session" flag passes
                    /// every other test in this file while failing only this one - the not-yet-polled test never notices,
                    /// because it asserts the state before any poll has happened, which a global flag also gets right.
                    ///
                    /// The failure it guards against is the whole point of the precondition: polling swarm A tells us nothing
                    /// about whether we have taken in what swarm B holds, so recovering B on the strength of A's poll is exactly
                    /// the "re-store before we have seen the current state" case
                    await fixture.markLevel(fixture.userSwarm)

                    /// The positive half, so this cannot pass by nothing running at all
                    await expect { await fixture.claim(["H1"]) }.to(equal(["H1"]))
                    await expect { await fixture.store.localStateIsLevelWithSwarm(swarmPublicKey: fixture.groupSwarm) }
                        .to(beFalse())
                    await expect { await fixture.claim(["H2"], swarmPublicKey: fixture.groupSwarm) }.to(beNil())
                }
            }

            // MARK: -- when a hash has already been stored
            context("when a hash has already been stored") {
                beforeEach {
                    await fixture.markLevel(fixture.userSwarm)
                    _ = await fixture.claim(["H2"])
                    await fixture.release(claimed: ["H2"], stored: ["H2"], retryable: [])
                }

                // MARK: ---- does not store it again straight away
                it("does not store it again straight away") {
                    /// A later poll reports the same hash missing again - which will happen, because the swarm takes time to
                    /// replicate the re-store - and it must not be sent a second time
                    await expect { await fixture.claim(["H2"]) }.to(beNil())
                }

                // MARK: ---- stores it again once the bar interval has elapsed
                it("stores it again once the bar interval has elapsed") {
                    /// The bar is bounded in time, not scoped to the session. A session can outlive the 30-day TTL - a
                    /// backgrounded mobile client, or a desktop client which has no foreground gate - and in that window a hash
                    /// barred after a *successful* store can expire from the swarm a second time. A session-scoped bar blocks
                    /// the very recovery that would put it back, and the excluded population is long-lived sessions, which is
                    /// exactly where configs expire.
                    ///
                    /// Driven by advancing the clock, not by rebuilding the store: a fresh store would have no bar at all,
                    /// so that version of this test passes against a session-scoped implementation and proves nothing
                    await expect { await fixture.claim(["H2"], now: fixture.now.addingTimeInterval(3599)) }.to(beNil())
                    await expect { await fixture.claim(["H2"], now: fixture.now.addingTimeInterval(3601)) }
                        .to(equal(["H2"]))
                }

                // MARK: ---- prunes lapsed bars so the map cannot grow across a long session
                it("prunes lapsed bars so the map cannot grow across a long session") {
                    /// Varies the key rather than repeating the operation. Settling the *same* hash twice overwrites one
                    /// map entry, so a size assertion never moves whether or not anything is pruned - the measuring-nothing
                    /// output is identical to the success output. The leak lives in accumulation across *distinct* keys, and in
                    /// production the keys genuinely rotate: a re-pushed config occupies new hashes.
                    ///
                    /// Asserted by naming the entry that must be gone rather than by a bare count, since a count also moves for
                    /// reasons unrelated to pruning
                    await fixture.release(claimed: ["OLD-1"], stored: ["OLD-1"], retryable: [])

                    let later: Date = fixture.now.addingTimeInterval(3601)
                    await fixture.release(claimed: ["NEW-1"], stored: ["NEW-1"], retryable: [], now: later)

                    /// The lapsed entry is gone - it is claimable again, which is only true if it is no longer barred...
                    await expect { await fixture.claim(["OLD-1"], now: later) }.to(equal(["OLD-1"]))

                    /// ...while the fresh one is still held
                    await expect { await fixture.claim(["NEW-1"], now: later) }.to(beNil())
                }

                // MARK: ---- still accepts a different hash straight away
                it("still accepts a different hash straight away") {
                    await expect { await fixture.claim(["H2", "H3"]) }.to(equal(["H3"]))
                }
            }

            // MARK: -- when a guard ruled a hash out
            context("when a guard ruled a hash out") {
                beforeEach {
                    await fixture.markLevel(fixture.userSwarm)
                    _ = await fixture.claim(["H2"])

                    /// Neither stored nor retryable - which is what a guard reaching a decision looks like
                    await fixture.release(claimed: ["H2"], stored: [], retryable: [])
                }

                // MARK: ---- does not re-inspect it on the next poll
                it("does not re-inspect it on the next poll") {
                    /// This constrains the "a thrown inspection stays retryable" rule from the other side: that says *don't*
                    /// bar without a verdict, this says *do* bar on a real one. A fix for either that overshoots breaks the
                    /// other, and nothing else in the suite pins that boundary
                    await expect { await fixture.claim(["H2"]) }.to(beNil())
                }

                // MARK: ---- costs the swarm no backoff
                it("costs the swarm no backoff") {
                    /// A guard-only pass must be free - otherwise hashes a guard has already settled crowd out the retryable
                    /// ones by consuming the retry budget of genuinely retryable hashes on the same swarm
                    await expect { await fixture.claim(["H6"]) }.to(equal(["H6"]))
                }
            }

            // MARK: -- when an attempt fails
            context("when an attempt fails") {
                beforeEach {
                    await fixture.markLevel(fixture.userSwarm)
                    _ = await fixture.claim(["H2"])
                    await fixture.release(claimed: ["H2"], stored: [], retryable: ["H2"])
                }

                // MARK: ---- retries the hash whose store failed
                it("retries the hash whose store failed") {
                    /// The companion to the stored-hash test above, and the pair is the point: that one asserts a stored
                    /// hash isn't stored again, which passes just as happily on an implementation that bars a hash the
                    /// moment it is *dispatched*. Only this direction catches the over-holding version.
                    ///
                    /// A store that failed is not a re-store, so barring it would withdraw recovery from a device with a
                    /// genuinely expired config for a whole bar interval on the strength of one network blip
                    await expect { await fixture.claim(["H2"], now: fixture.now.addingTimeInterval(61)) }
                        .to(equal(["H2"]))
                }

                // MARK: ---- backs off before trying the swarm again
                it("backs off before trying the swarm again") {
                    await expect { await fixture.claim(["H2", "H3"]) }.to(beNil())
                    await expect { await fixture.claim(["H2", "H3"], now: fixture.now.addingTimeInterval(61)) }
                        .to(equal(["H2", "H3"]))
                }

                // MARK: ---- doubles the deferral on each consecutive failure
                it("doubles the deferral on each consecutive failure") {
                    /// One failure has already happened, so the deferral is 60s. Each further failed round doubles it, which
                    /// matters most on a client with no foreground gate - there "for the session" means days, and a flat 60s
                    /// would be ~1,440 rounds per swarm per day
                    let second: Date = fixture.now.addingTimeInterval(61)
                    _ = await fixture.claim(["H2"], now: second)
                    await fixture.release(claimed: ["H2"], stored: [], retryable: ["H2"], now: second)

                    /// 2nd failure -> 120s, so the second wait is strictly longer than the first
                    await expect { await fixture.claim(["H2"], now: second.addingTimeInterval(119)) }.to(beNil())
                    await expect { await fixture.claim(["H2"], now: second.addingTimeInterval(121)) }
                        .to(equal(["H2"]))
                }

                // MARK: ---- never stops retrying, however many rounds have failed
                it("never stops retrying, however many rounds have failed") {
                    /// The growth is a deferral, not a cap. An implementation that treats consecutive failures as a budget
                    /// would pass every other test here while permanently abandoning the swarm - which is the question worth
                    /// asking of every guard in this file: *which population does it exclude?* Here it is the swarms that have
                    /// failed the most, which are exactly the ones whose configs are most likely to be gone
                    var when: Date = fixture.now

                    for _ in 0..<20 {
                        when = when.addingTimeInterval(1801)
                        _ = await fixture.claim(["H2"], now: when)
                        await fixture.release(claimed: ["H2"], stored: [], retryable: ["H2"], now: when)
                    }

                    await expect { await fixture.claim(["H2"], now: when.addingTimeInterval(1801)) }
                        .to(equal(["H2"]))
                }

                // MARK: ---- resets the deferral once a store succeeds
                it("resets the deferral once a store succeeds") {
                    /// Any success resets the growth - and that can't loop, because a stored hash is barred, so successes only
                    /// ever move in one direction
                    let second: Date = fixture.now.addingTimeInterval(61)
                    _ = await fixture.claim(["H2"], now: second)
                    await fixture.release(claimed: ["H2"], stored: ["H2"], retryable: [], now: second)

                    /// No deferral at all after a success, so a newly-detected hash is immediately claimable
                    await expect { await fixture.claim(["H5"], now: second.addingTimeInterval(1)) }
                        .to(equal(["H5"]))
                }
            }

            // MARK: -- when an inspection threw between two failed rounds
            context("when an inspection threw between two failed rounds") {
                // MARK: ---- leaves the backoff growth where it was
                it("leaves the backoff growth where it was") {
                    /// A round that only failed to inspect attempted nothing, so it must not count as a failure - and must not
                    /// count as a success either. Resetting the growth there would let a swarm whose stores keep failing drop
                    /// back to the shortest deferral every time an inspection happens to throw in between
                    await fixture.markLevel(fixture.userSwarm)
                    _ = await fixture.claim(["H2"])
                    await fixture.release(claimed: ["H2"], stored: [], retryable: ["H2"])

                    let second: Date = fixture.now.addingTimeInterval(61)
                    _ = await fixture.claim(["H2"], now: second)
                    await fixture.release(claimed: ["H2"], stored: [], retryable: [], uninspected: ["H2"], now: second)

                    let third: Date = second.addingTimeInterval(1)
                    await expect { await fixture.claim(["H2"], now: third) }.to(equal(["H2"]))
                    await fixture.release(claimed: ["H2"], stored: [], retryable: ["H2"], now: third)

                    /// Second consecutive failure, so 120s - a reset in between would have made it 60s
                    await expect { await fixture.claim(["H2"], now: third.addingTimeInterval(61)) }.to(beNil())
                    await expect { await fixture.claim(["H2"], now: third.addingTimeInterval(121)) }.to(equal(["H2"]))
                }
            }

            // MARK: -- when limiting concurrency
            context("when limiting concurrency") {
                // MARK: ---- won't claim the same swarm twice at once
                it("won't claim the same swarm twice at once") {
                    await fixture.markLevel(fixture.userSwarm)

                    await expect { await fixture.claim(["H1", "H2"]) }.toNot(beNil())
                    await expect { await fixture.claim(["H1", "H2"]) }.to(beNil())
                }

                // MARK: ---- won't exceed the concurrent swarm limit
                it("won't exceed the concurrent swarm limit") {
                    for key in ["05a", "05b", "05c"] {
                        await fixture.markLevel(key)
                    }

                    await expect { await fixture.claim(["Ha"], swarmPublicKey: "05a", maxConcurrentSwarms: 2) }
                        .toNot(beNil())
                    await expect { await fixture.claim(["Hb"], swarmPublicKey: "05b", maxConcurrentSwarms: 2) }
                        .toNot(beNil())
                    await expect { await fixture.claim(["Hc"], swarmPublicKey: "05c", maxConcurrentSwarms: 2) }
                        .to(beNil())
                }
            }
        }

        // MARK: - generating recovery data
        describe("generating recovery data") {
            // MARK: -- includes a clean config whose hash the swarm has lost
            it("includes a clean config whose hash the swarm has lost") {
                let result: [LibSession.ConfigRecoveryData] = fixture.recoveryData(missing: ["HASH-INFO"])

                expect(result.count).to(equal(1))
                expect(result.first?.variant).to(equal(.groupInfo))
                expect(result.first?.missingHashes).to(equal(["HASH-INFO"]))
                expect(result.first?.allHashes).to(equal(["HASH-INFO"]))
                expect(result.first?.data.isEmpty).to(beFalse())
            }

            // MARK: -- leaves the sequence number untouched
            it("leaves the sequence number untouched") {
                /// Recovery must not be a new revision - if generating the data bumped the seqno it would trigger a merge on
                /// every other device, which is the entire thing this design avoids
                let before: Int64 = fixture.currentSeqNo()
                let result: [LibSession.ConfigRecoveryData] = fixture.recoveryData(missing: ["HASH-INFO"])
                let after: Int64 = fixture.currentSeqNo()

                expect(result.first?.seqNo).to(equal(before))
                expect(after).to(equal(before))
                expect(LibSession.Config.groupInfo(fixture.groupInfoConf).needsPush).to(beFalse())
            }

            // MARK: -- re-stores every part of a multipart config
            it("re-stores every part of a multipart config") {
                /// `libSession` returns `active_hashes()` as an unordered set, so a part hash cannot be mapped back to its
                /// index in `push()`'s vector - every part of an affected config is re-stored rather than just the missing
                /// ones. Storing a part which is still present is a no-op TTL refresh, so this is safe
                let result: [LibSession.ConfigRecoveryData] = fixture.recoveryData(missing: ["HASH-INFO"])

                expect(result.first?.data.count).to(equal(1))
                expect(result.first?.allHashes).to(equal(["HASH-INFO"]))
            }

            // MARK: -- re-stores for a non-admin member
            it("re-stores for a non-admin member") {
                /// A member's dump retains the admin's signature, so its re-store reproduces byte-identical bytes and the
                /// storage server accepts it under member auth - group recovery does not need an admin online
                /// Positive proof the fixture really is the member view rather than the admin one
                expect(fixture.memberConfigIsReadOnly()).to(beTrue())

                let result: [LibSession.ConfigRecoveryData] = fixture.memberRecoveryData(missing: ["HASH-MEMBER"])

                expect(result.count).to(equal(1))
                expect(result.first?.data.isEmpty).to(beFalse())

                /// A read-only config never gets the obsolete-hash list handed back, so a member can re-store but never prune
                expect(result.first?.obsoleteHashes).to(beEmpty())
            }

            // MARK: -- generates keys recovery data from the retained bytes
            it("generates keys recovery data from the retained bytes") {
                /// `libSession` retains each active keys message verbatim, so the bytes can be pushed back unchanged -
                /// same hash, no signature required - which is what lets a *member* repair a group's keys, and is why a keys
                /// config is recoverable at all despite never being re-generatable from a dump.
                ///
                /// The premise is asserted first: if the config held no active hashes this would return empty for an
                /// entirely different reason and pass without exercising anything
                expect(fixture.keysOnlyActiveHashes()).to(equal(["HASH-KEYS"]))

                let inspection: LibSession.ConfigRecoveryInspection = fixture.keysOnlyInspection(missing: ["HASH-KEYS"])

                expect(inspection.data.count).to(equal(1))
                expect(inspection.data.first?.variant).to(equal(.groupKeys))
                expect(inspection.data.first?.missingHashes).to(equal(["HASH-KEYS"]))

                /// The retained bytes actually came back - an empty payload would re-store nothing while looking like success
                expect(inspection.data.first?.data.count).to(equal(1))
                expect(inspection.data.first?.data.first?.isEmpty).to(beFalse())

                /// A keys message carries no obsolete-hash list, so this path issues no delete at all
                expect(inspection.data.first?.obsoleteHashes).to(beEmpty())

                /// And it is a settled answer, not a deferred one
                expect(inspection.inspectionFailedHashes).to(beEmpty())
            }

            // MARK: -- skips a hash which is no longer one of the config's active hashes
            it("skips a hash which is no longer one of the config's active hashes") {
                /// Only re-store what the device believes is current - a superseded hash has no business being put back
                expect(fixture.recoveryData(missing: ["HASH-OBSOLETE"])).to(beEmpty())
            }

            // MARK: -- skips a group which was kicked
            it("skips a group which was kicked") {
                try fixture.libSessionCache.markAsKicked(groupSessionIds: [fixture.groupSwarm])

                expect(fixture.libSessionCache.wasKickedFromGroup(groupSessionId: fixture.groupSessionId)).to(beTrue())

                /// Re-storing is impossible anyway - the credentials were cleared and the subaccount token revoked - so
                /// attempting it would only generate auth failures
                expect(fixture.recoveryData(missing: ["HASH-INFO"])).to(beEmpty())
            }

            // MARK: -- skips a group which was destroyed
            it("skips a group which was destroyed") {
                fixture.markGroupDestroyed()

                expect(fixture.libSessionCache.groupIsDestroyed(groupSessionId: fixture.groupSessionId)).to(beTrue())
                expect(fixture.recoveryData(missing: ["HASH-INFO"])).to(beEmpty())
            }

            // MARK: -- skips a config with unpushed local changes
            it("skips a config with unpushed local changes") {
                /// Recovery re-uploads state which already exists, it never creates new state - a dirty config will be stored
                /// under a new hash by the pending `ConfigurationSyncJob` anyway
                groups_info_set_name(fixture.groupInfoConf, "ChangedName")

                expect(LibSession.Config.groupInfo(fixture.groupInfoConf).needsPush).to(beTrue())
                expect(fixture.recoveryData(missing: ["HASH-INFO"])).to(beEmpty())

                /// This cannot isolate the `needsPush` guard *for this config*, and the mechanism is narrower than it
                /// looks. `ConfigBase::set_state` moves `_curr_hashes` into `_old_hashes` and clears it on the first change
                /// away from Clean - so a dirtied config has no *current* hashes, the intersection is empty, and it is excluded
                /// one step before `needsPush` is consulted. Deleting that guard leaves this test passing; measured.
                ///
                /// But `active_hashes()` is `_curr_hashes` UNION the parts of any pending multipart set (`!part.done &&
                /// part.expiry > now`), and `set_state` does not touch those. So a config that goes dirty *while a multipart
                /// set is still arriving* keeps a non-empty active-hash list, can intersect a genuinely missing part hash, and
                /// reaches `needsPush` - which is load-bearing in exactly that case, not redundant in general.
                ///
                /// The assertion below therefore holds *because this fixture has no multipart set in flight*, which is the
                /// ordinary case, and not because dirtying empties active hashes as a rule. It is still a useful tripwire for
                /// the curr-hash clearing; it is not a claim that the guard is dead code
                expect(fixture.libSessionCache.activeHashesByVariant(for: fixture.groupSwarm)[.groupInfo]).to(beEmpty())
            }

            // MARK: -- reports a lossy merge rather than treating it as level with the swarm
            it("reports a lossy merge rather than treating it as level with the swarm") {
                /// Merging deliberately tolerates an individual message failing - one undecryptable config must not fail a
                /// whole poll - so a successful call is not proof we incorporated what the swarm sent. A poll that dropped
                /// a config message is exactly the state where our view is knowably stale, which is what the level-with-swarm
                /// precondition exists to catch
                let result = try fixture.mergeOneGoodOneGarbage()

                /// It did not throw - which is the whole trap - but it reports taking in exactly one of the two
                ///
                /// Asserted as `1` rather than "fewer than 2" deliberately: if the good message failed too this would still be
                /// under 2 while demonstrating nothing about a *partial* merge
                expect(result.mergedCount).to(equal(1))
            }

            // MARK: -- does nothing when no hashes are missing
            it("does nothing when no hashes are missing") {
                expect(fixture.recoveryData(missing: [])).to(beEmpty())
            }

            // MARK: -- keeps a thrown inspection retryable rather than treating it as a verdict
            it("keeps a thrown inspection retryable rather than treating it as a verdict") {
                /// A guard says "this must not be re-stored"; a thrown inspection says nothing at all. Collapsing the two bars
                /// a hash permanently on a transient error, which is why they are separate fields rather than one optional
                let inspection: LibSession.ConfigRecoveryInspection = LibSession.ConfigRecoveryInspection(
                    data: [],
                    inspectionFailedHashes: ["HASH-THREW"]
                )

                expect(inspection.data).to(beEmpty())
                expect(inspection.inspectionFailedHashes).to(equal(["HASH-THREW"]))
            }
        }

        // MARK: - backfilling keys bytes
        ///
        /// Retention captures a keys message's bytes when it is loaded, so a group that loaded its keys before
        /// retention existed holds the key and the hash and nothing behind them. Re-loading the message fixes that - the merge
        /// takes `insert_key`'s early return, a no-op for key state, and still captures the bytes.
        describe("backfilling keys bytes") {
            @TestState var fetchCount: Int! = 0

            // MARK: -- captures bytes for a hash it holds no bytes for
            it("captures bytes for a hash it holds no bytes for") {
                /// The device also holds a `groupInfo` hash on purpose - with keys hashes alone the empty-ask rule would be in
                /// play and this would be measuring the empty-ask rule instead
                try await fixture.stubBackfill(activeKeys: ["K1"], withBytes: [])

                await fixture.backfill { _ in fetchCount += 1; return [fixture.keysMessage(hash: "K1")] }

                /// It went and looked...
                expect(fetchCount).to(equal(1))

                /// ...and fed what it found through the ordinary load path, which is where retention happens. Asserting the
                /// merge rather than the fetch is the point: a fetch that never merges captures nothing
                await fixture.mockLibSessionCache
                    .verify { try $0.handleConfigMessages(.any, swarmPublicKey: .any, messages: .any) }
                    .wasCalled(exactly: 1, timeout: .milliseconds(500))
            }

            // MARK: -- records the attempt even when the swarm has nothing
            it("records the attempt even when the swarm has nothing") {
                /// The keys message has expired from the swarm too, so there is nothing to capture. Without recording the
                /// attempt this group re-reads the namespace on every poll forever - which is the case the bar exists for,
                /// and the one where the read is never going to succeed
                try await fixture.stubBackfill(activeKeys: ["K1"], withBytes: [])

                /// Every node answered and none had it, so this is a failure - and the next poll inside the bar does not
                /// look again
                await expect { await fixture.backfill { _ in fetchCount += 1; return [] } }.to(equal(.failed))
                await expect { await fixture.backfill { _ in fetchCount += 1; return [] } }.to(equal(.notAttempted))

                /// Twice asked, once fetched - the bar is claimed by the attempt, not by its result
                expect(fetchCount).to(equal(1))

                /// And it lapses. Asserting the block alone passes a *permanent* block, which would be a different bug
                /// with the same green: a group whose keys later return to the swarm would never be looked at again
                fixture.dependencies.dateNow = fixture.now.addingTimeInterval(3601)

                await fixture.backfill { _ in fetchCount += 1; return [] }

                expect(fetchCount).to(equal(2))

                /// And nothing was merged, so this is the bar rather than a silent success
                await fixture.mockLibSessionCache
                    .verify { try $0.handleConfigMessages(.any, swarmPublicKey: .any, messages: .any) }
                    .wasNotCalled(timeout: .milliseconds(100))
            }

            // MARK: -- captures from another node when the first has nothing
            it("captures from another node when the first has nothing") {
                /// One node lacking the message says nothing about the others, and every other member's poll renews its TTL
                /// on the nodes that do hold it
                try await fixture.stubBackfill(activeKeys: ["K1"], withBytes: [])
                var bytesReads: Int = 0
                try await fixture.mockLibSessionCache
                    .when { $0.recoverableKeysHashes(for: .any) }
                    .thenReturn { _ in
                        bytesReads += 1
                        return (bytesReads == 1 ? [] : ["K1"])
                    }
                var asked: [String] = []

                let outcome: ConfigRecovery.KeysBackfillOutcome = await fixture.backfill(
                    nodes: [fixture.node("a"), fixture.node("b"), fixture.node("c")]
                ) { node in
                    asked.append(node.ed25519PubkeyHex)
                    return (node == fixture.node("b") ? [fixture.keysMessage(hash: "K1")] : [])
                }

                expect(outcome).to(equal(.captured))

                /// It stopped once nothing was missing
                expect(asked).to(equal([fixture.node("a").ed25519PubkeyHex, fixture.node("b").ed25519PubkeyHex]))
            }

            // MARK: -- is inconclusive when a node did not answer
            it("is inconclusive when a node did not answer") {
                /// The node that timed out may be the one holding the message, so nothing here says nobody has it
                try await fixture.stubBackfill(activeKeys: ["K1"], withBytes: [])

                let outcome: ConfigRecovery.KeysBackfillOutcome = await fixture.backfill(
                    nodes: [fixture.node("a"), fixture.node("b")]
                ) { node in
                    guard node != fixture.node("b") else { throw TestError.mock }

                    return []
                }

                expect(outcome).to(equal(.inconclusive))
            }

            // MARK: -- is inconclusive when the swarm cannot be looked up
            it("is inconclusive when the swarm cannot be looked up") {
                /// No node was asked, so nothing says the bytes are gone - and the attempt still claims the bar, so a lookup
                /// that keeps failing is retried hourly rather than every poll
                try await fixture.stubBackfill(activeKeys: ["K1"], withBytes: [])

                let outcome: ConfigRecovery.KeysBackfillOutcome = await ConfigRecovery.backfillKeysIfNeeded(
                    swarmPublicKey: fixture.groupSwarm,
                    keysVerdict: .noVerdict,
                    swarm: { throw TestError.mock },
                    fetchKeysMessages: { _ in [] },
                    using: fixture.dependencies
                )

                expect(outcome).to(equal(.inconclusive))
                await expect { await fixture.backfill { _ in [] } }.to(equal(.notAttempted))
            }

            // MARK: -- is inconclusive when fetched bytes cannot be taken in
            it("is inconclusive when fetched bytes cannot be taken in") {
                /// A node that returned the message is not a node that lacks it. If the merge fails, those bytes may be the
                /// ones missing, so the attempt proves nothing
                try await fixture.stubBackfill(activeKeys: ["K1"], withBytes: [])
                try await fixture.mockLibSessionCache
                    .when { try $0.handleConfigMessages(.any, swarmPublicKey: .any, messages: .any) }
                    .thenThrow(TestError.mock)

                let outcome: ConfigRecovery.KeysBackfillOutcome = await fixture.backfill { _ in
                    [fixture.keysMessage(hash: "K1")]
                }

                expect(outcome).to(equal(.inconclusive))
            }

            // MARK: -- does not fetch at all when the bytes are already held
            it("does not fetch at all when the bytes are already held") {
                /// The trigger is bytes-absent, not keys-related. A backfill that fires regardless still passes the capture
                /// test, so this is the test that separates "runs when it should" from "runs always" - and running always
                /// means a whole-swarm read every hour for every healthy group
                try await fixture.stubBackfill(activeKeys: ["K1"], withBytes: ["K1"])

                await fixture.backfill { _ in fetchCount += 1; return [fixture.keysMessage(hash: "K1")] }

                expect(fetchCount).to(equal(0))
            }

            // MARK: -- does not fetch a hash whose bytes libSession dropped under its retention rules
            it("does not fetch a hash whose bytes libSession dropped under its retention rules") {
                /// libSession would drop the bytes again as soon as the fetched message loaded, so a fetch here would read the
                /// whole swarm every hour and capture nothing.
                try await fixture.stubBackfill(activeKeys: ["K-OLD"], withBytes: [])
                try await fixture.mockLibSessionCache.when { $0.unretainedKeysHashes(for: .any) }.thenReturn(["K-OLD"])

                await expect { await fixture.backfill { _ in fetchCount += 1; return [] } }.to(equal(.notAttempted))
                expect(fetchCount).to(equal(0))
            }

            // MARK: -- does not fetch in the background, and leaves the bar for the foreground
            it("does not fetch in the background, and leaves the bar for the foreground") {
                /// A whole-swarm read is the costliest request this feature makes and the likeliest to be cut off in a
                /// background window
                try await fixture.stubBackfill(activeKeys: ["K1"], withBytes: [])
                try await fixture.mockAppContext
                    .when { $0.reportedApplicationState }
                    .thenReturn(UIApplication.State.background)

                await expect { await fixture.backfill { _ in fetchCount += 1; return [] } }.to(equal(.notAttempted))
                expect(fetchCount).to(equal(0))

                /// Refused before the bar is claimed, so the foreground poll straight after is free to run. Without this half
                /// a refusal that also spent the hour would pass
                try await fixture.foreground()

                await expect { await fixture.backfill { _ in fetchCount += 1; return [] } }.to(equal(.failed))
                expect(fetchCount).to(equal(1))
            }

            // MARK: -- feeds the ordinary re-store path rather than replacing it
            it("feeds the ordinary re-store path rather than replacing it") {
                /// The backfill restores the input and recovery does the work. A backfill that also re-stored would
                /// duplicate recovery, so this pins both halves: the hashes it captured are now offerable to recovery, and the
                /// backfill itself consumed none of recovery's budget for them
                try await fixture.stubBackfill(activeKeys: ["K1"], withBytes: [])

                await fixture.backfill { _ in fetchCount += 1; return [fixture.keysMessage(hash: "K1")] }

                /// A later poll finding those hashes gone now has bytes to work with, which it did not before
                let report: ConfigRecovery.DetectionReport = ConfigRecovery.DetectionReport(
                    detection: .checked(missingHashes: ["K1"]),
                    activeHashesByVariant: [.groupKeys: ["K1"], .groupInfo: ["I1"]],
                    recoverableKeysHashes: ["K1"]
                )

                expect(report.keysHashesDecidingExpiry).to(equal(["K1"]))
                expect(report.keysVerdict).to(equal(.noVerdict))

                /// And the backfill did not bar the hash for re-store - it is a read, not an attempt at the repair
                await expect { await fixture.isStillRetryable("K1") }.to(beTrue())

                /// Both halves, because either alone is satisfiable by the wrong implementation. A zero store count
                /// passes an implementation that stored *instead of* fetching, and a fetch count alone says nothing about
                /// whether it also re-stored. The backfill is exactly one read and no writes to the swarm
                expect(fetchCount).to(equal(1))
                await fixture.mockNetwork
                    .verify {
                        try await $0.send(
                            endpoint: MockEndpoint.any,
                            destination: .any,
                            body: .any,
                            category: .any,
                            requestTimeout: .any,
                            overallTimeout: .any
                        )
                    }
                    .wasNotCalled(timeout: .milliseconds(100))
            }
        }

        // MARK: - giving up on a keys backfill
        ///
        /// Every node answers every attempt here with nothing, so each attempt that runs fails, unless a test says otherwise
        describe("giving up on a keys backfill") {
            @TestState var fetchCount: Int! = 0

            beforeEach {
                try await fixture.stubBackfill(activeKeys: ["K1"], withBytes: [])
            }

            // MARK: -- stops asking for a hash after two failures an hour apart, across a relaunch
            it("stops asking for a hash after two failures an hour apart, across a relaunch") {
                let start: Date = fixture.now
                var outcomes: [ConfigRecovery.KeysBackfillOutcome] = []

                for offset in [0, 3601, 7202] as [TimeInterval] {
                    fixture.dependencies.dateNow = start.addingTimeInterval(offset)
                    outcomes.append(await fixture.backfill { _ in fetchCount += 1; return [] })
                }

                /// The relaunch empties the in-memory bar, so only the persisted give-up can refuse this one
                fixture.relaunch()
                fixture.dependencies.dateNow = start.addingTimeInterval(10803)
                outcomes.append(await fixture.backfill { _ in fetchCount += 1; return [] })

                expect(outcomes).to(equal([.failed, .failed, .notAttempted, .notAttempted]))
                expect(fetchCount).to(equal(2))
            }

            // MARK: -- still asks for a hash it has not given up on
            it("still asks for a hash it has not given up on") {
                let start: Date = fixture.now
                await expect { await fixture.failBackfillTwice(from: start) }.to(equal([.failed, .failed]))

                try await fixture.stubBackfill(activeKeys: ["K1", "K2"], withBytes: [])
                fixture.dependencies.dateNow = start.addingTimeInterval(7202)

                await expect { await fixture.backfill { _ in fetchCount += 1; return [] } }.to(equal(.failed))
                expect(fetchCount).to(equal(1))
            }

            // MARK: -- never records a failure for a hash whose bytes libSession dropped under its retention rules
            it("never records a failure for a hash whose bytes libSession dropped under its retention rules") {
                /// The backfill still runs twice for `K1`, which has no bytes for another reason, and both attempts fail. Only
                /// `K1` may be recorded, because the backfill never asked any node for `K-OLD`.
                try await fixture.stubBackfill(activeKeys: ["K1", "K-OLD"], withBytes: [])
                try await fixture.mockLibSessionCache.when { $0.unretainedKeysHashes(for: .any) }.thenReturn(["K-OLD"])

                await expect { await fixture.failBackfillTwice(from: fixture.now) }.to(equal([.failed, .failed]))

                let giveUps: ConfigRecovery.KeysBackfillGiveUps? = try await fixture.mockStorage.read { db in
                    ConfigRecovery.keysBackfillGiveUps(db, swarmPublicKey: fixture.groupSwarm)
                }
                expect(giveUps?.givenUp).to(equal(["K1"]))
                expect(giveUps.map { Set($0.firstFailures.keys) }).toNot(contain("K-OLD"))
            }

            // MARK: -- counts two failures inside one bar once
            it("counts two failures inside one bar once") {
                /// A relaunch before each attempt clears the bar, as it is for an app relaunched more often than hourly
                let start: Date = fixture.now
                var outcomes: [ConfigRecovery.KeysBackfillOutcome] = []

                for offset in [0, 600, 3601, 3700] as [TimeInterval] {
                    fixture.relaunch()
                    fixture.dependencies.dateNow = start.addingTimeInterval(offset)
                    outcomes.append(await fixture.backfill { _ in fetchCount += 1; return [] })
                }

                expect(outcomes).to(equal([.failed, .failed, .failed, .notAttempted]))
            }

            // MARK: -- does not count an attempt a node did not answer
            it("does not count an attempt a node did not answer") {
                let start: Date = fixture.now
                var outcomes: [ConfigRecovery.KeysBackfillOutcome] = []

                for offset in [0, 3601, 7202, 10803] as [TimeInterval] {
                    fixture.dependencies.dateNow = start.addingTimeInterval(offset)
                    outcomes.append(
                        await fixture.backfill { _ in
                            fetchCount += 1

                            guard fetchCount > 1 else { throw TestError.mock }

                            return []
                        }
                    )
                }

                expect(outcomes).to(equal([.inconclusive, .failed, .failed, .notAttempted]))
            }

            // MARK: -- keeps asking as an admin whose every keys hash is missing
            it("keeps asking as an admin whose every keys hash is missing") {
                /// The rekey acts only on a failed backfill from its own poll, and this admin is the one device that can
                /// rekey
                try await fixture.mockLibSessionCache.when { $0.isAdmin(groupSessionId: .any) }.thenReturn(true)
                let start: Date = fixture.now
                var outcomes: [ConfigRecovery.KeysBackfillOutcome] = []

                for offset in [0, 3601, 7202, 10803] as [TimeInterval] {
                    fixture.dependencies.dateNow = start.addingTimeInterval(offset)
                    outcomes.append(await fixture.backfill(keysVerdict: .expired) { _ in fetchCount += 1; return [] })
                }

                expect(outcomes).to(equal([.failed, .failed, .failed, .failed]))
            }

            // MARK: -- gives up as a member whose every keys hash is missing
            it("gives up as a member whose every keys hash is missing") {
                try await fixture.mockLibSessionCache.when { $0.isAdmin(groupSessionId: .any) }.thenReturn(false)
                let start: Date = fixture.now
                var outcomes: [ConfigRecovery.KeysBackfillOutcome] = []

                for offset in [0, 3601, 7202] as [TimeInterval] {
                    fixture.dependencies.dateNow = start.addingTimeInterval(offset)
                    outcomes.append(await fixture.backfill(keysVerdict: .expired) { _ in fetchCount += 1; return [] })
                }

                expect(outcomes).to(equal([.failed, .failed, .notAttempted]))
            }

            // MARK: -- asks again for a given-up hash once detection sees it on the swarm
            it("asks again for a given-up hash once detection sees it on the swarm") {
                let start: Date = fixture.now
                await expect { await fixture.failBackfillTwice(from: start) }.to(equal([.failed, .failed]))

                await ConfigRecovery.forgetStaleKeysBackfillGiveUps(
                    ConfigRecovery.DetectionReport(
                        keysVerdict: .notExpired,
                        recoverableMissingHashes: [],
                        keysHashesSeenPresent: ["K1"]
                    ),
                    swarmPublicKey: fixture.groupSwarm,
                    using: fixture.dependencies
                )

                /// A later loss of it gets two fresh attempts before it is given up on again
                var outcomes: [ConfigRecovery.KeysBackfillOutcome] = []

                for offset in [7202, 10803, 14404] as [TimeInterval] {
                    fixture.dependencies.dateNow = start.addingTimeInterval(offset)
                    outcomes.append(await fixture.backfill { _ in fetchCount += 1; return [] })
                }

                expect(outcomes).to(equal([.failed, .failed, .notAttempted]))
            }

            // MARK: -- forgets a given-up hash that leaves the active set
            it("forgets a given-up hash that leaves the active set") {
                /// Asked for afresh if it ever becomes active again, which is the only way the forgetting can be seen
                let start: Date = fixture.now
                await expect { await fixture.failBackfillTwice(from: start) }.to(equal([.failed, .failed]))

                try await fixture.stubBackfill(activeKeys: ["K2"], withBytes: ["K2"])
                await ConfigRecovery.forgetStaleKeysBackfillGiveUps(
                    .noDetection,
                    swarmPublicKey: fixture.groupSwarm,
                    using: fixture.dependencies
                )

                try await fixture.stubBackfill(activeKeys: ["K1"], withBytes: [])
                fixture.dependencies.dateNow = start.addingTimeInterval(7202)

                await expect { await fixture.backfill { _ in fetchCount += 1; return [] } }.to(equal(.failed))
            }

            // MARK: -- forgets a group's give-ups along with its state
            it("forgets a group's give-ups along with its state") {
                /// Leaving, deleting, destroying and being kicked all remove the group's libSession state
                let start: Date = fixture.now
                await expect { await fixture.failBackfillTwice(from: start) }.to(equal([.failed, .failed]))

                try await fixture.mockStorage.write { db in
                    try ClosedGroup.removeData(
                        db,
                        threadIds: [fixture.groupSwarm],
                        dataToRemove: [.libSessionState],
                        using: fixture.dependencies
                    )
                }

                fixture.dependencies.dateNow = start.addingTimeInterval(7202)

                await expect { await fixture.backfill { _ in fetchCount += 1; return [] } }.to(equal(.failed))
            }
        }

        // MARK: - a ConfigMessageReceiveJob
        ///
        /// The job merges messages a poll has already moved the `lastHash` past, so what it takes in or loses is final - but
        /// it is not a poll, and knows nothing about the namespaces it was not handed.
        describe("a ConfigMessageReceiveJob") {
            // MARK: -- does not treat a complete merge as levelness
            it("does not treat a complete merge as levelness") {
                /// A complete merge of the messages one namespace returned says nothing about a namespace whose retrieve
                /// failed in the same poll. Only a poll that heard back from every config namespace can say we are level
                try await fixture.mockLibSessionCache
                    .when { try $0.handleConfigMessages(.any, swarmPublicKey: .any, messages: .any) }
                    .thenReturn(true)

                _ = try await ConfigMessageReceiveJob.run(fixture.configMessageReceiveJob(), using: fixture.dependencies)

                /// Premise: the merge ran, so the refusal to mark is the job's decision rather than an early exit
                await fixture.mockLibSessionCache
                    .verify { try $0.handleConfigMessages(.any, swarmPublicKey: .any, messages: .any) }
                    .wasCalled(exactly: 1, timeout: .milliseconds(500))
                await expect { await fixture.store.localStateIsLevelWithSwarm(swarmPublicKey: fixture.groupSwarm) }
                    .to(beFalse())
            }

            // MARK: -- withdraws levelness when the merge throws
            it("withdraws levelness when the merge throws") {
                /// A thrown merge loses the job's messages as surely as a partial one: they are past the `lastHash`, the job
                /// fails permanently, and nothing will offer them again. A quiet poll afterwards must not read as level
                await fixture.markLevel(fixture.groupSwarm)
                try await fixture.mockLibSessionCache
                    .when { try $0.handleConfigMessages(.any, swarmPublicKey: .any, messages: .any) }
                    .thenThrow(TestError.mock)

                await expect {
                    try await ConfigMessageReceiveJob.run(fixture.configMessageReceiveJob(), using: fixture.dependencies)
                }.to(throwError())

                await fixture.markLevel(fixture.groupSwarm)
                await expect { await fixture.store.localStateIsLevelWithSwarm(swarmPublicKey: fixture.groupSwarm) }
                    .to(beFalse())
            }

            // MARK: -- withdraws levelness when the merge loses a message
            it("withdraws levelness when the merge loses a message") {
                await fixture.markLevel(fixture.groupSwarm)
                try await fixture.mockLibSessionCache
                    .when { try $0.handleConfigMessages(.any, swarmPublicKey: .any, messages: .any) }
                    .thenReturn(false)

                _ = try await ConfigMessageReceiveJob.run(fixture.configMessageReceiveJob(), using: fixture.dependencies)

                await fixture.markLevel(fixture.groupSwarm)
                await expect { await fixture.store.localStateIsLevelWithSwarm(swarmPublicKey: fixture.groupSwarm) }
                    .to(beFalse())
            }

            // MARK: -- saves the re-fetch its lost message needs, until the group's state is removed
            it("saves the re-fetch its lost message needs, until the group's state is removed") {
                try await fixture.mockLibSessionCache
                    .when { try $0.handleConfigMessages(.any, swarmPublicKey: .any, messages: .any) }
                    .thenReturn(false)

                _ = try await ConfigMessageReceiveJob.run(fixture.configMessageReceiveJob(), using: fixture.dependencies)

                let saved: ConfigRecovery.SavedConfigRefetch? = try await fixture.mockStorage.read { db in
                    ConfigRecovery.savedConfigRefetch(db, swarmPublicKey: fixture.groupSwarm)
                }
                expect(saved).to(equal(ConfigRecovery.SavedConfigRefetch(attempts: 0)))

                /// Leaving, deleting, destroying and being kicked all remove the group's libSession state
                try await fixture.mockStorage.write { db in
                    try ClosedGroup.removeData(
                        db,
                        threadIds: [fixture.groupSwarm],
                        dataToRemove: [.libSessionState],
                        using: fixture.dependencies
                    )
                }

                let savedAfterRemoval: ConfigRecovery.SavedConfigRefetch? = try await fixture.mockStorage.read { db in
                    ConfigRecovery.savedConfigRefetch(db, swarmPublicKey: fixture.groupSwarm)
                }
                expect(savedAfterRemoval).to(beNil())
            }
        }

        // MARK: - force rekeying
        ///
        /// The last resort: the keys are gone from the swarm and a backfill has already established that no
        /// re-read will bring them back. Kept behind a seam because it is the one write here that every member on every
        /// version sees, so it can be withdrawn on its own.
        describe("force rekeying") {
            // MARK: -- rekeys when an admin has established nobody can restore the keys
            it("rekeys when an admin has established nobody can restore the keys") {
                /// The precondition is a backfill that ran and failed, not merely keys missing. Keys-missing alone is true of a
                /// group nobody has looked at yet, and rekeying that group throws away keys a backfill would have restored
                try await fixture.stubRekey(isAdmin: true)
                let token: ConfigRecovery.PollToken = await fixture.beginLevelPoll()

                await ConfigRecovery.forceRekeyIfPossible(
                    swarmPublicKey: fixture.groupSwarm,
                    pollToken: token,
                    using: fixture.dependencies
                )

                await fixture.mockLibSessionCache
                    .verify { try $0.performAndPushChange(.any, for: .groupKeys, sessionId: .any, change: { _ in }) }
                    .wasCalled(exactly: 1, timeout: .milliseconds(500))
            }

            // MARK: -- does not rekey, or try to, as a member
            it("does not rekey, or try to, as a member") {
                /// A member cannot produce a keys message, so reaching the rekey would generate auth failures rather than a
                /// repair - "must not appear to try" is the requirement, not merely "must not succeed"
                try await fixture.stubRekey(isAdmin: false)
                let token: ConfigRecovery.PollToken = await fixture.beginLevelPoll()

                await ConfigRecovery.forceRekeyIfPossible(
                    swarmPublicKey: fixture.groupSwarm,
                    pollToken: token,
                    using: fixture.dependencies
                )

                await fixture.mockLibSessionCache
                    .verify { try $0.performAndPushChange(.any, for: .any, sessionId: .any, change: { _ in }) }
                    .wasNotCalled(timeout: .milliseconds(100))
            }

            // MARK: -- does not rekey when this poll did not establish levelness
            it("does not rekey when this poll did not establish levelness") {
                /// A device that was not level with the swarm as of this poll may hold a `GroupMembers` view missing
                /// anyone added while it was away, and `rekey` encrypts the new key to exactly the view it is handed - so
                /// rekeying from a stale view silently excludes those members
                try await fixture.stubRekey(isAdmin: true)

                /// A poll that ran and never reached levelness - the swarm was polled, nothing marked it
                let token: ConfigRecovery.PollToken = await fixture.store
                    .beginPoll(swarmPublicKey: fixture.groupSwarm)

                await ConfigRecovery.forceRekeyIfPossible(
                    swarmPublicKey: fixture.groupSwarm,
                    pollToken: token,
                    using: fixture.dependencies
                )

                /// "Did not try", not merely "did not succeed" - asserted against `.any` config so it cannot pass on a rekey
                /// that reached libSession and was refused there
                await fixture.mockLibSessionCache
                    .verify { try $0.performAndPushChange(.any, for: .any, sessionId: .any, change: { _ in }) }
                    .wasNotCalled()

                /// And the refusal is not permanent - without this half a rekey that never fired at all would pass
                await fixture.store.markLocalStateLevelWithSwarm(swarmPublicKey: fixture.groupSwarm, token: token)

                await ConfigRecovery.forceRekeyIfPossible(
                    swarmPublicKey: fixture.groupSwarm,
                    pollToken: token,
                    using: fixture.dependencies
                )

                await fixture.mockLibSessionCache
                    .verify { try $0.performAndPushChange(.any, for: .groupKeys, sessionId: .any, change: { _ in }) }
                    .wasCalled(exactly: 1, timeout: .milliseconds(500))
            }

            // MARK: -- does not rekey on a level mark left by an earlier poll
            it("does not rekey on a level mark left by an earlier poll") {
                /// The case the sticky predicate cannot express: we *were* level, but not during the poll asking to rekey.
                /// Between the two polls a member may have been added and not yet merged, and the rekey would encrypt to a
                /// members view that predates them
                try await fixture.stubRekey(isAdmin: true)

                let firstPoll: ConfigRecovery.PollToken = await fixture.beginLevelPoll()
                let secondPoll: ConfigRecovery.PollToken = await fixture.store
                    .beginPoll(swarmPublicKey: fixture.groupSwarm)

                await ConfigRecovery.forceRekeyIfPossible(
                    swarmPublicKey: fixture.groupSwarm,
                    pollToken: secondPoll,
                    using: fixture.dependencies
                )

                await fixture.mockLibSessionCache
                    .verify { try $0.performAndPushChange(.any, for: .any, sessionId: .any, change: { _ in }) }
                    .wasNotCalled()

                /// The sticky reading must still be TRUE here. Without this the test also passes when both readings
                /// went false together - which is what folding the poll-scoped question back into the withdrawal would do,
                /// and it would pass for entirely the wrong reason while the re-store silently stopped working
                await expect { await fixture.store.localStateIsLevelWithSwarm(swarmPublicKey: fixture.groupSwarm) }
                    .to(beTrue())

                /// And the earlier poll's own token is not a way back in - it is stale precisely because it is not current
                await ConfigRecovery.forceRekeyIfPossible(
                    swarmPublicKey: fixture.groupSwarm,
                    pollToken: firstPoll,
                    using: fixture.dependencies
                )

                await fixture.mockLibSessionCache
                    .verify { try $0.performAndPushChange(.any, for: .any, sessionId: .any, change: { _ in }) }
                    .wasNotCalled()

                /// Levelness reached during the poll that is asking - now it fires
                await fixture.store.markLocalStateLevelWithSwarm(swarmPublicKey: fixture.groupSwarm, token: secondPoll)

                await ConfigRecovery.forceRekeyIfPossible(
                    swarmPublicKey: fixture.groupSwarm,
                    pollToken: secondPoll,
                    using: fixture.dependencies
                )

                await fixture.mockLibSessionCache
                    .verify { try $0.performAndPushChange(.any, for: .groupKeys, sessionId: .any, change: { _ in }) }
                    .wasCalled(exactly: 1, timeout: .milliseconds(500))
            }

            // MARK: -- is not made stale by another swarm's poll
            it("is not made stale by another swarm's poll") {
                /// Poll tokens are per swarm. A single counter shared by every swarm would let any other poll invalidate this
                /// one's mark moments after it was made, and a device in more than one group would never rekey - silently,
                /// since a refusal looks exactly like a guard doing its job
                try await fixture.stubRekey(isAdmin: true)
                let token: ConfigRecovery.PollToken = await fixture.beginLevelPoll()

                _ = await fixture.store.beginPoll(swarmPublicKey: fixture.userSwarm)

                await expect {
                    await fixture.store.localStateIsLevelWithSwarm(swarmPublicKey: fixture.groupSwarm, asOf: token)
                }.to(beTrue())

                await ConfigRecovery.forceRekeyIfPossible(
                    swarmPublicKey: fixture.groupSwarm,
                    pollToken: token,
                    using: fixture.dependencies
                )

                await fixture.mockLibSessionCache
                    .verify { try $0.performAndPushChange(.any, for: .groupKeys, sessionId: .any, change: { _ in }) }
                    .wasCalled(exactly: 1, timeout: .milliseconds(500))
            }

            // MARK: -- does not rekey while this device still holds keys bytes
            it("does not rekey while this device still holds keys bytes") {
                /// The detection and the backfill record are both older than the rekey: the detection was built from the bytes
                /// held when the poll began, and the record from whichever backfill last came up empty. A backfill earlier in
                /// the same poll can capture the bytes in between, and a device that holds them repairs the group by re-storing
                /// - so the rekey has to read the bytes itself, at the moment it runs
                try await fixture.stubRekey(isAdmin: true)
                try await fixture.mockLibSessionCache
                    .when { $0.recoverableKeysHashes(for: .any) }
                    .thenReturn(["K1"])
                let token: ConfigRecovery.PollToken = await fixture.beginLevelPoll()

                await ConfigRecovery.forceRekeyIfPossible(
                    swarmPublicKey: fixture.groupSwarm,
                    pollToken: token,
                    using: fixture.dependencies
                )

                await fixture.mockLibSessionCache
                    .verify { try $0.performAndPushChange(.any, for: .any, sessionId: .any, change: { _ in }) }
                    .wasNotCalled(timeout: .milliseconds(100))

                /// And the refusal cost no rekey window: with the bytes gone again, the same poll's rekey goes ahead rather
                /// than finding the cooldown claimed by an attempt that never happened
                try await fixture.mockLibSessionCache
                    .when { $0.recoverableKeysHashes(for: .any) }
                    .thenReturn([])

                await ConfigRecovery.forceRekeyIfPossible(
                    swarmPublicKey: fixture.groupSwarm,
                    pollToken: token,
                    using: fixture.dependencies
                )

                await fixture.mockLibSessionCache
                    .verify { try $0.performAndPushChange(.any, for: .groupKeys, sessionId: .any, change: { _ in }) }
                    .wasCalled(exactly: 1, timeout: .milliseconds(500))
            }

            // MARK: -- does not rekey in the background, and spends no cooldown on it
            it("does not rekey in the background, and spends no cooldown on it") {
                /// Every other precondition holds, so the app state is the only thing refusing it
                try await fixture.stubRekey(isAdmin: true)
                try await fixture.mockAppContext
                    .when { $0.reportedApplicationState }
                    .thenReturn(UIApplication.State.background)
                let token: ConfigRecovery.PollToken = await fixture.beginLevelPoll()

                await ConfigRecovery.forceRekeyIfPossible(
                    swarmPublicKey: fixture.groupSwarm,
                    pollToken: token,
                    using: fixture.dependencies
                )

                await fixture.mockLibSessionCache
                    .verify { try $0.performAndPushChange(.any, for: .any, sessionId: .any, change: { _ in }) }
                    .wasNotCalled(timeout: .milliseconds(100))

                /// The same poll in the foreground rekeys, so the refusal did not claim the day-long cooldown
                try await fixture.foreground()

                await ConfigRecovery.forceRekeyIfPossible(
                    swarmPublicKey: fixture.groupSwarm,
                    pollToken: token,
                    using: fixture.dependencies
                )

                await fixture.mockLibSessionCache
                    .verify { try $0.performAndPushChange(.any, for: .groupKeys, sessionId: .any, change: { _ in }) }
                    .wasCalled(exactly: 1, timeout: .milliseconds(500))
            }

            // MARK: -- bounds rekeys rather than one per admin per poll
            it("bounds rekeys rather than one per admin per poll") {
                /// Several admins reach this in the same window - they poll the same swarm and see the same missing keys - and
                /// a rekey is irreversible and visible to everyone, so doing it too often is materially worse than doing it
                /// late. The guard's state lives with the rekey so that removing the rekey removes it
                try await fixture.stubRekey(isAdmin: true)
                let token: ConfigRecovery.PollToken = await fixture.beginLevelPoll()

                for _ in 0..<3 {
                    await ConfigRecovery.forceRekeyIfPossible(
                    swarmPublicKey: fixture.groupSwarm,
                    pollToken: token,
                    using: fixture.dependencies
                )
                }

                /// Three passes, one rekey - and asserted as `exactly` rather than `atMost`, since a guard that blocked all
                /// three would also satisfy "not three"
                await fixture.mockLibSessionCache
                    .verify { try $0.performAndPushChange(.any, for: .groupKeys, sessionId: .any, change: { _ in }) }
                    .wasCalled(exactly: 1, timeout: .milliseconds(500))

                /// Two hours later, still blocked - which is what pins the interval at a day rather than merely at "some
                /// interval". Without this step the test passes just as happily on an hour-long bar, so a silent shortening
                /// of the interval would look identical
                fixture.dependencies.dateNow = fixture.now.addingTimeInterval(2 * 60 * 60)

                await ConfigRecovery.forceRekeyIfPossible(
                    swarmPublicKey: fixture.groupSwarm,
                    pollToken: token,
                    using: fixture.dependencies
                )

                await fixture.mockLibSessionCache
                    .verify { try $0.performAndPushChange(.any, for: .groupKeys, sessionId: .any, change: { _ in }) }
                    .wasCalled(exactly: 1, timeout: .milliseconds(500))

                /// And past a day it lapses. Without this the test passes on a guard that blocks forever, which is a different
                /// bug wearing the same green - and the longer the interval, the longer that bug survives unnoticed
                fixture.dependencies.dateNow = fixture.now.addingTimeInterval((25 * 60 * 60) + 1)

                await ConfigRecovery.forceRekeyIfPossible(
                    swarmPublicKey: fixture.groupSwarm,
                    pollToken: token,
                    using: fixture.dependencies
                )

                await fixture.mockLibSessionCache
                    .verify { try $0.performAndPushChange(.any, for: .groupKeys, sessionId: .any, change: { _ in }) }
                    .wasCalled(exactly: 2, timeout: .milliseconds(500))
            }
        }

        // MARK: - recovering from a real config
        ///
        /// The round with a real `libSession` cache behind it, so what the inspection decides is what gets sent. The network is
        /// stubbed to land every store
        describe("recovering from a real config") {
            beforeEach {
                try await fixture.foreground()
                try await fixture.stubRecovery(partCount: 1, obsoleteHashes: [], outcome: .landed)
                await fixture.markLevel(fixture.groupSwarm)
                fixture.giveAdminGroupAuth()
                fixture.useRealLibSession(fixture.libSessionCache)
            }

            // MARK: -- re-stores a group config the swarm has lost
            it("re-stores a group config the swarm has lost") {
                /// The control for the refusals below: the same round, with nothing ruling the config out, does send
                await fixture.recoveryRound(missing: ["HASH-INFO"], variant: .groupInfo, swarmPublicKey: fixture.groupSwarm)

                expect(fixture.storesSent.value).to(equal(1))
            }

            // MARK: -- sends nothing for a hash that is no longer one of the config's active hashes
            it("sends nothing for a hash that is no longer one of the config's active hashes") {
                /// The poll's report names the hash, but the config has moved on from it - putting a superseded state back
                /// would be restoring something this device no longer believes is current
                await fixture.recoveryRound(missing: ["HASH-OBSOLETE"], variant: .groupInfo, swarmPublicKey: fixture.groupSwarm)

                expect(fixture.storesSent.value).to(equal(0))
            }

            // MARK: -- sends nothing for a group this device was kicked from
            it("sends nothing for a group this device was kicked from") {
                /// This pins the outcome, not the guard. Being kicked clears the group's credentials, so the round could not
                /// authenticate a store even without the kicked check - the check itself is pinned by the inspection test,
                /// which is what fails when it is removed
                try fixture.libSessionCache.markAsKicked(groupSessionIds: [fixture.groupSwarm])

                await fixture.recoveryRound(missing: ["HASH-INFO"], variant: .groupInfo, swarmPublicKey: fixture.groupSwarm)

                expect(fixture.storesSent.value).to(equal(0))
            }

            // MARK: -- sends nothing for a group that was destroyed
            it("sends nothing for a group that was destroyed") {
                /// Like the kicked case, this pins the outcome: destroying a group also clears its credentials, so the round
                /// cannot authenticate a store either way. The destroyed check is pinned by its inspection test
                fixture.markGroupDestroyed()

                await fixture.recoveryRound(missing: ["HASH-INFO"], variant: .groupInfo, swarmPublicKey: fixture.groupSwarm)

                expect(fixture.storesSent.value).to(equal(0))
            }

            // MARK: -- re-stores every part of a three-part config when one part is lost
            it("re-stores every part of a three-part config when one part is lost") {
                /// `active_hashes()` is an unordered set, so a lost part's hash cannot be mapped back to its index - the round
                /// re-stores every part, and storing a part that is still there only refreshes its TTL
                let contacts: (cache: LibSession.Cache, hashes: [String]) = try fixture.threePartContacts()

                /// Premise: the config really did split into three parts
                expect(contacts.hashes.count).to(equal(3))

                fixture.useRealLibSession(contacts.cache)
                await fixture.markLevel(fixture.userSwarm)
                await fixture.recoveryRound(missing: [contacts.hashes[1]], variant: .contacts)

                expect(fixture.storesSent.value).to(equal(3))
            }

            // MARK: -- keeps a multipart config pending until every part lands
            it("keeps a multipart config pending until every part lands") {
                /// A config is back only when every part is. One part failing leaves the whole config to be tried again - and
                /// once all three land, the next poll reporting the same hash sends nothing
                let contacts: (cache: LibSession.Cache, hashes: [String]) = try fixture.threePartContacts()
                expect(contacts.hashes.count).to(equal(3))

                try await fixture.stubRecovery(partCount: 3, obsoleteHashes: [], outcome: .codes([200, 500, 200]))
                fixture.useRealLibSession(contacts.cache)
                await fixture.markLevel(fixture.userSwarm)
                let start: Date = fixture.now

                await fixture.recoveryRound(missing: [contacts.hashes[1]], variant: .contacts)
                expect(fixture.storesSent.value).to(equal(3))
                await expect { await fixture.isStillRetryable(contacts.hashes[1]) }.to(beTrue())

                try await fixture.stubRecovery(partCount: 3, obsoleteHashes: [], outcome: .landed)
                fixture.useRealLibSession(contacts.cache)

                await fixture.recoveryRound(missing: [contacts.hashes[1]], variant: .contacts, at: start.addingTimeInterval(61))
                expect(fixture.storesSent.value).to(equal(6))

                await fixture.recoveryRound(missing: [contacts.hashes[1]], variant: .contacts, at: start.addingTimeInterval(62))
                expect(fixture.storesSent.value).to(equal(6))
            }

            // MARK: -- re-stores for a member who is not an admin, without sweeping anything
            it("re-stores for a member who is not an admin, without sweeping anything") {
                /// A member's dump keeps the admin's signature, so its re-store is byte-identical and needs no admin online.
                /// It never sweeps: `push()` hands obsolete hashes back only for a config that can write, so a member's list
                /// is empty by construction - this asserts the re-store lands and that no delete goes with it, not that a
                /// gate on the list holds, since no change here could make that list non-empty.
                ///
                /// The signature is mocked. What decides whether a store goes out is the member's real config
                try await fixture.giveMemberGroupAuth()
                fixture.useRealLibSession(fixture.memberLibSessionCache)
                expect(fixture.memberConfigIsReadOnly()).to(beTrue())

                await fixture.recoveryRound(missing: ["HASH-MEMBER"], variant: .groupInfo, swarmPublicKey: fixture.groupSwarm)

                expect(fixture.storesSent.value).to(equal(1))
                expect(fixture.requestsSent.value).to(equal(1))
                await expect { await fixture.isStillRetryable("HASH-MEMBER") }.to(beFalse())
            }
        }

        // MARK: - backfilling keys bytes into a real config
        ///
        /// A keys config that knows its hash and holds no bytes for it, which is how a device that loaded its keys before
        /// retention existed looks - rebuilt from a dump with the retained bytes taken out, the format that older code wrote
        describe("backfilling keys bytes into a real config") {
            @TestState var keys: ConfigRecoveryTestFixture.KeysWithoutBytes!

            beforeEach {
                keys = try fixture.keysWithoutBytes()
                fixture.useRealLibSession(keys.cache)
                try await fixture.stubDumpReplication()
                try await fixture.foreground()

                /// Premise: the hash is active and nothing is held for it
                expect(keys.cache.activeHashesByVariant(for: fixture.groupSwarm)[.groupKeys]).to(contain("HASH-KEYS"))
                expect(keys.cache.recoverableKeysHashes(for: fixture.groupSwarm)).to(beEmpty())
            }

            // MARK: -- captures the bytes from the message it fetches, and persists them
            it("captures the bytes from the message it fetches, and persists them") {
                /// The merge that takes the message in again is a no-op for the key, and still records the bytes. Persisting
                /// the dump is what makes the capture survive the next launch
                let outcome: ConfigRecovery.KeysBackfillOutcome = await fixture.backfill { _ in
                    [fixture.realKeysMessage(keys.message)]
                }

                expect(outcome).to(equal(.captured))
                expect(keys.cache.recoverableKeysHashes(for: fixture.groupSwarm)).to(equal(["HASH-KEYS"]))
                await expect { try await fixture.storedKeysDumpContains(keys.message) }.to(beTrue())
            }

            // MARK: -- loads the other messages in a response when libSession rejects one
            it("loads the other messages in a response when libSession rejects one") {
                /// The rejected message comes first, so a merge that stopped at it would load nothing.
                let outcome: ConfigRecovery.KeysBackfillOutcome = await fixture.backfill { _ in
                    [fixture.rejectedKeysMessage(keys.message), fixture.realKeysMessage(keys.message)]
                }

                expect(outcome).to(equal(.captured))
                expect(keys.cache.recoverableKeysHashes(for: fixture.groupSwarm)).to(equal(["HASH-KEYS"]))
            }

            // MARK: -- fails when every node holds only a message libSession rejects
            it("fails when every node holds only a message libSession rejects") {
                /// Each node answered, and none of them had bytes libSession would keep. The attempt must count as failed,
                /// not inconclusive, because an admin's rekey acts only on a failed backfill.
                let outcome: ConfigRecovery.KeysBackfillOutcome = await fixture.backfill(
                    nodes: [fixture.node("a"), fixture.node("b")]
                ) { _ in
                    [fixture.rejectedKeysMessage(keys.message)]
                }

                expect(outcome).to(equal(.failed))
            }

            // MARK: -- reports a merge that skipped a message libSession rejects as having taken everything in
            it("reports a merge that skipped a message libSession rejects as having taken everything in") {
                /// This is the call a poll makes. The rejected message comes first, and the valid message after it still
                /// loads. The rejected message could never be taken in, so it must not count as one the merge lost.
                let tookInEverything: Bool? = try await fixture.mockStorage.write { db in
                    try keys.cache.handleConfigMessages(
                        db,
                        swarmPublicKey: fixture.groupSwarm,
                        messages: [fixture.rejectedKeysMessage(keys.message), fixture.realKeysMessage(keys.message)]
                    )
                }

                expect(tookInEverything).to(beTrue())
                expect(keys.cache.recoverableKeysHashes(for: fixture.groupSwarm)).to(equal(["HASH-KEYS"]))
                await expect { try await fixture.storedKeysDumpContains(keys.message) }.to(beTrue())
            }

            // MARK: -- lets a later round re-store exactly the bytes it captured
            it("lets a later round re-store exactly the bytes it captured") {
                /// The backfill only restores the input. When a later poll finds the keys hash gone, the ordinary round puts
                /// back the very message the backfill read
                _ = await fixture.backfill { _ in [fixture.realKeysMessage(keys.message)] }

                try await fixture.foreground()
                try await fixture.stubRecovery(partCount: 1, obsoleteHashes: [], outcome: .landed)
                await fixture.markLevel(fixture.groupSwarm)

                /// Again, because stubbing the network goes through the mock cache, which puts it back in place
                fixture.useRealLibSession(keys.cache)

                await ConfigRecovery.recoverIfNeeded(
                    fixture.groupKeysReport(
                        keys: ["HASH-KEYS"],
                        missing: ["HASH-KEYS"],
                        withBytes: keys.cache.recoverableKeysHashes(for: fixture.groupSwarm)
                    ),
                    swarmPublicKey: fixture.groupSwarm,
                    using: fixture.dependencies
                )

                /// The request body is JSON with `/` escaped, and base64 uses `/`, so the body is unescaped before looking
                expect(fixture.storesSent.value).to(equal(1))
                expect(
                    fixture.sentBodies.value.contains {
                        $0.replacingOccurrences(of: "\\/", with: "/").contains(keys.message.base64EncodedString())
                    }
                ).to(beTrue())
            }
        }

        // MARK: - backfilling a real config that dropped keys bytes under its retention rules
        describe("backfilling a real config that dropped keys bytes under its retention rules") {
            // MARK: -- does not fetch the message whose bytes were dropped
            it("does not fetch the message whose bytes were dropped") {
                let keys: (cache: LibSession.Cache, oldMessage: Data) = try fixture.keysWithUnretainedHash()
                fixture.useRealLibSession(keys.cache)
                try await fixture.stubDumpReplication()
                try await fixture.foreground()
                var fetchCount: Int = 0

                /// These premises show that the only hash without bytes is the one libSession dropped under its retention
                /// rules, so the backfill has nothing else it could fetch.
                expect(keys.cache.activeHashesByVariant(for: fixture.groupSwarm)[.groupKeys])
                    .to(equal(["HASH-OLD", "HASH-MID", "HASH-KEYS"]))
                expect(keys.cache.recoverableKeysHashes(for: fixture.groupSwarm)).to(equal(["HASH-MID", "HASH-KEYS"]))
                expect(keys.cache.unretainedKeysHashes(for: fixture.groupSwarm)).to(equal(["HASH-OLD"]))

                let outcome: ConfigRecovery.KeysBackfillOutcome = await fixture.backfill { _ in
                    fetchCount += 1

                    return [
                        ConfigMessageReceiveJob.Details.MessageInfo(
                            namespace: .configGroupKeys,
                            serverHash: "HASH-OLD",
                            serverTimestampMs: 1_700_000_000_000,
                            data: keys.oldMessage
                        )
                    ]
                }

                expect(outcome).to(equal(.notAttempted))
                expect(fetchCount).to(equal(0))
            }
        }

        // MARK: - repairing keys from real retained bytes
        ///
        /// The round's inspection reads the keys messages the config really retained, so what goes back on the swarm is what
        /// libSession kept
        describe("repairing keys from real retained bytes") {
            beforeEach {
                try await fixture.foreground()
                try await fixture.insertGroup(expired: false)
                await fixture.markLevel(fixture.groupSwarm)
            }

            // MARK: -- re-stores the keys message it retained and leaves the expired flag down
            it("re-stores the keys message it retained and leaves the expired flag down") {
                /// Every keys hash is gone, but this device kept the bytes when it loaded them, so the group is being repaired
                /// rather than lost: nothing flags it, and the message goes back unchanged
                let keys: ConfigRecoveryTestFixture.KeysWithoutBytes = try fixture.keysWithoutBytes(retainingBytes: true)
                try await fixture.stubRecovery(partCount: 1, obsoleteHashes: [], outcome: .landed)
                fixture.useRealLibSession(keys.cache)

                /// Premise: the bytes are really retained, and the poll's verdict withholds the flag for them
                let held: Set<String> = keys.cache.recoverableKeysHashes(for: fixture.groupSwarm)
                expect(held).to(equal(["HASH-KEYS"]))
                let report: ConfigRecovery.DetectionReport = fixture.groupKeysReport(
                    keys: ["HASH-KEYS"],
                    missing: ["HASH-KEYS"],
                    withBytes: held
                )
                expect(report.keysVerdict).to(equal(.noVerdict))

                await ConfigRecovery.recoverIfNeeded(report, swarmPublicKey: fixture.groupSwarm, using: fixture.dependencies)

                expect(fixture.storesSent.value).to(equal(1))
                expect(fixture.sentBodiesUnescaped.contains { $0.contains(keys.message.base64EncodedString()) }).to(beTrue())
                await expect { try await fixture.groupExpiredFlag() }.to(equal(false))
            }

            // MARK: -- holds the message under the hash the storage server returned, and does not re-store it again
            it("holds the message under the hash the storage server returned, and does not re-store it again") {
                let keys: ConfigRecoveryTestFixture.KeysWithoutBytes = try fixture.keysWithoutBytes(retainingBytes: true)
                try await fixture.stubRecovery(
                    partCount: 1,
                    obsoleteHashes: [],
                    outcome: .landed,
                    storeBodies: [
                        ConfigRecoveryTestFixture.storeBody(
                            hash: "HASH-RETURNED",
                            nodeHashes: ["HASH-RETURNED", "HASH-RETURNED"]
                        )
                    ]
                )
                try await fixture.stubDumpReplication()
                fixture.useRealLibSession(keys.cache)

                await ConfigRecovery.recoverIfNeeded(
                    fixture.groupKeysReport(keys: ["HASH-KEYS"], missing: ["HASH-KEYS"], withBytes: ["HASH-KEYS"]),
                    swarmPublicKey: fixture.groupSwarm,
                    using: fixture.dependencies
                )

                expect(keys.cache.activeHashesByVariant(for: fixture.groupSwarm)[.groupKeys]).to(equal(["HASH-RETURNED"]))
                expect(keys.cache.recoverableKeysHashes(for: fixture.groupSwarm)).to(equal(["HASH-RETURNED"]))
                await expect { try await fixture.storedKeysDumpContains(Data("HASH-RETURNED".utf8)) }.to(beTrue())

                /// The next detection, after the bar on the stored hash has lapsed, asks the swarm about the hashes this
                /// device now holds. The swarm holds the message under the returned hash, so nothing is missing and nothing
                /// is stored again.
                fixture.dependencies.dateNow = fixture.now.addingTimeInterval(3601)
                let active: Set<String> = (keys.cache.activeHashesByVariant(for: fixture.groupSwarm)[.groupKeys] ?? [])

                await ConfigRecovery.recoverIfNeeded(
                    fixture.groupKeysReport(
                        keys: active,
                        missing: active.subtracting(["HASH-RETURNED"]),
                        withBytes: keys.cache.recoverableKeysHashes(for: fixture.groupSwarm)
                    ),
                    swarmPublicKey: fixture.groupSwarm,
                    using: fixture.dependencies
                )

                expect(fixture.storesSent.value).to(equal(1))
            }

            // MARK: -- keeps the stored hash when the nodes return different hashes
            it("keeps the stored hash when the nodes return different hashes") {
                let keys: ConfigRecoveryTestFixture.KeysWithoutBytes = try fixture.keysWithoutBytes(retainingBytes: true)
                try await fixture.stubRecovery(
                    partCount: 1,
                    obsoleteHashes: [],
                    outcome: .landed,
                    storeBodies: [
                        ConfigRecoveryTestFixture.storeBody(hash: "HASH-A", nodeHashes: ["HASH-A", "HASH-B"])
                    ]
                )
                try await fixture.stubDumpReplication()
                fixture.useRealLibSession(keys.cache)

                await ConfigRecovery.recoverIfNeeded(
                    fixture.groupKeysReport(keys: ["HASH-KEYS"], missing: ["HASH-KEYS"], withBytes: ["HASH-KEYS"]),
                    swarmPublicKey: fixture.groupSwarm,
                    using: fixture.dependencies
                )

                expect(fixture.storesSent.value).to(equal(1))
                expect(keys.cache.activeHashesByVariant(for: fixture.groupSwarm)[.groupKeys]).to(equal(["HASH-KEYS"]))
            }

            // MARK: -- keeps the stored hash when the store failed
            it("keeps the stored hash when the store failed") {
                let keys: ConfigRecoveryTestFixture.KeysWithoutBytes = try fixture.keysWithoutBytes(retainingBytes: true)
                try await fixture.stubRecovery(
                    partCount: 1,
                    obsoleteHashes: [],
                    outcome: .subRequestFailed,
                    storeBodies: [
                        ConfigRecoveryTestFixture.storeBody(hash: "HASH-RETURNED", nodeHashes: ["HASH-RETURNED"])
                    ]
                )
                try await fixture.stubDumpReplication()
                fixture.useRealLibSession(keys.cache)

                await ConfigRecovery.recoverIfNeeded(
                    fixture.groupKeysReport(keys: ["HASH-KEYS"], missing: ["HASH-KEYS"], withBytes: ["HASH-KEYS"]),
                    swarmPublicKey: fixture.groupSwarm,
                    using: fixture.dependencies
                )

                expect(fixture.storesSent.value).to(equal(1))
                expect(keys.cache.activeHashesByVariant(for: fixture.groupSwarm)[.groupKeys]).to(equal(["HASH-KEYS"]))
            }

            // MARK: -- pairs each returned hash with the message whose store returned it
            it("pairs each returned hash with the message whose store returned it") {
                let keys: ConfigRecoveryTestFixture.KeysWithoutBytes = try fixture.keysWithoutBytes(
                    withSupplemental: true,
                    retainingBytes: true
                )
                guard let supplemental: Data = keys.supplemental else { return fail("No supplemental was generated") }
                try await fixture.stubRecovery(
                    partCount: 2,
                    obsoleteHashes: [],
                    outcome: .landed,
                    storeBodies: [
                        ConfigRecoveryTestFixture.storeBody(hash: "HASH-FIRST", nodeHashes: ["HASH-FIRST"]),
                        ConfigRecoveryTestFixture.storeBody(hash: "HASH-SECOND", nodeHashes: ["HASH-SECOND"])
                    ]
                )
                try await fixture.stubDumpReplication()
                fixture.useRealLibSession(keys.cache)

                await ConfigRecovery.recoverIfNeeded(
                    fixture.groupKeysReport(
                        keys: ["HASH-KEYS", "HASH-SUPPLEMENT"],
                        missing: ["HASH-KEYS"],
                        withBytes: ["HASH-KEYS", "HASH-SUPPLEMENT"]
                    ),
                    swarmPublicKey: fixture.groupSwarm,
                    using: fixture.dependencies
                )

                /// The sub-responses answer the stores in the order the request sent them, so the message sent first is the
                /// one whose store returned `HASH-FIRST`.
                let body: String = fixture.sentBodiesUnescaped.joined()
                guard
                    let rekeyAt: String.Index = body.range(of: keys.message.base64EncodedString())?.lowerBound,
                    let supplementAt: String.Index = body.range(of: supplemental.base64EncodedString())?.lowerBound
                else { return fail("Both keys messages should have been sent") }
                let sentFirst: Data = (rekeyAt < supplementAt ? keys.message : supplemental)
                let sentSecond: Data = (rekeyAt < supplementAt ? supplemental : keys.message)
                let retained: [String: Data]? = keys.cache
                    .config(for: .groupKeys, sessionId: fixture.groupSessionId)?
                    .activeKeyMessages()

                expect(keys.cache.activeHashesByVariant(for: fixture.groupSwarm)[.groupKeys])
                    .to(equal(["HASH-FIRST", "HASH-SECOND"]))
                expect(retained?["HASH-FIRST"]).to(equal(sentFirst))
                expect(retained?["HASH-SECOND"]).to(equal(sentSecond))
            }

            // MARK: -- re-stores every keys message a backfill retained, supplemental included
            it("re-stores every keys message a backfill retained, supplemental included") {
                /// A generation is its rekey plus every supplemental issued against it, and retention is keyed by hash with no
                /// generation in it - so the repair sends every retained message, not a computed subset. Here the retention
                /// itself comes from a real merge: the config starts with both hashes and no bytes, and a backfill reads them
                let keys: ConfigRecoveryTestFixture.KeysWithoutBytes = try fixture.keysWithoutBytes(withSupplemental: true)
                guard let supplemental: Data = keys.supplemental else { return fail("No supplemental was generated") }
                fixture.useRealLibSession(keys.cache)
                try await fixture.stubDumpReplication()

                /// Premise: both hashes are active and nothing is held for either
                expect(keys.cache.activeHashesByVariant(for: fixture.groupSwarm)[.groupKeys])
                    .to(equal(["HASH-KEYS", "HASH-SUPPLEMENT"]))
                expect(keys.cache.recoverableKeysHashes(for: fixture.groupSwarm)).to(beEmpty())

                let outcome: ConfigRecovery.KeysBackfillOutcome = await fixture.backfill { _ in
                    [
                        fixture.realKeysMessage(keys.message),
                        ConfigMessageReceiveJob.Details.MessageInfo(
                            namespace: .configGroupKeys,
                            serverHash: "HASH-SUPPLEMENT",
                            serverTimestampMs: 1234567891,
                            data: supplemental
                        )
                    ]
                }
                expect(outcome).to(equal(.captured))
                expect(keys.cache.recoverableKeysHashes(for: fixture.groupSwarm)).to(equal(["HASH-KEYS", "HASH-SUPPLEMENT"]))

                try await fixture.stubRecovery(partCount: 2, obsoleteHashes: [], outcome: .landed)
                fixture.useRealLibSession(keys.cache)

                /// Only the rekey is reported gone; the supplemental goes back with it regardless
                await ConfigRecovery.recoverIfNeeded(
                    fixture.groupKeysReport(
                        keys: ["HASH-KEYS", "HASH-SUPPLEMENT"],
                        missing: ["HASH-KEYS"],
                        withBytes: keys.cache.recoverableKeysHashes(for: fixture.groupSwarm)
                    ),
                    swarmPublicKey: fixture.groupSwarm,
                    using: fixture.dependencies
                )

                expect(fixture.storesSent.value).to(equal(2))
                expect(fixture.sentBodiesUnescaped.contains { $0.contains(keys.message.base64EncodedString()) }).to(beTrue())
                expect(fixture.sentBodiesUnescaped.contains { $0.contains(supplemental.base64EncodedString()) }).to(beTrue())
            }
        }

        // MARK: - recovering before any poll
        describe("recovering before any poll") {
            // MARK: -- sends nothing
            it("sends nothing") {
                /// A device that has not heard back from its swarm this session may be about to receive newer config than it
                /// holds, and re-storing its own would put back state that has since been changed
                try await fixture.foreground()
                try await fixture.stubRecovery(partCount: 1, obsoleteHashes: [], outcome: .landed)

                await fixture.recoveryRound()

                expect(fixture.storesSent.value).to(equal(0))
                await fixture.mockLibSessionCache
                    .verify { $0.configRecoveryData(swarmPublicKey: .any, missingHashes: .any) }
                    .wasNotCalled(timeout: .milliseconds(100))
            }
        }

        // MARK: - recovering
        describe("recovering") {
            beforeEach {
                await fixture.markLevel(fixture.userSwarm)
            }

            // MARK: -- does nothing in the background
            it("does nothing in the background") {
                /// Detection runs wherever polling runs, including the background, but acting on it does not - recovery is N
                /// extra store requests and the largest N coincides with the long-offline case most likely to be in a
                /// constrained background window
                ///
                /// Note: `isAppForegroundAndActive` is a protocol *extension* default so it is statically dispatched and
                /// can't be stubbed directly - `reportedApplicationState` is the requirement it reads
                try await fixture.mockAppContext
                    .when { $0.reportedApplicationState }
                    .thenReturn(UIApplication.State.background)

                expect(fixture.dependencies[singleton: .appContext].isAppForegroundAndActive).to(beFalse())

                await ConfigRecovery.recoverIfNeeded(
                    fixture.report(missing: ["H2"], activeHashesByVariant: [.userProfile: ["H2"]]),
                    swarmPublicKey: fixture.userSwarm,
                    using: fixture.dependencies
                )

                /// The libSession guards were never consulted, which is what proves it returned before doing any work
                await fixture.mockLibSessionCache
                    .verify { $0.configRecoveryData(swarmPublicKey: .any, missingHashes: .any) }
                    .wasNotCalled(timeout: .milliseconds(100))
            }

            // MARK: -- consults the guards in the foreground
            it("consults the guards in the foreground") {
                /// The positive counterpart the negative above depends on - it asserts an effect that only exists if the path
                /// ran to completion, rather than that the happy path merely didn't fail
                try await fixture.foreground()

                await ConfigRecovery.recoverIfNeeded(
                    fixture.report(missing: ["H2"], activeHashesByVariant: [.userProfile: ["H2"]]),
                    swarmPublicKey: fixture.userSwarm,
                    using: fixture.dependencies
                )

                await fixture.mockLibSessionCache
                    .verify { $0.configRecoveryData(swarmPublicKey: .any, missingHashes: .any) }
                    .wasCalled(exactly: 1, timeout: .milliseconds(100))
            }

            // MARK: -- chunks a recovery that exceeds the server's sub-request limit
            it("chunks a recovery that exceeds the server's sub-request limit") {
                /// The storage server rejects a batch of more than 20 sub-requests outright rather than truncating it, so
                /// an unchunked recovery loses every store in it - and because a single config can split into ~66 parts, the
                /// accounts with the most to lose are exactly the ones that would be rejected wholesale.
                ///
                /// Asserts the boundary, not eventual success: the fixture supplies 25 parts plus a delete, so a correct
                /// implementation must send exactly two batches of at most 20 sub-requests each. Counting only "did everything
                /// store" would pass on an implementation that got lucky with a small fixture
                try await fixture.foreground()
                try await fixture.stubRecovery(partCount: 25)

                await ConfigRecovery.recoverIfNeeded(
                    fixture.report(missing: ["H2"], activeHashesByVariant: [.userProfile: ["H2"]]),
                    swarmPublicKey: fixture.userSwarm,
                    using: fixture.dependencies
                )

                let calls: [(subRequests: Int, hasDelete: Bool)] = await fixture.batchShapes()
                let storeBatches: [(subRequests: Int, hasDelete: Bool)] = calls.filter { $0.subRequests > 0 }

                /// Asserted as properties rather than exact sizes: pinning the split would break under a legitimate refactor
                /// that packed the batches differently, even though the boundary still held
                expect(storeBatches.count).to(beGreaterThan(1))
                expect(storeBatches.allSatisfy { $0.subRequests <= 20 }).to(beTrue())

                /// Every part reached the wire
                expect(storeBatches.map { $0.subRequests }.reduce(0, +)).to(equal(25))
            }

            // MARK: -- does not sweep superseded hashes when the restore didn't land
            it("does not sweep superseded hashes when the restore didn't land") {
                /// The sweep exists because `push()` clears `libSession`'s copy of the superseded hashes, so an undeleted one
                /// lingers until its TTL. But a restore that did not land leaves the swarm still holding the state those
                /// hashes belong to, and deleting them then removes data with nothing put back in its place.
                ///
                /// Here the stubbed batch reports no sub-responses, so no store is confirmed - and nothing is swept. The
                /// landed case is the next test
                try await fixture.foreground()
                try await fixture.stubRecovery(partCount: 2, outcome: .noSubResponses)

                await ConfigRecovery.recoverIfNeeded(
                    fixture.report(missing: ["H2"], activeHashesByVariant: [.userProfile: ["H2"]]),
                    swarmPublicKey: fixture.userSwarm,
                    using: fixture.dependencies
                )

                let calls: [(subRequests: Int, hasDelete: Bool)] = await fixture.batchShapes()

                expect(calls.contains { $0.hasDelete }).to(beFalse())

                /// The stores were still attempted, so this is the sweep being withheld rather than the round doing nothing
                expect(calls.filter { $0.subRequests > 0 }.count).to(equal(1))
            }

            // MARK: -- sweeps the superseded hashes once the restore has landed
            it("sweeps the superseded hashes once the restore has landed") {
                /// The positive direction of the sweep rule, and the counterpart the two negatives above and below both depend on.
                /// Asserting
                /// only that a sweep is *withheld* cannot distinguish "the rule held" from "the sweep is never issued at all",
                /// which is the shape that makes the sweep a silent no-op
                try await fixture.foreground()
                try await fixture.stubRecovery(partCount: 2, obsoleteHashes: ["OLD-HASH"], outcome: .landed)

                await ConfigRecovery.recoverIfNeeded(
                    fixture.report(missing: ["H2"], activeHashesByVariant: [.userProfile: ["H2"]]),
                    swarmPublicKey: fixture.userSwarm,
                    using: fixture.dependencies
                )

                let calls: [(subRequests: Int, hasDelete: Bool)] = await fixture.batchShapes()

                /// One store batch, then the sweep - and in that order, which is the other half of the rule: a delete applied before
                /// its stores would strand them if it were rejected
                expect(calls.count).to(equal(2))
                expect(calls.first?.subRequests).to(equal(2))
                expect(calls.last?.hasDelete).to(beTrue())

                /// The store landed, so its hash is barred rather than left pending
                await expect { await fixture.isStillRetryable("H2") }.to(beFalse())
            }

            // MARK: -- issues no delete when there are no superseded hashes
            it("issues no delete when there are no superseded hashes") {
                /// The counterpart to the sweep test above: a config whose `push()` hands back an empty obsolete-hash list
                /// must not produce a delete request at all. The natural bug is issuing one anyway - an empty `delete` is a
                /// signed request the server accepts and does nothing with, so it never surfaces as an error, it just costs
                /// a round trip on every recovery.
                ///
                /// Asserted by the total number of requests, not by what the delete contained. With no obsolete hashes there
                /// is no hash to look for, so a "the delete didn't mention OLD-HASH" assertion passes on an implementation which
                /// sends an empty delete - the exact bug this test exists for
                try await fixture.foreground()
                try await fixture.stubRecovery(partCount: 2, obsoleteHashes: [], outcome: .landed)

                await ConfigRecovery.recoverIfNeeded(
                    fixture.report(missing: ["H2"], activeHashesByVariant: [.userProfile: ["H2"]]),
                    swarmPublicKey: fixture.userSwarm,
                    using: fixture.dependencies
                )

                let calls: [(subRequests: Int, hasDelete: Bool)] = await fixture.batchShapes()

                /// The reachability control: the store batch did go out and did land, so the path reached the point where
                /// a landed restore issues its sweep. Without this, total inaction satisfies the assertion below
                expect(calls.first?.subRequests).to(equal(2))
                await expect { await fixture.isStillRetryable("H2") }.to(beFalse())

                /// The store batch is the only request - nothing followed it
                expect(calls.count).to(equal(1))
            }

            // MARK: -- clears the expired flag itself when the repair lands
            it("clears the expired flag itself when the repair lands") {
                /// The reactive path cannot do this one. It clears the flag when a keys message is successfully *handled* -
                /// which happens on the *peer* that fetches the re-stored message. The device that did the re-storing already
                /// holds that hash and will never re-handle it, so relying on reactivity leaves its own flag set forever over
                /// keys it just put back on the swarm.
                ///
                /// So a landed repair applies `notExpired` eagerly, and a failed one applies `expired` - the two are different
                /// code paths from the same branch, which is why the failed-repair test and this cannot share a fixture
                try await fixture.foreground()
                try await fixture.stubRecovery(partCount: 1, obsoleteHashes: [], outcome: .landed)

                await ConfigRecovery.recoverIfNeeded(
                    fixture.keysReport(missing: ["H2"]),
                    swarmPublicKey: fixture.userSwarm,
                    using: fixture.dependencies
                )

                /// The repair landed, so the hash is banked rather than left pending - which is the input to the eager clear
                await expect { await fixture.isStillRetryable("H2") }.to(beFalse())

                /// The flag in storage is read back by "clears the expired flag when a keys repair lands", the same round
                /// against a stored group. This one pins the input that selects it: `keysHashesDecidingExpiry` is non-empty
                /// and fully stored, the only state that selects `notExpired` over `expired`
                expect(fixture.keysReport(missing: ["H2"]).keysHashesDecidingExpiry).to(equal(["H2"]))
            }

            // MARK: -- keeps a failed keys repair retryable rather than banking it
            it("keeps a failed keys repair retryable rather than banking it") {
                /// A keys repair that did not land leaves the user unable to decrypt, so it must not be recorded as done. The
                /// hashes stay eligible for a later round under the usual backoff, exactly like any other failed store - the
                /// difference is only that the group is flagged expired afterwards, since a failed repair should not leave the
                /// user with no signal
                try await fixture.foreground()
                try await fixture.stubRecovery(partCount: 2, obsoleteHashes: [], outcome: .subRequestFailed)

                await ConfigRecovery.recoverIfNeeded(
                    fixture.report(missing: ["H2"], activeHashesByVariant: [.userProfile: ["H2"]]),
                    swarmPublicKey: fixture.userSwarm,
                    using: fixture.dependencies
                )

                /// The stores were attempted and none landed, so nothing is banked
                let calls: [(subRequests: Int, hasDelete: Bool)] = await fixture.batchShapes()

                expect(calls.filter { $0.subRequests > 0 }.count).to(equal(1))
                await expect { await fixture.isStillRetryable("H2") }.to(beTrue())

                /// The flag in storage is read back by "raises the expired flag when a keys repair fails". This one pins the
                /// input that decides it: `keysHashesDecidingExpiry` is non-empty only when a repair was attempted (the
                /// repairable case) and empty whenever one was not (the no-bytes case), so the flag cannot be raised for a
                /// group that was never being repaired
                expect(
                    ConfigRecovery.DetectionReport(
                        detection: .checked(missingHashes: ["K1"]),
                        activeHashesByVariant: [.groupKeys: ["K1"], .groupInfo: ["I1"]],
                        recoverableKeysHashes: []
                    ).keysHashesDecidingExpiry
                ).to(beEmpty())
            }

            // MARK: -- keeps a hash retryable when the store's own sub-response failed
            it("keeps a hash retryable when the store's own sub-response failed") {
                /// A `sequence` returns 200 whenever the *request* was understood; each store carries its own code inside. So
                /// "the call didn't throw" is not "the config was stored", and treating it as such bars the hash on a response
                /// where nothing was written - withdrawing recovery from a device whose config really is gone.
                ///
                /// The stubbed sub-response carries a decodable body with a 5xx code, so the status check is the only thing
                /// that can reject it: an implementation keying on "didn't throw", or on whether the body parsed, accepts this
                try await fixture.foreground()
                try await fixture.stubRecovery(partCount: 2, outcome: .subRequestFailed)

                await ConfigRecovery.recoverIfNeeded(
                    fixture.report(missing: ["H2"], activeHashesByVariant: [.userProfile: ["H2"]]),
                    swarmPublicKey: fixture.userSwarm,
                    using: fixture.dependencies
                )

                let calls: [(subRequests: Int, hasDelete: Bool)] = await fixture.batchShapes()

                /// The stores were attempted - the difference from the landed sweep test is only what came back
                expect(calls.filter { $0.subRequests > 0 }.count).to(equal(1))

                /// Nothing landed, so nothing may be swept and the hash stays eligible for a later round
                expect(calls.contains { $0.hasDelete }).to(beFalse())
                await expect { await fixture.isStillRetryable("H2") }.to(beTrue())
            }

            // MARK: -- lets the swarm try again at once after an inspection throws
            it("lets the swarm try again at once after an inspection throws") {
                /// An inspection that threw attempted nothing - no store reached the network - so the round must leave the
                /// hash eligible and the swarm undeferred. Counting it as a failed attempt would push the next round back by
                /// the backoff over an error the swarm never saw
                try await fixture.foreground()
                try await fixture.stubRecovery(partCount: 1)
                try await fixture.mockLibSessionCache
                    .when { $0.configRecoveryData(swarmPublicKey: .any, missingHashes: .any) }
                    .thenReturn(LibSession.ConfigRecoveryInspection(data: [], inspectionFailedHashes: ["H2"]))

                await ConfigRecovery.recoverIfNeeded(
                    fixture.report(missing: ["H2"], activeHashesByVariant: [.userProfile: ["H2"]]),
                    swarmPublicKey: fixture.userSwarm,
                    using: fixture.dependencies
                )

                await expect { await fixture.claim(["H2"]) }.to(equal(["H2"]))
            }

            // MARK: -- does not re-store a hash straight after storing it
            it("does not re-store a hash straight after storing it") {
                /// A node that has not caught up keeps reporting the hash missing for a poll or two after the store lands,
                /// and each of those polls must not send it again
                try await fixture.foreground()
                try await fixture.stubRecovery(partCount: 1, obsoleteHashes: [], outcome: .landed)

                await fixture.recoveryRound()
                await fixture.recoveryRound()

                expect(fixture.storesSent.value).to(equal(1))
            }

            // MARK: -- re-stores a hash again once the bar interval has elapsed
            it("re-stores a hash again once the bar interval has elapsed") {
                /// The bar is an hour, not the session - a session can outlive the TTL, and the stored hash can expire again
                try await fixture.foreground()
                try await fixture.stubRecovery(partCount: 1, obsoleteHashes: [], outcome: .landed)

                await fixture.recoveryRound()
                await fixture.recoveryRound(at: fixture.now.addingTimeInterval(3599))
                expect(fixture.storesSent.value).to(equal(1))

                await fixture.recoveryRound(at: fixture.now.addingTimeInterval(2))
                expect(fixture.storesSent.value).to(equal(2))
            }

            // MARK: -- sends a failed store again once the backoff has passed
            it("sends a failed store again once the backoff has passed") {
                /// A failed store is not a re-store: it must be tried again, but not on the very next poll
                try await fixture.foreground()
                try await fixture.stubRecovery(partCount: 1, obsoleteHashes: [], outcome: .subRequestFailed)
                let start: Date = fixture.now

                await fixture.recoveryRound()
                await fixture.recoveryRound(at: start.addingTimeInterval(59))
                expect(fixture.storesSent.value).to(equal(1))

                await fixture.recoveryRound(at: start.addingTimeInterval(61))
                expect(fixture.storesSent.value).to(equal(2))
            }

            // MARK: -- doubles the wait before each further attempt after consecutive failures
            it("doubles the wait before each further attempt after consecutive failures") {
                try await fixture.foreground()
                try await fixture.stubRecovery(partCount: 1, obsoleteHashes: [], outcome: .subRequestFailed)
                let start: Date = fixture.now

                await fixture.recoveryRound()
                await fixture.recoveryRound(at: start.addingTimeInterval(61))
                expect(fixture.storesSent.value).to(equal(2))

                /// The second failure defers the third attempt by 120 s, so 61 s later is still too soon
                await fixture.recoveryRound(at: start.addingTimeInterval(61 + 61))
                expect(fixture.storesSent.value).to(equal(2))

                await fixture.recoveryRound(at: start.addingTimeInterval(61 + 121))
                expect(fixture.storesSent.value).to(equal(3))
            }

            // MARK: -- keeps sending after every failure, however long the failures go on
            it("keeps sending after every failure, however long the failures go on") {
                /// The ceiling bounds the wait, never the number of attempts. A config that stays expired for a long session
                /// has to be tried again after the thirtieth failure exactly as after the first
                try await fixture.foreground()
                try await fixture.stubRecovery(partCount: 1, obsoleteHashes: [], outcome: .subRequestFailed)
                var now: Date = fixture.now

                for _ in 0..<30 {
                    await fixture.recoveryRound(at: now)
                    now = now.addingTimeInterval(30 * 60 + 1)
                }

                expect(fixture.storesSent.value).to(equal(30))
            }

            // MARK: -- does not inspect a hash again once a guard has ruled it out
            it("does not inspect a hash again once a guard has ruled it out") {
                /// A guard's decision settles the hash for the bar interval, so later polls reporting it missing do not reach
                /// the inspection at all - and send nothing
                try await fixture.foreground()
                try await fixture.stubRecovery(partCount: 1, obsoleteHashes: [], outcome: .landed)
                try await fixture.mockLibSessionCache
                    .when { $0.configRecoveryData(swarmPublicKey: .any, missingHashes: .any) }
                    .thenReturn(LibSession.ConfigRecoveryInspection(data: []))

                await fixture.recoveryRound()
                await fixture.recoveryRound()

                await fixture.mockLibSessionCache
                    .verify { $0.configRecoveryData(swarmPublicKey: .any, missingHashes: .any) }
                    .wasCalled(exactly: 1, timeout: .milliseconds(100))
                expect(fixture.storesSent.value).to(equal(0))
            }

            // MARK: -- sends nothing for a swarm another swarm's poll made level
            it("sends nothing for a swarm another swarm's poll made level") {
                /// The user swarm is level; the group swarm has never been polled. Its detection must not ride on the other
                /// swarm's precondition
                try await fixture.foreground()
                try await fixture.stubRecovery(partCount: 1, obsoleteHashes: [], outcome: .landed)

                await fixture.recoveryRound(swarmPublicKey: fixture.groupSwarm)

                expect(fixture.storesSent.value).to(equal(0))
                await fixture.mockLibSessionCache
                    .verify { $0.configRecoveryData(swarmPublicKey: .any, missingHashes: .any) }
                    .wasNotCalled(timeout: .milliseconds(100))

                /// Control: the level swarm, same stubs, does send
                await fixture.recoveryRound()
                expect(fixture.storesSent.value).to(equal(1))
            }

            // MARK: -- raises the expired flag when a keys repair fails
            it("raises the expired flag when a keys repair fails") {
                /// Every keys hash is gone and this device holds their bytes, so the poll withheld the flag while the repair
                /// ran. The repair did not land, so the user cannot decrypt - and the flag is the only signal they get
                try await fixture.foreground()
                try await fixture.insertGroup(expired: false)
                await fixture.markLevel(fixture.groupSwarm)
                try await fixture.stubKeysRepair(missing: ["K1"], outcome: .subRequestFailed)

                await ConfigRecovery.recoverIfNeeded(
                    fixture.groupKeysReport(keys: ["K1"], missing: ["K1"], withBytes: ["K1"]),
                    swarmPublicKey: fixture.groupSwarm,
                    using: fixture.dependencies
                )

                expect(fixture.storesSent.value).to(equal(1))
                await expect { try await fixture.groupExpiredFlag() }.to(equal(true))
            }

            // MARK: -- clears the expired flag when a keys repair lands
            it("clears the expired flag when a keys repair lands") {
                /// This device already holds the hash it just put back and will never handle it again, so nothing else would
                /// clear its own flag
                try await fixture.foreground()
                try await fixture.insertGroup(expired: true)
                await fixture.markLevel(fixture.groupSwarm)
                try await fixture.stubKeysRepair(missing: ["K1"], outcome: .landed)

                await ConfigRecovery.recoverIfNeeded(
                    fixture.groupKeysReport(keys: ["K1"], missing: ["K1"], withBytes: ["K1"]),
                    swarmPublicKey: fixture.groupSwarm,
                    using: fixture.dependencies
                )

                expect(fixture.storesSent.value).to(equal(1))
                await expect { try await fixture.groupExpiredFlag() }.to(equal(false))
            }

            // MARK: -- passes on the hash a keys store returned
            it("passes on the hash a keys store returned") {
                try await fixture.foreground()
                try await fixture.insertGroup(expired: false)
                await fixture.markLevel(fixture.groupSwarm)
                try await fixture.stubKeysRepair(
                    missing: ["K1"],
                    outcome: .landed,
                    keysMessageHash: "K1",
                    storeBody: ConfigRecoveryTestFixture.storeBody(hash: "K2")
                )

                await ConfigRecovery.recoverIfNeeded(
                    fixture.groupKeysReport(keys: ["K1"], missing: ["K1"], withBytes: ["K1"]),
                    swarmPublicKey: fixture.groupSwarm,
                    using: fixture.dependencies
                )

                await fixture.mockLibSessionCache
                    .verify { try $0.replaceKeysMessageHashes(["K1": "K2"], swarmPublicKey: .any, timestampMs: .any) }
                    .wasCalled(exactly: 1, timeout: .milliseconds(500))
            }

            // MARK: -- replaces nothing when a keys store returned no hash
            it("replaces nothing when a keys store returned no hash") {
                try await fixture.foreground()
                try await fixture.insertGroup(expired: false)
                await fixture.markLevel(fixture.groupSwarm)
                try await fixture.stubKeysRepair(
                    missing: ["K1"],
                    outcome: .landed,
                    keysMessageHash: "K1",
                    storeBody: ConfigRecoveryTestFixture.storeBody(hash: "")
                )

                await ConfigRecovery.recoverIfNeeded(
                    fixture.groupKeysReport(keys: ["K1"], missing: ["K1"], withBytes: ["K1"]),
                    swarmPublicKey: fixture.groupSwarm,
                    using: fixture.dependencies
                )

                expect(fixture.storesSent.value).to(equal(1))
                await fixture.mockLibSessionCache
                    .verify { try $0.replaceKeysMessageHashes(.any, swarmPublicKey: .any, timestampMs: .any) }
                    .wasNotCalled(timeout: .milliseconds(100))
            }

            // MARK: -- leaves the expired flag down when a keys repair fails while another keys hash survives
            it("leaves the expired flag down when a keys repair fails while another keys hash survives") {
                /// One surviving keys hash means every member can still decrypt, so the failed repair of the missing one must
                /// not raise the banner
                try await fixture.foreground()
                try await fixture.insertGroup(expired: false)
                await fixture.markLevel(fixture.groupSwarm)
                try await fixture.stubKeysRepair(missing: ["K1"], outcome: .subRequestFailed)

                await ConfigRecovery.recoverIfNeeded(
                    fixture.groupKeysReport(keys: ["K1", "K2"], missing: ["K1"], withBytes: ["K1"]),
                    swarmPublicKey: fixture.groupSwarm,
                    using: fixture.dependencies
                )

                /// Premise: the repair was attempted and failed, so only the survivor keeps the flag down
                expect(fixture.storesSent.value).to(equal(1))
                await expect { try await fixture.groupExpiredFlag() }.to(equal(false))
            }

            // MARK: -- does nothing when the detection offered no candidates
            it("does nothing when the detection offered no candidates") {
                try await fixture.foreground()

                await ConfigRecovery.recoverIfNeeded(
                    .noDetection,
                    swarmPublicKey: fixture.userSwarm,
                    using: fixture.dependencies
                )

                await fixture.mockLibSessionCache
                    .verify { $0.configRecoveryData(swarmPublicKey: .any, missingHashes: .any) }
                    .wasNotCalled(timeout: .milliseconds(100))
            }
        }
    }
}

// MARK: - ConfigRecoveryTestFixture

private class ConfigRecoveryTestFixture: FixtureBase {
    /// A group identity keypair distinct from the user's (the same pair `LibSessionSpec` stubs `createGroup` with)
    static let groupPublicKey: String = "cbd569f56fb13ea95a3f0c05c331cc24139c0090feb412069dc49fab34406ece"
    static let groupSecretKey: String = [
        "0123456789abcdef0123456789abcdeffedcba9876543210fedcba9876543210",
        "cbd569f56fb13ea95a3f0c05c331cc24139c0090feb412069dc49fab34406ece"
    ].joined()

    let userSwarm: String = "05\(TestConstants.publicKey)"
    let groupSessionId: SessionId = SessionId(.group, hex: ConfigRecoveryTestFixture.groupPublicKey)
    var groupSwarm: String { groupSessionId.hexString }
    var now: Date { dependencies.dateNow }

    /// The real store, because these tests are about the values it ends up holding
    let store: ConfigRecovery.Store = ConfigRecovery.Store()

    /// The force rekey's own store - separate so the rekey can be deleted, and its state with it
    let forceRekeyStore: ConfigRecovery.ForceRekeyStore = ConfigRecovery.ForceRekeyStore()

    /// A real `libSession` cache too - the recovery guards live inside it, and a mock would only assert what the mock returns
    private(set) var libSessionCache: LibSession.Cache!
    private(set) var groupInfoConf: UnsafeMutablePointer<config_object>!
    private(set) var groupKeysConf: UnsafeMutablePointer<config_group_keys>!
    private(set) var userGroupsConf: UnsafeMutablePointer<config_object>!
    private(set) var memberInfoConf: UnsafeMutablePointer<config_object>!

    /// A separate cache holding the read-only member view, so the member path can be exercised without disturbing the admin one
    private(set) var memberLibSessionCache: LibSession.Cache!

    /// A cache holding only a `groupKeys` config, so the "a keys config is never recovered" guard can be reached
    ///
    /// Deliberately its own cache with nothing else in it. A `.groupKeys` `Config` owns the keys, info *and* members
    /// pointers, so registering one alongside that group's `.groupInfo` would free the info pointer twice on deinit - which
    /// aborts the whole test process rather than failing a test
    private(set) var keysOnlyLibSessionCache: LibSession.Cache!

    /// The backfill merges inside a database write - retention lives in the config dump, so a merge that does not persist would
    /// capture the bytes in memory and lose them on the next launch
    var mockStorage: Storage {
        mock(for: .storage) { dependencies in try! Storage.createForTesting(using: dependencies) }
    }
    var mockNetwork: MockNetwork { mock(for: .network) }
    var mockGeneralCache: MockGeneralCache { mock(cache: .general) }
    var mockAppContext: MockAppContext { mock(for: .appContext) }
    var mockLibSessionCache: MockLibSessionCache { mock(cache: .libSession) }

    // MARK: - Convenience

    /// A report whose missing hash is a keys hash the device holds bytes for, i.e. a repair in flight
    func keysReport(missing: Set<String>) -> ConfigRecovery.DetectionReport {
        return ConfigRecovery.DetectionReport(
            detection: .checked(missingHashes: missing),
            activeHashesByVariant: [.groupKeys: missing, .groupInfo: ["I1"]],
            recoverableKeysHashes: missing
        )
    }

    /// Build a `DetectionReport` the way a poll would
    func report(
        missing: Set<String>,
        activeHashesByVariant: [ConfigDump.Variant: Set<String>]
    ) -> ConfigRecovery.DetectionReport {
        return ConfigRecovery.DetectionReport(
            detection: .checked(missingHashes: missing),
            activeHashesByVariant: activeHashesByVariant
        )
    }

    func claim(
        _ candidateHashes: Set<String>,
        swarmPublicKey: String? = nil,
        maxConcurrentSwarms: Int = 3,
        now: Date? = nil
    ) async -> Set<String>? {
        return await store.beginRecovery(
            swarmPublicKey: (swarmPublicKey ?? userSwarm),
            candidateHashes: candidateHashes,
            maxConcurrentSwarms: maxConcurrentSwarms,
            now: (now ?? self.now)
        )
    }

    func release(
        claimed: Set<String>,
        stored: Set<String>,
        retryable: Set<String>,
        uninspected: Set<String> = [],
        swarmPublicKey: String? = nil,
        now: Date? = nil
    ) async {
        await store.endRecovery(
            swarmPublicKey: (swarmPublicKey ?? userSwarm),
            claimedHashes: claimed,
            storedHashes: stored,
            retryableHashes: retryable,
            uninspectedHashes: uninspected,
            now: (now ?? self.now),
            barInterval: (60 * 60),
            baseBackoff: 60,
            maxBackoff: (30 * 60)
        )
    }

    /// What the stubbed `sequence` reports back about the stores inside it
    ///
    /// The three cases are genuinely different branches of the check in `recoverIfNeeded`, not degrees of the same one, and a
    /// `Bool` would collapse the two failures into each other
    enum StoreOutcome: Equatable {
        /// A batch whose body carries no sub-responses at all, so no store can be confirmed
        case noSubResponses

        /// Every store's own sub-response is a decodable 2xx - the only shape that counts as landed
        case landed

        /// The batch returns 200 while the store's own sub-response carries a 5xx
        ///
        /// The body is still decodable on purpose: it leaves the status code as the *only* thing that can reject the store, so an
        /// implementation which keys off "didn't throw" or "the body parsed" accepts it
        case subRequestFailed

        /// One sub-response per store with these status codes, in order - so one part of a multipart config can fail alone
        case codes([Int])
    }

    /// Make the recovery path produce `partCount` store sub-requests, and stub the network so each batch is observable
    func stubRecovery(
        partCount: Int,
        obsoleteHashes: Set<String> = ["OLD-HASH"],
        outcome: StoreOutcome = .noSubResponses,
        storeBodies: [String]? = nil
    ) async throws {
        /// A `SendMessagesResponse` the batch decoder will actually accept - it needs the store's `hash`, a `swarm` dict and the
        /// `hf`/`t` every storage server response carries. The swarm may be empty because a sub-response inside a batch is not
        /// re-validated; only its code and whether the body parsed are read
        ///
        /// Wrapped in `{"results": […]}` because that is what the storage server returns for `sequence` - it has no
        /// bare-array response path at all; the bare form is SOGS's, and `decodingResponses` branches on the difference. A
        /// bare-array stub here would test the right logic through a branch this path never takes
        let storeBody: String = "{\"hash\":\"H2\",\"swarm\":{},\"hf\":[19,3],\"t\":1}"
        let responseData: Data = {
            switch outcome {
                case .noSubResponses: return Data("{\"results\":[]}".utf8)
                case .landed, .subRequestFailed:
                    let code: Int = (outcome == .landed ? 200 : 500)
                    let subResponses: String = (storeBodies ?? Array(repeating: storeBody, count: partCount))
                        .map { "{\"code\":\(code),\"body\":\($0)}" }
                        .joined(separator: ",")

                    return Data("{\"results\":[\(subResponses)]}".utf8)

                case .codes(let codes):
                    let subResponses: String = codes
                        .map { "{\"code\":\($0),\"body\":\(storeBody)}" }
                        .joined(separator: ",")

                    return Data("{\"results\":[\(subResponses)]}".utf8)
            }
        }()

        try await mockNetwork.defaultInitialSetup(using: dependencies)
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
            .then { [storesSent, requestsSent, sentBodies] args in
                let body: String = ((args[2] as? Data).map { String(decoding: $0, as: UTF8.self) } ?? "")
                storesSent.add(body.components(separatedBy: "\"method\":\"store\"").count - 1)
                requestsSent.add(1)
                sentBodies.append(body)
            }
            .thenReturn((Network.ResponseInfo(code: 200, headers: [:]), responseData))

        /// One config with `partCount` parts, and whichever obsolete hashes the test needs swept (or none)
        try await mockLibSessionCache
            .when { $0.configRecoveryData(swarmPublicKey: .any, missingHashes: .any) }
            .thenReturn(
                LibSession.ConfigRecoveryInspection(
                    data: [
                        LibSession.ConfigRecoveryData(
                            variant: .userProfile,
                            missingHashes: ["H2"],
                            allHashes: ["H2"],
                            data: (0..<partCount).map { Data([UInt8($0)]) },
                            seqNo: 1,
                            obsoleteHashes: obsoleteHashes
                        )
                    ]
                )
            )
    }

    /// Stub the byte-holding picture the backfill reads: which keys hashes are active, which already have bytes, and which
    /// have bytes once a merge has run
    ///
    /// The `groupInfo` hash is always present because a device holding *only* keys hashes is a different case. The app is in
    /// the foreground, the only place the backfill runs
    func stubBackfill(activeKeys: Set<String>, withBytes: Set<String>) async throws {
        try await foreground()
        try await mockLibSessionCache
            .when { $0.activeHashesByVariant(for: .any) }
            .thenReturn([.groupKeys: activeKeys, .groupInfo: ["I1"]])
        try await mockLibSessionCache
            .when { try $0.handleConfigMessages(.any, swarmPublicKey: .any, messages: .any) }
            .thenReturn(true)

        try await mockLibSessionCache
            .when { $0.recoverableKeysHashes(for: .any) }
            .thenReturn(withBytes)
    }

    /// Everything the force rekey reads: whether we are an admin, and a rekey path that records rather than performs. The app
    /// is in the foreground, the only place the rekey runs
    func stubRekey(isAdmin: Bool) async throws {
        dependencies.set(singleton: .configForceRekey, to: forceRekeyStore)
        try await foreground()

        try await mockLibSessionCache.when { $0.isAdmin(groupSessionId: .any) }.thenReturn(isAdmin)
        try await mockLibSessionCache.when { $0.recoverableKeysHashes(for: .any) }.thenReturn([])
        try await mockLibSessionCache
            .when { try $0.performAndPushChange(.any, for: .any, sessionId: .any, change: { _ in }) }
            .thenReturn(())
    }

    /// Open a poll for the group and record that it reached levelness, as a good poll does - returning that poll's token
    @discardableResult func beginLevelPoll() async -> ConfigRecovery.PollToken {
        return await markLevel(groupSwarm)
    }

    /// Record the swarm as level the only way production can: from a poll, stamped with that poll's token
    @discardableResult func markLevel(_ swarmPublicKey: String) async -> ConfigRecovery.PollToken {
        let token: ConfigRecovery.PollToken = await store.beginPoll(swarmPublicKey: swarmPublicKey)
        await store.markLocalStateLevelWithSwarm(swarmPublicKey: swarmPublicKey, token: token)

        return token
    }

    /// A `ConfigMessageReceiveJob` for one keys message, built the way the poller queues one
    func configMessageReceiveJob() -> Job {
        return Job(
            variant: .configMessageReceive,
            threadId: groupSwarm,
            details: ConfigMessageReceiveJob.Details(
                messages: [
                    .config(
                        publicKey: groupSwarm,
                        namespace: .configGroupInfo,
                        serverHash: "HASH-JOB",
                        serverTimestampMs: 1234567890,
                        data: Data([1, 2, 3]),
                        uniqueIdentifier: "HASH-JOB"
                    )
                ]
            )
        )!
    }

    /// A service node whose ed25519 key is `character` repeated
    func node(_ character: Character) -> LibSession.Snode {
        return LibSession.Snode(
            ed25519PubkeyHex: String(repeating: character, count: 64),
            ip: "1.1.1.1",
            httpsPort: 10,
            quicPort: 1,
            version: "2.11.0",
            swarmId: 1
        )
    }

    /// Run the keys backfill over `nodes`, each answering with what `answer` returns for it
    @discardableResult func backfill(
        nodes: [LibSession.Snode]? = nil,
        keysVerdict: ConfigRecovery.KeysVerdict = .noVerdict,
        answer: (LibSession.Snode) throws -> [ConfigMessageReceiveJob.Details.MessageInfo]
    ) async -> ConfigRecovery.KeysBackfillOutcome {
        let nodes: [LibSession.Snode] = (nodes ?? [node("a")])

        return await ConfigRecovery.backfillKeysIfNeeded(
            swarmPublicKey: groupSwarm,
            keysVerdict: keysVerdict,
            swarm: { nodes },
            fetchKeysMessages: { try answer($0) },
            using: dependencies
        )
    }

    /// Two backfills an hour apart, from `start`, that every node answers with nothing - enough to give up on every hash
    /// they ask for
    func failBackfillTwice(from start: Date) async -> [ConfigRecovery.KeysBackfillOutcome] {
        var outcomes: [ConfigRecovery.KeysBackfillOutcome] = []

        for offset in [0, 3601] as [TimeInterval] {
            dependencies.dateNow = start.addingTimeInterval(offset)
            outcomes.append(await backfill { _ in [] })
        }

        return outcomes
    }

    /// What a relaunch does to recovery: the in-memory store starts empty, and the database keeps what was written to it
    func relaunch() {
        dependencies.set(singleton: .configRecovery, to: ConfigRecovery.Store())
    }

    /// A keys message as the backfill fetch would hand it back
    func keysMessage(hash: String) -> ConfigMessageReceiveJob.Details.MessageInfo {
        return ConfigMessageReceiveJob.Details.MessageInfo(
            namespace: .configGroupKeys,
            serverHash: hash,
            serverTimestampMs: 1234567890,
            data: Data([1, 2, 3])
        )
    }

    /// Store sub-requests sent to the swarm across every round so far, counted from each request's body as it goes out
    ///
    /// Counted at the network rather than read back from a verify, so a round that sends nothing reads as zero instead of
    /// failing an "at least one call" check
    let storesSent: Counter = Counter()

    /// Every request the round sent, of any kind
    let requestsSent: Counter = Counter()

    /// The body of every request sent, in order
    let sentBodies: Recorder = Recorder()

    /// The same bodies with JSON's `\/` turned back into `/`, since base64 uses `/` and the encoder escapes it
    var sentBodiesUnescaped: [String] { sentBodies.value.map { $0.replacingOccurrences(of: "\\/", with: "/") } }

    final class Recorder: @unchecked Sendable {
        private let lock: NSLock = NSLock()
        private var items: [String] = []

        var value: [String] { lock.withLock { items } }

        func append(_ item: String) { lock.withLock { items.append(item) } }
    }

    final class Counter: @unchecked Sendable {
        private let lock: NSLock = NSLock()
        private var count: Int = 0

        var value: Int { lock.withLock { count } }

        func add(_ amount: Int) { lock.withLock { count += amount } }
    }

    /// A keys config that holds `HASH-KEYS` as an active hash and no bytes behind it, with the message it was loaded from
    struct KeysWithoutBytes {
        let cache: LibSession.Cache
        let message: Data

        /// A supplemental for another member, loaded alongside the rekey, when one was asked for
        let supplemental: Data?
    }

    /// A real keys config holding `HASH-KEYS` - and `HASH-SUPPLEMENT` when `withSupplemental` - as active hashes
    ///
    /// With `retainingBytes` false the config holds no bytes for them: it is reloaded from its own dump with the retained
    /// bytes taken out. With it true the config keeps the bytes it retained when it loaded them
    func keysWithoutBytes(withSupplemental: Bool = false, retainingBytes: Bool = false) throws -> KeysWithoutBytes {
        let userEdSecretKey: [UInt8] = Array(Data(hex: TestConstants.edSecretKey))
        let groupSecret: Data = Data(hex: ConfigRecoveryTestFixture.groupSecretKey)

        /// The admin's view, which makes the keys message and loads it back - retaining its bytes
        let source: [ConfigDump.Variant: LibSession.Config] = try LibSession.createGroupState(
            groupSessionId: groupSessionId,
            userED25519SecretKey: userEdSecretKey,
            groupIdentityPrivateKey: groupSecret
        )

        guard case .groupKeys(let sourceKeys, let sourceInfo, let sourceMembers) = source[.groupKeys] else {
            throw LibSessionError.unableToCreateConfigObject(groupSwarm)
        }

        var member: config_group_member = config_group_member()
        member.set(\.session_id, to: userSwarm)
        member.set(\.admin, to: true)
        groups_members_set(sourceMembers, &member)

        /// A second member for the supplemental to be addressed to - any valid X25519 key that isn't ours
        let otherMemberId: String = "05\(TestConstants.serverPublicKey)"
        var otherMember: config_group_member = config_group_member()
        otherMember.set(\.session_id, to: otherMemberId)
        groups_members_set(sourceMembers, &otherMember)

        var pushPtr: UnsafePointer<UInt8>? = nil
        var pushLen: Int = 0

        guard
            groups_keys_rekey(sourceKeys, sourceInfo, sourceMembers, &pushPtr, &pushLen),
            let pushPtr: UnsafePointer<UInt8> = pushPtr
        else { throw LibSessionError.failedToRekeyGroup }

        let message: Data = Data(bytes: pushPtr, count: pushLen)
        var messageBytes: [UInt8] = Array(message)
        var cHash: [CChar] = "HASH-KEYS".cString(using: .utf8)!
        _ = groups_keys_load_message(
            sourceKeys,
            &cHash,
            &messageBytes,
            messageBytes.count,
            1234567890,
            sourceInfo,
            sourceMembers
        )
        try LibSessionError.throwIfNeeded(sourceKeys)

        let supplemental: Data? = try {
            guard withSupplemental else { return nil }

            let data: Data = try [otherMemberId].withUnsafeCStrArray { cMemberIds in
                var supplementPtr: UnsafeMutablePointer<UInt8>? = nil
                var supplementLen: Int = 0

                guard
                    groups_keys_key_supplement(
                        sourceKeys,
                        cMemberIds.baseAddress,
                        cMemberIds.count,
                        &supplementPtr,
                        &supplementLen
                    ),
                    let supplementPtr: UnsafeMutablePointer<UInt8> = supplementPtr
                else { throw LibSessionError.failedToKeySupplementGroup }

                defer { free(UnsafeMutableRawPointer(mutating: supplementPtr)) }

                return Data(bytes: supplementPtr, count: supplementLen)
            }
            var supplementBytes: [UInt8] = Array(data)
            var cSupplementHash: [CChar] = "HASH-SUPPLEMENT".cString(using: .utf8)!
            _ = groups_keys_load_message(
                sourceKeys,
                &cSupplementHash,
                &supplementBytes,
                supplementBytes.count,
                1234567891,
                sourceInfo,
                sourceMembers
            )
            try LibSessionError.throwIfNeeded(sourceKeys)

            return data
        }()

        var dumpPtr: UnsafeMutablePointer<UInt8>? = nil
        var dumpLen: Int = 0
        groups_keys_dump(sourceKeys, &dumpPtr, &dumpLen)

        guard let dumpPtr: UnsafeMutablePointer<UInt8> = dumpPtr else {
            throw LibSessionError.unableToCreateConfigObject(groupSwarm)
        }

        let dump: [UInt8] = Array(UnsafeBufferPointer(start: dumpPtr, count: dumpLen))
        free(dumpPtr)
        var oldDump: [UInt8] = try (
            retainingBytes ? dump : ConfigRecoveryTestFixture.removingRetainedBytes(fromKeysDump: dump)
        )

        /// The same keys reloaded from the old-format dump, with fresh info and members configs for it to key
        var secretKey: [UInt8] = userEdSecretKey
        var groupPublicKey: [UInt8] = groupSessionId.publicKey
        var groupSecretKey: [UInt8] = Array(groupSecret)
        var error: [CChar] = [CChar](repeating: 0, count: 256)
        var infoConf: UnsafeMutablePointer<config_object>? = nil
        var membersConf: UnsafeMutablePointer<config_object>? = nil
        var keysConf: UnsafeMutablePointer<config_group_keys>? = nil
        _ = groups_info_init(&infoConf, &groupPublicKey, &groupSecretKey, nil, 0, &error)
        _ = groups_members_init(&membersConf, &groupPublicKey, &groupSecretKey, nil, 0, &error)
        let result: Int32 = groups_keys_init(
            &keysConf,
            &secretKey,
            &groupPublicKey,
            &groupSecretKey,
            infoConf,
            membersConf,
            &oldDump,
            oldDump.count,
            &error
        )

        guard
            result == 0,
            let keysConf: UnsafeMutablePointer<config_group_keys> = keysConf,
            let infoConf: UnsafeMutablePointer<config_object> = infoConf,
            let membersConf: UnsafeMutablePointer<config_object> = membersConf
        else { throw LibSessionError.unableToCreateConfigObject(String(cString: error)) }

        return KeysWithoutBytes(
            cache: groupKeysCache(keys: keysConf, info: infoConf, members: membersConf),
            message: message,
            supplemental: supplemental
        )
    }

    /// Returns a member's real keys config that holds `HASH-OLD`, `HASH-MID` and `HASH-KEYS`, with no bytes for `HASH-OLD`.
    ///
    /// The member loads three rekeys. The second arrives a day after the first, and the third more than
    /// `Keys::RETAIN_WINDOW` after the second, so libSession drops the first message's bytes and lists its hash in
    /// `groups_keys_unretained_hashes`. The hash stays active because the first key has not expired yet.
    func keysWithUnretainedHash() throws -> (cache: LibSession.Cache, oldMessage: Data) {
        let userEdSecretKey: [UInt8] = Array(Data(hex: TestConstants.edSecretKey))
        let source: [ConfigDump.Variant: LibSession.Config] = try LibSession.createGroupState(
            groupSessionId: groupSessionId,
            userED25519SecretKey: userEdSecretKey,
            groupIdentityPrivateKey: Data(hex: ConfigRecoveryTestFixture.groupSecretKey)
        )

        guard case .groupKeys(let sourceKeys, let sourceInfo, let sourceMembers) = source[.groupKeys] else {
            throw LibSessionError.unableToCreateConfigObject(groupSwarm)
        }

        var member: config_group_member = config_group_member()
        member.set(\.session_id, to: userSwarm)
        groups_members_set(sourceMembers, &member)

        /// These configs belong to a second device that holds none of the keys yet. Each key it loads therefore takes its
        /// timestamp from the message, which is what lets the test place the first generation outside the retention
        /// window.
        var secretKey: [UInt8] = userEdSecretKey
        var groupPublicKey: [UInt8] = groupSessionId.publicKey
        var error: [CChar] = [CChar](repeating: 0, count: 256)
        var infoConf: UnsafeMutablePointer<config_object>? = nil
        var membersConf: UnsafeMutablePointer<config_object>? = nil
        var keysConf: UnsafeMutablePointer<config_group_keys>? = nil
        _ = groups_info_init(&infoConf, &groupPublicKey, nil, nil, 0, &error)
        _ = groups_members_init(&membersConf, &groupPublicKey, nil, nil, 0, &error)
        let result: Int32 = groups_keys_init(
            &keysConf,
            &secretKey,
            &groupPublicKey,
            nil,
            infoConf,
            membersConf,
            nil,
            0,
            &error
        )

        guard
            result == 0,
            let keysConf: UnsafeMutablePointer<config_group_keys> = keysConf,
            let infoConf: UnsafeMutablePointer<config_object> = infoConf,
            let membersConf: UnsafeMutablePointer<config_object> = membersConf
        else { throw LibSessionError.unableToCreateConfigObject(String(cString: error)) }

        let day: Int64 = (24 * 60 * 60 * 1000)
        let start: Int64 = 1_700_000_000_000
        var oldMessage: Data = Data()

        for (hash, timestampMs) in [("HASH-OLD", start), ("HASH-MID", start + day), ("HASH-KEYS", start + 17 * day)] {
            var pushPtr: UnsafePointer<UInt8>? = nil
            var pushLen: Int = 0

            guard
                groups_keys_rekey(sourceKeys, sourceInfo, sourceMembers, &pushPtr, &pushLen),
                let pushPtr: UnsafePointer<UInt8> = pushPtr
            else { throw LibSessionError.failedToRekeyGroup }

            let message: Data = Data(bytes: pushPtr, count: pushLen)
            var cHash: [CChar] = hash.cString(using: .utf8)!

            /// The admin loads its own rekey back, as a device does once its push lands, which clears the rekey it has
            /// pending.
            var sourceBytes: [UInt8] = Array(message)
            _ = groups_keys_load_message(
                sourceKeys,
                &cHash,
                &sourceBytes,
                sourceBytes.count,
                timestampMs,
                sourceInfo,
                sourceMembers
            )
            try LibSessionError.throwIfNeeded(sourceKeys)

            var memberBytes: [UInt8] = Array(message)
            _ = groups_keys_load_message(
                keysConf,
                &cHash,
                &memberBytes,
                memberBytes.count,
                timestampMs,
                infoConf,
                membersConf
            )
            try LibSessionError.throwIfNeeded(keysConf)

            if hash == "HASH-OLD" { oldMessage = message }
        }

        return (groupKeysCache(keys: keysConf, info: infoConf, members: membersConf), oldMessage)
    }

    /// Returns a cache holding the group's keys, info and members configs, and a `userGroups` config that holds the group's
    /// secret key.
    ///
    /// The recovery round takes its auth from that `userGroups` entry.
    func groupKeysCache(
        keys keysConf: UnsafeMutablePointer<config_group_keys>,
        info infoConf: UnsafeMutablePointer<config_object>,
        members membersConf: UnsafeMutablePointer<config_object>
    ) -> LibSession.Cache {
        let cache: LibSession.Cache = LibSession.Cache(
            userSessionId: SessionId(.standard, hex: TestConstants.publicKey),
            using: dependencies
        )
        cache.setConfig(
            for: .groupKeys,
            sessionId: groupSessionId,
            to: .groupKeys(keysConf, info: infoConf, members: membersConf)
        )
        cache.setConfig(for: .groupInfo, sessionId: groupSessionId, to: .groupInfo(infoConf))
        cache.setConfig(for: .groupMembers, sessionId: groupSessionId, to: .groupMembers(membersConf))

        var userEdSK: [UInt8] = Array(Data(hex: TestConstants.edSecretKey))
        var groupsConf: UnsafeMutablePointer<config_object>!
        _ = user_groups_init(&groupsConf, &userEdSK, nil, 0, nil)
        var userGroup: ugroups_group_info = ugroups_group_info()
        var cGroupId: [CChar] = groupSwarm.cString(using: .utf8)!
        _ = user_groups_get_or_construct_group(groupsConf, &userGroup, &cGroupId)
        userGroup.set(\.secretkey, to: Data(hex: ConfigRecoveryTestFixture.groupSecretKey))
        userGroup.have_secretkey = true
        _ = user_groups_set_group(groupsConf, &userGroup)
        cache.setConfig(
            for: .userGroups,
            sessionId: SessionId(.standard, hex: TestConstants.publicKey),
            to: .userGroups(groupsConf)
        )

        return cache
    }

    /// A Keys dump with its retained message bytes - the `C` entry of the top-level dict - taken out
    ///
    /// The raw encodings are copied rather than re-serialised, so what comes back is byte-for-byte what code from before
    /// retention wrote for the same state
    static func removingRetainedBytes(fromKeysDump dump: [UInt8]) throws -> [UInt8] {
        struct Malformed: Error {}

        /// The index just past the element starting at `index`
        func end(of index: Int) throws -> Int {
            guard index < dump.count else { throw Malformed() }

            switch dump[index] {
                case UInt8(ascii: "i"):
                    guard let e: Int = dump[index...].firstIndex(of: UInt8(ascii: "e")) else { throw Malformed() }
                    return e + 1

                case UInt8(ascii: "l"), UInt8(ascii: "d"):
                    var cursor: Int = index + 1
                    while cursor < dump.count, dump[cursor] != UInt8(ascii: "e") { cursor = try end(of: cursor) }
                    guard cursor < dump.count else { throw Malformed() }
                    return cursor + 1

                default:
                    guard let colon: Int = dump[index...].firstIndex(of: UInt8(ascii: ":")) else { throw Malformed() }
                    guard let length: Int = Int(String(decoding: dump[index..<colon], as: UTF8.self)) else { throw Malformed() }
                    return colon + 1 + length
            }
        }

        guard dump.first == UInt8(ascii: "d") else { throw Malformed() }

        var result: [UInt8] = [UInt8(ascii: "d")]
        var cursor: Int = 1

        while cursor < dump.count, dump[cursor] != UInt8(ascii: "e") {
            let keyEnd: Int = try end(of: cursor)
            let valueEnd: Int = try end(of: keyEnd)

            if Array(dump[cursor..<keyEnd]) != Array("1:C".utf8) {
                result.append(contentsOf: dump[cursor..<valueEnd])
            }

            cursor = valueEnd
        }

        result.append(UInt8(ascii: "e"))
        return result
    }

    /// A keys message as a fetch hands it back, carrying the real bytes
    func realKeysMessage(_ data: Data) -> ConfigMessageReceiveJob.Details.MessageInfo {
        return ConfigMessageReceiveJob.Details.MessageInfo(
            namespace: .configGroupKeys,
            serverHash: "HASH-KEYS",
            serverTimestampMs: 1234567890,
            data: data
        )
    }

    /// Returns the body of a store sub-response whose top-level hash is `hash`, with one node in `swarm` returning each
    /// of `nodeHashes`.
    ///
    /// Each node signs the hash it returns with its own key, because a store response fails validation unless enough of
    /// its nodes' signatures verify.
    static func storeBody(hash: String, nodeHashes: [String] = []) -> String {
        let swarm: String = nodeHashes.enumerated()
            .map { index, nodeHash in
                var seed: [UInt8] = [UInt8](repeating: UInt8(index + 1), count: 32)
                var publicKey: [UInt8] = [UInt8](repeating: 0, count: 32)
                var secretKey: [UInt8] = [UInt8](repeating: 0, count: 64)
                var message: [UInt8] = Array(nodeHash.utf8)
                var signature: [UInt8] = [UInt8](repeating: 0, count: 64)
                _ = session_ed25519_key_pair_seed(&seed, &publicKey, &secretKey)
                _ = session_ed25519_sign(&secretKey, &message, message.count, &signature)
                let nodeKey: String = publicKey.map { String(format: "%02x", $0) }.joined()

                return "\"\(nodeKey)\":{\"hash\":\"\(nodeHash)\",\"signature\":\"\(Data(signature).base64EncodedString())\"}"
            }
            .joined(separator: ",")

        return "{\"hash\":\"\(hash)\",\"swarm\":{\(swarm)},\"hf\":[19,3],\"t\":1}"
    }

    /// Returns a keys message that libSession rejects, under its own hash.
    ///
    /// It is a valid keys message with one byte appended. libSession rejects a keys message with anything after its dict, so
    /// this message is rejected although the dict itself is valid.
    func rejectedKeysMessage(_ data: Data) -> ConfigMessageReceiveJob.Details.MessageInfo {
        return ConfigMessageReceiveJob.Details.MessageInfo(
            namespace: .configGroupKeys,
            serverHash: "HASH-REJECTED",
            serverTimestampMs: 1234567891,
            data: (data + Data([UInt8(ascii: "e")]))
        )
    }

    /// Whether the group's stored keys dump now carries `message`'s bytes
    func storedKeysDumpContains(_ message: Data) async throws -> Bool {
        let dump: Data? = try await mockStorage.read { [groupSwarm] db in
            try ConfigDump
                .filter(ConfigDump.Columns.publicKey == groupSwarm)
                .filter(ConfigDump.Columns.variant == ConfigDump.Variant.groupKeys)
                .fetchOne(db)?
                .data
        }

        return (dump?.range(of: message) != nil)
    }

    /// A merge through a real cache persists the dump, which also replicates it to the notification extension
    func stubDumpReplication() async throws {
        let extensionHelper: MockExtensionHelper = MockExtensionHelper.create(using: dependencies)
        dependencies.set(singleton: .extensionHelper, to: extensionHelper)
        try await extensionHelper.when { $0.replicate(dump: .any, replaceExisting: .any) }.thenReturn(())
    }

    /// A real contacts config large enough to push as three parts, pushed and confirmed, in a cache of its own
    ///
    /// Contacts filled with pseudo-random names, nicknames, profile URLs and keys, so compression cannot fold them back
    /// under a part's size. Seeded, so the part count is the same on every run
    func threePartContacts() throws -> (cache: LibSession.Cache, hashes: [String]) {
        var userEdSecretKey: [UInt8] = Array(Data(hex: TestConstants.edSecretKey))
        var error: [CChar] = [CChar](repeating: 0, count: 256)
        var conf: UnsafeMutablePointer<config_object>?
        _ = contacts_init(&conf, &userEdSecretKey, nil, 0, &error)

        guard let conf: UnsafeMutablePointer<config_object> = conf else {
            throw LibSessionError.unableToCreateConfigObject("contacts")
        }

        var random: ARC4RandomNumberGenerator = ARC4RandomNumberGenerator(seed: 1000)

        for _ in 0..<500 {
            var cSessionId: [CChar] = "05\(random.nextBytes(count: 32).toHexString())".cString(using: .utf8)!
            var contact: contacts_contact = contacts_contact()

            guard contacts_get_or_construct(conf, &contact, &cSessionId) else {
                throw LibSessionError.getOrConstructFailedUnexpectedly
            }

            contact.set(\.name, to: random.nextBytes(count: 50).toHexString())
            contact.set(\.nickname, to: random.nextBytes(count: 50).toHexString())
            contact.set(\.profile_pic.url, to: random.nextBytes(count: 111).toHexString())
            contact.set(\.profile_pic.key, to: random.nextBytes(count: 32))
            contacts_set(conf, &contact)
        }

        let config: LibSession.Config = .contacts(conf)
        let pushed: LibSession.PendingPushes? = try config.push(variant: .contacts)
        let parts: Int = (pushed?.pushData.first?.data.count ?? 0)
        let hashes: [String] = (0..<parts).map { "HASH-CONTACTS-\($0)" }
        try config.confirmPushed(seqNo: (pushed?.pushData.first?.seqNo ?? 0), hashes: hashes)

        let cache: LibSession.Cache = LibSession.Cache(
            userSessionId: SessionId(.standard, hex: TestConstants.publicKey),
            using: dependencies
        )
        cache.setConfig(for: .contacts, sessionId: SessionId(.standard, hex: TestConstants.publicKey), to: config)

        return (cache, hashes)
    }

    /// Route the recovery round through `cache` instead of the mock
    func useRealLibSession(_ cache: LibSession.Cache) {
        dependencies.set(cache: .libSession, to: cache)
    }

    /// Give the admin cache's `userGroups` entry the group's secret key, which is where the round's auth comes from
    func giveAdminGroupAuth() {
        var userGroup: ugroups_group_info = ugroups_group_info()
        var cGroupId: [CChar] = groupSwarm.cString(using: .utf8)!

        guard user_groups_get_group(userGroupsConf, &userGroup, &cGroupId) else { return }

        userGroup.set(\.secretkey, to: Data(hex: ConfigRecoveryTestFixture.groupSecretKey))
        userGroup.have_secretkey = true
        _ = user_groups_set_group(userGroupsConf, &userGroup)
    }

    /// Give the member cache member auth - its own `userGroups` config holding auth data - and a crypto that signs anything
    ///
    /// A fresh `userGroups` config rather than the admin cache's: one config registered in two caches is freed twice
    func giveMemberGroupAuth() async throws {
        var userEdSecretKey: [UInt8] = Array(Data(hex: TestConstants.edSecretKey))
        var groupsConf: UnsafeMutablePointer<config_object>!
        _ = user_groups_init(&groupsConf, &userEdSecretKey, nil, 0, nil)

        var userGroup: ugroups_group_info = ugroups_group_info()
        var cGroupId: [CChar] = groupSwarm.cString(using: .utf8)!
        _ = user_groups_get_or_construct_group(groupsConf, &userGroup, &cGroupId)
        userGroup.set(\.auth_data, to: Data(repeating: 1, count: 100))
        userGroup.have_auth_data = true
        _ = user_groups_set_group(groupsConf, &userGroup)

        memberLibSessionCache.setConfig(
            for: .userGroups,
            sessionId: SessionId(.standard, hex: TestConstants.publicKey),
            to: .userGroups(groupsConf)
        )

        let crypto: MockCrypto = MockCrypto.create(using: dependencies)
        dependencies.set(singleton: .crypto, to: crypto)
        try await crypto
            .when { try $0.tryGenerate(.signatureSubaccount(config: .any, verificationBytes: .any, memberAuthData: .any)) }
            .thenReturn(Authentication.Signature.subaccount(subaccount: [], subaccountSig: [], signature: []))
    }

    /// Store the group's thread and `ClosedGroup` row, with the expired flag as given
    func insertGroup(expired: Bool) async throws {
        try await mockStorage.write { [groupSwarm, dependencies] db in
            _ = try SessionThread.upsert(
                db,
                id: groupSwarm,
                variant: .group,
                values: SessionThread.TargetValues(creationDateTimestamp: .setTo(0), shouldBeVisible: .useExisting),
                using: dependencies
            )
            try ClosedGroup(
                threadId: groupSwarm,
                name: "TestGroup",
                formationTimestamp: 0,
                shouldPoll: true,
                invited: false,
                expired: expired
            ).upsert(db)
        }
    }

    /// The group's expired flag as stored
    func groupExpiredFlag() async throws -> Bool? {
        return try await mockStorage.read { [groupSwarm] db in
            try ClosedGroup
                .filter(id: groupSwarm)
                .select(.expired)
                .asRequest(of: Bool.self)
                .fetchOne(db)
        }
    }

    /// A report from the group's poll: `keys` are its active keys hashes, `missing` of them are gone, and this device holds
    /// bytes for `withBytes`. The group's info hash is held and present
    func groupKeysReport(keys: Set<String>, missing: Set<String>, withBytes: Set<String>) -> ConfigRecovery.DetectionReport {
        return ConfigRecovery.DetectionReport(
            detection: .checked(missingHashes: missing),
            activeHashesByVariant: [.groupKeys: keys, .groupInfo: ["I1"]],
            recoverableKeysHashes: withBytes
        )
    }

    /// Make the round's inspection hand back the retained bytes for `missing` keys hashes, and the store answer `outcome`
    ///
    /// The message is retained under `keysMessageHash` when one is given, and the store's sub-response body is
    /// `storeBody` when one is given.
    func stubKeysRepair(
        missing: Set<String>,
        outcome: StoreOutcome,
        keysMessageHash: String? = nil,
        storeBody: String? = nil
    ) async throws {
        try await stubRecovery(partCount: 1, obsoleteHashes: [], outcome: outcome, storeBodies: storeBody.map { [$0] })
        try await mockLibSessionCache
            .when { $0.authData(groupSessionId: .any) }
            .thenReturn(
                GroupAuthData(groupIdentityPrivateKey: Data(hex: ConfigRecoveryTestFixture.groupSecretKey), authData: nil)
            )
        try await mockLibSessionCache
            .when { $0.configRecoveryData(swarmPublicKey: .any, missingHashes: .any) }
            .thenReturn(
                LibSession.ConfigRecoveryInspection(
                    data: [
                        LibSession.ConfigRecoveryData(
                            variant: .groupKeys,
                            missingHashes: missing,
                            allHashes: missing,
                            data: [Data([7])],
                            seqNo: 0,
                            obsoleteHashes: [],
                            keysMessageHashes: (keysMessageHash.map { [$0] } ?? [])
                        )
                    ]
                )
            )
    }

    /// Run one recovery round for `swarmPublicKey` with `missing` reported gone from a `userProfile` config, at `now`
    func recoveryRound(
        missing: Set<String> = ["H2"],
        variant: ConfigDump.Variant = .userProfile,
        swarmPublicKey: String? = nil,
        at now: Date? = nil
    ) async {
        if let now: Date = now { dependencies.dateNow = now }

        await ConfigRecovery.recoverIfNeeded(
            report(missing: missing, activeHashesByVariant: [variant: missing]),
            swarmPublicKey: (swarmPublicKey ?? userSwarm),
            using: dependencies
        )
    }

    /// Whether the hash is still available for another attempt, i.e. it was not barred by the round that just ran
    func isStillRetryable(_ hash: String) async -> Bool {
        return await store.hashesEligibleForRecovery([hash], now: now).contains(hash)
    }

    /// The shape of each batch that actually reached the network, in order
    func batchShapes() async -> [(subRequests: Int, hasDelete: Bool)] {
        let info = await mockNetwork
            .verify {
                try await $0.send(
                    endpoint: MockEndpoint.any,
                    destination: .any,
                    body: .any,
                    category: .any,
                    requestTimeout: .any,
                    overallTimeout: .any
                )
            }
            .wasCalled(atLeast: 1, timeout: .milliseconds(500))

        return (info?.matchingCalls ?? []).map { call in
            /// Counting method occurrences rather than decoding the batch - the body is the encoded sequence, and the count
            /// plus whether a delete is present is all these assertions need
            let summary: String = (call.parameterSummary ?? "")

            return (
                subRequests: (summary.components(separatedBy: "\"method\"").count - 1),
                /// Identified by the hash it must sweep rather than by an endpoint name - that asserts the sweep targeted
                /// the right thing, and doesn't depend on how the summary spells the endpoint
                hasDelete: summary.contains("OLD-HASH")
            )
        }
    }

    func foreground() async throws {
        try await mockAppContext.when { $0.reportedApplicationState }.thenReturn(UIApplication.State.active)

        /// Needed only by the keys tests: a landed repair clears the expired flag, and that write reaches `isMainApp`
        try await mockAppContext.when { $0.isMainApp }.thenReturn(true)
    }

    func recoveryData(missing: Set<String>) -> [LibSession.ConfigRecoveryData] {
        return libSessionCache.configRecoveryData(swarmPublicKey: groupSwarm, missingHashes: missing).data
    }

    func memberRecoveryData(missing: Set<String>) -> [LibSession.ConfigRecoveryData] {
        return memberLibSessionCache.configRecoveryData(swarmPublicKey: groupSwarm, missingHashes: missing).data
    }

    func keysOnlyInspection(missing: Set<String>) -> LibSession.ConfigRecoveryInspection {
        return keysOnlyLibSessionCache.configRecoveryData(swarmPublicKey: groupSwarm, missingHashes: missing)
    }

    /// What the keys-only cache believes it currently holds - the premise the test below rests on
    func keysOnlyActiveHashes() -> Set<String> {
        return (keysOnlyLibSessionCache.activeHashesByVariant(for: groupSwarm)[.groupKeys] ?? [])
    }

    func memberConfigIsReadOnly() -> Bool {
        /// A read-only config never gets the obsolete-hash list handed back, which is the observable difference that makes the
        /// "member can re-store but never prune" assertion meaningful rather than incidental
        return (LibSession.Config.groupInfo(memberInfoConf).activeHashes() == ["HASH-MEMBER"])
    }

    func currentSeqNo() -> Int64 {
        return ((try? LibSession.Config.groupInfo(groupInfoConf).push(variant: .groupInfo))?.pushData.first?.seqNo ?? -1)
    }

    func markGroupDestroyed() {
        var userGroup: ugroups_group_info = ugroups_group_info()
        var cGroupId: [CChar] = groupSwarm.cString(using: .utf8)!

        guard user_groups_get_group(userGroupsConf, &userGroup, &cGroupId) else { return }

        ugroups_group_set_destroyed(&userGroup)
        _ = user_groups_set_group(userGroupsConf, &userGroup)
    }

    /// One message this config can take in and one it cannot, to show a partial merge reports itself
    func mergeOneGoodOneGarbage() throws -> (latestServerTimestampMs: Int64?, mergedCount: Int, rejectedCount: Int) {
        let good: Data = ((try LibSession.Config.groupInfo(groupInfoConf).push(variant: .groupInfo))?
            .pushData.first?.data.first ?? Data())

        return try LibSession.Config.groupInfo(groupInfoConf).merge([
            ConfigMessageReceiveJob.Details.MessageInfo(
                namespace: .configGroupInfo,
                serverHash: "HASH-GOOD",
                serverTimestampMs: 1234567890,
                data: good
            ),
            ConfigMessageReceiveJob.Details.MessageInfo(
                namespace: .configGroupInfo,
                serverHash: "HASH-GARBAGE",
                serverTimestampMs: 1234567891,
                data: Data([9, 9, 9, 9])
            )
        ])
    }

    // MARK: - Initialization

    static func create() async throws -> ConfigRecoveryTestFixture {
        let fixture: ConfigRecoveryTestFixture = ConfigRecoveryTestFixture()
        try await fixture.applyBaselineStubs()

        return fixture
    }

    private func applyBaselineStubs() async throws {
        dependencies.set(singleton: .configRecovery, to: store)
        try await mockStorage.perform(migrations: SNMessagingKit.migrations)
        try await mockGeneralCache.defaultInitialSetup()
        try await mockLibSessionCache.defaultInitialSetup()

        libSessionCache = LibSession.Cache(
            userSessionId: SessionId(.standard, hex: TestConstants.publicKey),
            using: dependencies
        )

        /// A full group config set (keys wired into info & members) - a standalone `groups_info` config has no encryption key
        /// until a keys message is loaded into it, so it can't produce push data at all
        let groupState: [ConfigDump.Variant: LibSession.Config] = try LibSession.createGroupState(
            groupSessionId: groupSessionId,
            userED25519SecretKey: Array(Data(hex: TestConstants.edSecretKey)),
            groupIdentityPrivateKey: Data(hex: ConfigRecoveryTestFixture.groupSecretKey)
        )

        guard case .groupKeys(let keysConf, let infoConf, let membersConf) = groupState[.groupKeys] else {
            throw LibSessionError.unableToCreateConfigObject(groupSessionId.hexString)
        }

        groups_info_set_name(infoConf, "TestGroup")
        groupInfoConf = infoConf
        groupKeysConf = keysConf

        /// The group needs its admin as a member and an initial key generation, otherwise the info config has no encryption
        /// key and can't produce push data at all
        var member: config_group_member = config_group_member()
        member.set(\.session_id, to: userSwarm)
        member.set(\.admin, to: true)
        groups_members_set(membersConf, &member)
        try LibSessionError.throwIfNeeded(membersConf)

        var pushResult: UnsafePointer<UInt8>? = nil
        var pushResultLen: Int = 0
        _ = groups_keys_rekey(keysConf, infoConf, membersConf, &pushResult, &pushResultLen)

        /// The admin's keys message, needed to give the member view a decryption key
        let keysMessage: Data = (pushResult.map { Data(bytes: $0, count: pushResultLen) } ?? Data())

        /// Push and confirm so the config is clean with a single known active hash - the state a real config is in
        /// whenever recovery could apply to it
        let config: LibSession.Config = .groupInfo(infoConf)
        let pushed: LibSession.PendingPushes? = try config.push(variant: .groupInfo)
        try config.confirmPushed(seqNo: (pushed?.pushData.first?.seqNo ?? 0), hashes: ["HASH-INFO"])

        /// A read-only member view of the same group, for the member-path test
        ///
        /// Built the way a real member gets one: no group identity key (so `is_readonly()`), the admin's keys message loaded to
        /// supply the decryption key, then the admin's config merged in. That merge is what retains the admin's signature, which
        /// is why a member's re-store reproduces byte-identical bytes without being able to sign
        let memberState: [ConfigDump.Variant: LibSession.Config] = try LibSession.createGroupState(
            groupSessionId: groupSessionId,
            userED25519SecretKey: Array(Data(hex: TestConstants.edSecretKey)),
            groupIdentityPrivateKey: nil
        )

        guard
            case .groupKeys(let memberKeysConf, let readOnlyInfoConf, let memberMembersConf) = memberState[.groupKeys]
        else { throw LibSessionError.unableToCreateConfigObject(groupSessionId.hexString) }

        memberInfoConf = readOnlyInfoConf

        var keysBytes: [UInt8] = Array(keysMessage)
        var cKeysHash: [CChar] = "HASH-KEYS".cString(using: .utf8)!
        _ = groups_keys_load_message(
            memberKeysConf,
            &cKeysHash,
            &keysBytes,
            keysBytes.count,
            1234567890,
            readOnlyInfoConf,
            memberMembersConf
        )

        /// Merge the admin's pushed config so the member view *becomes* it, carrying the signature, and ends up clean with
        /// `HASH-MEMBER` as its one active hash
        let adminInfoPush: Data = (pushed?.pushData.first?.data.first ?? Data())
        _ = try LibSession.Config.groupInfo(readOnlyInfoConf).merge([
            ConfigMessageReceiveJob.Details.MessageInfo(
                namespace: .configGroupInfo,
                serverHash: "HASH-MEMBER",
                serverTimestampMs: 1234567891,
                data: adminInfoPush
            )
        ])

        memberLibSessionCache = LibSession.Cache(
            userSessionId: SessionId(.standard, hex: TestConstants.publicKey),
            using: dependencies
        )
        memberLibSessionCache.setConfig(for: .groupInfo, sessionId: groupSessionId, to: .groupInfo(readOnlyInfoConf))

        /// A third member view, used only to register a `groupKeys` config on its own
        ///
        /// It has to be its own state rather than reusing the member view above, for the double-free reason on
        /// `keysOnlyLibSessionCache`: that view's info pointer is already registered as `.groupInfo` elsewhere
        let keysOnlyState: [ConfigDump.Variant: LibSession.Config] = try LibSession.createGroupState(
            groupSessionId: groupSessionId,
            userED25519SecretKey: Array(Data(hex: TestConstants.edSecretKey)),
            groupIdentityPrivateKey: nil
        )

        guard
            case .groupKeys(let keysOnlyKeysConf, let keysOnlyInfoConf, let keysOnlyMembersConf) = keysOnlyState[.groupKeys],
            let keysOnlyConfig: LibSession.Config = keysOnlyState[.groupKeys]
        else { throw LibSessionError.unableToCreateConfigObject(groupSessionId.hexString) }

        /// Load the admin's keys message so the config genuinely holds `HASH-KEYS` as an active hash - without that the guard
        /// under test is never reached, because the hash wouldn't match anything
        var keysOnlyBytes: [UInt8] = Array(keysMessage)
        var cKeysOnlyHash: [CChar] = "HASH-KEYS".cString(using: .utf8)!
        _ = groups_keys_load_message(
            keysOnlyKeysConf,
            &cKeysOnlyHash,
            &keysOnlyBytes,
            keysOnlyBytes.count,
            1234567890,
            keysOnlyInfoConf,
            keysOnlyMembersConf
        )

        keysOnlyLibSessionCache = LibSession.Cache(
            userSessionId: SessionId(.standard, hex: TestConstants.publicKey),
            using: dependencies
        )
        keysOnlyLibSessionCache.setConfig(for: .groupKeys, sessionId: groupSessionId, to: keysOnlyConfig)

        var userEdSecretKey: [UInt8] = Array(Data(hex: TestConstants.edSecretKey))
        var groupsConf: UnsafeMutablePointer<config_object>!
        _ = user_groups_init(&groupsConf, &userEdSecretKey, nil, 0, nil)
        userGroupsConf = groupsConf

        /// The group has to exist in `userGroups` for the kicked/destroyed checks to have anything to read
        var userGroup: ugroups_group_info = ugroups_group_info()
        var cGroupId: [CChar] = groupSwarm.cString(using: .utf8)!
        _ = user_groups_get_or_construct_group(groupsConf, &userGroup, &cGroupId)
        _ = user_groups_set_group(groupsConf, &userGroup)

        /// Deliberately no `userGroups` on the member cache. Registering the *same* config pointer in two
        /// `LibSession.Cache` instances double-frees it - each `ConfigStore.deinit` frees what it holds, so the second
        /// deallocation aborts the whole test process. The kicked/destroyed checks return `false` when the config is absent,
        /// which is what this path wants anyway
        libSessionCache.setConfig(for: .groupInfo, sessionId: groupSessionId, to: .groupInfo(infoConf))
        libSessionCache.setConfig(
            for: .userGroups,
            sessionId: SessionId(.standard, hex: TestConstants.publicKey),
            to: .userGroups(groupsConf)
        )
    }
}

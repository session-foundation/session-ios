// Copyright © 2026 Session Technology Foundation. All rights reserved.

import Foundation
import UIKit
import GRDB
import Quick
import Nimble
import SessionUtil
import SessionUtilitiesKit
import TestUtilities

@testable import SessionNetworkingKit
@testable import SessionMessagingKit

class SwarmPollerSpec: AsyncSpec {
    override class func spec() {
        @TestState var fixture: SwarmPollerTestFixture!

        beforeEach {
            fixture = try await SwarmPollerTestFixture.create()
        }

        // MARK: - a SwarmPoller processing a poll response
        describe("a SwarmPoller processing a poll response") {
            // MARK: -- when a message fails to process on the notification extension import path
            context("when a message fails to process on the notification extension import path") {
                // MARK: ---- removes the orphan dedupe record so the message can be reprocessed by a later poll
                it("removes the orphan dedupe record so the message can be reprocessed by a later poll") {
                    _ = try await fixture.mockStorage.write { db in
                        SwarmPoller.processPollResponse(
                            db,
                            cat: .poller,
                            source: .pushNotification,
                            swarmPublicKey: fixture.groupId.hexString,
                            shouldStoreMessages: true,
                            ignoreDedupeFiles: true,
                            forceSynchronousProcessing: true,
                            sortedMessages: [(
                                namespace: .groupMessages,
                                messages: [fixture.message(hash: "TestHash")],
                                lastHash: nil
                            )],
                            using: fixture.dependencies
                        )
                    }

                    await fixture.mockExtensionHelper
                        .verify {
                            try $0.removeDedupeRecord(
                                threadId: fixture.groupId.hexString,
                                uniqueIdentifier: "TestHash"
                            )
                        }
                        .wasCalled(exactly: 1, timeout: .milliseconds(100))
                }
            }

            // MARK: -- when a config message fails to merge on the notification extension import path
            context("when a config message fails to merge on the notification extension import path") {
                // MARK: ---- removes the orphan dedupe record so the config message can be reprocessed by a later poll
                it("removes the orphan dedupe record so the config message can be reprocessed by a later poll") {
                    _ = try await fixture.mockStorage.write { db in
                        SwarmPoller.processPollResponse(
                            db,
                            cat: .poller,
                            source: .pushNotification,
                            swarmPublicKey: fixture.userSessionId.hexString,
                            shouldStoreMessages: true,
                            ignoreDedupeFiles: true,
                            forceSynchronousProcessing: true,
                            sortedMessages: [(
                                namespace: .configUserGroups,
                                messages: [fixture.configMessage(hash: "TestConfigHash")],
                                lastHash: nil
                            )],
                            using: fixture.dependencies
                        )
                    }

                    /// The extension created a dedupe file for this config message when it received it, so without removing it the
                    /// message would be dropped as a duplicate on every future poll and the config change would never apply
                    await fixture.mockExtensionHelper
                        .verify {
                            try $0.removeDedupeRecord(
                                threadId: fixture.userSessionId.hexString,
                                uniqueIdentifier: "TestConfigHash"
                            )
                        }
                        .wasCalled(exactly: 1, timeout: .milliseconds(100))
                }
            }

            // MARK: -- when a config message fails to merge on the normal (non-synchronous) poll path
            context("when a config message fails to merge on the normal (non-synchronous) poll path") {
                // MARK: ---- does not remove the dedupe record
                it("does not remove the dedupe record") {
                    _ = try await fixture.mockStorage.write { db in
                        SwarmPoller.processPollResponse(
                            db,
                            cat: .poller,
                            source: .snode(fixture.snode),
                            swarmPublicKey: fixture.userSessionId.hexString,
                            shouldStoreMessages: true,
                            ignoreDedupeFiles: false,
                            forceSynchronousProcessing: false,
                            sortedMessages: [(
                                namespace: .configUserGroups,
                                messages: [fixture.configMessage(hash: "TestConfigHash")],
                                lastHash: nil
                            )],
                            using: fixture.dependencies
                        )
                    }

                    await fixture.mockExtensionHelper
                        .verify { try $0.removeDedupeRecord(threadId: .any, uniqueIdentifier: .any) }
                        .wasNotCalled(timeout: .milliseconds(100))
                }
            }

            // MARK: -- when a message fails to process on the normal (non-synchronous) poll path
            context("when a message fails to process on the normal (non-synchronous) poll path") {
                // MARK: ---- does not remove the dedupe record
                it("does not remove the dedupe record") {
                    _ = try await fixture.mockStorage.write { db in
                        SwarmPoller.processPollResponse(
                            db,
                            cat: .poller,
                            source: .pushNotification,
                            swarmPublicKey: fixture.groupId.hexString,
                            shouldStoreMessages: true,
                            ignoreDedupeFiles: false,
                            forceSynchronousProcessing: false,
                            sortedMessages: [(
                                namespace: .groupMessages,
                                messages: [fixture.message(hash: "TestHash")],
                                lastHash: nil
                            )],
                            using: fixture.dependencies
                        )
                    }

                    await fixture.mockExtensionHelper
                        .verify { try $0.removeDedupeRecord(threadId: .any, uniqueIdentifier: .any) }
                        .wasNotCalled(timeout: .milliseconds(100))
                }
            }
        }

        // MARK: - a SwarmPoller deciding whether local state is level with the swarm
        ///
        /// Config recovery will not re-store anything until this is established, so getting it wrong in either direction
        /// breaks the feature silently: too strict and recovery never runs, too loose and a device can re-store over state
        /// it hasn't seen yet.
        ///
        /// Deliberately driven through the real poll path rather than by calling the recovery cache directly - supplying
        /// the precondition in test setup is exactly what would hide the defect these two cover.
        describe("a SwarmPoller deciding whether local state is level with the swarm") {
            // MARK: -- when every namespace answered with no messages
            context("when every namespace answered with no messages") {
                // MARK: ---- V22 treats the local state as level with the swarm
                it("V22 treats the local state as level with the swarm") {
                    try await fixture.stubPoll(namespacesAnswer: .allSucceededEmpty)

                    /// Not `try?` - if the poll fails, the flag would be unset for the wrong reason and this test would be
                    /// asserting nothing
                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    await expect { await fixture.recoveryStore.localStateIsLevelWithSwarm(swarmPublicKey: fixture.userSwarm) }
                        .to(beTrue())
                }
            }

            // MARK: -- when every namespace failed
            context("when every namespace failed") {
                // MARK: ---- V22a does not treat the local state as level with the swarm
                it("V22a does not treat the local state as level with the swarm") {
                    /// A failed retrieve is dropped from the response entirely, so this arrives with the same message count
                    /// as a swarm that genuinely holds nothing. It tells us nothing about swarm state, and treating it as
                    /// "level" would let recovery run on the strength of a total failure
                    try await fixture.stubPoll(namespacesAnswer: .allFailed)

                    /// Not `try?` - a poll that threw would leave the flag unset too, so swallowing the error would make
                    /// this assertion meaningless
                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    await expect { await fixture.recoveryStore.localStateIsLevelWithSwarm(swarmPublicKey: fixture.userSwarm) }
                        .to(beFalse())
                }
            }

            // MARK: -- when a failed poll is followed by a clean one
            context("when a failed poll is followed by a clean one") {
                // MARK: ---- V22e treats the local state as level, because a failed poll lost no information
                it("V22e treats the local state as level, because a failed poll lost no information") {
                    /// The narrowing that keeps the incomplete-merge stickiness honest: a failed fetch must not withdraw
                    /// the swarm for the session. Nothing was consumed - the read cursor never moved - so a later successful
                    /// poll is free to establish that we're level.
                    ///
                    /// Only an incomplete *merge* is sticky, and only because that one advances the cursor past a message it
                    /// then fails to take in. Without this test, widening the stickiness to "any not-level verdict" would pass
                    /// every other vector while disabling recovery for a session over a single network blip
                    try await fixture.stubPoll(namespacesAnswer: .allFailed)
                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    await expect { await fixture.recoveryStore.localStateIsLevelWithSwarm(swarmPublicKey: fixture.userSwarm) }
                        .to(beFalse())

                    try await fixture.stubPoll(namespacesAnswer: .allSucceededEmpty)
                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    await expect { await fixture.recoveryStore.localStateIsLevelWithSwarm(swarmPublicKey: fixture.userSwarm) }
                        .to(beTrue())
                }
            }

            // MARK: -- when recovery has work and it fails
            context("when recovery has work and it fails") {
                // MARK: ---- V13f completes the poll normally regardless
                it("V13f completes the poll normally regardless") {
                    /// Recovery is a best-effort repair that RIDES ON the poll, so it must never be able to fail the thing it
                    /// depends on - a recovery step that stops polling removes its own precondition and takes everything else
                    /// polling does with it (messages, merges, the failure counter).
                    ///
                    /// On iOS the escape route is closed by the type system rather than by a catch: `recoverIfNeeded` and
                    /// `applyKeysVerdictIfNeeded` are `async` without `throws`, so the call sites below compile without
                    /// `try` and the compiler guarantees nothing propagates. `configRecoveryData` is likewise non-throwing in
                    /// the protocol, so not even a mock can throw from the inspection. This asserts the observable half:
                    /// recovery genuinely running and failing leaves the poll intact.
                    ///
                    /// Recovery only runs on a detection, and a detection needs held config hashes and an `expire` answer
                    /// that lacks one of them - so the poll holds `H2` and the node's answer does not know it
                    try await fixture.stubPoll(namespacesAnswer: .allSucceededEmpty, expireMissing: ["H2"])
                    try await fixture.mockAppContext
                        .when { $0.reportedApplicationState }
                        .thenReturn(UIApplication.State.active)
                    try await fixture.mockLibSessionCache
                        .when { $0.configRecoveryData(swarmPublicKey: .any, missingHashes: .any) }
                        .thenReturn(
                            LibSession.ConfigRecoveryInspection(
                                data: [
                                    LibSession.ConfigRecoveryData(
                                        variant: .userProfile,
                                        missingHashes: ["H2"],
                                        allHashes: ["H2"],
                                        data: [Data([1, 2, 3])],
                                        seqNo: 1,
                                        obsoleteHashes: []
                                    )
                                ]
                            )
                        )

                    /// Give recovery something to do, and a swarm it believes it is level with
                    let earlierPoll: ConfigRecovery.PollToken = await fixture.recoveryStore.beginPoll(swarmPublicKey: fixture.userSwarm)
                    await fixture.recoveryStore.markLocalStateLevelWithSwarm(swarmPublicKey: fixture.userSwarm, token: earlierPoll)


                    /// The poll itself must still succeed - the store inside recovery will not, since the stubbed response
                    /// shape belongs to the retrieve
                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    /// Premise: recovery ran as far as the inspection, so the poll surviving is not just recovery never
                    /// starting
                    await fixture.mockLibSessionCache
                        .verify { $0.configRecoveryData(swarmPublicKey: .any, missingHashes: .any) }
                        .wasCalled(exactly: 1, timeout: .milliseconds(500))

                    /// And the hash stays retryable rather than being spent on a round that never reached the swarm
                    await expect { await fixture.recoveryStore.hashesEligibleForRecovery(["H2"], now: fixture.dependencies.dateNow) }
                        .to(equal(["H2"]))
                }
            }

            // MARK: -- when one config namespace failed and another returned a config message
            context("when one config namespace failed and another returned a config message") {
                // MARK: ---- V22b holds at the merge marker too, not just the empty-poll one
                it("V22b holds at the merge marker too, not just the empty-poll one") {
                    /// There are two places that mark the swarm level, and `V22b` only ever reached one. The empty-poll
                    /// marker is gated on every requested config namespace having answered; the merge marker - reached when a
                    /// config message *did* come back and merged completely - was not gated at all.
                    ///
                    /// The state that separates them is this one: one config namespace's retrieve failed while another returned
                    /// something mergeable. A fixture returning an empty retrieve for every namespace it does not fail cannot
                    /// reach it, because the poll returns before any merge runs - hence a dedicated one
                    try await fixture.stubPoll(namespacesAnswer: .oneConfigFailedAnotherReturnedAConfig)
                    try await fixture.mockLibSessionCache
                        .when { try $0.handleConfigMessages(.any, swarmPublicKey: .any, messages: .any) }
                        .thenReturn(true)

                    /// `forceSynchronousProcessing: true` is load-bearing, not incidental. The merge marker is only reached
                    /// when config messages are handled inside the poll, which needs
                    /// `namespace.shouldHandleSynchronously || forceSynchronousProcessing` - and of the user namespaces none
                    /// handle synchronously. In production the reachable route is a group poll, where `.configGroupKeys`
                    /// does handle synchronously; this is the same code path reached the cheap way
                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: true) }
                        .toNot(throwError())

                    /// Assert the premise first. This vector is only about the merge marker, and the merge marker is only
                    /// reached if a config message was actually handed to `handleConfigMessages`. Without this the test passes
                    /// whenever the message failed to parse, which looks identical from the outside
                    await fixture.mockLibSessionCache
                        .verify { try $0.handleConfigMessages(.any, swarmPublicKey: .any, messages: .any) }
                        .wasCalled(atLeast: 1, timeout: .milliseconds(500))

                    /// The merge took in everything it was given - but it was not *given* what the failed namespace holds, and
                    /// that is the whole point of §4.1. A complete merge of a partial answer is not levelness
                    await expect { await fixture.recoveryStore.localStateIsLevelWithSwarm(swarmPublicKey: fixture.userSwarm) }
                        .to(beFalse())
                }
            }

            // MARK: -- when only some namespaces answered
            context("when only some namespaces answered") {
                // MARK: ---- V22b does not treat the local state as level with the swarm
                it("V22b does not treat the local state as level with the swarm") {
                    /// A partial answer leaves us ignorant about the namespaces which didn't reply, so it can't establish
                    /// that we're up to date either
                    try await fixture.stubPoll(namespacesAnswer: .firstConfigNamespaceFailed)

                    /// Not `try?` - a poll that threw would leave the flag unset too, so swallowing the error would make
                    /// this assertion meaningless
                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    await expect { await fixture.recoveryStore.localStateIsLevelWithSwarm(swarmPublicKey: fixture.userSwarm) }
                        .to(beFalse())
                }
            }

            // MARK: -- when a config merge throws
            context("when a config merge throws") {
                // MARK: ---- does not treat a later quiet poll as level with the swarm
                it("does not treat a later quiet poll as level with the swarm") {
                    /// The `lastHash` moves past a message when it is parsed, before the merge, so a merge that throws has lost
                    /// that message for good. The next poll returns nothing for the namespace and would otherwise read as
                    /// level - which is the one conclusion the lost message makes false.
                    ///
                    /// The fixture's merge throws by default. `forceSynchronousProcessing` is what routes the user namespaces
                    /// through the in-poll merge; in production a group's keys namespace always takes it
                    try await fixture.stubPoll(namespacesAnswer: .allAnsweredOneReturnedAConfig)
                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: true) }
                        .toNot(throwError())

                    /// Premise: the message reached the merge, so this is the thrown merge being recorded rather than the
                    /// message never getting that far
                    await fixture.mockLibSessionCache
                        .verify { try $0.handleConfigMessages(.any, swarmPublicKey: .any, messages: .any) }
                        .wasCalled(atLeast: 1, timeout: .milliseconds(500))

                    try await fixture.stubPoll(namespacesAnswer: .allSucceededEmpty)
                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    await expect { await fixture.recoveryStore.localStateIsLevelWithSwarm(swarmPublicKey: fixture.userSwarm) }
                        .to(beFalse())
                }
            }

            // MARK: -- when one namespace's merge loses a message and a later namespace's merge takes everything in
            context("when one namespace's merge loses a message and a later namespace's merge takes everything in") {
                // MARK: ---- does not treat the local state as level with the swarm
                it("does not treat the local state as level with the swarm") {
                    /// Each config namespace merged in the poll reports its own outcome. The loss is permanent - the message
                    /// is past its `lastHash` - so a complete merge of a different namespace afterwards cannot undo it
                    try await fixture.stubPoll(namespacesAnswer: .allAnsweredTwoReturnedConfigs)
                    var merges: Int = 0
                    try await fixture.mockLibSessionCache
                        .when { try $0.handleConfigMessages(.any, swarmPublicKey: .any, messages: .any) }
                        .thenReturn { _ in
                            merges += 1
                            return (merges > 1)
                        }

                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: true) }
                        .toNot(throwError())

                    /// Premise: both namespaces merged, so the incomplete one was followed by a complete one
                    expect(merges).to(equal(2))
                    await expect { await fixture.recoveryStore.localStateIsLevelWithSwarm(swarmPublicKey: fixture.userSwarm) }
                        .to(beFalse())
                }
            }
        }

        // MARK: - a group poll whose detection finds every keys hash expired
        ///
        /// The backfill and the rekey trigger live in `poll()`, after the detection made at the start of the same poll.
        /// Driven through a real group poll: a stubbed `expire` answer that knows the info hash and not the keys hash,
        /// retrieves that all answer, one from-scratch keys read per node, and a `get_swarm` answer for the swarm's members
        describe("a group poll whose detection finds every keys hash expired") {
            // MARK: -- when every member of the swarm answers with nothing
            context("when every member of the swarm answers with nothing") {
                // MARK: ---- V25 rekeys once as the admin
                it("V25 rekeys once as the admin") {
                    try await fixture.stubGroupPollWithKeysExpired(answers: [.empty, .empty, .empty])

                    _ = try await require { try await fixture.groupPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    /// Premise: it asked every node, and confirmed the membership, before concluding nobody has it
                    expect(fixture.backfillReads.value).to(equal(3))
                    expect(fixture.swarmMembershipReads.value).to(equal(1))
                    await fixture.mockLibSessionCache
                        .verify { try $0.performAndPushChange(.any, for: .groupKeys, sessionId: .any, change: { _ in }) }
                        .wasCalled(exactly: 1, timeout: .milliseconds(500))
                }

                // MARK: ---- V24a does not ask again on the next poll
                it("V24a does not ask again on the next poll") {
                    try await fixture.stubGroupPollWithKeysExpired(answers: [.empty, .empty, .empty])

                    _ = try await require { try await fixture.groupPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())
                    _ = try await require { try await fixture.groupPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    /// Three nodes asked once, not twice - the failure bars the next attempt for an hour
                    expect(fixture.backfillReads.value).to(equal(3))
                }
            }

            // MARK: -- when the first node has nothing and another has the keys message
            context("when the first node has nothing and another has the keys message") {
                // MARK: ---- V25h takes the bytes from that node and does not rekey
                it("V25h takes the bytes from that node and does not rekey") {
                    /// One node lacking the message says nothing about the others. The bytes come back through the ordinary
                    /// merge, inside a database write, and the ordinary re-store puts them back on the swarm
                    try await fixture.stubGroupPollWithKeysExpired(
                        answers: [.empty, .has([(hash: "K1", data: Data([1, 2, 3]))]), .empty],
                        /// Absent for the detection and the backfill's trigger, present once the fetched message has merged
                        bytesHeld: { reads in (reads <= 2 ? [] : ["K1"]) }
                    )

                    _ = try await require { try await fixture.groupPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    await fixture.mockLibSessionCache
                        .verify { try $0.handleConfigMessages(.any, swarmPublicKey: .any, messages: .any) }
                        .wasCalled(exactly: 1, timeout: .milliseconds(500))

                    /// Not asserted here: how many nodes it asked. The network hands the swarm back as a set, so the node holding
                    /// the message can come first or last - stopping once nothing is missing is pinned with a fixed order in
                    /// `ConfigRecoverySpec`
                    await fixture.mockLibSessionCache
                        .verify { try $0.performAndPushChange(.any, for: .any, sessionId: .any, change: { _ in }) }
                        .wasNotCalled(timeout: .milliseconds(100))
                }
            }

            // MARK: -- when a node does not answer
            context("when a node does not answer") {
                // MARK: ---- V25i does not rekey
                it("V25i does not rekey") {
                    /// The node that timed out may be the one holding the message
                    try await fixture.stubGroupPollWithKeysExpired(answers: [.empty, .empty, .timesOut])

                    _ = try await require { try await fixture.groupPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    expect(fixture.backfillReads.value).to(equal(3))
                    await fixture.mockLibSessionCache
                        .verify { try $0.performAndPushChange(.any, for: .any, sessionId: .any, change: { _ in }) }
                        .wasNotCalled(timeout: .milliseconds(100))
                }
            }

            // MARK: -- when the cached swarm has since dropped the node that did not answer
            context("when the cached swarm has since dropped the node that did not answer") {
                // MARK: ---- V25j does not rekey
                it("V25j does not rekey") {
                    /// The first attempt has a node time out, and the cached swarm then sheds it. An hour later every node left
                    /// on the cached list answers empty - but the swarm still has the node nobody heard from, and the swarm the
                    /// network reports now says so
                    try await fixture.stubGroupPollWithKeysExpired(answers: [.empty, .empty, .timesOut])
                    _ = try await require { try await fixture.groupPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    fixture.dependencies.dateNow = fixture.dependencies.dateNow.addingTimeInterval(3601)
                    try await fixture.stubGroupPollWithKeysExpired(
                        answers: [.empty, .empty],
                        members: Set((0..<3).map { SwarmPollerTestFixture.groupNode($0).ed25519PubkeyHex })
                    )
                    _ = try await require { try await fixture.groupPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    /// Premise: the second attempt ran, asked the two nodes it knew about, and checked the membership
                    expect(fixture.backfillReads.value).to(equal(2))
                    expect(fixture.swarmMembershipReads.value).to(equal(1))
                    await fixture.mockLibSessionCache
                        .verify { try $0.performAndPushChange(.any, for: .any, sessionId: .any, change: { _ in }) }
                        .wasNotCalled(timeout: .milliseconds(100))
                }
            }

            // MARK: -- when a failed backfill was refused a rekey and the next poll is inside the bar
            context("when a failed backfill was refused a rekey and the next poll is inside the bar") {
                // MARK: ---- V25k does not rekey on the remembered failure
                it("V25k does not rekey on the remembered failure") {
                    /// The first poll's backfill fails, but one config namespace's retrieve failed too, so the poll is not level
                    /// and the rekey refuses. The next poll is level, but its backfill is barred and does not run - and in the
                    /// hour since the failure a peer may have put the message back. Only a failure from this poll's own attempt
                    /// may authorise a rekey
                    try await fixture.stubGroupPollWithKeysExpired(
                        answers: [.empty, .empty, .empty],
                        failedNamespace: .configGroupInfo
                    )
                    _ = try await require { try await fixture.groupPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    /// Premise: that attempt did fail, having asked everyone
                    expect(fixture.swarmMembershipReads.value).to(equal(1))

                    try await fixture.stubGroupPollWithKeysExpired(answers: [.empty, .empty, .empty])
                    _ = try await require { try await fixture.groupPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    /// Premise: the second poll was level, so levelness is not what refuses it
                    await expect { await fixture.recoveryStore.localStateIsLevelWithSwarm(swarmPublicKey: fixture.groupId.hexString) }
                        .to(beTrue())
                    expect(fixture.backfillReads.value).to(equal(0))
                    await fixture.mockLibSessionCache
                        .verify { try $0.performAndPushChange(.any, for: .any, sessionId: .any, change: { _ in }) }
                        .wasNotCalled(timeout: .milliseconds(100))
                }
            }
        }

        // MARK: - a group poll receiving a keys supplemental that holds no key for this device
        ///
        /// A group that adds a member with history gets a supplemental keys message. For the admin it never decrypts, and for
        /// every member but the one it is addressed to it carries nothing - libSession's C++ `load_key_message` returns
        /// `false` for both. It still accepted and retained the message, so the merge took it in, and counting it as lost
        /// would withdraw the group from recovery for the session every time a member is added.
        ///
        /// Driven end to end: the supplemental is generated by libSession, delivered through a stubbed retrieve, parsed and
        /// merged by the real poll into a real `libSession` cache. The mock cache only dispatches `handleConfigMessages` to
        /// it and answers the reads that decide which hashes to ask the swarm about
        describe("a group poll receiving a keys supplemental that holds no key for this device") {
            // MARK: -- as the admin
            context("as the admin") {
                // MARK: ---- still treats the local state as level with the swarm
                it("still treats the local state as level with the swarm") {
                    try await fixture.assertSupplementalKeepsGroupLevel(asAdmin: true)
                }
            }

            // MARK: -- as a member it was not addressed to
            context("as a member it was not addressed to") {
                // MARK: ---- still treats the local state as level with the swarm
                it("still treats the local state as level with the swarm") {
                    try await fixture.assertSupplementalKeepsGroupLevel(asAdmin: false)
                }
            }
        }
    }
}

// MARK: - SwarmPollerTestFixture

private class SwarmPollerTestFixture: FixtureBase {
    var mockStorage: Storage {
        mock(for: .storage) { dependencies in
            try! Storage.createForTesting(using: dependencies)
        }
    }
    var mockCrypto: MockCrypto { mock(for: .crypto) }
    var mockExtensionHelper: MockExtensionHelper { mock(for: .extensionHelper) }
    var mockGeneralCache: MockGeneralCache { mock(cache: .general) }
    var mockNetwork: MockNetwork { mock(for: .network) }
    var mockAppContext: MockAppContext { mock(for: .appContext) }
    var mockLibSessionCache: MockLibSessionCache { mock(cache: .libSession) }

    let groupId: SessionId = SessionId(
        .group,
        hex: "03cbd569f56fb13ea95a3f0c05c331cc24139c0090feb412069dc49fab34406ece"
    )
    let userSessionId: SessionId = SessionId(.standard, hex: TestConstants.publicKey)
    let snode: LibSession.Snode = LibSession.Snode(
        ed25519PubkeyHex: TestConstants.edPublicKey,
        ip: "1.1.1.1",
        httpsPort: 10,
        quicPort: 1,
        version: "2.11.0",
        swarmId: 1
    )
    var userSwarm: String { SessionId(.standard, hex: TestConstants.publicKey).hexString }

    /// A real cache rather than a mock, since these tests are about the value it ends up holding
    ///
    /// Registered eagerly in `applyBaselineStubs`, and must stay that way. Registering it from a `lazy var`
    /// initialiser instead would make correct wiring depend on *where the first property access happens* - a test reading it
    /// midway would repair itself for the rest of its body, and one reading it only at the end would silently assert against a
    /// different instance than the poller mutated
    let recoveryStore: ConfigRecovery.Store = ConfigRecovery.Store()

    lazy var poller: CurrentUserPoller = CurrentUserPoller(
        pollerName: "TestPoller",
        destination: .swarm(userSwarm),
        swarmDrainStrategy: .limitedReuse(count: 6),
        namespaces: CurrentUserPoller.namespaces,
        shouldStoreMessages: true,
        logStartAndStopCalls: false,
        key: nil,
        using: dependencies
    )

    enum NamespacesAnswer {
        /// Every namespace replied, and none of them had anything for us
        case allSucceededEmpty

        /// Every retrieve errored - which arrives with the same message count as `allSucceededEmpty`
        case allFailed

        /// One config namespace errored while the rest replied
        case firstConfigNamespaceFailed
        case oneConfigFailedAnotherReturnedAConfig

        /// Every namespace replied, and one or two config namespaces returned a message to merge
        case allAnsweredOneReturnedAConfig
        case allAnsweredTwoReturnedConfigs
    }

    static func create() async throws -> SwarmPollerTestFixture {
        let fixture: SwarmPollerTestFixture = SwarmPollerTestFixture()
        try await fixture.applyBaselineStubs()

        return fixture
    }

    // MARK: - Convenience

    func configMessage(hash: String) -> Network.StorageServer.Message {
        return Network.StorageServer.Message(
            snode: nil,
            publicKey: userSessionId.hexString,
            namespace: .configUserGroups,
            rawMessage: Network.StorageServer.GetMessagesResponse.RawMessage(
                base64EncodedDataString: Data([1, 2, 3]).base64EncodedString(),
                expirationMs: nil,
                hash: hash,
                timestampMs: 1234567890
            )
        )!
    }

    /// Stub everything a real `poll()` needs, with the retrieve sub-responses shaped by `namespacesAnswer`
    ///
    /// With `expireMissing`, the device holds those hashes as `userProfile` config and the poll's `expire` answer knows none of
    /// them, which is a conclusive detection that they have expired
    func stubPoll(namespacesAnswer: NamespacesAnswer, expireMissing: Set<String> = []) async throws {
        try await stubPollDependencies()

        if !expireMissing.isEmpty {
            try await mockLibSessionCache
                .when { $0.activeHashesByVariant(for: .any) }
                .thenReturn([.userProfile: expireMissing])
            try await mockCrypto
                .when { $0.verify(.signature(message: .any, publicKey: .any, signature: .any)) }
                .thenReturn(true)
        }

        let namespaces: [Network.StorageServer.Namespace] = CurrentUserPoller.namespaces
        let emptyRetrieve: Data = [
            "{\"code\":200,\"headers\":{},\"body\":",
            "{\"messages\":[],\"more\":false,\"hf\":[2,11],\"t\":0}}"
        ].joined().data(using: .utf8)!
        /// A sub-response the poll can't extract a body from, which is how a failed retrieve arrives
        let failedRetrieve: Data = "{\"code\":500,\"headers\":{}}".data(using: .utf8)!
        /// A retrieve carrying one config message, so the poll reaches the merge rather than returning early
        ///
        /// Each namespace gets its own hash - the same hash twice in one poll is dropped as a duplicate before any merge
        let configRetrieve: (String) -> Data = { hash in
            SwarmPollerTestFixture.retrieveBody(messages: [(hash: hash, data: Data("TestConfig".utf8))])
        }
        let bodies: [Data] = namespaces.enumerated().map { index, namespace in
            switch namespacesAnswer {
                case .allSucceededEmpty: return emptyRetrieve
                case .allFailed: return failedRetrieve
                case .firstConfigNamespaceFailed:
                    return (namespace.isConfigNamespace && index == 1 ? failedRetrieve : emptyRetrieve)

                case .oneConfigFailedAnotherReturnedAConfig:
                    switch index {
                        case 1: return failedRetrieve        /// .configUserProfile - dropped from the response
                        case 2: return configRetrieve("CONFIG-HASH")    /// .configContacts - returns something to merge
                        default: return emptyRetrieve
                    }

                case .allAnsweredOneReturnedAConfig:
                    return (index == 2 ? configRetrieve("CONFIG-HASH") : emptyRetrieve)

                case .allAnsweredTwoReturnedConfigs:
                    switch index {
                        case 2: return configRetrieve("CONFIG-HASH-CONTACTS")
                        case 3: return configRetrieve("CONFIG-HASH-CONVO")
                        default: return emptyRetrieve
                    }
            }
        }

        try await stubSend(
            (expireMissing.isEmpty ? [] : [expireBody(unchanged: [])]) +
            zip(namespaces, bodies).map { _, body in body }
        )
    }

    /// An `expire` sub-response from `snode` whose `unchanged` map names exactly these hashes
    ///
    /// An `unchanged` map being present is what makes the answer conclusive; any requested hash missing from it (and from
    /// `updated`) is reported as expired
    func expireBody(unchanged: Set<String>) -> Data {
        let unchangedMap: String = unchanged.sorted().map { "\"\($0)\":9999999999999" }.joined(separator: ",")

        return [
            "{\"code\":200,\"headers\":{},\"body\":{\"swarm\":{\"\(snode.ed25519PubkeyHex)\":{",
            "\"updated\":[],\"unchanged\":{\(unchangedMap)},\"expiry\":9999999999999,",
            "\"signature\":\"\(Data("TestSignature".utf8).base64EncodedString())\"}},\"hf\":[2,11],\"t\":0}}"
        ].joined().data(using: .utf8)!
    }

    /// A storage server retrieve sub-response carrying the given messages
    static func retrieveBody(messages: [(hash: String, data: Data)]) -> Data {
        let items: String = messages
            .map { message in
                [
                    "{\"data\":\"\(message.data.base64EncodedString())\",\"expiration\":9999999999999,",
                    "\"hash\":\"\(message.hash)\",\"timestamp\":1234567890}"
                ].joined()
            }
            .joined(separator: ",")

        return [
            "{\"code\":200,\"headers\":{},\"body\":{\"messages\":[\(items)],",
            "\"more\":false,\"hf\":[2,11],\"t\":0}}"
        ].joined().data(using: .utf8)!
    }

    /// Answer every request the poll sends with a batch of these retrieve sub-responses, in order
    func stubSend(_ bodies: [Data]) async throws {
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
            .thenReturn(
                /// The storage server shape (`{"results": […]}`), not the bare array SOGS returns - these tests drive a
                /// swarm poll, and `decodingResponses` takes a different branch for each, so the bare form would exercise a
                /// branch this path never reaches
                MockNetwork.storageServerBatchResponseData(
                    with: bodies.map { body in (endpoint: Network.StorageServer.Endpoint.getMessages, data: body) }
                )
            )
    }

    /// Everything a real `poll()` needs other than the network's answer
    ///
    /// No config hashes are held, so no `expire` sub-request is built - these tests are about the "is our state level with
    /// the swarm" decision, which is made from the retrieve responses alone
    func stubPollDependencies() async throws {
        /// First, so the `send` stub replaces the throwing default
        try await mockNetwork.defaultInitialSetup(using: dependencies)

        try await mockAppContext.when { $0.reportedApplicationState }.thenReturn(UIApplication.State.background)
        /// Needed only by the shapes that actually reach the merge - the empty-poll ones return before it
        try await mockAppContext.when { $0.isMainApp }.thenReturn(true)
        try await mockGeneralCache.when { $0.userExists }.thenReturn(true)
        try await mockGeneralCache.when { $0.ed25519Seed }.thenReturn(Array(Data(hex: TestConstants.edKeySeed)))
        try await mockLibSessionCache.when { $0.activeHashesByVariant(for: .any) }.thenReturn([:])
        try await mockLibSessionCache.when { $0.recoverableKeysHashes(for: .any) }.thenReturn([])
        try await mockLibSessionCache.when { $0.activeHashes(for: .any) }.thenReturn([])
        try await mockCrypto
            .when { $0.generate(.ed25519KeyPair(seed: Array<UInt8>.any)) }
            .thenReturn(
                KeyPair(
                    publicKey: Array(Data(hex: TestConstants.edPublicKey)),
                    secretKey: Array(Data(hex: TestConstants.edSecretKey))
                )
            )
        try await mockCrypto
            .when { try $0.tryGenerate(.signature(message: .any, ed25519SecretKey: .any)) }
            .thenReturn(
                Authentication.Signature.standard(signature: Array("TestSignature".data(using: .utf8)!))
            )
    }

    /// A poll of `groupId` over every namespace a real group poll asks for
    lazy var groupPoller: GroupPoller = GroupPoller(
        pollerName: "TestGroupPoller",
        destination: .swarm(groupId.hexString),
        swarmDrainStrategy: .limitedReuse(count: 6),
        namespaces: GroupPoller.namespaces(swarmPublicKey: groupId.hexString),
        failureCount: 0,
        numConsecutiveEmptyPolls: 0,
        shouldStoreMessages: true,
        logStartAndStopCalls: false,
        customAuthMethod: nil,
        key: nil,
        using: dependencies
    )

    /// How one node answers the backfill's from-scratch keys read
    enum KeysReadAnswer {
        case empty
        case has([(hash: String, data: Data)])
        case timesOut
    }

    /// A member of `groupId`'s swarm, distinct per index
    static func groupNode(_ index: Int) -> LibSession.Snode {
        return LibSession.Snode(
            ed25519PubkeyHex: String(repeating: "abc"[String.Index(utf16Offset: index, in: "abc")], count: 64),
            ip: "1.1.1.\(index + 2)",
            httpsPort: 10,
            quicPort: 1,
            version: "2.11.0",
            swarmId: 1
        )
    }

    /// Counts of the requests the backfill sent in the most recent stubbed poll - its per-node keys reads, and its reads
    /// of the swarm's membership
    let backfillReads: Counter = Counter()
    let swarmMembershipReads: Counter = Counter()

    /// Incremented synchronously from inside the network stub, so a count read after the poll returns is final
    final class Counter: @unchecked Sendable {
        private let lock: NSLock = NSLock()
        private var count: Int = 0

        var value: Int { lock.withLock { count } }

        func increment() { lock.withLock { count += 1 } }
        func reset() { lock.withLock { count = 0 } }
    }

    /// Stub a group poll in which detection finds every keys hash expired, as an admin of the group
    ///
    /// The device holds keys hash `K1` and info hash `I1`. The node's `expire` answer carries an `unchanged` map naming `I1`
    /// alone, which is the shape of a conclusive "`K1` is gone". Every retrieve answers empty, except `failedNamespace`, so
    /// otherwise the poll is level as of itself.
    ///
    /// The swarm is one node per entry in `answers`, and each answers the backfill's from-scratch keys read as given. The
    /// swarm's members as `get_swarm` reports them are `members`, by default exactly those nodes. `bytesHeld` answers each
    /// read of the retained keys bytes in turn (1-based)
    func stubGroupPollWithKeysExpired(
        answers: [KeysReadAnswer],
        members: Set<String>? = nil,
        failedNamespace: Network.StorageServer.Namespace? = nil,
        bytesHeld: @escaping (Int) -> Set<String> = { _ in [] }
    ) async throws {
        try await stubPollDependencies()
        backfillReads.reset()
        swarmMembershipReads.reset()

        let nodes: [LibSession.Snode] = answers.indices.map { SwarmPollerTestFixture.groupNode($0) }
        let members: Set<String> = (members ?? Set(nodes.map { $0.ed25519PubkeyHex }))

        try await mockNetwork
            .when { try await $0.getSwarm(for: .any, ignoreStrikeCount: .any) }
            .thenReturn(Set(nodes))
        try await mockLibSessionCache
            .when { $0.activeHashesByVariant(for: .any) }
            .thenReturn([.groupKeys: ["K1"], .groupInfo: ["I1"]])
        try await mockLibSessionCache
            .when { $0.activeHashes(for: .any) }
            .thenReturn(["K1", "I1"])

        var bytesReads: Int = 0
        try await mockLibSessionCache
            .when { $0.recoverableKeysHashes(for: .any) }
            .thenReturn { _ in
                bytesReads += 1
                return bytesHeld(bytesReads)
            }
        try await mockLibSessionCache
            .when { $0.authData(groupSessionId: .any) }
            .thenReturn(
                GroupAuthData(
                    groupIdentityPrivateKey: Data(hex: SwarmPollerTestFixture.groupSecretKey),
                    authData: nil
                )
            )
        try await mockLibSessionCache.when { $0.isAdmin(groupSessionId: .any) }.thenReturn(true)
        try await mockLibSessionCache
            .when { try $0.performAndPushChange(.any, for: .any, sessionId: .any, change: { _ in }) }
            .thenReturn(())
        try await mockLibSessionCache
            .when { try $0.handleConfigMessages(.any, swarmPublicKey: .any, messages: .any) }
            .thenReturn(true)
        try await mockCrypto
            .when { $0.verify(.signature(message: .any, publicKey: .any, signature: .any)) }
            .thenReturn(true)

        let emptyRetrieve: Data = SwarmPollerTestFixture.retrieveBody(messages: [])
        let failedRetrieve: Data = "{\"code\":500,\"headers\":{}}".data(using: .utf8)!
        let pollResponse: (ResponseInfoType, Data?) = MockNetwork.storageServerBatchResponseData(
            with: [(endpoint: Network.StorageServer.Endpoint.expire, data: expireBody(unchanged: ["I1"]))] +
                GroupPoller.namespaces(swarmPublicKey: groupId.hexString).map { namespace in
                    (
                        endpoint: Network.StorageServer.Endpoint.getMessages,
                        data: (namespace == failedNamespace ? failedRetrieve : emptyRetrieve)
                    )
                }
        )

        /// A lone retrieve rather than a batch, so each gets the bare response body
        let keysReadResponses: [String: (ResponseInfoType, Data?)] = zip(nodes, answers)
            .reduce(into: [:]) { result, next in
                let messages: [(hash: String, data: Data)] = {
                    switch next.1 {
                        case .has(let messages): return messages
                        case .empty, .timesOut: return []
                    }
                }()
                let items: String = messages
                    .map { message in
                        [
                            "{\"data\":\"\(message.data.base64EncodedString())\",\"expiration\":9999999999999,",
                            "\"hash\":\"\(message.hash)\",\"timestamp\":1234567890}"
                        ].joined()
                    }
                    .joined(separator: ",")

                result[next.0.ed25519PubkeyHex] = MockNetwork.response(
                    data: "{\"messages\":[\(items)],\"more\":false,\"hf\":[2,11],\"t\":0}".data(using: .utf8)!
                )
            }
        let membersResponse: (ResponseInfoType, Data?) = MockNetwork.response(
            data: [
                "{\"snodes\":[",
                members.sorted().map { "{\"pubkey_ed25519\":\"\($0)\"}" }.joined(separator: ","),
                "],\"swarm\":\"1\",\"hf\":[2,11],\"t\":0}"
            ].joined().data(using: .utf8)!
        )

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
            .thenReturn { [backfillReads, swarmMembershipReads] args in
                switch (args[0] as? Network.StorageServer.Endpoint, args[1] as? Network.Destination) {
                    case (.getMessages, .snode(let node, _)):
                        backfillReads.increment()
                        return (keysReadResponses[node.ed25519PubkeyHex] ?? pollResponse)

                    case (.getSwarm, _):
                        swarmMembershipReads.increment()
                        return membersResponse

                    default: return pollResponse
                }
            }

        /// A node that does not answer throws from the network, as a timeout does - registered after the stub above so it
        /// takes precedence for that node's keys read alone
        for (node, answer) in zip(nodes, answers) {
            guard case .timesOut = answer else { continue }

            try await mockNetwork
                .when {
                    try await $0.send(
                        endpoint: Network.StorageServer.Endpoint.getMessages,
                        destination: Network.Destination.snode(node, swarmPublicKey: self.groupId.hexString),
                        body: .any,
                        category: .any,
                        requestTimeout: .any,
                        overallTimeout: .any
                    )
                }
                .then { [backfillReads] _ in backfillReads.increment() }
                .thenThrow(NetworkError.timeout(error: "timeout", rawData: nil))
        }
    }

    /// The secret half of `groupId`'s identity keypair (the same pair `LibSessionSpec` stubs `createGroup` with)
    static let groupSecretKey: String = [
        "0123456789abcdef0123456789abcdeffedcba9876543210fedcba9876543210",
        "cbd569f56fb13ea95a3f0c05c331cc24139c0090feb412069dc49fab34406ece"
    ].joined()

    /// A second member of the group, so there is a supplemental to address to someone other than this device
    ///
    /// Any valid X25519 key that isn't ours does; the SOGS test key is one
    static let otherMemberId: String = "05\(TestConstants.serverPublicKey)"

    /// Poll `groupId`'s keys namespace, which receives a supplemental libSession generated for `otherMemberId`, and assert
    /// the merge counted it as taken in
    ///
    /// Each premise is asserted before the outcome, because every one of them failing would also leave the swarm level for
    /// the wrong reason or not level for an unrelated one: the supplemental must reach the real merge, carry no key for this
    /// device, and still be retained
    func assertSupplementalKeepsGroupLevel(asAdmin: Bool) async throws {
        let userEdSecretKey: [UInt8] = Array(Data(hex: TestConstants.edSecretKey))

        /// The admin's view builds the group: this device and `otherMemberId` as members, one rekey so both hold a key,
        /// then the supplemental for `otherMemberId` alone
        let adminState: [ConfigDump.Variant: LibSession.Config] = try LibSession.createGroupState(
            groupSessionId: groupId,
            userED25519SecretKey: userEdSecretKey,
            groupIdentityPrivateKey: Data(hex: SwarmPollerTestFixture.groupSecretKey)
        )

        guard case .groupKeys(let adminKeysConf, let adminInfoConf, let adminMembersConf) = adminState[.groupKeys] else {
            throw LibSessionError.unableToCreateConfigObject(groupId.hexString)
        }

        for (memberId, isAdmin) in [(userSessionId.hexString, true), (SwarmPollerTestFixture.otherMemberId, false)] {
            var member: config_group_member = config_group_member()
            member.set(\.session_id, to: memberId)
            member.set(\.admin, to: isAdmin)
            groups_members_set(adminMembersConf, &member)
            try LibSessionError.throwIfNeeded(adminMembersConf)
        }

        var rekeyPtr: UnsafePointer<UInt8>? = nil
        var rekeyLen: Int = 0

        guard
            groups_keys_rekey(adminKeysConf, adminInfoConf, adminMembersConf, &rekeyPtr, &rekeyLen),
            let rekeyPtr: UnsafePointer<UInt8> = rekeyPtr
        else { throw LibSessionError.failedToRekeyGroup }

        let rekeyMessage: Data = Data(bytes: rekeyPtr, count: rekeyLen)

        /// Every device in the group loads the rekey from the swarm, the admin included - it loads its own push back, and
        /// until it does the key is only pending, so there is nothing to supplement
        func loadRekey(into state: [ConfigDump.Variant: LibSession.Config]) throws {
            guard case .groupKeys(let keysConf, let infoConf, let membersConf) = state[.groupKeys] else {
                throw LibSessionError.unableToCreateConfigObject(groupId.hexString)
            }

            var rekeyBytes: [UInt8] = Array(rekeyMessage)
            var cRekeyHash: [CChar] = "HASH-REKEY".cString(using: .utf8)!
            _ = groups_keys_load_message(keysConf, &cRekeyHash, &rekeyBytes, rekeyBytes.count, 1234567890, infoConf, membersConf)
            try LibSessionError.throwIfNeeded(keysConf)
        }

        try loadRekey(into: adminState)

        let supplemental: Data = try [SwarmPollerTestFixture.otherMemberId].withUnsafeCStrArray { cMemberIds in
            var supplementPtr: UnsafeMutablePointer<UInt8>? = nil
            var supplementLen: Int = 0

            guard
                groups_keys_key_supplement(
                    adminKeysConf,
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

        /// The device under test: the admin's own view, or a member view with no group secret
        let deviceState: [ConfigDump.Variant: LibSession.Config] = try {
            guard !asAdmin else { return adminState }

            return try LibSession.createGroupState(
                groupSessionId: groupId,
                userED25519SecretKey: userEdSecretKey,
                groupIdentityPrivateKey: nil
            )
        }()

        if !asAdmin { try loadRekey(into: deviceState) }

        guard case .groupKeys(let keysConf, _, _) = deviceState[.groupKeys] else {
            throw LibSessionError.unableToCreateConfigObject(groupId.hexString)
        }

        let keysBefore: Int = Int(groups_keys_size(keysConf))

        /// This device holds the group's key, so a supplemental that gives it nothing is a supplemental for someone else
        /// rather than a device that cannot decrypt anything at all
        expect(keysBefore).to(beGreaterThan(0))

        /// Registered the way the app registers a group: all three variants from one state, which is also what frees the
        /// shared info and members pointers exactly once
        let realCache: LibSession.Cache = LibSession.Cache(userSessionId: userSessionId, using: dependencies)
        [ConfigDump.Variant.groupKeys, .groupInfo, .groupMembers].forEach { variant in
            deviceState[variant].map { realCache.setConfig(for: variant, sessionId: groupId, to: $0) }
        }

        try await stubPollDependencies()
        try await stubSend([
            SwarmPollerTestFixture.retrieveBody(messages: [(hash: "HASH-SUPPLEMENT", data: supplemental)])
        ])

        /// A real merge persists the dump, which also replicates it to the notification extension
        try await mockExtensionHelper
            .when { $0.replicate(dump: .any, replaceExisting: .any) }
            .thenReturn(())

        var mergeResults: [Bool] = []
        var mergeError: Error?
        try await mockLibSessionCache
            .when { try $0.handleConfigMessages(.any, swarmPublicKey: .any, messages: .any) }
            .thenReturn { args in
                guard
                    let db: ObservingDatabase = args[0] as? ObservingDatabase,
                    let swarmPublicKey: String = args[1] as? String,
                    let messages: [ConfigMessageReceiveJob.Details.MessageInfo] = args[2] as? [ConfigMessageReceiveJob.Details.MessageInfo]
                else { return false }

                do {
                    let result: Bool = try realCache.handleConfigMessages(db, swarmPublicKey: swarmPublicKey, messages: messages)
                    mergeResults.append(result)
                    return result
                }
                catch {
                    mergeError = error
                    return false
                }
            }

        let poller: GroupPoller = GroupPoller(
            pollerName: "TestGroupPoller",
            destination: .swarm(groupId.hexString),
            swarmDrainStrategy: .limitedReuse(count: 6),
            namespaces: [.configGroupKeys],
            failureCount: 0,
            numConsecutiveEmptyPolls: 0,
            shouldStoreMessages: true,
            logStartAndStopCalls: false,
            customAuthMethod: Authentication.groupAdmin(
                groupSessionId: groupId,
                ed25519SecretKey: Array(Data(hex: SwarmPollerTestFixture.groupSecretKey))
            ),
            key: nil,
            using: dependencies
        )

        _ = try await require { try await poller.poll(forceSynchronousProcessing: false) }.toNot(throwError())

        /// The supplemental reached the real merge, which did not throw...
        expect(mergeError).to(beNil())
        expect(mergeResults.count).to(equal(1))

        /// ...gave this device no key, which is the case the C++ call answers `false` for...
        expect(Int(groups_keys_size(keysConf))).to(equal(keysBefore))

        /// ...and retained it, which is what "taken in" means for a keys message
        let groupSwarm: String = groupId.hexString
        expect(realCache.recoverableKeysHashes(for: groupSwarm)).to(contain("HASH-SUPPLEMENT"))

        expect(mergeResults).to(equal([true]))
        await expect { await self.recoveryStore.localStateIsLevelWithSwarm(swarmPublicKey: self.groupId.hexString) }
            .to(beTrue())
    }

    func message(hash: String) -> Network.StorageServer.Message {
        return Network.StorageServer.Message(
            snode: nil,
            publicKey: groupId.hexString,
            namespace: .groupMessages,
            rawMessage: Network.StorageServer.GetMessagesResponse.RawMessage(
                base64EncodedDataString: Data([1, 2, 3]).base64EncodedString(),
                expirationMs: nil,
                hash: hash,
                timestampMs: 1234567890
            )
        )!
    }

    // MARK: - Setup

    private func applyBaselineStubs() async throws {
        dependencies.set(singleton: .configRecovery, to: recoveryStore)

        try await mockStorage.perform(migrations: SNMessagingKit.migrations)
        try await mockStorage.write { db in
            try Identity(variant: .x25519PublicKey, data: Data(hex: TestConstants.publicKey)).insert(db)
            try Identity(variant: .ed25519SecretKey, data: Data(hex: TestConstants.edSecretKey)).insert(db)
        }

        try await mockGeneralCache
            .when { $0.sessionId }
            .thenReturn(SessionId(.standard, hex: TestConstants.publicKey))
        try await mockGeneralCache
            .when { $0.ed25519SecretKey }
            .thenReturn(Array(Data(hex: TestConstants.edSecretKey)))

        /// Force message parsing to fail (as it would when the group keys haven't synced into the main app yet)
        try await mockCrypto
            .when {
                try $0.tryGenerate(
                    .decodedMessage(
                        encodedMessage: Data.any,
                        origin: .swarm(
                            publicKey: .any,
                            namespace: .groupMessages,
                            serverHash: .any,
                            serverTimestampMs: .any,
                            serverExpirationTimestamp: .any
                        )
                    )
                )
            }
            .thenThrow(CryptoError.invalidKey)

        try await mockExtensionHelper
            .when { try $0.removeDedupeRecord(threadId: .any, uniqueIdentifier: .any) }
            .thenReturn(())
        try await mockExtensionHelper
            .when { try $0.createDedupeRecord(threadId: .any, uniqueIdentifier: .any) }
            .thenReturn(())
        try await mockExtensionHelper
            .when { $0.dedupeRecordExists(threadId: .any, uniqueIdentifier: .any) }
            .thenReturn(false)

        /// Force the config merge to fail (as it would when the config data can't be applied)
        try await mockLibSessionCache.defaultInitialSetup()
        try await mockLibSessionCache
            .when { try $0.handleConfigMessages(.any, swarmPublicKey: .any, messages: .any) }
            .thenThrow(TestError.mock)
    }
}

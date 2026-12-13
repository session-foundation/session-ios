// Copyright © 2026 Session Technology Foundation. All rights reserved.

import Foundation
import UIKit
import GRDB
import Quick
import Nimble
import SessionUtil
import TestUtilities

@testable import SessionUtilitiesKit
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
                        try SwarmPoller.processPollResponse(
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
                
                // MARK: ---- reports the failure against the message's server hash
                it("reports the failure against the message's server hash") {
                    let result: PollResult<SwarmPoller.PollResponse> = try await fixture.mockStorage.write { db in
                        try SwarmPoller.processPollResponse(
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
                        ).2
                    }
                    
                    expect(result.rawMessageCount).to(equal(1))
                    expect(result.validMessageCount).to(equal(0))
                    expect(Array(result.messageErrors.keys)).to(equal(["TestHash"]))
                }
                
                // MARK: ---- does not count a message which failed to be handled as valid
                it("does not count a message which failed to be handled as valid") {
                    let content = SNProtoContent.builder()
                    let dataMessage = SNProtoDataMessage.builder()
                    dataMessage.setBody("Test")
                    content.setDataMessage(try dataMessage.build())
                    try await fixture.mockCrypto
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
                        .thenReturn(
                            DecodedMessage(
                                content: try content.build().serializedData(),
                                sender: SessionId(.standard, hex: TestConstants.blind15PublicKey),
                                decodedPro: nil,
                                decodedEnvelope: nil,
                                sentTimestampMs: 1234567890
                            )
                        )
                    
                    let result: PollResult<SwarmPoller.PollResponse> = try await fixture.mockStorage.write { db in
                        try SwarmPoller.processPollResponse(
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
                        ).2
                    }
                    
                    /// The message must have decoded, or this is the parse failure covered above
                    expect(result.messageErrors["TestHash"]).toNot(beNil())
                    expect(result.messageErrors["TestHash"] as? CryptoError).to(beNil())
                    expect(result.rawMessageCount).to(equal(1))
                    expect(result.validMessageCount).to(equal(0))
                }
            }

            // MARK: -- when the write is cancelled part way through the messages
            context("when the write is cancelled part way through the messages") {
                beforeEach {
                    try await fixture.mockCrypto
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
                        .thenThrow(CancellationError())
                }

                // MARK: ---- stops at the first message and rethrows the cancellation
                it("stops at the first message and rethrows the cancellation") {
                    var thrownError: Error?

                    do {
                        _ = try await fixture.mockStorage.write { db in
                            try SwarmPoller.processPollResponse(
                                db,
                                cat: .poller,
                                source: .snode(fixture.snode),
                                swarmPublicKey: fixture.groupId.hexString,
                                shouldStoreMessages: true,
                                ignoreDedupeFiles: false,
                                forceSynchronousProcessing: false,
                                sortedMessages: [(
                                    namespace: .groupMessages,
                                    messages: [
                                        fixture.message(hash: "TestHash1"),
                                        fixture.message(hash: "TestHash2"),
                                        fixture.message(hash: "TestHash3")
                                    ],
                                    lastHash: nil
                                )],
                                using: fixture.dependencies
                            )
                        }
                    }
                    catch { thrownError = error }

                    expect(thrownError).to(beAKindOf(CancellationError.self))
                    await fixture.mockCrypto
                        .verify {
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
                        .wasCalled(exactly: 1)
                }

                // MARK: ---- keeps the extension's dedupe records on the notification extension import path
                it("keeps the extension's dedupe records on the notification extension import path") {
                    /// The messages will be fetched again, so removing the records the extension saved would let a later poll show
                    /// notifications for messages the extension already handled
                    _ = try? await fixture.mockStorage.write { db in
                        try SwarmPoller.processPollResponse(
                            db,
                            cat: .poller,
                            source: .pushNotification,
                            swarmPublicKey: fixture.groupId.hexString,
                            shouldStoreMessages: true,
                            ignoreDedupeFiles: true,
                            forceSynchronousProcessing: true,
                            sortedMessages: [(
                                namespace: .groupMessages,
                                messages: [fixture.message(hash: "TestHash1"), fixture.message(hash: "TestHash2")],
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

            // MARK: -- when a config message fails to merge on the notification extension import path
            context("when a config message fails to merge on the notification extension import path") {
                // MARK: ---- removes the orphan dedupe record so the config message can be reprocessed by a later poll
                it("removes the orphan dedupe record so the config message can be reprocessed by a later poll") {
                    _ = try await fixture.mockStorage.write { db in
                        try SwarmPoller.processPollResponse(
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
                        try SwarmPoller.processPollResponse(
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
                        try SwarmPoller.processPollResponse(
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
                // MARK: ---- treats the local state as level with the swarm
                it("treats the local state as level with the swarm") {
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
                // MARK: ---- does not treat the local state as level with the swarm
                it("does not treat the local state as level with the swarm") {
                    /// A failed retrieve returns no messages, so this arrives with the same message count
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
                // MARK: ---- treats the local state as level, because a failed poll lost no information
                it("treats the local state as level, because a failed poll lost no information") {
                    /// The narrowing that keeps the incomplete-merge stickiness honest: a failed fetch must not withdraw
                    /// the swarm for the session. Nothing was consumed - the read cursor never moved - so a later successful
                    /// poll is free to establish that we're level.
                    ///
                    /// Only an incomplete *merge* is sticky, and only because that one advances the cursor past a message it
                    /// then fails to take in. Without this test, widening the stickiness to "any not-level verdict" would pass
                    /// every other test while disabling recovery for a session over a single network blip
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
                // MARK: ---- completes the poll normally regardless
                it("completes the poll normally regardless") {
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
                // MARK: ---- holds at the merge marker too, not just the empty-poll one
                it("holds at the merge marker too, not just the empty-poll one") {
                    /// There are two places that mark the swarm level: one for a poll that returned no config messages, and one
                    /// for a poll whose config messages all merged. Both must be gated on every requested config namespace
                    /// having answered, and only a poll that also returned something mergeable reaches the second.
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

                    /// Assert the premise first. This test is only about the merge marker, and the merge marker is only
                    /// reached if a config message was actually handed to `handleConfigMessages`. Without this the test passes
                    /// whenever the message failed to parse, which looks identical from the outside
                    await fixture.mockLibSessionCache
                        .verify { try $0.handleConfigMessages(.any, swarmPublicKey: .any, messages: .any) }
                        .wasCalled(atLeast: 1, timeout: .milliseconds(500))

                    /// The merge took in everything it was given - but it was not *given* what the failed namespace holds, and
                    /// and levelness is about what the swarm holds. A complete merge of a partial answer is not levelness
                    await expect { await fixture.recoveryStore.localStateIsLevelWithSwarm(swarmPublicKey: fixture.userSwarm) }
                        .to(beFalse())
                }
            }

            // MARK: -- when only some namespaces answered
            context("when only some namespaces answered") {
                // MARK: ---- does not treat the local state as level with the swarm
                it("does not treat the local state as level with the swarm") {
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

                    /// The next poll re-fetches the config messages from the start, and its merge throws again, which defers
                    /// the attempt after it
                    try await fixture.stubPoll(namespacesAnswer: .allAnsweredOneReturnedAConfig)
                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    try await fixture.stubPoll(namespacesAnswer: .allSucceededEmpty)
                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    await expect { await fixture.recoveryStore.localStateIsLevelWithSwarm(swarmPublicKey: fixture.userSwarm) }
                        .to(beFalse())
                }
            }

            // MARK: -- when a merge lost a message and a quiet poll follows
            context("when a merge lost a message and a quiet poll follows") {
                // MARK: ---- does not recover on that poll's detection
                it("does not recover on that poll's detection") {
                    /// The lost message is past its `lastHash`, so the quiet poll after it is not evidence of catching up. A
                    /// detection on that poll must not reach a re-store
                    try await fixture.stubPoll(namespacesAnswer: .allAnsweredOneReturnedAConfig)
                    try await fixture.mockLibSessionCache
                        .when { try $0.handleConfigMessages(.any, swarmPublicKey: .any, messages: .any) }
                        .thenReturn(false)
                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: true) }
                        .toNot(throwError())

                    /// The next poll re-fetches the config messages from the start and loses one again, which defers the
                    /// attempt after it, so the quiet poll that follows is an ordinary one
                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    try await fixture.stubPoll(namespacesAnswer: .allSucceededEmpty, expireMissing: ["H2"])
                    try await fixture.mockAppContext.when { $0.reportedApplicationState }.thenReturn(UIApplication.State.active)
                    try await fixture.mockLibSessionCache
                        .when { $0.configRecoveryData(swarmPublicKey: .any, missingHashes: .any) }
                        .thenReturn(LibSession.ConfigRecoveryInspection())
                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    await fixture.mockLibSessionCache
                        .verify { $0.configRecoveryData(swarmPublicKey: .any, missingHashes: .any) }
                        .wasNotCalled(timeout: .milliseconds(100))
                }
            }

            // MARK: -- when the inspection throws during a poll that also carries a config message
            context("when the inspection throws during a poll that also carries a config message") {
                // MARK: ---- completes the poll, processes its message, and defers nothing
                it("completes the poll, processes its message, and defers nothing") {
                    /// What is observable here: the poll returns, the poll's own config message still merges, the hash stays
                    /// eligible and the swarm is claimable again at once. The poller's failure count is read too, though
                    /// `poll()` never writes it - the loop that calls it does
                    try await fixture.stubPoll(namespacesAnswer: .allAnsweredOneReturnedAConfig, expireMissing: ["H2"])
                    try await fixture.mockAppContext.when { $0.reportedApplicationState }.thenReturn(UIApplication.State.active)
                    try await fixture.mockLibSessionCache
                        .when { try $0.handleConfigMessages(.any, swarmPublicKey: .any, messages: .any) }
                        .thenReturn(true)
                    try await fixture.mockLibSessionCache
                        .when { $0.configRecoveryData(swarmPublicKey: .any, missingHashes: .any) }
                        .thenReturn(LibSession.ConfigRecoveryInspection(data: [], inspectionFailedHashes: ["H2"]))

                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: true) }
                        .toNot(throwError())

                    await fixture.mockLibSessionCache
                        .verify { try $0.handleConfigMessages(.any, swarmPublicKey: .any, messages: .any) }
                        .wasCalled(atLeast: 1, timeout: .milliseconds(500))
                    await fixture.mockLibSessionCache
                        .verify { $0.configRecoveryData(swarmPublicKey: .any, missingHashes: .any) }
                        .wasCalled(exactly: 1, timeout: .milliseconds(500))
                    await expect {
                        await fixture.recoveryStore.beginRecovery(
                            swarmPublicKey: fixture.userSwarm,
                            candidateHashes: ["H2"],
                            maxConcurrentSwarms: 3,
                            now: fixture.dependencies.dateNow
                        )
                    }.to(equal(["H2"]))
                    await expect { await fixture.poller.failureCount }.to(equal(0))
                }
            }

            // MARK: -- when a quiet poll finds a config hash expired
            context("when a quiet poll finds a config hash expired") {
                // MARK: ---- marks the local state level and re-stores the hash in the same poll
                it("marks the local state level and re-stores the hash in the same poll") {
                    /// Nothing marked the swarm level beforehand, so the store is only reachable if this poll's own quiet
                    /// answer established levelness before recovery read it
                    try await fixture.stubPoll(namespacesAnswer: .allSucceededEmpty, expireMissing: ["H2"])
                    try await fixture.mockAppContext.when { $0.reportedApplicationState }.thenReturn(UIApplication.State.active)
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

                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    await expect { await fixture.recoveryStore.localStateIsLevelWithSwarm(swarmPublicKey: fixture.userSwarm) }
                        .to(beTrue())
                    expect(fixture.storesSent.value).to(equal(1))
                }
            }

            // MARK: -- when a poll fetches a message for a config whose hash it found expired
            context("when a poll fetches a message for a config whose hash it found expired") {
                // MARK: ---- leaves that config out of the re-store and recovers the rest
                it("leaves that config out of the re-store and recovers the rest") {
                    /// The contacts message goes to a job, which has not run when recovery does, and it may supersede `HC`.
                    /// The profile config fetched nothing, so `HP` is still offered - which is what shows recovery ran
                    try await fixture.stubPoll(namespacesAnswer: .allAnsweredOneReturnedAConfig, expireMissing: ["HP", "HC"])
                    try await fixture.mockLibSessionCache
                        .when { $0.activeHashesByVariant(for: .any) }
                        .thenReturn([.userProfile: ["HP"], .contacts: ["HC"]])
                    try await fixture.mockAppContext.when { $0.reportedApplicationState }.thenReturn(UIApplication.State.active)
                    try await fixture.mockLibSessionCache
                        .when { $0.configRecoveryData(swarmPublicKey: .any, missingHashes: .any) }
                        .thenReturn(LibSession.ConfigRecoveryInspection())

                    /// Level from an earlier poll, since a poll that fetches a config message to merge later marks nothing
                    let token: ConfigRecovery.PollToken = await fixture.recoveryStore.beginPoll(swarmPublicKey: fixture.userSwarm)
                    await fixture.recoveryStore.markLocalStateLevelWithSwarm(swarmPublicKey: fixture.userSwarm, token: token)

                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    await fixture.mockLibSessionCache
                        .verify { $0.configRecoveryData(swarmPublicKey: .any, missingHashes: ["HP"]) }
                        .wasCalled(exactly: 1, timeout: .milliseconds(500))
                    await fixture.mockLibSessionCache
                        .verify { $0.configRecoveryData(swarmPublicKey: .any, missingHashes: .any) }
                        .wasCalled(exactly: 1, timeout: .milliseconds(100))
                }
            }

            // MARK: -- when a real merge takes in fewer messages than it was given
            context("when a real merge takes in fewer messages than it was given") {
                // MARK: ---- withdraws levelness at that poll and keeps it withdrawn
                it("withdraws levelness at that poll and keeps it withdrawn") {
                    /// The merge is libSession's own: one message it can read and one it can't, so it takes in one of two
                    /// without throwing. The swarm was level before that poll, and the quiet poll after it must not put it back
                    try await fixture.stubPoll(namespacesAnswer: .allSucceededEmpty)
                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    /// Premise: level before the lossy poll, so what follows is a withdrawal rather than never being level
                    await expect { await fixture.recoveryStore.localStateIsLevelWithSwarm(swarmPublicKey: fixture.userSwarm) }
                        .to(beTrue())

                    let merge: SwarmPollerTestFixture.RealMerge = try await fixture.stubLossyContactsPoll()
                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: true) }
                        .toNot(throwError())

                    /// Premise: the real merge ran once, did not throw, and reported the loss
                    expect(merge.error).to(beNil())
                    expect(merge.results).to(equal([false]))
                    await expect { await fixture.recoveryStore.localStateIsLevelWithSwarm(swarmPublicKey: fixture.userSwarm) }
                        .to(beFalse())

                    /// The next poll re-fetches the config messages from the start and the same message fails again, which
                    /// defers the attempt after it
                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())
                    expect(merge.results).to(equal([false, false]))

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

            // MARK: -- after a merge loses a message
            ///
            /// The message that failed is behind the cursor, so the poll after it re-fetches every config namespace from the
            /// start, and only a re-fetch that takes in everything the swarm holds makes the swarm level again
            context("after a merge loses a message") {
                beforeEach {
                    try await fixture.storeUserCursor("MESSAGE-CURSOR", namespace: .default)
                    try await fixture.storeUserCursor("PROFILE-CURSOR", namespace: .configUserProfile)
                    try await fixture.stubPoll(namespacesAnswer: .allAnsweredOneReturnedAConfig)
                    try await fixture.mockLibSessionCache
                        .when { try $0.handleConfigMessages(.any, swarmPublicKey: .any, messages: .any) }
                        .thenReturn(false)
                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: true) }
                        .toNot(throwError())

                    /// The merge withdrew the swarm, and that poll still sent the stored cursors
                    await expect { await fixture.recoveryStore.localStateIsLevelWithSwarm(swarmPublicKey: fixture.userSwarm) }
                        .to(beFalse())
                    expect(fixture.lastPollCursors[.configUserProfile]).to(equal(.some("PROFILE-CURSOR")))
                }

                // MARK: ---- re-fetches the config namespaces from the start, keeps the message cursor, and is level once it takes everything in
                it("re-fetches the config namespaces from the start, keeps the message cursor, and is level once it takes everything in") {
                    try await fixture.mockLibSessionCache
                        .when { try $0.handleConfigMessages(.any, swarmPublicKey: .any, messages: .any) }
                        .thenReturn(true)

                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    let cursors: [Network.StorageServer.Namespace: String?] = fixture.lastPollCursors
                    CurrentUserPoller.namespaces.filter { $0.isConfigNamespace }.forEach { namespace in
                        expect(cursors[namespace]).to(equal(.some(nil)))
                    }
                    expect(cursors[.default]).to(equal(.some("MESSAGE-CURSOR")))
                    await expect { await fixture.recoveryStore.localStateIsLevelWithSwarm(swarmPublicKey: fixture.userSwarm) }
                        .to(beTrue())
                }

                // MARK: ---- stays withdrawn when a config namespace does not answer the re-fetch
                it("stays withdrawn when a config namespace does not answer the re-fetch") {
                    try await fixture.mockLibSessionCache
                        .when { try $0.handleConfigMessages(.any, swarmPublicKey: .any, messages: .any) }
                        .thenReturn(true)
                    try await fixture.stubPoll(namespacesAnswer: .firstConfigNamespaceFailed)

                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    expect(fixture.lastPollCursors[.configUserProfile]).to(equal(.some(nil)))
                    await expect { await fixture.recoveryStore.localStateIsLevelWithSwarm(swarmPublicKey: fixture.userSwarm) }
                        .to(beFalse())
                }

                // MARK: ---- stays withdrawn after an ordinary poll that takes in everything it fetched
                it("stays withdrawn after an ordinary poll that takes in everything it fetched") {
                    /// The first re-fetch loses a message again, so the next poll falls inside the deferral and is an ordinary
                    /// one
                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())
                    try await fixture.storeUserCursor("PROFILE-CURSOR-2", namespace: .configUserProfile)
                    try await fixture.mockLibSessionCache
                        .when { try $0.handleConfigMessages(.any, swarmPublicKey: .any, messages: .any) }
                        .thenReturn(true)

                    /// It merges a new config message completely, in the poll, but it started from the cursor, so it was
                    /// never offered the message that failed
                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: true) }
                        .toNot(throwError())

                    expect(fixture.lastPollCursors[.configUserProfile]).to(equal(.some("PROFILE-CURSOR-2")))
                    await fixture.mockLibSessionCache
                        .verify { try $0.handleConfigMessages(.any, swarmPublicKey: .any, messages: .any) }
                        .wasCalled(atLeast: 3, timeout: .milliseconds(500))
                    await expect { await fixture.recoveryStore.localStateIsLevelWithSwarm(swarmPublicKey: fixture.userSwarm) }
                        .to(beFalse())
                }

                // MARK: ---- re-fetches again only once the deferral has passed, and a quiet poll before then stays withdrawn
                it("re-fetches again only once the deferral has passed, and a quiet poll before then stays withdrawn") {
                    let start: Date = fixture.dependencies.dateNow

                    /// The first re-fetch loses a message again
                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())
                    expect(fixture.lastPollCursors[.configUserProfile]).to(equal(.some(nil)))

                    /// A cursor stored after it shows whether a later poll reset the cursors
                    try await fixture.storeUserCursor("PROFILE-CURSOR-2", namespace: .configUserProfile)
                    try await fixture.stubPoll(namespacesAnswer: .allSucceededEmpty)
                    fixture.dependencies.dateNow = start.addingTimeInterval(ConfigRecovery.baseConfigRefetchBackoff - 1)

                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    expect(fixture.lastPollCursors[.configUserProfile]).to(equal(.some("PROFILE-CURSOR-2")))
                    await expect { await fixture.recoveryStore.localStateIsLevelWithSwarm(swarmPublicKey: fixture.userSwarm) }
                        .to(beFalse())

                    fixture.dependencies.dateNow = start.addingTimeInterval(ConfigRecovery.baseConfigRefetchBackoff)

                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    /// This poll re-fetched, every config namespace answered with nothing, and the swarm is level again
                    expect(fixture.lastPollCursors[.configUserProfile]).to(equal(.some(nil)))
                    await expect { await fixture.recoveryStore.localStateIsLevelWithSwarm(swarmPublicKey: fixture.userSwarm) }
                        .to(beTrue())
                }

                // MARK: ---- stays withdrawn, keeping the saved re-fetch, when the re-fetch's response is dropped
                it("stays withdrawn, keeping the saved re-fetch, when the re-fetch's response is dropped") {
                    try await fixture.mockLibSessionCache
                        .when { try $0.handleConfigMessages(.any, swarmPublicKey: .any, messages: .any) }
                        .thenReturn(true)

                    /// The message cursor's message is deleted while the re-fetch is in flight, as a deletion marks it, so the
                    /// cursors no longer match the ones the request used and the poll drops its response
                    try await fixture.stubPoll(namespacesAnswer: .allAnsweredOneReturnedAConfig) { db in
                        _ = try SnodeReceivedMessageInfo
                            .filter(SnodeReceivedMessageInfo.Columns.hash == "MESSAGE-CURSOR")
                            .updateAll(db, SnodeReceivedMessageInfo.Columns.wasDeletedOrInvalid.set(to: true))
                    }

                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    /// These premises show the poll was a re-fetch that every config namespace answered, and that the only
                    /// merge was the one before it
                    expect(fixture.lastPollCursors[.configUserProfile]).to(equal(.some(nil)))
                    await fixture.mockLibSessionCache
                        .verify { try $0.handleConfigMessages(.any, swarmPublicKey: .any, messages: .any) }
                        .wasCalled(exactly: 1, timeout: .milliseconds(500))

                    await expect { await fixture.recoveryStore.localStateIsLevelWithSwarm(swarmPublicKey: fixture.userSwarm) }
                        .to(beFalse())
                    await expect { try await fixture.savedUserConfigRefetch() }
                        .to(equal(ConfigRecovery.SavedConfigRefetch(attempts: 1)))
                }

                // MARK: ---- re-fetches on the first poll after a relaunch, and deletes the saved re-fetch once it takes everything in
                it("re-fetches on the first poll after a relaunch, and deletes the saved re-fetch once it takes everything in") {
                    await expect { try await fixture.savedUserConfigRefetch() }.to(equal(ConfigRecovery.SavedConfigRefetch(attempts: 0)))

                    fixture.relaunch()
                    try await fixture.mockLibSessionCache
                        .when { try $0.handleConfigMessages(.any, swarmPublicKey: .any, messages: .any) }
                        .thenReturn(true)

                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    let cursors: [Network.StorageServer.Namespace: String?] = fixture.lastPollCursors
                    CurrentUserPoller.namespaces.filter { $0.isConfigNamespace }.forEach { namespace in
                        expect(cursors[namespace]).to(equal(.some(nil)))
                    }
                    expect(cursors[.default]).to(equal(.some("MESSAGE-CURSOR")))
                    await expect { await fixture.recoveryStore.localStateIsLevelWithSwarm(swarmPublicKey: fixture.userSwarm) }
                        .to(beTrue())
                    await expect { try await fixture.savedUserConfigRefetch() }.to(beNil())
                }

                // MARK: ---- keeps a quiet poll after a relaunch from making the swarm level, and carries the attempts over
                it("keeps a quiet poll after a relaunch from making the swarm level, and carries the attempts over") {
                    let start: Date = fixture.dependencies.dateNow

                    /// The first re-fetch loses a message again, and the saved re-fetch counts that attempt
                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())
                    await expect { try await fixture.savedUserConfigRefetch() }.to(equal(ConfigRecovery.SavedConfigRefetch(attempts: 1)))

                    /// After the relaunch the next attempt is due at once, inside the deferral the first one set, and it fails
                    /// because a config namespace does not answer
                    fixture.relaunch()
                    try await fixture.mockLibSessionCache
                        .when { try $0.handleConfigMessages(.any, swarmPublicKey: .any, messages: .any) }
                        .thenReturn(true)
                    try await fixture.stubPoll(namespacesAnswer: .firstConfigNamespaceFailed)

                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    expect(fixture.lastPollCursors[.configUserProfile]).to(equal(.some(nil)))

                    /// It was the second attempt, so a quiet poll later than one base deferral but earlier than two is an
                    /// ordinary poll, and it leaves the swarm withdrawn
                    try await fixture.storeUserCursor("PROFILE-CURSOR-2", namespace: .configUserProfile)
                    try await fixture.stubPoll(namespacesAnswer: .allSucceededEmpty)
                    fixture.dependencies.dateNow = start.addingTimeInterval(ConfigRecovery.baseConfigRefetchBackoff * 1.5)

                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    expect(fixture.lastPollCursors[.configUserProfile]).to(equal(.some("PROFILE-CURSOR-2")))
                    await expect { await fixture.recoveryStore.localStateIsLevelWithSwarm(swarmPublicKey: fixture.userSwarm) }
                        .to(beFalse())
                    await expect { try await fixture.savedUserConfigRefetch() }.to(equal(ConfigRecovery.SavedConfigRefetch(attempts: 2)))
                }
            }
        }

        // MARK: - a SwarmPoller covering its processing write with a background task
        describe("a SwarmPoller covering its processing write with a background task") {
            // MARK: -- when the poll returned messages
            context("when the poll returned messages") {
                // MARK: ---- begins a background task and ends it once the poll finishes
                it("begins a background task and ends it once the poll finishes") {
                    try await fixture.stubPoll(namespacesAnswer: .oneConfigFailedAnotherReturnedAConfig)
                    try await fixture.mockAppContext
                        .when { $0.beginBackgroundTask(expirationHandler: {}) }
                        .thenReturn(UIBackgroundTaskIdentifier(rawValue: 1234))
                    try await fixture.mockAppContext
                        .when { $0.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: 1234)) }
                        .thenReturn(())

                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    await fixture.mockAppContext
                        .verify { $0.beginBackgroundTask(expirationHandler: {}) }
                        .wasCalled(exactly: 1)
                    await fixture.mockAppContext
                        .verify { $0.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: 1234)) }
                        .wasCalled(exactly: 1)
                }
            }

            // MARK: -- when the poll returned no messages
            context("when the poll returned no messages") {
                // MARK: ---- does not begin a background task
                it("does not begin a background task") {
                    try await fixture.stubPoll(namespacesAnswer: .allSucceededEmpty)

                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    await fixture.mockAppContext
                        .verify { $0.beginBackgroundTask(expirationHandler: {}) }
                        .wasNotCalled()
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
                // MARK: ---- rekeys once as the admin
                it("rekeys once as the admin") {
                    try await fixture.stubGroupPollWithKeysExpired(answers: [.empty, .empty, .empty])

                    _ = try await require { try await fixture.everyNamespaceGroupPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    /// Premise: it asked every node before concluding nobody has it
                    expect(fixture.backfillReads.value).to(equal(3))
                    await fixture.mockLibSessionCache
                        .verify { try $0.performAndPushChange(.any, for: .groupKeys, sessionId: .any, change: { _ in }) }
                        .wasCalled(exactly: 1, timeout: .milliseconds(500))
                }

                // MARK: ---- does not ask again on the next poll
                it("does not ask again on the next poll") {
                    /// Both extends fail, so the second poll sends one too and the backfill is refused by its bar rather than
                    /// by the TTL cooldown
                    try await fixture.stubGroupPollWithKeysExpired(answers: [.empty, .empty, .empty], extendFails: true)

                    _ = try await require { try await fixture.everyNamespaceGroupPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())
                    _ = try await require { try await fixture.everyNamespaceGroupPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    /// Three nodes asked once, not twice - the failure bars the next attempt for an hour
                    expect(fixture.expiresSent.value).to(equal(2))
                    expect(fixture.backfillReads.value).to(equal(3))
                }
            }

            // MARK: -- when the first node has nothing and another has the keys message
            context("when the first node has nothing and another has the keys message") {
                // MARK: ---- takes the bytes from that node and does not rekey
                it("takes the bytes from that node and does not rekey") {
                    /// One node lacking the message says nothing about the others. The bytes come back through the ordinary
                    /// merge, inside a database write, and the ordinary re-store puts them back on the swarm
                    try await fixture.stubGroupPollWithKeysExpired(
                        answers: [.empty, .has([(hash: "K1", data: Data([1, 2, 3]))]), .empty],
                        /// Absent for the detection and the backfill's trigger, present once the fetched message has merged
                        bytesHeld: { reads in (reads <= 2 ? [] : ["K1"]) }
                    )

                    _ = try await require { try await fixture.everyNamespaceGroupPoller.poll(forceSynchronousProcessing: false) }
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
                // MARK: ---- does not rekey
                it("does not rekey") {
                    /// The node that timed out may be the one holding the message
                    try await fixture.stubGroupPollWithKeysExpired(answers: [.empty, .empty, .timesOut])

                    _ = try await require { try await fixture.everyNamespaceGroupPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    expect(fixture.backfillReads.value).to(equal(3))
                    await fixture.mockLibSessionCache
                        .verify { try $0.performAndPushChange(.any, for: .any, sessionId: .any, change: { _ in }) }
                        .wasNotCalled(timeout: .milliseconds(100))
                }
            }

            // MARK: -- when a node that did not answer has strikes against it on the next attempt
            context("when a node that did not answer has strikes against it on the next attempt") {
                // MARK: ---- asks it again and does not rekey without its answer
                it("asks it again and does not rekey without its answer") {
                    /// The first attempt has a node time out, which earns it strikes, and the network's strike-filtered
                    /// swarm then leaves it out. An hour later the other nodes answer empty again - and if the list the
                    /// backfill asks from were strike-filtered, that would read as every node answering. The backfill asks
                    /// the whole swarm, so the node that has not answered is asked again, and without its answer there is no
                    /// failure to rekey on
                    try await fixture.stubGroupPollWithKeysExpired(answers: [.empty, .empty, .timesOut], struckOff: [2])
                    _ = try await require { try await fixture.everyNamespaceGroupPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    fixture.dependencies.dateNow = fixture.dependencies.dateNow.addingTimeInterval(3601)
                    try await fixture.stubGroupPollWithKeysExpired(answers: [.empty, .empty, .timesOut], struckOff: [2])
                    _ = try await require { try await fixture.everyNamespaceGroupPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    /// The second attempt ran and asked all three, the struck-off node included
                    expect(fixture.backfillReads.value).to(equal(3))
                    await fixture.mockLibSessionCache
                        .verify { try $0.performAndPushChange(.any, for: .any, sessionId: .any, change: { _ in }) }
                        .wasNotCalled(timeout: .milliseconds(100))
                }
            }

            // MARK: -- when a failed backfill was refused a rekey and the next poll is inside the bar
            context("when a failed backfill was refused a rekey and the next poll is inside the bar") {
                // MARK: ---- does not rekey on the remembered failure
                it("does not rekey on the remembered failure") {
                    /// The first poll's backfill fails, but one config namespace's retrieve failed too, so the poll is not level
                    /// and the rekey refuses. The next poll is level, but its backfill is barred and does not run - and in the
                    /// hour since the failure a peer may have put the message back. Only a failure from this poll's own attempt
                    /// may authorise a rekey.
                    ///
                    /// The first poll's extend fails as well. The TTL cooldown starts only on a successful extend, so that is
                    /// what lets the next poll, inside the hour, extend and detect again - without it the rekey would be
                    /// refused for want of a detection, and this would pass without reaching the rule
                    try await fixture.stubGroupPollWithKeysExpired(
                        answers: [.empty, .empty, .empty],
                        failedNamespace: .configGroupInfo,
                        extendFails: true
                    )
                    _ = try await require { try await fixture.everyNamespaceGroupPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    /// Premise: that attempt did fail, having asked everyone
                    expect(fixture.backfillReads.value).to(equal(3))

                    try await fixture.stubGroupPollWithKeysExpired(answers: [.empty, .empty, .empty])
                    _ = try await require { try await fixture.everyNamespaceGroupPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    /// Premise: the second poll extended, so it detected, and it was level - neither is what refuses it
                    expect(fixture.expiresSent.value).to(equal(2))
                    await expect { await fixture.recoveryStore.localStateIsLevelWithSwarm(swarmPublicKey: fixture.groupId.hexString) }
                        .to(beTrue())
                    expect(fixture.backfillReads.value).to(equal(0))
                    await fixture.mockLibSessionCache
                        .verify { try $0.performAndPushChange(.any, for: .any, sessionId: .any, change: { _ in }) }
                        .wasNotCalled(timeout: .milliseconds(100))
                }
            }

            // MARK: -- when this admin's backfill has already failed twice
            context("when this admin's backfill has already failed twice") {
                // MARK: ---- keeps asking, and rekeys once a poll is level
                it("keeps asking, and rekeys once a poll is level") {
                    /// The first two polls an hour apart miss a namespace, so neither is level and the rekey refuses both -
                    /// leaving two failed backfills an hour apart, which is where a member gives up
                    for _ in 0..<2 {
                        try await fixture.stubGroupPollWithKeysExpired(
                            answers: [.empty, .empty, .empty],
                            failedNamespace: .configGroupInfo
                        )
                        _ = try await require { try await fixture.everyNamespaceGroupPoller.poll(forceSynchronousProcessing: false) }
                            .toNot(throwError())

                        expect(fixture.backfillReads.value).to(equal(3))
                        fixture.advanceTime(by: 3601)
                    }

                    await fixture.mockLibSessionCache
                        .verify { try $0.performAndPushChange(.any, for: .any, sessionId: .any, change: { _ in }) }
                        .wasNotCalled(timeout: .milliseconds(100))

                    try await fixture.stubGroupPollWithKeysExpired(answers: [.empty, .empty, .empty])
                    _ = try await require { try await fixture.everyNamespaceGroupPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    expect(fixture.expiresSent.value).to(equal(3))
                    expect(fixture.backfillReads.value).to(equal(3))
                    await fixture.mockLibSessionCache
                        .verify { try $0.performAndPushChange(.any, for: .groupKeys, sessionId: .any, change: { _ in }) }
                        .wasCalled(exactly: 1, timeout: .milliseconds(500))
                }
            }

            // MARK: -- when the poll that sends the extend runs in the background
            context("when the poll that sends the extend runs in the background") {
                // MARK: ---- detects there, and backfills and rekeys only on a later foreground poll
                it("detects there, and backfills and rekeys only on a later foreground poll") {
                    /// The background poll's extend lands, so the next extend is an hour away - the foreground poll that sends
                    /// it is the first with both a detection and a backfill
                    try await fixture.insertGroup(expired: false)
                    try await fixture.stubGroupPollWithKeysExpired(answers: [.empty, .empty, .empty], foreground: false)
                    _ = try await require { try await fixture.everyNamespaceGroupPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    /// Premise: it detected, and was level as of itself - neither is what holds the rekey off
                    expect(fixture.expiresSent.value).to(equal(1))
                    await expect { try await fixture.groupExpiredFlag() }.to(equal(true))
                    await expect { await fixture.recoveryStore.localStateIsLevelWithSwarm(swarmPublicKey: fixture.groupId.hexString) }
                        .to(beTrue())
                    expect(fixture.backfillReads.value).to(equal(0))
                    await fixture.mockLibSessionCache
                        .verify { try $0.performAndPushChange(.any, for: .any, sessionId: .any, change: { _ in }) }
                        .wasNotCalled(timeout: .milliseconds(100))

                    fixture.advanceTime(by: 3601)
                    try await fixture.stubGroupPollWithKeysExpired(answers: [.empty, .empty, .empty])
                    _ = try await require { try await fixture.everyNamespaceGroupPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    expect(fixture.expiresSent.value).to(equal(2))
                    expect(fixture.backfillReads.value).to(equal(3))
                    await fixture.mockLibSessionCache
                        .verify { try $0.performAndPushChange(.any, for: .groupKeys, sessionId: .any, change: { _ in }) }
                        .wasCalled(exactly: 1, timeout: .milliseconds(500))
                }
            }
        }

        // MARK: - a group poll deciding the expired flag
        ///
        /// The flag is read back from storage after the poll, so each of these holds through the write rather than stopping at
        /// the verdict
        describe("a group poll deciding the expired flag") {
            // MARK: -- when every keys hash is gone and this device holds no bytes for them
            context("when every keys hash is gone and this device holds no bytes for them") {
                // MARK: ---- flags the group expired and re-stores nothing
                it("flags the group expired and re-stores nothing") {
                    /// There is nothing to put back and nothing to wait for. A member, so no rekey clouds the result
                    try await fixture.insertGroup(expired: false)
                    try await fixture.stubGroupPollWithKeysExpired(answers: [.empty], isAdmin: false)

                    _ = try await require { try await fixture.everyNamespaceGroupPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    await expect { try await fixture.groupExpiredFlag() }.to(equal(true))
                    expect(fixture.storesSent.value).to(equal(0))
                }
            }

            // MARK: -- when one keys hash is gone and another survives
            context("when one keys hash is gone and another survives") {
                // MARK: ---- clears the expired flag
                it("clears the expired flag") {
                    /// A single surviving keys hash is enough for every member to decrypt, so a group flagged earlier is
                    /// not expired now
                    try await fixture.insertGroup(expired: true)
                    try await fixture.stubGroupPollWithKeysExpired(
                        answers: [.empty],
                        keys: ["K1", "K2"],
                        present: ["K2", "I1"],
                        isAdmin: false
                    )

                    _ = try await require { try await fixture.everyNamespaceGroupPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    await expect { try await fixture.groupExpiredFlag() }.to(equal(false))
                }
            }

            // MARK: -- when only the info hash is gone
            context("when only the info hash is gone") {
                // MARK: ---- re-stores the info config and leaves the expired flag down
                it("re-stores the info config and leaves the expired flag down") {
                    /// The keys config alone decides the flag. Info going missing is a re-store, never a banner
                    try await fixture.insertGroup(expired: false)
                    try await fixture.stubGroupPollWithKeysExpired(
                        answers: [.empty],
                        bytesHeld: { _ in ["K1"] },
                        present: ["K1"],
                        inspection: LibSession.ConfigRecoveryInspection(
                            data: [
                                LibSession.ConfigRecoveryData(
                                    variant: .groupInfo,
                                    missingHashes: ["I1"],
                                    allHashes: ["I1"],
                                    data: [Data([1])],
                                    seqNo: 1,
                                    obsoleteHashes: []
                                )
                            ]
                        )
                    )

                    _ = try await require { try await fixture.everyNamespaceGroupPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    expect(fixture.storesSent.value).to(equal(1))
                    await expect { try await fixture.groupExpiredFlag() }.to(equal(false))
                }
            }

            // MARK: -- as a member whose backfill found nothing
            context("as a member whose backfill found nothing") {
                // MARK: ---- does not rekey and keeps the flag raised
                it("does not rekey and keeps the flag raised") {
                    /// A member cannot make a keys message, so the rekey must not be attempted - and the group stays flagged,
                    /// since nothing has repaired it
                    try await fixture.insertGroup(expired: true)
                    try await fixture.stubGroupPollWithKeysExpired(answers: [.empty, .empty], isAdmin: false)

                    _ = try await require { try await fixture.everyNamespaceGroupPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    /// Premise: every precondition but admin held - the backfill ran to a failure
                    expect(fixture.backfillReads.value).to(equal(2))
                    await fixture.mockLibSessionCache
                        .verify { try $0.performAndPushChange(.any, for: .any, sessionId: .any, change: { _ in }) }
                        .wasNotCalled(timeout: .milliseconds(100))
                    await expect { try await fixture.groupExpiredFlag() }.to(equal(true))
                }
            }
        }

        // MARK: - a group poll's keys backfill with the rekey unable to act
        ///
        /// The backfill has to stand on its own: every outcome below holds with the rekey entry reduced to a no-op, so the
        /// rekey could be deleted without taking any of the backfill with it
        describe("a group poll's keys backfill with the rekey unable to act") {
            beforeEach {
                fixture.dependencies.set(singleton: .configForceRekey, to: SwarmPollerTestFixture.InertRekeyStore())
            }

            // MARK: -- takes the bytes from a node that has the keys message
            it("takes the bytes from a node that has the keys message") {
                try await fixture.stubGroupPollWithKeysExpired(
                    answers: [.has([(hash: "K1", data: Data([1, 2, 3]))])],
                    bytesHeld: { reads in (reads <= 2 ? [] : ["K1"]) }
                )

                _ = try await require { try await fixture.everyNamespaceGroupPoller.poll(forceSynchronousProcessing: false) }
                    .toNot(throwError())

                await fixture.mockLibSessionCache
                    .verify { try $0.handleConfigMessages(.any, swarmPublicKey: .any, messages: .any) }
                    .wasCalled(exactly: 1, timeout: .milliseconds(500))
            }

            // MARK: -- does not ask again on the next poll once every node had nothing
            it("does not ask again on the next poll once every node had nothing") {
                /// Both extends fail, so the second poll sends one too and only the bar can refuse its backfill
                try await fixture.stubGroupPollWithKeysExpired(answers: [.empty, .empty, .empty], extendFails: true)
                _ = try await require { try await fixture.everyNamespaceGroupPoller.poll(forceSynchronousProcessing: false) }
                    .toNot(throwError())
                _ = try await require { try await fixture.everyNamespaceGroupPoller.poll(forceSynchronousProcessing: false) }
                    .toNot(throwError())

                expect(fixture.expiresSent.value).to(equal(2))
                expect(fixture.backfillReads.value).to(equal(3))
            }

            // MARK: -- does not ask at all when the bytes are already held
            it("does not ask at all when the bytes are already held") {
                try await fixture.stubGroupPollWithKeysExpired(answers: [.empty], bytesHeld: { _ in ["K1"] })

                _ = try await require { try await fixture.everyNamespaceGroupPoller.poll(forceSynchronousProcessing: false) }
                    .toNot(throwError())

                expect(fixture.backfillReads.value).to(equal(0))
            }

            // MARK: -- re-stores the captured keys message when a later poll finds it gone
            it("re-stores the captured keys message when a later poll finds it gone") {
                try await fixture.stubGroupPollWithKeysExpired(
                    answers: [.has([(hash: "K1", data: Data([1, 2, 3]))])],
                    bytesHeld: { reads in (reads <= 2 ? [] : ["K1"]) },
                    inspection: SwarmPollerTestFixture.keysInspection(missing: ["K1"])
                )
                _ = try await require { try await fixture.everyNamespaceGroupPoller.poll(forceSynchronousProcessing: false) }
                    .toNot(throwError())

                /// Premise: nothing was re-stored before the bytes were held
                expect(fixture.storesSent.value).to(equal(0))

                /// Past the TTL cooldown, so the later poll extends again and so detects again
                fixture.advanceTime(by: Network.StorageServer.ConfigTtlExtensionThrottle.cooldown)

                try await fixture.stubGroupPollWithKeysExpired(
                    answers: [.empty],
                    bytesHeld: { _ in ["K1"] },
                    inspection: SwarmPollerTestFixture.keysInspection(missing: ["K1"])
                )
                _ = try await require { try await fixture.everyNamespaceGroupPoller.poll(forceSynchronousProcessing: false) }
                    .toNot(throwError())

                expect(fixture.storesSent.value).to(equal(1))
            }
        }

        // MARK: - a group poll's keys backfill after giving up on a hash
        describe("a group poll's keys backfill after giving up on a hash") {
            beforeEach {
                try await fixture.mockStorage.write { db in
                    ConfigRecovery.setKeysBackfillGiveUps(
                        db,
                        swarmPublicKey: fixture.groupId.hexString,
                        to: ConfigRecovery.KeysBackfillGiveUps(givenUp: ["K1"])
                    )
                }
            }

            // MARK: -- does not ask for it while detection finds it missing
            it("does not ask for it while detection finds it missing") {
                try await fixture.stubGroupPollWithKeysExpired(answers: [.empty, .empty, .empty], isAdmin: false)
                _ = try await require { try await fixture.everyNamespaceGroupPoller.poll(forceSynchronousProcessing: false) }
                    .toNot(throwError())

                expect(fixture.expiresSent.value).to(equal(1))
                expect(fixture.backfillReads.value).to(equal(0))
            }

            // MARK: -- asks for it again in the poll whose detection sees it on the swarm
            it("asks for it again in the poll whose detection sees it on the swarm") {
                try await fixture.stubGroupPollWithKeysExpired(
                    answers: [.empty, .empty, .empty],
                    present: ["I1", "K1"],
                    isAdmin: false
                )
                _ = try await require { try await fixture.everyNamespaceGroupPoller.poll(forceSynchronousProcessing: false) }
                    .toNot(throwError())

                expect(fixture.backfillReads.value).to(equal(3))
            }
        }

        // MARK: - a group poll's keys backfill reading several nodes
        describe("a group poll's keys backfill reading several nodes") {
            // MARK: -- writes no poll cursor
            it("writes no poll cursor") {
                /// The backfill re-reads the keys namespace from scratch, out of order with the poll. Storing what it reads as
                /// the namespace's cursor would move the poll past messages it never consumed
                try await fixture.stubGroupPollWithKeysExpired(
                    answers: [
                        .has([(hash: "K7", data: Data([7]))]),
                        .has([(hash: "K8", data: Data([8]))]),
                        .has([(hash: "K9", data: Data([9]))])
                    ]
                )

                _ = try await require { try await fixture.everyNamespaceGroupPoller.poll(forceSynchronousProcessing: false) }
                    .toNot(throwError())

                /// Premise: all three nodes were read and every answer merged
                expect(fixture.backfillReads.value).to(equal(3))
                await fixture.mockLibSessionCache
                    .verify { try $0.handleConfigMessages(.any, swarmPublicKey: .any, messages: .any) }
                    .wasCalled(exactly: 3, timeout: .milliseconds(500))
                await expect { try await fixture.keysCursorRecords() }.to(equal(0))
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

        // MARK: - a group poll whose keys response holds a message libSession rejects
        ///
        /// Any member can store a keys message, and libSession rejects some on their bytes alone. These tests drive a real group
        /// poll of a member device that holds nothing yet, merged by a real cache. The keys response holds two rekeys with a
        /// rejected message between them
        describe("a group poll whose keys response holds a message libSession rejects") {
            // MARK: -- on an ordinary poll
            context("on an ordinary poll") {
                // MARK: ---- loads the keys messages before and after it, and saves them
                it("loads the keys messages before and after it, and saves them") {
                    let poll: SwarmPollerTestFixture.RejectedKeysPoll = try await fixture.stubPollWithRejectedKeysMessage()

                    _ = try await require { try await poll.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    expect(poll.keyCount).to(equal(2))
                    expect(poll.cache.recoverableKeysHashes(for: fixture.groupId.hexString))
                        .to(equal(["HASH-REKEY-1", "HASH-REKEY-2"]))
                    expect(poll.cache.activeHashesByVariant(for: fixture.groupId.hexString)[.groupKeys])
                        .toNot(contain("HASH-REJECTED"))

                    /// The dump is written inside the poll's savepoint, so finding it stored shows the savepoint committed
                    await expect { try await fixture.storedKeysDumpContains(poll.laterRekey) }.to(beTrue())
                }

                // MARK: ---- does not withdraw recovery for the swarm
                it("does not withdraw recovery for the swarm") {
                    let poll: SwarmPollerTestFixture.RejectedKeysPoll = try await fixture.stubPollWithRejectedKeysMessage()

                    _ = try await require { try await poll.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    await expect { await fixture.recoveryStore.localStateIsLevelWithSwarm(swarmPublicKey: fixture.groupId.hexString) }
                        .to(beTrue())
                }

                // MARK: ---- queues the info and members messages, and they merge with the keys it loaded
                it("queues the info and members messages, and they merge with the keys it loaded") {
                    /// An ordinary poll leaves the info and members messages to a job, so the keys merge in the poll cannot stop
                    /// them being queued. The rejected message could still cost them the key they are encrypted with, which only
                    /// the rekey after it carries
                    let poll: SwarmPollerTestFixture.RejectedKeysPoll = try await fixture.stubPollWithRejectedKeysMessage()

                    _ = try await require { try await poll.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    expect(poll.queuedJobs.map { $0.variant }).to(equal([.configMessageReceive]))

                    /// The poll left both messages to the job rather than merging either itself, which this checks first
                    expect(poll.groupName).to(beNil())

                    for job in poll.queuedJobs {
                        _ = try await require { try await ConfigMessageReceiveJob.run(job, using: fixture.dependencies) }
                            .toNot(throwError())
                    }

                    expect(poll.groupName).to(equal("Rejected Keys Group"))
                    expect(poll.memberCount).to(equal(2))
                    await expect { await fixture.recoveryStore.localStateIsLevelWithSwarm(swarmPublicKey: fixture.groupId.hexString) }
                        .to(beTrue())
                }
            }

            // MARK: -- on a background poll
            context("on a background poll") {
                // MARK: ---- merges the info and members messages in the same poll, and stays level
                it("merges the info and members messages in the same poll, and stays level") {
                    /// A background poll merges every config namespace inside the poll, one savepoint per namespace, which is
                    /// the path the import of the notification extension's messages also takes
                    let poll: SwarmPollerTestFixture.RejectedKeysPoll = try await fixture.stubPollWithRejectedKeysMessage()

                    _ = try await require { try await poll.poller.poll(forceSynchronousProcessing: true) }
                        .toNot(throwError())

                    expect(poll.keyCount).to(equal(2))
                    expect(poll.groupName).to(equal("Rejected Keys Group"))
                    expect(poll.memberCount).to(equal(2))
                    await expect { try await fixture.storedKeysDumpContains(poll.laterRekey) }.to(beTrue())
                    await expect { await fixture.recoveryStore.localStateIsLevelWithSwarm(swarmPublicKey: fixture.groupId.hexString) }
                        .to(beTrue())
                }
            }

            // MARK: -- on the notification extension import path
            context("on the notification extension import path") {
                // MARK: ---- commits the merge and removes no dedupe records
                it("commits the merge and removes no dedupe records") {
                    /// Config messages carry no dedupe records, so the only records this path touches are the ones a failed
                    /// merge removes. Removing none shows the merge did not fail
                    let poll: SwarmPollerTestFixture.RejectedKeysPoll = try await fixture.stubPollWithRejectedKeysMessage()

                    try await fixture.mockStorage.write { db in
                        try SwarmPoller.processPollResponse(
                            db,
                            cat: .poller,
                            source: .pushNotification,
                            swarmPublicKey: fixture.groupId.hexString,
                            shouldStoreMessages: true,
                            ignoreDedupeFiles: true,
                            forceSynchronousProcessing: true,
                            sortedMessages: fixture.importedMessages(poll),
                            using: fixture.dependencies
                        )
                    }

                    expect(poll.keyCount).to(equal(2))
                    expect(poll.groupName).to(equal("Rejected Keys Group"))
                    await expect { try await fixture.storedKeysDumpContains(poll.laterRekey) }.to(beTrue())
                    await fixture.mockExtensionHelper
                        .verify { try $0.removeDedupeRecord(threadId: .any, uniqueIdentifier: .any) }
                        .wasNotCalled(timeout: .milliseconds(100))
                }
            }
        }

        // MARK: - a group poll's keys backfill for a keys message loaded before this device held its generation
        ///
        /// libSession keeps no bytes for a keys message whose generation is above the newest key this device holds, and lists
        /// its hash as unretained. It works the list out on every call, so the hash leaves the list once a later poll loads a
        /// key for that generation. That poll's cursor is already past the message, so only the backfill, which reads with no
        /// cursor, can bring its bytes back. These tests drive real polls of a member device, merged by a real cache.
        describe("a group poll's keys backfill for a keys message loaded before this device held its generation") {
            // MARK: -- does not fetch it while libSession lists it as unretained
            it("does not fetch it while libSession lists it as unretained") {
                let poll: SwarmPollerTestFixture.UnretainedSupplementalPoll = try await fixture.stubPollWithUnretainedSupplemental()
                let groupSwarm: String = fixture.groupId.hexString

                _ = try await require { try await poll.poller.poll(forceSynchronousProcessing: false) }
                    .toNot(throwError())

                /// These premises show that the poll extended the TTL, so its backfill was eligible to run, and that the
                /// supplemental is the only keys hash without bytes.
                expect(fixture.expiresSent.value).to(equal(1))
                expect(poll.cache.activeHashesByVariant(for: groupSwarm)[.groupKeys])
                    .to(equal(["HASH-REKEY-1", "HASH-SUPPLEMENT"]))
                expect(poll.cache.recoverableKeysHashes(for: groupSwarm)).to(equal(["HASH-REKEY-1"]))
                expect(poll.cache.unretainedKeysHashes(for: groupSwarm)).to(equal(["HASH-SUPPLEMENT"]))

                expect(poll.backfillCursors).to(beEmpty())

                let giveUps: ConfigRecovery.KeysBackfillGiveUps = try await fixture.mockStorage.read { db in
                    ConfigRecovery.keysBackfillGiveUps(db, swarmPublicKey: groupSwarm)
                }
                expect(giveUps.isEmpty).to(beTrue())
            }

            // MARK: -- fetches it with no cursor once a later poll loads the key for its generation, and saves its bytes
            it("fetches it with no cursor once a later poll loads the key for its generation, and saves its bytes") {
                let poll: SwarmPollerTestFixture.UnretainedSupplementalPoll = try await fixture.stubPollWithUnretainedSupplemental()
                let groupSwarm: String = fixture.groupId.hexString

                _ = try await require { try await poll.poller.poll(forceSynchronousProcessing: false) }
                    .toNot(throwError())

                /// The rekey that carries this device's key for the supplemental's generation reaches the swarm after the
                /// supplemental. The next poll is past the TTL cooldown, so it extends the TTL again and its backfill is
                /// eligible to run.
                poll.store(hash: "HASH-REKEY-2", data: poll.laterRekey)
                fixture.advanceTime(by: Network.StorageServer.ConfigTtlExtensionThrottle.cooldown)

                _ = try await require { try await poll.poller.poll(forceSynchronousProcessing: false) }
                    .toNot(throwError())

                /// The second poll asked only for what came after the supplemental, so it was not offered the supplemental
                /// again, and it still extended the TTL.
                expect(poll.pollCursors).to(equal([nil, "HASH-SUPPLEMENT"]))
                expect(fixture.expiresSent.value).to(equal(2))

                expect(poll.cache.unretainedKeysHashes(for: groupSwarm)).to(beEmpty())
                expect(poll.backfillCursors).to(equal([nil]))
                expect(poll.cache.recoverableKeysHashes(for: groupSwarm))
                    .to(equal(["HASH-REKEY-1", "HASH-SUPPLEMENT", "HASH-REKEY-2"]))
                await expect { try await fixture.storedKeysDumpContains(poll.supplemental) }.to(beTrue())
            }
        }

        // MARK: - a group poll loading supplementals against the newest generation
        ///
        /// libSession asks an admin to rekey once enough supplementals against the newest generation hold more bytes than that
        /// generation's full rekey message, and it doesn't ask again while that rekey is pending. It counts only supplementals
        /// whose bytes it holds, so an admin sees its own supplementals once it loads them back from the swarm. These tests
        /// drive real polls, merged by a real cache, and store one supplemental on the swarm after another.
        describe("a group poll loading supplementals against the newest generation") {
            // MARK: -- as the admin who issued them
            context("as the admin who issued them") {
                // MARK: ---- rekeys once they outweigh the rekey, pushes it, and does not rekey again before it comes back
                it("rekeys once they outweigh the rekey, pushes it, and does not rekey again before it comes back") {
                    let poll: SwarmPollerTestFixture.SupplementalsPoll = try await fixture.stubPollsLoadingSupplementals(
                        asAdmin: true
                    )
                    let groupSwarm: String = fixture.groupId.hexString
                    let threshold: Int = poll.supplementalsForRekey

                    _ = try await require { try await poll.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    /// The first poll loaded back every supplemental but the last two, which is one too few for a rekey
                    expect(poll.cache.recoverableKeysHashes(for: groupSwarm).count).to(equal(threshold))
                    expect(poll.pendingKeysMessage).to(beNil())
                    expect(poll.keysPush(groupSwarm: groupSwarm)).to(beEmpty())

                    let generationHeld: Int = poll.currentGeneration
                    poll.store(hash: "HASH-SUPPLEMENT-\(threshold)", data: poll.supplementals[threshold - 1])

                    _ = try await require { try await poll.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    /// The rekey stays pending until it comes back from the swarm, and libSession reports its generation, the
                    /// next one, as current. It is what the config sync pushes for the group's keys, and a config sync is
                    /// queued.
                    let pendingRekey: Data = try require(poll.pendingKeysMessage).toNot(beNil())
                    expect(poll.currentGeneration).to(equal(generationHeld + 1))
                    expect(poll.keysPush(groupSwarm: groupSwarm)).to(equal([pendingRekey]))
                    await expect { poll.queuedJobs.filter { $0.variant == .configurationSync }.map { $0.threadId } }
                        .toEventually(contain(groupSwarm))

                    poll.store(hash: "HASH-SUPPLEMENT-\(threshold + 1)", data: poll.supplementals[threshold])

                    _ = try await require { try await poll.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    /// The third poll merged another supplemental, and the rekey left pending is still the first one
                    expect(poll.pollCursors)
                        .to(equal([nil, "HASH-SUPPLEMENT-\(threshold - 1)", "HASH-SUPPLEMENT-\(threshold)"]))
                    expect(poll.cache.recoverableKeysHashes(for: groupSwarm))
                        .to(contain("HASH-SUPPLEMENT-\(threshold + 1)"))
                    expect(poll.pendingKeysMessage).to(equal(pendingRekey))
                    expect(poll.keysPush(groupSwarm: groupSwarm)).to(equal([pendingRekey]))
                }
            }

            // MARK: -- as a member
            context("as a member") {
                // MARK: ---- never rekeys
                it("never rekeys") {
                    let poll: SwarmPollerTestFixture.SupplementalsPoll = try await fixture.stubPollsLoadingSupplementals(
                        asAdmin: false
                    )
                    let groupSwarm: String = fixture.groupId.hexString
                    let threshold: Int = poll.supplementalsForRekey

                    _ = try await require { try await poll.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    for index in [threshold, threshold + 1] {
                        poll.store(hash: "HASH-SUPPLEMENT-\(index)", data: poll.supplementals[index - 1])

                        _ = try await require { try await poll.poller.poll(forceSynchronousProcessing: false) }
                            .toNot(throwError())
                    }

                    /// The member loaded the rekey's key and kept every supplemental's bytes, so it holds what an admin would
                    /// rekey on
                    expect(poll.currentGeneration).to(equal(0))
                    expect(poll.cache.recoverableKeysHashes(for: groupSwarm).count).to(equal(threshold + 2))

                    /// The last merge finished, because it saved the dump with the last supplemental in it
                    await expect { try await fixture.storedKeysDumpContains(poll.supplementals[threshold]) }.to(beTrue())

                    expect(poll.pendingKeysMessage).to(beNil())
                    expect(poll.queuedJobs.map { $0.variant }).toNot(contain(.configurationSync))
                }
            }

            // MARK: -- as another device of the admin, when a poll also brings the new member
            ///
            /// The rekey encrypts the new key to the device's members view, so the device rekeys only once it has merged the
            /// members message that adds the member whose supplemental made libSession ask, and only from a poll that left it
            /// level with the swarm
            context("as another device of the admin, when a poll also brings the new member") {
                // MARK: ---- rekeys once the members message has merged, and the new member can read the rekey
                it("rekeys once the members message has merged, and the new member can read the rekey") {
                    let poll: SwarmPollerTestFixture.NewMemberSupplementalPoll = try await fixture
                        .stubPollsLoadingSupplementalForNewMember()

                    _ = try await require { try await poll.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())
                    expect(poll.pendingKeysMessage).to(beNil())

                    fixture.storeNewMemberInvite(on: poll)

                    _ = try await require { try await poll.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    /// The poll merged the supplemental that makes libSession ask, and left the members message to a job
                    expect(LibSession.groupKeysNeedRekey(groupSessionId: fixture.groupId, using: fixture.dependencies))
                        .to(beTrue())
                    expect(poll.deviceHasMember(SwarmPollerTestFixture.newMemberId)).to(beFalse())
                    expect(poll.pendingKeysMessage).to(beNil())

                    let membersJob: Job = try require(poll.queuedJobs.first { $0.variant == .configMessageReceive })
                        .toNot(beNil())
                    _ = try await require { try await ConfigMessageReceiveJob.run(membersJob, using: fixture.dependencies) }
                        .toNot(throwError())
                    expect(poll.deviceHasMember(SwarmPollerTestFixture.newMemberId)).to(beTrue())

                    _ = try await require { try await poll.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    let pendingRekey: Data = try require(poll.pendingKeysMessage).toNot(beNil())
                    expect(poll.newMemberGeneration(afterLoading: pendingRekey)).to(equal(1))
                }

                // MARK: ---- rekeys in the same poll when that poll merges the members message itself
                it("rekeys in the same poll when that poll merges the members message itself") {
                    let poll: SwarmPollerTestFixture.NewMemberSupplementalPoll = try await fixture
                        .stubPollsLoadingSupplementalForNewMember()

                    _ = try await require { try await poll.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    fixture.storeNewMemberInvite(on: poll)

                    /// A background poll merges every config message itself, keys first and members after
                    _ = try await require { try await poll.poller.poll(forceSynchronousProcessing: true) }
                        .toNot(throwError())

                    expect(poll.deviceHasMember(SwarmPollerTestFixture.newMemberId)).to(beTrue())

                    let pendingRekey: Data = try require(poll.pendingKeysMessage).toNot(beNil())
                    expect(poll.newMemberGeneration(afterLoading: pendingRekey)).to(equal(1))
                }

                // MARK: ---- takes in a members message whose merge failed by re-fetching it, and then rekeys for the new member
                it("takes in a members message whose merge failed by re-fetching it, and then rekeys for the new member") {
                    let poll: SwarmPollerTestFixture.NewMemberSupplementalPoll = try await fixture
                        .stubPollsLoadingSupplementalForNewMember()

                    _ = try await require { try await poll.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    fixture.storeNewMemberInvite(on: poll)

                    _ = try await require { try await poll.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    /// The job holding the members message fails for good, which withdraws the swarm as the job itself does.
                    /// The members message is behind the cursor, so only a re-fetch offers it again
                    await fixture.recoveryStore.markMergeIncompleteForSwarm(swarmPublicKey: fixture.groupId.hexString)
                    expect(poll.deviceHasMember(SwarmPollerTestFixture.newMemberId)).to(beFalse())
                    expect(poll.pendingKeysMessage).to(beNil())

                    _ = try await require { try await poll.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    /// The re-fetch merged the members message in the poll and left the swarm level, so the poll rekeyed, and
                    /// the new member can read the rekey
                    expect(poll.deviceHasMember(SwarmPollerTestFixture.newMemberId)).to(beTrue())
                    await expect {
                        await fixture.recoveryStore.localStateIsLevelWithSwarm(swarmPublicKey: fixture.groupId.hexString)
                    }.to(beTrue())

                    let pendingRekey: Data = try require(poll.pendingKeysMessage).toNot(beNil())
                    expect(poll.newMemberGeneration(afterLoading: pendingRekey)).to(equal(1))
                }

                // MARK: ---- does not rekey from a poll that did not leave it level with the swarm
                it("does not rekey from a poll that did not leave it level with the swarm") {
                    let poll: SwarmPollerTestFixture.NewMemberSupplementalPoll = try await fixture
                        .stubPollsLoadingSupplementalForNewMember()

                    _ = try await require { try await poll.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    fixture.storeNewMemberInvite(on: poll)
                    poll.setMembersRetrieveFails(true)

                    _ = try await require { try await poll.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    /// The keys retrieve answered and the members retrieve failed, so the poll merged the supplemental but
                    /// can't say it heard everything the swarm holds
                    expect(LibSession.groupKeysNeedRekey(groupSessionId: fixture.groupId, using: fixture.dependencies))
                        .to(beTrue())
                    expect(poll.queuedJobs.map { $0.variant }).toNot(contain(.configMessageReceive))
                    expect(poll.pendingKeysMessage).to(beNil())
                }

                // MARK: ---- does not rekey while a members message an earlier poll fetched waits for its job
                it("does not rekey while a members message an earlier poll fetched waits for its job") {
                    let poll: SwarmPollerTestFixture.NewMemberSupplementalPoll = try await fixture
                        .stubPollsLoadingSupplementalForNewMember()

                    _ = try await require { try await poll.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    fixture.storeNewMemberInvite(on: poll)

                    _ = try await require { try await poll.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    let membersJob: Job = try require(poll.queuedJobs.first { $0.variant == .configMessageReceive })
                        .toNot(beNil())
                    let currentJobRunner: JobRunnerType = fixture.dependencies[singleton: .jobRunner]
                    let jobRunner: MockJobRunner = try require(currentJobRunner as? MockJobRunner).toNot(beNil())
                    try await jobRunner
                        .when { await $0.jobsMatching(filters: .any) }
                        .thenReturn([
                            JobQueue.JobQueueId(databaseId: 1)!: JobState(
                                queueId: JobQueue.JobQueueId(databaseId: 1)!,
                                job: membersJob,
                                jobDependencies: [],
                                executionState: .pending(lastAttempt: nil),
                                resultStream: CurrentValueAsyncStream(nil)
                            )
                        ])

                    /// This poll fetches nothing new, so it leaves the device level with the swarm, but the members message is
                    /// still waiting for its job
                    _ = try await require { try await poll.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    expect(LibSession.groupKeysNeedRekey(groupSessionId: fixture.groupId, using: fixture.dependencies))
                        .to(beTrue())
                    expect(poll.deviceHasMember(SwarmPollerTestFixture.newMemberId)).to(beFalse())
                    expect(poll.pendingKeysMessage).to(beNil())
                }
            }

            // MARK: -- as an admin whose own rekey is pending
            ///
            /// libSession keeps asking because of a collision while this device's own rekey is pending, and another rekey in
            /// that time would only collide with it again
            context("as an admin whose own rekey is pending") {
                // MARK: ---- makes no second rekey for a collision, and rekeys once its own rekey has loaded back
                it("makes no second rekey for a collision, and rekeys once its own rekey has loaded back") {
                    let poll: SwarmPollerTestFixture.CollidingRekeysPoll = try await fixture.stubPollsLoadingCollidingRekeys()

                    expect(poll.pendingKeysMessage).to(equal(poll.deviceRekey))

                    _ = try await require { try await poll.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    /// The poll loaded the two colliding rekeys, so libSession asks for a rekey, and the device's own is still
                    /// the one pending
                    expect(LibSession.groupKeysNeedRekey(groupSessionId: fixture.groupId, using: fixture.dependencies))
                        .to(beTrue())
                    expect(poll.pendingKeysMessage).to(equal(poll.deviceRekey))

                    poll.store(hash: "HASH-DEVICE-REKEY", data: poll.deviceRekey)

                    _ = try await require { try await poll.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    /// Loading its own rekey back ended the pending state and left three keys in one generation, so the
                    /// device rekeyed into the next
                    let newRekey: Data = try require(poll.pendingKeysMessage).toNot(beNil())
                    expect(newRekey).toNot(equal(poll.deviceRekey))
                    expect(poll.cache.recoverableKeysHashes(for: fixture.groupId.hexString)).to(contain("HASH-DEVICE-REKEY"))
                }
            }
        }

        // MARK: - a group poll's keys backfill under the config TTL cooldown
        ///
        /// The rekey needs a failed backfill and a detection from the same poll, and only a poll that sends the config TTL
        /// extension can detect. So the backfill runs only on those polls, and every timer that can hold recovery off reads a
        /// clock moved backwards as lapsed
        describe("a group poll's keys backfill under the config TTL cooldown") {
            // MARK: -- backfills on the first poll after launch
            it("backfills on the first poll after launch") {
                /// Nothing has started the cooldown or the bar yet, so the first poll extends and backfills
                try await fixture.stubGroupPollWithKeysExpired(answers: [.empty, .empty, .empty])
                _ = try await require { try await fixture.everyNamespaceGroupPoller.poll(forceSynchronousProcessing: false) }
                    .toNot(throwError())

                expect(fixture.expiresSent.value).to(equal(1))
                expect(fixture.backfillReads.value).to(equal(3))
            }

            // MARK: -- fetches keys only on polls that send an extend, and rekeys once the two line up
            it("fetches keys only on polls that send an extend, and rekeys once the two line up") {
                /// The bar and the cooldown are started five seconds apart: the first extend fails, so the bar starts at 0
                /// and the cooldown at 5, when the retried extend succeeds. From then on the bar lapses five seconds before
                /// the next extend is due. A backfill free to run on that poll in between would fail there without a
                /// detection, restart its bar, and be barred again on the extend poll - every hour, so the rekey would never
                /// get its chance
                let start: Date = fixture.dependencies.dateNow
                var readsPerPoll: [Int] = []
                var extendsPerPoll: [Int] = []

                func poll(at offset: TimeInterval) async throws {
                    let reads: Int = fixture.backfillReads.value
                    let extends: Int = fixture.expiresSent.value
                    fixture.dependencies.dateNow = start.addingTimeInterval(offset)
                    _ = try await require { try await fixture.everyNamespaceGroupPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())
                    readsPerPoll.append(fixture.backfillReads.value - reads)
                    extendsPerPoll.append(fixture.expiresSent.value - extends)
                }

                try await fixture.stubGroupPollWithKeysExpired(answers: [.empty, .empty, .empty], extendFails: true)
                try await poll(at: 0)
                try await fixture.stubGroupPollWithKeysExpired(answers: [.empty, .empty, .empty])
                try await poll(at: 5)
                try await poll(at: 3600)
                try await poll(at: 3605)
                try await poll(at: 7200)

                expect(extendsPerPoll).to(equal([1, 1, 0, 1, 0]))
                expect(readsPerPoll).to(equal([3, 0, 0, 3, 0]))
                await fixture.mockLibSessionCache
                    .verify { try $0.performAndPushChange(.any, for: .groupKeys, sessionId: .any, change: { _ in }) }
                    .wasCalled(exactly: 1, timeout: .milliseconds(500))
            }

            // MARK: -- retries a failed extend and detects only from the poll whose extend answered
            it("retries a failed extend and detects only from the poll whose extend answered") {
                /// A failed extend doesn't start the cooldown, so the next poll sends it again. The backfill ran with the
                /// first, and its bar holds it off the second
                try await fixture.insertGroup(expired: false)
                try await fixture.stubGroupPollWithKeysExpired(answers: [.empty, .empty, .empty], extendFails: true)
                _ = try await require { try await fixture.everyNamespaceGroupPoller.poll(forceSynchronousProcessing: false) }
                    .toNot(throwError())

                expect(fixture.expiresSent.value).to(equal(1))
                expect(fixture.backfillReads.value).to(equal(3))
                await expect { try await fixture.groupExpiredFlag() }.to(equal(false))

                fixture.advanceTime(by: 5)
                try await fixture.stubGroupPollWithKeysExpired(answers: [.empty, .empty, .empty])
                _ = try await require { try await fixture.everyNamespaceGroupPoller.poll(forceSynchronousProcessing: false) }
                    .toNot(throwError())

                expect(fixture.expiresSent.value).to(equal(2))
                expect(fixture.backfillReads.value).to(equal(0))
                await expect { try await fixture.groupExpiredFlag() }.to(equal(true))
            }

            // MARK: -- when the clock moves backwards
            ///
            /// Each timer is recorded by a first poll, then the clock is moved back by more than its interval. The next poll must
            /// act as though the timer had lapsed
            context("when the clock moves backwards") {
                // MARK: ---- backfills again despite the backfill bar
                it("backfills again despite the backfill bar") {
                    try await fixture.stubGroupPollWithKeysExpired(answers: [.empty, .empty, .empty], isAdmin: false)
                    _ = try await require { try await fixture.everyNamespaceGroupPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    fixture.advanceTime(by: -(2 * 60 * 60))
                    _ = try await require { try await fixture.everyNamespaceGroupPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    expect(fixture.expiresSent.value).to(equal(2))
                    expect(fixture.backfillReads.value).to(equal(6))
                }

                // MARK: ---- rekeys again despite the rekey cooldown
                it("rekeys again despite the rekey cooldown") {
                    try await fixture.stubGroupPollWithKeysExpired(answers: [.empty, .empty, .empty])
                    _ = try await require { try await fixture.everyNamespaceGroupPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    fixture.advanceTime(by: -(48 * 60 * 60))
                    _ = try await require { try await fixture.everyNamespaceGroupPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    await fixture.mockLibSessionCache
                        .verify { try $0.performAndPushChange(.any, for: .groupKeys, sessionId: .any, change: { _ in }) }
                        .wasCalled(exactly: 2, timeout: .milliseconds(500))
                }

                // MARK: ---- re-stores a hash again despite its bar
                it("re-stores a hash again despite its bar") {
                    try await fixture.stubGroupPollWithKeysExpired(
                        answers: [.empty],
                        bytesHeld: { _ in ["K1"] },
                        present: ["K1"],
                        inspection: LibSession.ConfigRecoveryInspection(
                            data: [
                                LibSession.ConfigRecoveryData(
                                    variant: .groupInfo,
                                    missingHashes: ["I1"],
                                    allHashes: ["I1"],
                                    data: [Data([1])],
                                    seqNo: 1,
                                    obsoleteHashes: []
                                )
                            ]
                        )
                    )
                    _ = try await require { try await fixture.everyNamespaceGroupPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    /// Premise: the store landed, so the hash is barred rather than left to retry
                    expect(fixture.storesSent.value).to(equal(1))

                    fixture.advanceTime(by: -(2 * 60 * 60))
                    _ = try await require { try await fixture.everyNamespaceGroupPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    expect(fixture.storesSent.value).to(equal(2))
                }

                // MARK: ---- retries a failed store despite the backoff
                it("retries a failed store despite the backoff") {
                    /// The user poll's store isn't answered as landed, so the swarm is backed off rather than the hash barred
                    try await fixture.stubPoll(namespacesAnswer: .allSucceededEmpty, expireMissing: ["H2"])
                    try await fixture.mockAppContext.when { $0.reportedApplicationState }.thenReturn(UIApplication.State.active)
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
                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    /// Premise: the store went out and was left to retry
                    expect(fixture.storesSent.value).to(equal(1))
                    await expect { await fixture.recoveryStore.hashesEligibleForRecovery(["H2"], now: fixture.dependencies.dateNow) }
                        .to(equal(["H2"]))

                    fixture.advanceTime(by: -(2 * 60))
                    _ = try await require { try await fixture.poller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    expect(fixture.storesSent.value).to(equal(2))
                }
            }
        }

        // MARK: - a swarm poll refreshing config TTLs
        describe("a swarm poll refreshing config TTLs") {
            beforeEach {
                try await fixture.stubPollResponses()
            }

            // MARK: -- sends one extension for two polls inside the cooldown
            it("sends one extension for two polls inside the cooldown") {
                try await fixture.poll(swarm: fixture.userSessionId)
                fixture.advanceTime(by: 30 * 60)
                try await fixture.poll(swarm: fixture.userSessionId)

                expect(fixture.sentPollCount).to(equal(2))
                expect(fixture.sentExtensionCount).to(equal(1))
            }

            // MARK: -- sends another extension once the cooldown has passed
            it("sends another extension once the cooldown has passed") {
                try await fixture.poll(swarm: fixture.userSessionId)
                fixture.advanceTime(by: Network.StorageServer.ConfigTtlExtensionThrottle.cooldown - 1)
                try await fixture.poll(swarm: fixture.userSessionId)
                fixture.advanceTime(by: 1)
                try await fixture.poll(swarm: fixture.userSessionId)

                expect(fixture.sentPollCount).to(equal(3))
                expect(fixture.sentExtensionCount).to(equal(2))
            }

            // MARK: -- does not start the cooldown when the extension fails
            it("does not start the cooldown when the extension fails") {
                fixture.extensionResponseCode = 500
                try await fixture.poll(swarm: fixture.userSessionId)
                fixture.advanceTime(by: 1)
                try await fixture.poll(swarm: fixture.userSessionId)
                expect(fixture.sentExtensionCount).to(equal(2))

                /// Positive control: once one succeeds the next poll is throttled, so the retries above are retries rather
                /// than a throttle that never engages
                fixture.extensionResponseCode = 200
                try await fixture.poll(swarm: fixture.userSessionId)
                try await fixture.poll(swarm: fixture.userSessionId)
                expect(fixture.sentExtensionCount).to(equal(3))
            }

            // MARK: -- does not start the cooldown when the extension response cannot be parsed
            it("does not start the cooldown when the extension response cannot be parsed") {
                fixture.extensionResponseBody = "\"not an expire response\""
                try await fixture.poll(swarm: fixture.userSessionId)
                try await fixture.poll(swarm: fixture.userSessionId)

                expect(fixture.sentExtensionCount).to(equal(2))
            }

            // MARK: -- does not start the cooldown when the whole poll fails
            it("does not start the cooldown when the whole poll fails") {
                fixture.failWholeRequest = true
                await expect { try await fixture.poll(swarm: fixture.userSessionId) }.to(throwError())

                fixture.failWholeRequest = false
                try await fixture.poll(swarm: fixture.userSessionId)
                expect(fixture.sentExtensionCount).to(equal(2))
            }

            // MARK: -- does not hold the cooldown open when the clock moves backwards
            it("does not hold the cooldown open when the clock moves backwards") {
                try await fixture.poll(swarm: fixture.userSessionId)
                fixture.advanceTime(by: -(24 * 60 * 60))
                try await fixture.poll(swarm: fixture.userSessionId)

                expect(fixture.sentExtensionCount).to(equal(2))
            }

            // MARK: -- tracks the cooldown per swarm
            it("tracks the cooldown per swarm") {
                try await fixture.poll(swarm: fixture.groupId)
                try await fixture.poll(swarm: fixture.otherGroupId)
                try await fixture.poll(swarm: fixture.userSessionId)
                try await fixture.poll(swarm: fixture.groupId)

                expect(fixture.sentPollCount).to(equal(4))
                expect(fixture.sentExtensionCount).to(equal(3))
            }
        }

        // MARK: - a SwarmPoller whose swarm's cursor is reset during a poll
        ///
        /// A reset asks the next poll of the swarm to fetch from the beginning - on promotion to admin, and on removal from a
        /// group. A poll already in flight finishes afterwards and would store the newest hash it received as the cursor,
        /// undoing the reset so the history is never fetched. Driven through a real group poll, with the reset performed by
        /// the production reset functions at the moment named in each case
        describe("a SwarmPoller whose swarm's cursor is reset during a poll") {
            // MARK: -- when nothing resets the cursor
            context("when nothing resets the cursor") {
                // MARK: ---- stores the newest hash it received as the cursor
                it("stores the newest hash it received as the cursor") {
                    try await fixture.stubCursorPoll(hashes: ["H1", "H2"], resetWhileRetrieving: nil)

                    _ = try await require { try await fixture.groupPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    await expect { try await fixture.cursor() }.to(equal("H2"))
                }
            }

            // MARK: -- when the cursor is reset while the retrieve is in flight
            context("when the cursor is reset while the retrieve is in flight") {
                // MARK: ---- leaves the cursor reset
                it("leaves the cursor reset") {
                    /// The promotion reset, which keeps the records and marks them invalid
                    try await fixture.storeCursor("H0")
                    try await fixture.stubCursorPoll(hashes: ["H1", "H2"]) { db in
                        try SnodeReceivedMessageInfo.invalidateCursor(
                            db,
                            swarmPublicKey: fixture.groupId.hexString,
                            namespace: .configGroupInfo,
                            using: fixture.dependencies
                        )
                    }

                    _ = try await require { try await fixture.groupPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    /// Premise: the reset ran, during the retrieve
                    expect(fixture.resetRan).to(beTrue())
                    await expect { try await fixture.cursor() }.to(beNil())
                }
            }

            // MARK: -- when the cursor was already empty and is reset while the retrieve is in flight
            context("when the cursor was already empty and is reset while the retrieve is in flight") {
                // MARK: ---- leaves the cursor reset
                it("leaves the cursor reset") {
                    /// The cursor reads the same before and after this reset, so a check comparing cursor values passes it and
                    /// the poll stores its hash
                    try await fixture.stubCursorPoll(hashes: ["H1", "H2"]) { db in
                        try SnodeReceivedMessageInfo.deleteCursor(
                            db,
                            swarmPublicKey: fixture.groupId.hexString,
                            using: fixture.dependencies
                        )
                    }

                    _ = try await require { try await fixture.groupPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    expect(fixture.resetRan).to(beTrue())
                    await expect { try await fixture.cursor() }.to(beNil())
                }
            }

            // MARK: -- when the cursor is reset inside the poll's own write, after its cursor check and before it stores a hash
            context("when the cursor is reset inside the poll's own write, after its cursor check and before it stores a hash") {
                // MARK: ---- leaves the cursor reset
                it("leaves the cursor reset") {
                    /// The last point a reset can land before the poll's cursor write: inside the same write transaction, after
                    /// the poll's check that its cursors still match what it sent, and before it stores a hash. The check at
                    /// the start of the write passes here - the cursor is still `H0` - so only a check made at the write
                    /// itself can see the reset.
                    ///
                    /// The promotion reset on the messages namespace, from the message decode that precedes the cursor write
                    try await fixture.storeCursor("H0", namespace: .groupMessages)
                    try await fixture.stubCursorPoll(namespace: .groupMessages, hashes: ["H1", "H2"], resetWhileRetrieving: nil)
                    try await fixture.resetInsideTheWriteBeforeFirstCursorWrite { db in
                        try SnodeReceivedMessageInfo.invalidateCursor(
                            db,
                            swarmPublicKey: fixture.groupId.hexString,
                            namespace: .groupMessages,
                            using: fixture.dependencies
                        )
                    }

                    _ = try await require {
                        try await fixture.groupPoller(namespace: .groupMessages).poll(forceSynchronousProcessing: false)
                    }.toNot(throwError())

                    expect(fixture.resetRan).to(beTrue())
                    await expect { try await fixture.cursor(namespace: .groupMessages) }.to(beNil())
                }
            }
        }

        // MARK: - a SwarmPoller whose retrieve returns messages it cannot decode
        ///
        /// The node returns the oldest messages after the cursor, up to a size cap. If the cursor stops short of messages that
        /// fail to decode, every poll gets them back and nothing newer arrives from that node until they expire
        describe("a SwarmPoller whose retrieve returns messages it cannot decode") {
            // MARK: -- when undecodable messages are followed by valid ones
            context("when undecodable messages are followed by valid ones") {
                // MARK: ---- moves the cursor to the last hash and asks for messages after it
                it("moves the cursor to the last hash and asks for messages after it") {
                    try await fixture.stubDecodes([false, false, false, true, true])
                    try await fixture.stubCursorPoll(
                        namespace: .groupMessages,
                        hashes: ["U1", "U2", "U3", "V1", "V2"],
                        resetWhileRetrieving: nil
                    )
                    let poller: GroupPoller = fixture.groupPoller(namespace: .groupMessages)

                    let result: PollResult<SwarmPoller.PollResponse> = try await require {
                        try await poller.poll(forceSynchronousProcessing: false)
                    }.toNot(throwError())
                    _ = try await require { try await poller.poll(forceSynchronousProcessing: false) }.toNot(throwError())

                    /// Premise: the first three failed to decode and the last two did not
                    expect(result.invalidMessageCount).to(equal(3))
                    expect(result.response.count).to(equal(2))
                    await expect { try await fixture.cursor(namespace: .groupMessages) }.to(equal("V2"))
                    expect(fixture.sentRetrieveCursors).to(equal(["", "V2"]))
                }
            }

            // MARK: -- when valid messages are followed by undecodable ones
            context("when valid messages are followed by undecodable ones") {
                // MARK: ---- moves the cursor to the last hash and asks for messages after it
                it("moves the cursor to the last hash and asks for messages after it") {
                    try await fixture.stubDecodes([true, true, false, false, false])
                    try await fixture.stubCursorPoll(
                        namespace: .groupMessages,
                        hashes: ["V1", "V2", "U1", "U2", "U3"],
                        resetWhileRetrieving: nil
                    )
                    let poller: GroupPoller = fixture.groupPoller(namespace: .groupMessages)

                    let result: PollResult<SwarmPoller.PollResponse> = try await require {
                        try await poller.poll(forceSynchronousProcessing: false)
                    }.toNot(throwError())
                    _ = try await require { try await poller.poll(forceSynchronousProcessing: false) }.toNot(throwError())

                    expect(result.invalidMessageCount).to(equal(3))
                    expect(result.response.count).to(equal(2))
                    await expect { try await fixture.cursor(namespace: .groupMessages) }.to(equal("U3"))
                    expect(fixture.sentRetrieveCursors).to(equal(["", "U3"]))
                }
            }

            // MARK: -- when every message is undecodable
            context("when every message is undecodable") {
                // MARK: ---- moves the cursor to the last hash and asks for messages after it
                it("moves the cursor to the last hash and asks for messages after it") {
                    try await fixture.storeCursor("H0", namespace: .groupMessages)
                    try await fixture.stubCursorPoll(
                        namespace: .groupMessages,
                        hashes: ["U1", "U2", "U3"],
                        resetWhileRetrieving: nil
                    )
                    let poller: GroupPoller = fixture.groupPoller(namespace: .groupMessages)

                    let result: PollResult<SwarmPoller.PollResponse> = try await require {
                        try await poller.poll(forceSynchronousProcessing: false)
                    }.toNot(throwError())
                    _ = try await require { try await poller.poll(forceSynchronousProcessing: false) }.toNot(throwError())

                    expect(result.invalidMessageCount).to(equal(3))
                    expect(result.response).to(beEmpty())
                    await expect { try await fixture.cursor(namespace: .groupMessages) }.to(equal("U3"))
                    expect(fixture.sentRetrieveCursors).to(equal(["H0", "U3"]))
                }
            }
        }

        // MARK: - a group poll fetching a kick while the current user holds no group keys
        describe("a group poll fetching a kick while the current user holds no group keys") {
            beforeEach {
                try await fixture.stubKickPoll()
            }

            // MARK: -- when a config namespace fails for a reason other than a refused signature
            context("when a config namespace fails for a reason other than a refused signature") {
                beforeEach {
                    fixture.configCodes = [200, 500, 200]
                }

                // MARK: ---- does not move the cursor past the kick
                it("does not move the cursor past the kick") {
                    let result = try await require { try await fixture.kickPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    expect(result.response).to(beEmpty())
                    await expect { try await fixture.cursor(namespace: .revokedRetrievableGroupMessages) }.to(beNil())
                }

                // MARK: ---- lets the next poll decide
                it("lets the next poll decide") {
                    _ = try await require { try await fixture.kickPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())
                    fixture.configCodes = [200, 200, 200]

                    let result = try await require { try await fixture.kickPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    expect(result.response.map { $0.groupAccess }).to(equal([.granted]))
                    await expect { try await fixture.cursor(namespace: .revokedRetrievableGroupMessages) }.to(equal("K1"))
                }
            }

            // MARK: -- when a config namespace refuses the signature
            context("when a config namespace refuses the signature") {
                // MARK: ---- passes the kick on as revoked
                it("passes the kick on as revoked") {
                    fixture.configCodes = [200, 401, 500]

                    let result = try await require { try await fixture.kickPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    expect(result.response.map { $0.groupAccess }).to(equal([.revoked]))
                    await expect { try await fixture.cursor(namespace: .revokedRetrievableGroupMessages) }.to(equal("K1"))
                }
            }

            // MARK: -- when every config namespace succeeds
            context("when every config namespace succeeds") {
                // MARK: ---- does not move the cursor past a recent kick
                it("does not move the cursor past a recent kick") {
                    fixture.configCodes = [200, 200, 200]
                    fixture.kickTimestampMs = (await fixture.dependencies.networkOffsetTimestampMs() - 60_000)

                    let result = try await require { try await fixture.kickPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    expect(result.response).to(beEmpty())
                    await expect { try await fixture.cursor(namespace: .revokedRetrievableGroupMessages) }.to(beNil())
                }

                // MARK: ---- passes an old kick on as granted
                it("passes an old kick on as granted") {
                    fixture.configCodes = [200, 200, 200]

                    let result = try await require { try await fixture.kickPoller.poll(forceSynchronousProcessing: false) }
                        .toNot(throwError())

                    expect(result.response.map { $0.groupAccess }).to(equal([.granted]))
                }
            }
        }

        // MARK: - a SwarmPoller handling a config namespace synchronously
        describe("a SwarmPoller handling a config namespace synchronously") {
            // MARK: -- when the merge throws
            context("when the merge throws") {
                // MARK: ---- moves the cursor to the last hash and hands the messages to a config job
                it("moves the cursor to the last hash and hands the messages to a config job") {
                    try await fixture.stubJobRunnerAdds()
                    try await fixture.storeCursor("H0", namespace: .configGroupKeys)

                    _ = try await fixture.processSnodeResponse(namespace: .configGroupKeys, hashes: ["K1", "K2"])

                    await expect { try await fixture.cursor(namespace: .configGroupKeys) }.to(equal("K2"))
                    expect(fixture.addedJobs.map { $0.variant }).to(equal([.configMessageReceive]))
                    expect(fixture.addedJobs.first?.threadId).to(equal(fixture.groupId.hexString))
                    expect(fixture.addedConfigJobHashes).to(equal(["K1", "K2"]))
                }
            }

            // MARK: -- when the merge succeeds
            context("when the merge succeeds") {
                // MARK: ---- moves the cursor to the last hash without adding a job
                it("moves the cursor to the last hash without adding a job") {
                    try await fixture.stubJobRunnerAdds()
                    try await fixture.mockLibSessionCache
                        .when { try $0.handleConfigMessages(.any, swarmPublicKey: .any, messages: .any) }
                        .thenReturn(true)
                    try await fixture.storeCursor("H0", namespace: .configGroupKeys)

                    _ = try await fixture.processSnodeResponse(namespace: .configGroupKeys, hashes: ["K1", "K2"])

                    await expect { try await fixture.cursor(namespace: .configGroupKeys) }.to(equal("K2"))
                    expect(fixture.addedJobs).to(beEmpty())
                }
            }
        }

        // MARK: - a LibSessionMessage
        describe("a LibSessionMessage") {
            // MARK: -- reads a missing group access as unknown
            it("reads a missing group access as unknown") {
                /// A receive job saved before the group access was stored has no value for it
                let message: LibSessionMessage = LibSessionMessage(ciphertext: Data([1, 2, 3]))
                message.groupAccess = .revoked
                var json: [String: Any] = try JSONSerialization
                    .jsonObject(with: try JSONEncoder().encode(message)) as! [String: Any]
                json["groupAccess"] = nil

                let decoded: LibSessionMessage = try JSONDecoder().decode(
                    LibSessionMessage.self,
                    from: try JSONSerialization.data(withJSONObject: json)
                )

                expect(decoded.groupAccess).to(equal(.unknown))
            }

            // MARK: -- keeps its group access through encoding
            it("keeps its group access through encoding") {
                let message: LibSessionMessage = LibSessionMessage(ciphertext: Data([1, 2, 3]))
                message.groupAccess = .revoked

                let decoded: LibSessionMessage = try JSONDecoder().decode(
                    LibSessionMessage.self,
                    from: try JSONEncoder().encode(message)
                )

                expect(decoded.groupAccess).to(equal(.revoked))
            }
        }

        // MARK: - a group's access shown by a poll
        describe("a group's access shown by a poll") {
            // MARK: -- is revoked when any config namespace refuses the signature
            it("is revoked when any config namespace refuses the signature") {
                expect(LibSessionMessage.GroupAccess(configResponses: [configResponse(200), configResponse(401), configResponse(500)]))
                    .to(equal(.revoked))
            }

            // MARK: -- is granted when every config namespace succeeds
            it("is granted when every config namespace succeeds") {
                expect(LibSessionMessage.GroupAccess(configResponses: [configResponse(200), configResponse(200), configResponse(200)]))
                    .to(equal(.granted))
            }

            // MARK: -- is unknown when a config namespace fails for another reason
            it("is unknown when a config namespace fails for another reason") {
                expect(LibSessionMessage.GroupAccess(configResponses: [configResponse(200), configResponse(500), configResponse(200)]))
                    .to(equal(.unknown))
            }

            // MARK: -- is unknown when a config namespace has no response
            it("is unknown when a config namespace has no response") {
                expect(LibSessionMessage.GroupAccess(configResponses: [configResponse(200), nil, configResponse(200)]))
                    .to(equal(.unknown))
            }

            // MARK: -- is unknown when a successful response has no messages
            it("is unknown when a successful response has no messages") {
                expect(LibSessionMessage.GroupAccess(configResponses: [configResponse(200), configResponse(200, hasBody: false)]))
                    .to(equal(.unknown))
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
    let otherGroupId: SessionId = SessionId(
        .group,
        hex: "03aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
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
    private(set) var recoveryStore: ConfigRecovery.Store = ConfigRecovery.Store()

    /// Replace the recovery store with an empty one, as a relaunch does, keeping the database
    func relaunch() {
        recoveryStore = ConfigRecovery.Store()
        dependencies.set(singleton: .configRecovery, to: recoveryStore)
    }

    func savedUserConfigRefetch() async throws -> ConfigRecovery.SavedConfigRefetch? {
        return try await mockStorage.read { [userSwarm] db in
            ConfigRecovery.savedConfigRefetch(db, swarmPublicKey: userSwarm)
        }
    }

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

    // MARK: - Config TTL refresh

    var extensionResponseCode: Int = 200
    var extensionResponseBody: String = #"{"swarm":{},"hf":[2,11],"t":1234567890000}"#
    var failWholeRequest: Bool = false
    @ThreadSafeObject private var sentBatchBodies: [Data] = []

    var sentPollCount: Int { sentBatchBodies.count }
    var sentExtensionCount: Int {
        sentBatchBodies.filter { body in
            guard
                let json: [String: Any] = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                let requests: [[String: Any]] = json["requests"] as? [[String: Any]]
            else { return false }

            return requests.contains { ($0["method"] as? String) == Network.StorageServer.Endpoint.expire.path }
        }.count
    }

    func advanceTime(by interval: TimeInterval) {
        dependencies.dateNow = dependencies.dateNow.addingTimeInterval(interval)
    }

    func poll(swarm: SessionId) async throws {
        _ = try await Network.StorageServer.poll(
            namespaces: [.configUserProfile],
            lastHashes: [:],
            refreshingConfigHashes: ["TestConfigHash1", "TestConfigHash2"],
            updateExpiryDates: { _, _ in },
            from: snode,
            authMethod: SignedAuthenticationMethod(info: .standard(sessionId: swarm, ed25519PublicKey: [1, 2, 3])),
            using: dependencies
        )
    }

    func stubPollResponses() async throws {
        try await mockNetwork.defaultInitialSetup(using: dependencies)
        await mockNetwork.removeRequestMocks()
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
            .thenReturn { [weak self] args -> (info: ResponseInfoType, value: Data?) in
                guard let self, let body: Data = args[2] as? Data else {
                    return (MockResponseInfo.mock, nil)
                }

                self._sentBatchBodies.performUpdate { $0 + [body] }

                if self.failWholeRequest {
                    return (MockResponseInfo(requestData: .mock, code: 502, headers: [:]), nil)
                }

                let getMessagesResponse: String = #"{"code":200,"body":{"messages":[],"more":false,"hf":[2,11],"t":1234567890000}}"#
                let includesExtension: Bool = String(data: body, encoding: .utf8)?
                    .contains(#""method":"\#(Network.StorageServer.Endpoint.expire.path)""#) == true
                let subResponses: [String] = (includesExtension ?
                    [#"{"code":\#(self.extensionResponseCode),"body":\#(self.extensionResponseBody)}"#, getMessagesResponse] :
                    [getMessagesResponse]
                )

                return (MockResponseInfo.mock, "[\(subResponses.joined(separator: ","))]".data(using: .utf8))
            }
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
    func stubPoll(
        namespacesAnswer: NamespacesAnswer,
        expireMissing: Set<String> = [],
        whileRetrieving: ((ObservingDatabase) throws -> Void)? = nil
    ) async throws {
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
                        case 1: return failedRetrieve        /// .configUserProfile - kept in the response without data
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
            zip(namespaces, bodies).map { _, body in body },
            whileRetrieving: whileRetrieving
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
        return "{\"code\":200,\"headers\":{},\"body\":\(retrieveJSON(messages: messages))}".data(using: .utf8)!
    }

    /// The body of a storage server retrieve response carrying the given messages, which a lone retrieve gets as its whole
    /// response
    static func retrieveJSON(messages: [(hash: String, data: Data)]) -> String {
        let items: String = messages
            .map { message in
                [
                    "{\"data\":\"\(message.data.base64EncodedString())\",\"expiration\":9999999999999,",
                    "\"hash\":\"\(message.hash)\",\"timestamp\":1234567890}"
                ].joined()
            }
            .joined(separator: ",")

        return "{\"messages\":[\(items)],\"more\":false,\"hf\":[2,11],\"t\":0}"
    }

    /// Answer every request the poll sends with a batch of these retrieve sub-responses, in order
    ///
    /// A recovery `sequence` gets the same answer, which it can't read as a landed store - but its stores are counted as they
    /// go out, so a test can see that recovery reached the swarm
    /// `whileRetrieving` runs in its own write transaction while the request is in flight, after the poll has read its cursors
    func stubSend(_ bodies: [Data], whileRetrieving: ((ObservingDatabase) throws -> Void)? = nil) async throws {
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
            .then { [storesSent, sentBodies, mockStorage, dependencies] args in
                if let whileRetrieving = whileRetrieving {
                    try? mockStorage.syncState.testDbWriter?.write { db in
                        try whileRetrieving(ObservingDatabase.create(db, using: dependencies))
                    }
                }

                let body: String = ((args[2] as? Data).map { String(decoding: $0, as: UTF8.self) } ?? "")
                let stores: Int = (body.components(separatedBy: "\"method\":\"store\"").count - 1)
                (0..<stores).forEach { _ in storesSent.increment() }
                sentBodies.append(body)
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

    /// What a real merge reported, one entry per call
    final class RealMerge: @unchecked Sendable {
        var results: [Bool] = []
        var error: Error?
    }

    /// Stub a poll whose contacts retrieve carries one message a real contacts config can merge and one it can't, and route
    /// the merge through that real config
    ///
    /// Both configs are built from the user's own key, so the good message decrypts and merges; the other is not a config
    /// message at all, which `merge` skips rather than throws on
    func stubLossyContactsPoll() async throws -> RealMerge {
        var userEdSecretKey: [UInt8] = Array(Data(hex: TestConstants.edSecretKey))
        var error: [CChar] = [CChar](repeating: 0, count: 256)
        var sourceConf: UnsafeMutablePointer<config_object>?
        var deviceConf: UnsafeMutablePointer<config_object>?
        _ = contacts_init(&sourceConf, &userEdSecretKey, nil, 0, &error)
        _ = contacts_init(&deviceConf, &userEdSecretKey, nil, 0, &error)

        guard
            let sourceConf: UnsafeMutablePointer<config_object> = sourceConf,
            let deviceConf: UnsafeMutablePointer<config_object> = deviceConf
        else { throw LibSessionError.unableToCreateConfigObject("contacts") }

        var cSessionId: [CChar] = "05\(TestConstants.serverPublicKey)".cString(using: .utf8)!
        var contact: contacts_contact = contacts_contact()

        guard contacts_get_or_construct(sourceConf, &contact, &cSessionId) else {
            throw LibSessionError.getOrConstructFailedUnexpectedly
        }

        contact.set(\.name, to: "Contact")
        contacts_set(sourceConf, &contact)

        let source: LibSession.Config = .contacts(sourceConf)

        guard let good: Data = try source.push(variant: .contacts)?.pushData.first?.data.first else {
            throw LibSessionError.unableToCreateConfigObject("contacts")
        }

        let realCache: LibSession.Cache = LibSession.Cache(userSessionId: userSessionId, using: dependencies)
        realCache.setConfig(for: .contacts, sessionId: userSessionId, to: .contacts(deviceConf))

        try await stubPollDependencies()
        try await stubSend(
            CurrentUserPoller.namespaces.map { namespace in
                guard namespace == .configContacts else {
                    return SwarmPollerTestFixture.retrieveBody(messages: [])
                }

                return SwarmPollerTestFixture.retrieveBody(
                    messages: [(hash: "CONFIG-HASH-GOOD", data: good), (hash: "CONFIG-HASH-BAD", data: Data("TestConfig".utf8))]
                )
            }
        )

        /// A real merge persists the dump, which also replicates it to the notification extension
        try await mockExtensionHelper
            .when { $0.replicate(dump: .any, replaceExisting: .any) }
            .thenReturn(())

        let merge: RealMerge = RealMerge()
        try await mockLibSessionCache
            .when { try $0.handleConfigMessages(.any, swarmPublicKey: .any, messages: .any) }
            .thenReturn { args in
                guard
                    let db: ObservingDatabase = args[0] as? ObservingDatabase,
                    let swarmPublicKey: String = args[1] as? String,
                    let messages: [ConfigMessageReceiveJob.Details.MessageInfo] = args[2] as? [ConfigMessageReceiveJob.Details.MessageInfo]
                else { return true }

                do {
                    let result: Bool = try realCache.handleConfigMessages(db, swarmPublicKey: swarmPublicKey, messages: messages)
                    merge.results.append(result)
                    return result
                }
                catch {
                    merge.error = error
                    return true
                }
            }

        return merge
    }

    /// Everything a real `poll()` needs other than the network's answer
    ///
    /// No config hashes are held, so no `expire` sub-request is built - these tests are about the "is our state level with
    /// the swarm" decision, which is made from the retrieve responses alone
    /// A group poll asks the cache whether the group's keys need a rekey. A mock cache holds no keys config, so it never does
    func stubNoGroupKeysConfig() async throws {
        try await mockLibSessionCache.when { $0.config(for: .groupKeys, sessionId: .any) }.thenReturn(nil)
    }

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
        try await stubNoGroupKeysConfig()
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
    lazy var everyNamespaceGroupPoller: GroupPoller = GroupPoller(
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

    /// The backfill's per-node keys reads in the most recent stubbed poll
    let backfillReads: Counter = Counter()

    /// Store sub-requests the recovery round sent, across every poll in the test
    let storesSent: Counter = Counter()

    /// Every request body `stubSend` answered, in order
    let sentBodies: BodyLog = BodyLog()

    /// Group polls that carried an `expire`, across every poll in the test
    let expiresSent: Counter = Counter()

    /// Store `groupId`'s thread and `ClosedGroup` row, with the expired flag as given
    func insertGroup(expired: Bool) async throws {
        try await mockStorage.write { [groupId, dependencies] db in
            _ = try SessionThread.upsert(
                db,
                id: groupId.hexString,
                variant: .group,
                values: SessionThread.TargetValues(creationDateTimestamp: .setTo(0), shouldBeVisible: .useExisting),
                using: dependencies
            )
            try ClosedGroup(
                threadId: groupId.hexString,
                name: "TestGroup",
                formationTimestamp: 0,
                shouldPoll: true,
                invited: false,
                expired: expired
            ).upsert(db)
        }
    }

    /// `groupId`'s expired flag as stored
    func groupExpiredFlag() async throws -> Bool? {
        return try await mockStorage.read { [groupId] db in
            try ClosedGroup
                .filter(id: groupId.hexString)
                .select(.expired)
                .asRequest(of: Bool.self)
                .fetchOne(db)
        }
    }

    /// How many cursor records exist for `groupId`'s keys namespace
    func keysCursorRecords() async throws -> Int {
        return try await mockStorage.read { [groupId] db in
            try SnodeReceivedMessageInfo
                .filter(SnodeReceivedMessageInfo.Columns.swarmPublicKey == groupId.hexString)
                .filter(SnodeReceivedMessageInfo.Columns.namespace == Network.StorageServer.Namespace.configGroupKeys.rawValue)
                .fetchCount(db)
        }
    }

    /// A force-rekey store that never grants a rekey, so the rekey entry can run and never act
    actor InertRekeyStore: ConfigForceRekeyStoreType {
        func beginRekey(swarmPublicKey: String, now: Date, interval: TimeInterval) -> Bool { false }
    }

    /// An inspection offering the group's retained bytes for `missing` keys hashes
    static func keysInspection(missing: Set<String>) -> LibSession.ConfigRecoveryInspection {
        return LibSession.ConfigRecoveryInspection(
            data: [
                LibSession.ConfigRecoveryData(
                    variant: .groupKeys,
                    missingHashes: missing,
                    allHashes: missing,
                    data: [Data([7])],
                    seqNo: 0,
                    obsoleteHashes: []
                )
            ]
        )
    }

    /// Appended to synchronously from inside the network stub, so what is read after the poll returns is final
    final class BodyLog: @unchecked Sendable {
        private let lock: NSLock = NSLock()
        private var bodies: [String] = []

        var all: [String] { lock.withLock { bodies } }

        func append(_ body: String) { lock.withLock { bodies.append(body) } }
    }

    /// Returns the cursor each retrieve in the last request `stubSend` answered sent, by namespace
    var lastPollCursors: [Network.StorageServer.Namespace: String?] {
        let retrieves = (sentBodies.all.last(where: { $0.contains("\"method\":\"retrieve\"") })
            .map { SwarmPollerTestFixture.retrieves(inBatchBody: $0) } ?? [])

        return retrieves.reduce(into: [:]) { result, retrieve in result[retrieve.namespace] = .some(retrieve.cursor) }
    }

    /// Store `hash` as the user swarm's cursor for `namespace` on the polled node
    /// Stored on every node of the swarm `MockNetwork.defaultInitialSetup` stubs, because a poll picks one of them at random
    /// and reads only that node's cursor
    func storeUserCursor(_ hash: String, namespace: Network.StorageServer.Namespace) async throws {
        let defaultSwarm: [LibSession.Snode] = [(10, 1), (20, 2), (30, 3)].map { httpsPort, quicPort in
            LibSession.Snode(
                ed25519PubkeyHex: TestConstants.edPublicKey,
                ip: "1.1.1.1",
                httpsPort: UInt16(httpsPort),
                quicPort: UInt16(quicPort),
                version: "2.11.0",
                swarmId: 1
            )
        }

        try await mockStorage.write { [userSwarm] db in
            try defaultSwarm.forEach { node in
                _ = try SnodeReceivedMessageInfo(
                    snode: node,
                    swarmPublicKey: userSwarm,
                    namespace: namespace,
                    hash: hash,
                    expirationDateMs: 9_999_999_999_999
                ).inserted(db)
            }
        }
    }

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
    /// network's strike-filtered swarm leaves out the nodes at the indices in `struckOff`, as it does once a node collects
    /// strikes; the unfiltered one always has them all. `bytesHeld` answers each read of the retained keys bytes in turn
    /// (1-based)
    ///
    /// A poll inside the TTL cooldown sends no `expire`, and is answered without one, as the server would. `extendFails`
    /// answers the `expire` with a 500 instead, which leaves the poll without a detection and doesn't start the cooldown
    ///
    /// The app is in the foreground unless `foreground` says otherwise, because the backfill and the rekey act only there -
    /// a background poll runs detection and nothing else
    func stubGroupPollWithKeysExpired(
        answers: [KeysReadAnswer],
        struckOff: Set<Int> = [],
        failedNamespace: Network.StorageServer.Namespace? = nil,
        extendFails: Bool = false,
        bytesHeld: @escaping (Int) -> Set<String> = { _ in [] },
        keys: Set<String> = ["K1"],
        present: Set<String> = ["I1"],
        isAdmin: Bool = true,
        foreground: Bool = true,
        inspection: LibSession.ConfigRecoveryInspection = LibSession.ConfigRecoveryInspection()
    ) async throws {
        try await stubPollDependencies()
        backfillReads.reset()

        if foreground {
            try await mockAppContext.when { $0.reportedApplicationState }.thenReturn(UIApplication.State.active)
        }

        try await mockLibSessionCache
            .when { $0.configRecoveryData(swarmPublicKey: .any, missingHashes: .any) }
            .thenReturn(inspection)

        let nodes: [LibSession.Snode] = answers.indices.map { SwarmPollerTestFixture.groupNode($0) }

        /// One stub that reads the flag it was given - a stub per value of a `Bool` argument cannot be told apart from the
        /// mock's `Bool` wildcard, so whichever registered last would answer both
        let unfiltered: Set<LibSession.Snode> = Set(nodes)
        let strikeFiltered: Set<LibSession.Snode> = Set(
            nodes.enumerated().filter { !struckOff.contains($0.offset) }.map { $0.element }
        )
        try await mockNetwork
            .when { try await $0.getSwarm(for: .any, ignoreStrikeCount: .any) }
            .thenReturn { args in ((args[1] as? Bool) == true ? unfiltered : strikeFiltered) }
        try await mockLibSessionCache
            .when { $0.activeHashesByVariant(for: .any) }
            .thenReturn([.groupKeys: keys, .groupInfo: ["I1"]])
        try await mockLibSessionCache
            .when { $0.activeHashes(for: .any) }
            .thenReturn(Array(keys) + ["I1"])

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
        try await mockLibSessionCache.when { $0.isAdmin(groupSessionId: .any) }.thenReturn(isAdmin)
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
        let retrieves: [(endpoint: Network.StorageServer.Endpoint, data: Data)] = GroupPoller
            .namespaces(swarmPublicKey: groupId.hexString)
            .map { namespace in
                (
                    endpoint: Network.StorageServer.Endpoint.getMessages,
                    data: (namespace == failedNamespace ? failedRetrieve : emptyRetrieve)
                )
            }
        let pollResponse: (ResponseInfoType, Data?) = MockNetwork.storageServerBatchResponseData(
            with: [(endpoint: .expire, data: (extendFails ? failedRetrieve : expireBody(unchanged: present)))] + retrieves
        )
        let pollResponseWithoutExtend: (ResponseInfoType, Data?) = MockNetwork.storageServerBatchResponseData(with: retrieves)

        /// A lone retrieve rather than a batch, so each gets the bare response body
        let keysReadResponses: [String: (ResponseInfoType, Data?)] = zip(nodes, answers)
            .reduce(into: [:]) { result, next in
                let messages: [(hash: String, data: Data)] = {
                    switch next.1 {
                        case .has(let messages): return messages
                        case .empty, .timesOut: return []
                    }
                }()
                result[next.0.ed25519PubkeyHex] = MockNetwork.response(
                    data: SwarmPollerTestFixture.retrieveJSON(messages: messages).data(using: .utf8)!
                )
            }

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
            .thenReturn { [backfillReads, storesSent, expiresSent] args in
                switch (args[0] as? Network.StorageServer.Endpoint, args[1] as? Network.Destination) {
                    case (.getMessages, .snode(let node, _)):
                        backfillReads.increment()
                        return (keysReadResponses[node.ed25519PubkeyHex] ?? pollResponse)

                    case (.sequence, _):
                        let body: String = ((args[2] as? Data).map { String(decoding: $0, as: UTF8.self) } ?? "")
                        let stores: Int = (body.components(separatedBy: "\"method\":\"store\"").count - 1)
                        (0..<stores).forEach { _ in storesSent.increment() }

                        /// Every store lands
                        let landed: String = Array(
                            repeating: "{\"code\":200,\"body\":{\"hash\":\"H\",\"swarm\":{},\"hf\":[19,3],\"t\":1}}",
                            count: stores
                        ).joined(separator: ",")
                        return MockNetwork.response(data: "{\"results\":[\(landed)]}".data(using: .utf8)!)

                    default:
                        let body: String = ((args[2] as? Data).map { String(decoding: $0, as: UTF8.self) } ?? "")

                        guard body.contains("\"method\":\"expire\"") else { return pollResponseWithoutExtend }

                        expiresSent.increment()
                        return pollResponse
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

    /// Returns the admin's view of `groupId`, with this device and `otherMemberId` as members and no keys yet
    func adminGroupState() throws -> [ConfigDump.Variant: LibSession.Config] {
        let adminState: [ConfigDump.Variant: LibSession.Config] = try LibSession.createGroupState(
            groupSessionId: groupId,
            userED25519SecretKey: Array(Data(hex: TestConstants.edSecretKey)),
            groupIdentityPrivateKey: Data(hex: SwarmPollerTestFixture.groupSecretKey)
        )

        guard case .groupKeys(_, _, let adminMembersConf) = adminState[.groupKeys] else {
            throw LibSessionError.unableToCreateConfigObject(groupId.hexString)
        }

        for (memberId, isAdmin) in [(userSessionId.hexString, true), (SwarmPollerTestFixture.otherMemberId, false)] {
            var member: config_group_member = config_group_member()
            member.set(\.session_id, to: memberId)
            member.set(\.admin, to: isAdmin)
            groups_members_set(adminMembersConf, &member)
            try LibSessionError.throwIfNeeded(adminMembersConf)
        }

        return adminState
    }

    /// Returns a member's view of `groupId` on this device, which holds no group secret and no keys yet
    func memberGroupState() throws -> [ConfigDump.Variant: LibSession.Config] {
        return try LibSession.createGroupState(
            groupSessionId: groupId,
            userED25519SecretKey: Array(Data(hex: TestConstants.edSecretKey)),
            groupIdentityPrivateKey: nil
        )
    }

    /// Rekeys the group from the admin's view, and loads the rekey back into that view under `hash`
    ///
    /// Every device in the group loads a rekey from the swarm, the admin included. Until the admin loads its own push back,
    /// the key is only pending, so nothing can be encrypted with it or supplemented
    func rekey(_ adminState: [ConfigDump.Variant: LibSession.Config], hash: String) throws -> Data {
        guard case .groupKeys(let keysConf, let infoConf, let membersConf) = adminState[.groupKeys] else {
            throw LibSessionError.unableToCreateConfigObject(groupId.hexString)
        }

        var rekeyPtr: UnsafePointer<UInt8>? = nil
        var rekeyLen: Int = 0

        guard
            groups_keys_rekey(keysConf, infoConf, membersConf, &rekeyPtr, &rekeyLen),
            let rekeyPtr: UnsafePointer<UInt8> = rekeyPtr
        else { throw LibSessionError.failedToRekeyGroup }

        let rekeyMessage: Data = Data(bytes: rekeyPtr, count: rekeyLen)
        try loadKeysMessage(rekeyMessage, hash: hash, into: adminState)

        return rekeyMessage
    }

    /// Loads a keys message into a view of `groupId` directly, without a poll
    func loadKeysMessage(_ message: Data, hash: String, into state: [ConfigDump.Variant: LibSession.Config]) throws {
        guard case .groupKeys(let keysConf, let infoConf, let membersConf) = state[.groupKeys] else {
            throw LibSessionError.unableToCreateConfigObject(groupId.hexString)
        }

        var bytes: [UInt8] = Array(message)
        var cHash: [CChar] = hash.cString(using: .utf8)!
        _ = groups_keys_load_message(keysConf, &cHash, &bytes, bytes.count, 1234567890, infoConf, membersConf)
        try LibSessionError.throwIfNeeded(keysConf)
    }

    /// Returns a cache holding `state` for `groupId`. The cache registers all three variants from one state, the way the app
    /// registers a group, which is also what frees the shared info and members pointers exactly once
    func realGroupCache(_ state: [ConfigDump.Variant: LibSession.Config]) -> LibSession.Cache {
        let realCache: LibSession.Cache = LibSession.Cache(userSessionId: userSessionId, using: dependencies)
        [ConfigDump.Variant.groupKeys, .groupInfo, .groupMembers].forEach { variant in
            state[variant].map { realCache.setConfig(for: variant, sessionId: groupId, to: $0) }
        }

        return realCache
    }

    /// Gives the user's own group list in `cache` an entry for `groupId`, holding `groupSecretKey` when one is given
    ///
    /// The entry is where a request that names no auth of its own takes the group's auth from, and where applying an info
    /// change records the group's new name.
    func registerUserGroup(in cache: LibSession.Cache, groupSecretKey: Data? = nil) throws {
        var userEdSecretKey: [UInt8] = Array(Data(hex: TestConstants.edSecretKey))
        var userGroupsConf: UnsafeMutablePointer<config_object>?
        _ = user_groups_init(&userGroupsConf, &userEdSecretKey, nil, 0, nil)

        guard let userGroupsConf: UnsafeMutablePointer<config_object> = userGroupsConf else {
            throw LibSessionError.unableToCreateConfigObject("userGroups")
        }

        var userGroup: ugroups_group_info = ugroups_group_info()
        var cGroupId: [CChar] = groupId.hexString.cString(using: .utf8)!
        _ = user_groups_get_or_construct_group(userGroupsConf, &userGroup, &cGroupId)

        if let groupSecretKey: Data = groupSecretKey {
            userGroup.set(\.secretkey, to: groupSecretKey)
            userGroup.have_secretkey = true
        }

        _ = user_groups_set_group(userGroupsConf, &userGroup)
        cache.setConfig(for: .userGroups, sessionId: userSessionId, to: .userGroups(userGroupsConf))
    }

    /// This holds what a test needs about a group poll set up by `stubPollWithRejectedKeysMessage`, whose keys response holds a
    /// message libSession rejects
    final class RejectedKeysPoll: @unchecked Sendable {
        let cache: LibSession.Cache
        let deviceState: [ConfigDump.Variant: LibSession.Config]
        let laterRekey: Data
        let poller: GroupPoller
        let rejectedMessage: Data
        let earlierRekey: Data
        let infoMessage: Data
        let membersMessage: Data
        var queuedJobs: [Job] = []

        init(
            cache: LibSession.Cache,
            deviceState: [ConfigDump.Variant: LibSession.Config],
            poller: GroupPoller,
            earlierRekey: Data,
            rejectedMessage: Data,
            laterRekey: Data,
            infoMessage: Data,
            membersMessage: Data
        ) {
            self.cache = cache
            self.deviceState = deviceState
            self.poller = poller
            self.earlierRekey = earlierRekey
            self.rejectedMessage = rejectedMessage
            self.laterRekey = laterRekey
            self.infoMessage = infoMessage
            self.membersMessage = membersMessage
        }

        /// Returns how many keys this device holds
        var keyCount: Int {
            guard case .groupKeys(let keysConf, _, _) = deviceState[.groupKeys] else { return 0 }

            return Int(groups_keys_size(keysConf))
        }

        /// Returns the group name this device's info config holds
        var groupName: String? {
            guard case .groupInfo(let infoConf) = deviceState[.groupInfo] else { return nil }

            return groups_info_get_name(infoConf).map { String(cString: $0) }
        }

        /// Returns how many members this device's members config holds
        var memberCount: Int {
            guard case .groupMembers(let membersConf) = deviceState[.groupMembers] else { return 0 }

            return Int(groups_members_size(membersConf))
        }

        /// Returns the poll's retrieve responses, one for each namespace it asks for
        var retrieveBodies: [Data] {
            return [
                SwarmPollerTestFixture.retrieveBody(messages: [
                    (hash: "HASH-REKEY-1", data: earlierRekey),
                    (hash: "HASH-REJECTED", data: rejectedMessage),
                    (hash: "HASH-REKEY-2", data: laterRekey)
                ]),
                SwarmPollerTestFixture.retrieveBody(messages: [(hash: "HASH-INFO", data: infoMessage)]),
                SwarmPollerTestFixture.retrieveBody(messages: [(hash: "HASH-MEMBERS", data: membersMessage)])
            ]
        }
    }

    /// Stubs a poll of `groupId`'s keys, info and members namespaces by a member device that holds nothing yet, merged by a
    /// real cache
    ///
    /// The admin rekeys twice, and the keys response holds a copy of the first rekey with a byte after its dict, which
    /// libSession rejects, between the two. The info and members messages are encrypted with the second rekey's key, so this
    /// device can read them only if it loaded the rekey that follows the rejected message.
    ///
    /// The real cache replaces the mock one, so a rejected message reaches the poller exactly as it would in the app. Nothing
    /// may touch `mockLibSessionCache` after this, because doing so would put a mock back in its place.
    func stubPollWithRejectedKeysMessage() async throws -> RejectedKeysPoll {
        let adminState: [ConfigDump.Variant: LibSession.Config] = try adminGroupState()
        let earlierRekey: Data = try rekey(adminState, hash: "HASH-REKEY-1")
        let laterRekey: Data = try rekey(adminState, hash: "HASH-REKEY-2")

        guard
            case .groupInfo(let adminInfoConf) = adminState[.groupInfo],
            let adminMembers: LibSession.Config = adminState[.groupMembers]
        else { throw LibSessionError.unableToCreateConfigObject(groupId.hexString) }

        var cName: [CChar] = "Rejected Keys Group".cString(using: .utf8)!
        groups_info_set_name(adminInfoConf, &cName)
        try LibSessionError.throwIfNeeded(adminInfoConf)

        guard
            let infoMessage: Data = try LibSession.Config.groupInfo(adminInfoConf)
                .push(variant: .groupInfo)?
                .pushData.first?
                .data.first,
            let membersMessage: Data = try adminMembers.push(variant: .groupMembers)?.pushData.first?.data.first
        else { throw LibSessionError.unableToCreateConfigObject(groupId.hexString) }

        let deviceState: [ConfigDump.Variant: LibSession.Config] = try memberGroupState()
        let cache: LibSession.Cache = realGroupCache(deviceState)

        /// Applying an info change updates the group's entry in the user's own group list, so the device needs one
        try registerUserGroup(in: cache)

        let poll: RejectedKeysPoll = RejectedKeysPoll(
            cache: cache,
            deviceState: deviceState,
            poller: groupAdminPoller(namespaces: [.configGroupKeys, .configGroupInfo, .configGroupMembers]),
            earlierRekey: earlierRekey,
            rejectedMessage: earlierRekey + Data("e".utf8),
            laterRekey: laterRekey,
            infoMessage: infoMessage,
            membersMessage: membersMessage
        )

        try await insertGroup(expired: false)
        try await stubPollDependencies()
        try await stubSend(poll.retrieveBodies)

        /// A real merge persists the dump, which also replicates it to the notification extension
        try await mockExtensionHelper
            .when { $0.replicate(dump: .any, replaceExisting: .any) }
            .thenReturn(())

        /// The job runner keeps each job the poll queues, so that a test can run it the way the job runner would
        let jobRunner: MockJobRunner = MockJobRunner.create(using: dependencies)
        dependencies.set(singleton: .jobRunner, to: jobRunner)
        try await jobRunner
            .when { $0.add(.any, job: .any, initialDependencies: .any) }
            .thenReturn { [poll] args in
                guard let job: Job = args[1] as? Job else { return nil }

                poll.queuedJobs.append(job)
                return job
            }

        dependencies.set(cache: .libSession, to: poll.cache)

        return poll
    }

    /// Returns the messages the notification extension saved for this poll's group, in the form its import hands them to the
    /// poller
    func importedMessages(
        _ poll: RejectedKeysPoll
    ) -> [(namespace: Network.StorageServer.Namespace, messages: [Network.StorageServer.Message], lastHash: String?)] {
        func message(_ hash: String, _ data: Data, _ namespace: Network.StorageServer.Namespace) -> Network.StorageServer.Message {
            return Network.StorageServer.Message(
                snode: nil,
                publicKey: groupId.hexString,
                namespace: namespace,
                rawMessage: Network.StorageServer.GetMessagesResponse.RawMessage(
                    base64EncodedDataString: data.base64EncodedString(),
                    expirationMs: 9999999999999,
                    hash: hash,
                    timestampMs: 1234567890
                )
            )!
        }

        return [
            (
                namespace: .configGroupKeys,
                messages: [
                    message("HASH-REKEY-1", poll.earlierRekey, .configGroupKeys),
                    message("HASH-REJECTED", poll.rejectedMessage, .configGroupKeys),
                    message("HASH-REKEY-2", poll.laterRekey, .configGroupKeys)
                ],
                lastHash: nil
            ),
            (namespace: .configGroupInfo, messages: [message("HASH-INFO", poll.infoMessage, .configGroupInfo)], lastHash: nil),
            (
                namespace: .configGroupMembers,
                messages: [message("HASH-MEMBERS", poll.membersMessage, .configGroupMembers)],
                lastHash: nil
            )
        ]
    }

    /// Returns whether the stored keys dump for `groupId` holds the given message's bytes
    func storedKeysDumpContains(_ message: Data) async throws -> Bool {
        let dump: Data? = try await mockStorage.read { [groupId] db in
            try ConfigDump
                .filter(ConfigDump.Columns.publicKey == groupId.hexString)
                .filter(ConfigDump.Columns.variant == ConfigDump.Variant.groupKeys)
                .fetchOne(db)?
                .data
        }

        return (dump?.range(of: message) != nil)
    }

    /// Returns a poll of `groupId`'s `namespaces` that stores what it receives and signs with the group's own key
    func groupAdminPoller(namespaces: [Network.StorageServer.Namespace]) -> GroupPoller {
        return GroupPoller(
            pollerName: "TestGroupPoller",
            destination: .swarm(groupId.hexString),
            swarmDrainStrategy: .limitedReuse(count: 6),
            namespaces: namespaces,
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
    }

    /// This holds what a test needs about ordinary polls of `groupId`'s keys namespace set up by `stubForegroundKeysPolls`
    ///
    /// `swarm` is the keys namespace as the swarm holds it, and a test stores to it between polls. Each retrieve is answered
    /// from it the way the storage server answers, with the messages after the request's cursor, or with every message when
    /// the request sends no cursor.
    class KeysSwarmPoll: @unchecked Sendable {
        let cache: LibSession.Cache
        let deviceState: [ConfigDump.Variant: LibSession.Config]
        let poller: GroupPoller
        private let lock: NSLock = NSLock()
        private var _swarm: [(hash: String, data: Data)]
        private var _pollCursors: [String?] = []
        private var _backfillCursors: [String?] = []

        init(
            cache: LibSession.Cache,
            deviceState: [ConfigDump.Variant: LibSession.Config],
            poller: GroupPoller,
            swarm: [(hash: String, data: Data)]
        ) {
            self.cache = cache
            self.deviceState = deviceState
            self.poller = poller
            self._swarm = swarm
        }

        var swarm: [(hash: String, data: Data)] { lock.withLock { _swarm } }

        /// The cursor each poll's keys retrieve sent, in order, with `nil` for a retrieve that sent none
        var pollCursors: [String?] { lock.withLock { _pollCursors } }

        /// The cursor each of the backfill's reads sent, in order, with `nil` for a read that sent none
        var backfillCursors: [String?] { lock.withLock { _backfillCursors } }

        func store(hash: String, data: Data) { lock.withLock { _swarm.append((hash: hash, data: data)) } }

        /// Records a retrieve's cursor, and returns the messages the swarm answers it with
        func retrieve(cursor: String?, byBackfill: Bool) -> [(hash: String, data: Data)] {
            return lock.withLock {
                if byBackfill { _backfillCursors.append(cursor) }
                else { _pollCursors.append(cursor) }

                return KeysSwarmPoll.messages(in: _swarm, after: cursor)
            }
        }

        /// The members namespace as the swarm holds it, which only a poll that asks for that namespace reads
        var membersSwarm: [(hash: String, data: Data)] { lock.withLock { _membersSwarm } }

        func storeMembers(hash: String, data: Data) { lock.withLock { _membersSwarm.append((hash: hash, data: data)) } }

        /// Makes every later members retrieve fail, or answer again
        func setMembersRetrieveFails(_ fails: Bool) { lock.withLock { _membersRetrieveFails = fails } }

        /// Returns the members messages the swarm answers a retrieve with, or `nil` when the retrieve fails
        func retrieveMembers(cursor: String?) -> [(hash: String, data: Data)]? {
            return lock.withLock {
                guard !_membersRetrieveFails else { return nil }

                return KeysSwarmPoll.messages(in: _membersSwarm, after: cursor)
            }
        }

        private var _membersSwarm: [(hash: String, data: Data)] = []
        private var _membersRetrieveFails: Bool = false
        private var _queuedJobs: [Job] = []

        /// The jobs queued since the polls were stubbed, in order, when `recordQueuedJobs` replaced the job runner
        var queuedJobs: [Job] { lock.withLock { _queuedJobs } }

        func append(job: Job) { lock.withLock { _queuedJobs.append(job) } }

        /// Returns the keys message a rekey on this device left for the config push, or `nil` when no rekey is pending
        var pendingKeysMessage: Data? {
            guard case .groupKeys(let keysConf, _, _) = deviceState[.groupKeys] else { return nil }

            var pendingPtr: UnsafePointer<UInt8>? = nil
            var pendingLen: Int = 0

            guard
                groups_keys_pending_config(keysConf, &pendingPtr, &pendingLen),
                let pendingPtr: UnsafePointer<UInt8> = pendingPtr
            else { return nil }

            return Data(bytes: pendingPtr, count: pendingLen)
        }

        /// Returns the keys messages the config sync would push for `groupSwarm`
        func keysPush(groupSwarm: String) -> [Data] {
            return ((try? cache.pendingPushes(swarmPublicKey: groupSwarm))?.pushData ?? [])
                .filter { $0.variant == .groupKeys }
                .flatMap { $0.data }
        }

        /// Returns the generation libSession reports as current, which is a pending rekey's when that is newer than every key
        /// this device holds
        var currentGeneration: Int {
            guard case .groupKeys(let keysConf, _, _) = deviceState[.groupKeys] else { return Int.min }

            return Int(groups_keys_current_generation(keysConf))
        }

        /// Returns the messages after `cursor`, or every message when there is no cursor or the namespace doesn't hold it
        private static func messages(
            in namespace: [(hash: String, data: Data)],
            after cursor: String?
        ) -> [(hash: String, data: Data)] {
            guard let cursor: String = cursor, let index: Int = namespace.firstIndex(where: { $0.hash == cursor }) else {
                return namespace
            }

            return Array(namespace[(index + 1)...])
        }
    }

    /// Returns the namespace and cursor of each retrieve in a batch request's body, in the order the batch sends them
    static func retrieves(inBatchBody body: String) -> [(namespace: Network.StorageServer.Namespace, cursor: String?)] {
        guard
            let json: [String: Any] = (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any],
            let requests: [[String: Any]] = json["requests"] as? [[String: Any]]
        else { return [] }

        return requests.compactMap { request in
            guard
                request["method"] as? String == "retrieve",
                let params: [String: Any] = request["params"] as? [String: Any],
                let rawNamespace: Int = params["namespace"] as? Int,
                let namespace: Network.StorageServer.Namespace = Network.StorageServer.Namespace(rawValue: rawNamespace)
            else { return nil }

            /// A retrieve with no cursor sends an empty one
            let cursor: String? = (params["last_hash"] as? String).flatMap { $0.isEmpty ? nil : $0 }

            return (namespace: namespace, cursor: cursor)
        }
    }

    /// Returns the cursor a retrieve request's body sends, or `nil` when it sends none
    static func cursor(inRequestBody body: String) -> String? {
        guard
            let match: Range<String.Index> = body.range(of: "\"last_hash\":\"[^\"]+\"", options: .regularExpression)
        else { return nil }

        return String(body[match].dropFirst("\"last_hash\":\"".count).dropLast())
    }

    /// Stubs ordinary polls of `groupId`'s keys namespace answered from `poll`'s swarm, and merged by `poll`'s real cache. A
    /// poll that also asks for the members namespace is answered from `poll`'s members namespace.
    ///
    /// The app is in the foreground, and the swarm is one node that answers both the poll and the backfill. A poll that
    /// extends the config TTL is told the swarm holds every message, so detection finds nothing missing. The real cache
    /// replaces the mock one, so nothing may touch `mockLibSessionCache` after this.
    func stubForegroundKeysPolls(_ poll: KeysSwarmPoll) async throws {
        /// The backfill does not use the poll's auth. It takes the group's auth from this entry.
        try registerUserGroup(in: poll.cache, groupSecretKey: Data(hex: SwarmPollerTestFixture.groupSecretKey))

        try await insertGroup(expired: false)
        try await stubPollDependencies()
        try await mockAppContext.when { $0.reportedApplicationState }.thenReturn(UIApplication.State.active)
        try await mockCrypto
            .when { $0.verify(.signature(message: .any, publicKey: .any, signature: .any)) }
            .thenReturn(true)
        try await mockNetwork.when { try await $0.getSwarm(for: .any, ignoreStrikeCount: .any) }.thenReturn([snode])

        /// A real merge persists the dump, which also replicates it to the notification extension
        try await mockExtensionHelper
            .when { $0.replicate(dump: .any, replaceExisting: .any) }
            .thenReturn(())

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
            .thenReturn { [weak self, poll, expiresSent] args -> (info: ResponseInfoType, value: Data?) in
                let body: String = ((args[2] as? Data).map { String(decoding: $0, as: UTF8.self) } ?? "")
                let cursor: String? = SwarmPollerTestFixture.cursor(inRequestBody: body)

                /// The backfill reads with a lone retrieve, and a poll sends a batch
                guard (args[0] as? Network.StorageServer.Endpoint) != .getMessages else {
                    let messages: [(hash: String, data: Data)] = poll.retrieve(cursor: cursor, byBackfill: true)

                    return MockNetwork.response(
                        data: SwarmPollerTestFixture.retrieveJSON(messages: messages).data(using: .utf8)!
                    )
                }

                /// A poll sends a retrieve for each namespace it asks for, in the order it asks for them
                let retrieves: [(endpoint: Network.StorageServer.Endpoint, data: Data)] = SwarmPollerTestFixture
                    .retrieves(inBatchBody: body)
                    .map { namespace, retrieveCursor in
                        guard namespace == .configGroupMembers else {
                            return (
                                endpoint: .getMessages,
                                data: SwarmPollerTestFixture.retrieveBody(
                                    messages: poll.retrieve(cursor: retrieveCursor, byBackfill: false)
                                )
                            )
                        }

                        return (
                            endpoint: .getMessages,
                            data: (poll.retrieveMembers(cursor: retrieveCursor).map {
                                SwarmPollerTestFixture.retrieveBody(messages: $0)
                            } ?? "{\"code\":500,\"headers\":{}}".data(using: .utf8)!)
                        )
                    }

                guard let self, body.contains("\"method\":\"expire\"") else {
                    return MockNetwork.storageServerBatchResponseData(with: retrieves)
                }

                expiresSent.increment()
                return MockNetwork.storageServerBatchResponseData(
                    with: [
                        (
                            endpoint: .expire,
                            data: self.expireBody(unchanged: Set((poll.swarm + poll.membersSwarm).map { $0.hash }))
                        )
                    ] + retrieves
                )
            }

        dependencies.set(cache: .libSession, to: poll.cache)
    }

    /// This holds what a test needs about the group polls set up by `stubPollWithUnretainedSupplemental`
    final class UnretainedSupplementalPoll: KeysSwarmPoll, @unchecked Sendable {
        let supplemental: Data
        let laterRekey: Data

        init(
            cache: LibSession.Cache,
            deviceState: [ConfigDump.Variant: LibSession.Config],
            poller: GroupPoller,
            swarm: [(hash: String, data: Data)],
            supplemental: Data,
            laterRekey: Data
        ) {
            self.supplemental = supplemental
            self.laterRekey = laterRekey

            super.init(cache: cache, deviceState: deviceState, poller: poller, swarm: swarm)
        }
    }

    /// Stubs ordinary polls of `groupId`'s keys namespace by a member device that holds the group's first key, merged by a
    /// real cache
    ///
    /// The admin rekeys twice and then sends a supplemental for `otherMemberId`, which carries the second generation. The
    /// device loaded the first rekey before the test. The swarm starts with the first rekey and the supplemental, so the
    /// device loads the supplemental before the rekey that carries its key for that generation, and libSession keeps no
    /// bytes for it. A test stores the second rekey on the swarm when it wants a poll to load it.
    func stubPollWithUnretainedSupplemental() async throws -> UnretainedSupplementalPoll {
        let adminState: [ConfigDump.Variant: LibSession.Config] = try adminGroupState()
        let earlierRekey: Data = try rekey(adminState, hash: "HASH-REKEY-1")
        let laterRekey: Data = try rekey(adminState, hash: "HASH-REKEY-2")
        let supplemental: Data = try keySupplement(adminState)

        let deviceState: [ConfigDump.Variant: LibSession.Config] = try memberGroupState()
        try loadKeysMessage(earlierRekey, hash: "HASH-REKEY-1", into: deviceState)

        let poll: UnretainedSupplementalPoll = UnretainedSupplementalPoll(
            cache: realGroupCache(deviceState),
            deviceState: deviceState,
            poller: groupAdminPoller(namespaces: [.configGroupKeys]),
            swarm: [(hash: "HASH-REKEY-1", data: earlierRekey), (hash: "HASH-SUPPLEMENT", data: supplemental)],
            supplemental: supplemental,
            laterRekey: laterRekey
        )
        try await stubForegroundKeysPolls(poll)

        return poll
    }

    /// This holds what a test needs about the group polls set up by `stubPollsLoadingSupplementals`
    class SupplementalsPoll: KeysSwarmPoll, @unchecked Sendable {
        let rekeyMessage: Data
        let supplementals: [Data]
        let supplementalsForRekey: Int

        init(
            cache: LibSession.Cache,
            deviceState: [ConfigDump.Variant: LibSession.Config],
            poller: GroupPoller,
            swarm: [(hash: String, data: Data)],
            rekeyMessage: Data,
            supplementals: [Data],
            supplementalsForRekey: Int
        ) {
            self.rekeyMessage = rekeyMessage
            self.supplementals = supplementals
            self.supplementalsForRekey = supplementalsForRekey

            super.init(cache: cache, deviceState: deviceState, poller: poller, swarm: swarm)
        }
    }

    /// Returns a valid session id for a member invited after the group was built, distinct for each `index`, and not this
    /// device's or `otherMemberId`
    static func invitedMemberId(_ index: Int) -> String {
        return "05\(String(format: "%02x", index + 1))\(TestConstants.serverPublicKey.dropFirst(2))"
    }

    /// The fewest supplementals against the newest generation that libSession counts towards a rekey, which libSession names
    /// `Keys::REKEY_MIN_SUPPLEMENTALS`
    static let fewestSupplementalsForRekey: Int = 5

    /// Stubs ordinary polls of `groupId`'s keys namespace by the admin who issued supplementals, or by a member, merged by a
    /// real cache
    ///
    /// The admin rekeys once, loads the rekey back, and then issues a supplemental for one new member after another, the way
    /// inviting each with access to history does, until there are enough of them, holding more bytes than the rekey, for
    /// libSession to ask for a rekey, and then one more. Each supplemental is for a different member because libSession
    /// builds identical bytes for identical supplementals and counts them as one message. The swarm starts with the rekey
    /// and every supplemental but the last two, and a test stores those when it wants a poll to load them. The admin device
    /// is the admin's own view, which holds no supplemental until a poll loads it back. The member device holds nothing
    /// until a poll loads the rekey.
    ///
    /// The job runner keeps each job a merge queues.
    func stubPollsLoadingSupplementals(asAdmin: Bool) async throws -> SupplementalsPoll {
        let adminState: [ConfigDump.Variant: LibSession.Config] = try adminGroupState()
        let rekeyMessage: Data = try rekey(adminState, hash: "HASH-REKEY")
        var supplementals: [Data] = []

        while
            supplementals.count < SwarmPollerTestFixture.fewestSupplementalsForRekey ||
            supplementals.map({ $0.count }).reduce(0, +) <= rekeyMessage.count
        {
            supplementals.append(try keySupplement(adminState, for: SwarmPollerTestFixture.invitedMemberId(supplementals.count)))
        }

        let supplementalsForRekey: Int = supplementals.count
        supplementals.append(try keySupplement(adminState, for: SwarmPollerTestFixture.invitedMemberId(supplementals.count)))

        let deviceState: [ConfigDump.Variant: LibSession.Config] = try (asAdmin ? adminState : memberGroupState())
        let poll: SupplementalsPoll = SupplementalsPoll(
            cache: realGroupCache(deviceState),
            deviceState: deviceState,
            poller: groupAdminPoller(namespaces: [.configGroupKeys]),
            swarm: [(hash: "HASH-REKEY", data: rekeyMessage)] + supplementals
                .prefix(supplementalsForRekey - 1)
                .enumerated()
                .map { index, data in (hash: "HASH-SUPPLEMENT-\(index + 1)", data: data) },
            rekeyMessage: rekeyMessage,
            supplementals: supplementals,
            supplementalsForRekey: supplementalsForRekey
        )
        try await stubForegroundKeysPolls(poll)
        try await recordQueuedJobs(in: poll)

        return poll
    }

    /// Replaces the job runner with one that keeps each job queued in `poll` and runs none of them, and returns it. The job
    /// runner reports no job as queued.
    @discardableResult func recordQueuedJobs(in poll: KeysSwarmPoll) async throws -> MockJobRunner {
        let jobRunner: MockJobRunner = MockJobRunner.create(using: dependencies)
        dependencies.set(singleton: .jobRunner, to: jobRunner)
        try await jobRunner
            .when { await $0.jobsMatching(filters: .any) }
            .thenReturn([:])
        try await jobRunner
            .when { $0.add(.any, job: .any, initialDependencies: .any) }
            .thenReturn { [poll] args in
                guard let job: Job = args[1] as? Job else { return nil }

                poll.append(job: job)
                return job
            }

        return jobRunner
    }

    /// This holds what a test needs about the group polls set up by `stubPollsLoadingCollidingRekeys`
    final class CollidingRekeysPoll: KeysSwarmPoll, @unchecked Sendable {
        let deviceRekey: Data

        init(
            cache: LibSession.Cache,
            deviceState: [ConfigDump.Variant: LibSession.Config],
            poller: GroupPoller,
            swarm: [(hash: String, data: Data)],
            deviceRekey: Data
        ) {
            self.deviceRekey = deviceRekey

            super.init(cache: cache, deviceState: deviceState, poller: poller, swarm: swarm)
        }
    }

    /// Stubs ordinary polls of `groupId`'s keys namespace by an admin device whose own rekey is pending, merged by a real
    /// cache
    ///
    /// Three devices of admins hold the group's first rekey. Two of them each rekey into the next generation, so the two
    /// rekeys collide. The device under test also rekeys into that generation, and its rekey is pending, because it is not on
    /// the swarm yet. libSession derives a rekey's key from the member list and the generation, so each device adds a
    /// different member before it rekeys, or the three rekeys would carry the same key.
    ///
    /// The swarm starts with the first rekey and the two colliding ones, and a test stores the device's own rekey when it
    /// wants a poll to load it back.
    ///
    /// The job runner keeps each job a poll queues, runs none of them, and reports none of them as queued.
    func stubPollsLoadingCollidingRekeys() async throws -> CollidingRekeysPoll {
        let firstAdminState: [ConfigDump.Variant: LibSession.Config] = try adminGroupState()
        let secondAdminState: [ConfigDump.Variant: LibSession.Config] = try adminGroupState()
        let firstRekey: Data = try rekey(firstAdminState, hash: "HASH-REKEY")
        try loadKeysMessage(firstRekey, hash: "HASH-REKEY", into: secondAdminState)

        let deviceState: [ConfigDump.Variant: LibSession.Config] = try adminGroupState()
        try loadKeysMessage(firstRekey, hash: "HASH-REKEY", into: deviceState)

        for (index, state) in [firstAdminState, secondAdminState, deviceState].enumerated() {
            guard case .groupMembers(let membersConf) = state[.groupMembers] else {
                throw LibSessionError.unableToCreateConfigObject(groupId.hexString)
            }

            var member: config_group_member = config_group_member()
            member.set(\.session_id, to: SwarmPollerTestFixture.invitedMemberId(index))
            groups_members_set(membersConf, &member)
            try LibSessionError.throwIfNeeded(membersConf)
        }

        let collidingRekeys: [Data] = [
            try rekey(firstAdminState, hash: "HASH-REKEY-A"),
            try rekey(secondAdminState, hash: "HASH-REKEY-B")
        ]

        guard case .groupKeys(let keysConf, let infoConf, let membersConf) = deviceState[.groupKeys] else {
            throw LibSessionError.unableToCreateConfigObject(groupId.hexString)
        }

        var deviceRekeyPtr: UnsafePointer<UInt8>? = nil
        var deviceRekeyLen: Int = 0

        guard
            groups_keys_rekey(keysConf, infoConf, membersConf, &deviceRekeyPtr, &deviceRekeyLen),
            let deviceRekeyPtr: UnsafePointer<UInt8> = deviceRekeyPtr
        else { throw LibSessionError.failedToRekeyGroup }

        let poll: CollidingRekeysPoll = CollidingRekeysPoll(
            cache: realGroupCache(deviceState),
            deviceState: deviceState,
            poller: groupAdminPoller(namespaces: [.configGroupKeys]),
            swarm: [
                (hash: "HASH-REKEY", data: firstRekey),
                (hash: "HASH-REKEY-A", data: collidingRekeys[0]),
                (hash: "HASH-REKEY-B", data: collidingRekeys[1])
            ],
            deviceRekey: Data(bytes: deviceRekeyPtr, count: deviceRekeyLen)
        )
        try await stubForegroundKeysPolls(poll)
        try await recordQueuedJobs(in: poll)

        return poll
    }

    /// This holds what a test needs about the group polls set up by `stubPollsLoadingSupplementalForNewMember`
    final class NewMemberSupplementalPoll: SupplementalsPoll, @unchecked Sendable {
        let newMemberState: [ConfigDump.Variant: LibSession.Config]
        let membersMessage: Data

        init(
            cache: LibSession.Cache,
            deviceState: [ConfigDump.Variant: LibSession.Config],
            poller: GroupPoller,
            swarm: [(hash: String, data: Data)],
            rekeyMessage: Data,
            supplementals: [Data],
            newMemberState: [ConfigDump.Variant: LibSession.Config],
            membersMessage: Data
        ) {
            self.newMemberState = newMemberState
            self.membersMessage = membersMessage

            super.init(
                cache: cache,
                deviceState: deviceState,
                poller: poller,
                swarm: swarm,
                rekeyMessage: rekeyMessage,
                supplementals: supplementals,
                supplementalsForRekey: supplementals.count
            )
        }

        /// Returns whether this device's members config holds `memberId`
        func deviceHasMember(_ memberId: String) -> Bool {
            guard case .groupMembers(let membersConf) = deviceState[.groupMembers] else { return false }

            var member: config_group_member = config_group_member()
            var cMemberId: [CChar] = memberId.cString(using: .utf8)!

            return groups_members_get(membersConf, &member, &cMemberId)
        }

        /// Returns the generation of the newest key the new member holds after loading `keysMessage`
        func newMemberGeneration(afterLoading keysMessage: Data) -> Int {
            guard case .groupKeys(let keysConf, let infoConf, let membersConf) = newMemberState[.groupKeys] else {
                return Int.min
            }

            var bytes: [UInt8] = Array(keysMessage)
            var cHash: [CChar] = "HASH-DEVICE-REKEY".cString(using: .utf8)!
            _ = groups_keys_load_message(keysConf, &cHash, &bytes, bytes.count, 1234567890, infoConf, membersConf)

            return Int(groups_keys_current_generation(keysConf))
        }
    }

    /// The session id of the member whose invite makes libSession ask for a rekey in `stubPollsLoadingSupplementalForNewMember`
    static var newMemberId: String { newMemberKeys.sessionId }

    /// A real key pair for the new member, so the member can load a keys message and take its key from it
    static let newMemberKeys: (ed25519SecretKey: [UInt8], sessionId: String) = {
        var seed: [UInt8] = [UInt8](repeating: 0x58, count: 32)
        var edPublicKey: [UInt8] = [UInt8](repeating: 0, count: 32)
        var edSecretKey: [UInt8] = [UInt8](repeating: 0, count: 64)
        var x25519PublicKey: [UInt8] = [UInt8](repeating: 0, count: 32)
        _ = session_ed25519_key_pair_seed(&seed, &edPublicKey, &edSecretKey)
        _ = session_to_curve25519_pubkey(&edPublicKey, &x25519PublicKey)

        return (edSecretKey, "05" + x25519PublicKey.map { String(format: "%02x", $0) }.joined())
    }()

    /// Stubs ordinary polls of `groupId`'s keys and members namespaces by a second device of the admin, merged by a real
    /// cache
    ///
    /// The inviting device rekeys once, loads the rekey back, and issues supplementals the way inviting with access to
    /// history does, one member after another, until there are enough of them, holding more bytes than the rekey, for
    /// libSession to ask for a rekey. The last of them is for the new member, and the inviting device's members message adds
    /// that member. The device under test is the admin's second device, which holds no members yet. The keys namespace starts
    /// with the rekey and every supplemental but the new member's, and the members namespace starts empty. A test stores the
    /// new member's supplemental and the members message when it wants a poll to load them.
    ///
    /// The job runner keeps each job a poll queues, runs none of them, and reports none of them as queued.
    func stubPollsLoadingSupplementalForNewMember() async throws -> NewMemberSupplementalPoll {
        let inviterState: [ConfigDump.Variant: LibSession.Config] = try adminGroupState()
        let rekeyMessage: Data = try rekey(inviterState, hash: "HASH-REKEY")
        var supplementals: [Data] = []

        while
            supplementals.count < SwarmPollerTestFixture.fewestSupplementalsForRekey ||
            supplementals.map({ $0.count }).reduce(0, +) <= rekeyMessage.count
        {
            supplementals.append(
                try keySupplement(inviterState, for: SwarmPollerTestFixture.invitedMemberId(supplementals.count))
            )
        }

        /// A supplemental for one member is as long whoever it is for, so the new member's still makes libSession ask
        supplementals[supplementals.count - 1] = try keySupplement(inviterState, for: SwarmPollerTestFixture.newMemberId)

        guard
            case .groupMembers(let inviterMembersConf) = inviterState[.groupMembers],
            let inviterMembers: LibSession.Config = inviterState[.groupMembers]
        else { throw LibSessionError.unableToCreateConfigObject(groupId.hexString) }

        var newMember: config_group_member = config_group_member()
        newMember.set(\.session_id, to: SwarmPollerTestFixture.newMemberId)
        groups_members_set(inviterMembersConf, &newMember)
        try LibSessionError.throwIfNeeded(inviterMembersConf)

        guard
            let membersMessage: Data = try inviterMembers.push(variant: .groupMembers)?.pushData.first?.data.first
        else { throw LibSessionError.unableToCreateConfigObject(groupId.hexString) }

        let deviceState: [ConfigDump.Variant: LibSession.Config] = try LibSession.createGroupState(
            groupSessionId: groupId,
            userED25519SecretKey: Array(Data(hex: TestConstants.edSecretKey)),
            groupIdentityPrivateKey: Data(hex: SwarmPollerTestFixture.groupSecretKey)
        )
        let newMemberState: [ConfigDump.Variant: LibSession.Config] = try LibSession.createGroupState(
            groupSessionId: groupId,
            userED25519SecretKey: SwarmPollerTestFixture.newMemberKeys.ed25519SecretKey,
            groupIdentityPrivateKey: nil
        )
        let poll: NewMemberSupplementalPoll = NewMemberSupplementalPoll(
            cache: realGroupCache(deviceState),
            deviceState: deviceState,
            poller: groupAdminPoller(namespaces: [.configGroupKeys, .configGroupMembers]),
            swarm: [(hash: "HASH-REKEY", data: rekeyMessage)] + supplementals
                .dropLast()
                .enumerated()
                .map { index, data in (hash: "HASH-SUPPLEMENT-\(index + 1)", data: data) },
            rekeyMessage: rekeyMessage,
            supplementals: supplementals,
            newMemberState: newMemberState,
            membersMessage: membersMessage
        )
        try await stubForegroundKeysPolls(poll)
        try await recordQueuedJobs(in: poll)

        return poll
    }

    /// Stores the new member's supplemental and the members message that adds the new member on `poll`'s swarm
    func storeNewMemberInvite(on poll: NewMemberSupplementalPoll) {
        poll.store(hash: "HASH-SUPPLEMENT-NEW-MEMBER", data: poll.supplementals[poll.supplementals.count - 1])
        poll.storeMembers(hash: "HASH-MEMBERS-NEW-MEMBER", data: poll.membersMessage)
    }

    /// Returns a supplemental keys message from the admin's view, addressed to `memberId` alone
    ///
    /// It carries every key the admin holds, so its generation is the admin's newest.
    func keySupplement(
        _ adminState: [ConfigDump.Variant: LibSession.Config],
        for memberId: String = SwarmPollerTestFixture.otherMemberId
    ) throws -> Data {
        guard case .groupKeys(let adminKeysConf, _, _) = adminState[.groupKeys] else {
            throw LibSessionError.unableToCreateConfigObject(groupId.hexString)
        }

        return try [memberId].withUnsafeCStrArray { cMemberIds in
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
    }

    /// Poll `groupId`'s keys namespace, which receives a supplemental libSession generated for `otherMemberId`, and assert
    /// the merge counted it as taken in
    ///
    /// Each premise is asserted before the outcome, because every one of them failing would also leave the swarm level for
    /// the wrong reason or not level for an unrelated one: the supplemental must reach the real merge, carry no key for this
    /// device, and still be retained
    func assertSupplementalKeepsGroupLevel(asAdmin: Bool) async throws {
        /// The admin's view builds the group: this device and `otherMemberId` as members, one rekey so both hold a key,
        /// then the supplemental for `otherMemberId` alone
        let adminState: [ConfigDump.Variant: LibSession.Config] = try adminGroupState()
        let rekeyMessage: Data = try rekey(adminState, hash: "HASH-REKEY")
        let supplemental: Data = try keySupplement(adminState)

        /// The device under test: the admin's own view, or a member view with no group secret
        let deviceState: [ConfigDump.Variant: LibSession.Config] = try (asAdmin ? adminState : memberGroupState())

        if !asAdmin { try loadKeysMessage(rekeyMessage, hash: "HASH-REKEY", into: deviceState) }

        guard case .groupKeys(let keysConf, _, _) = deviceState[.groupKeys] else {
            throw LibSessionError.unableToCreateConfigObject(groupId.hexString)
        }

        let keysBefore: Int = Int(groups_keys_size(keysConf))

        /// This device holds the group's key, so a supplemental that gives it nothing is a supplemental for someone else
        /// rather than a device that cannot decrypt anything at all
        expect(keysBefore).to(beGreaterThan(0))

        let realCache: LibSession.Cache = realGroupCache(deviceState)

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

        let poller: GroupPoller = groupAdminPoller(namespaces: [.configGroupKeys])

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

    // MARK: - Cursor resets

    var resetRan: Bool { lock.withLock { _resetRan } }
    private var _resetRan: Bool = false
    private let lock: NSLock = NSLock()

    /// A group poll of `groupId`'s info config namespace alone
    ///
    /// A config namespace because its messages are stored without decrypting them, so the cursor write happens for a stub
    /// payload. Not storing messages, so no jobs are queued - the cursor write comes before that decision and does not
    /// depend on it. `groupPoller(namespace:)` polls one other namespace the same way
    lazy var groupPoller: GroupPoller = groupPoller(namespace: .configGroupInfo)

    func groupPoller(namespace: Network.StorageServer.Namespace) -> GroupPoller {
        return GroupPoller(
            pollerName: "TestGroupPoller",
            destination: .swarm(groupId.hexString),
            swarmDrainStrategy: .limitedReuse(count: 6),
            namespaces: [namespace],
            failureCount: 0,
            numConsecutiveEmptyPolls: 0,
            shouldStoreMessages: false,
            logStartAndStopCalls: false,
            customAuthMethod: Authentication.groupAdmin(
                groupSessionId: groupId,
                ed25519SecretKey: Array(Data(hex: TestConstants.edSecretKey))
            ),
            key: nil,
            using: dependencies
        )
    }

    /// The cursor the next poll of `groupId`'s `namespace` would send
    func cursor(namespace: Network.StorageServer.Namespace = .configGroupInfo) async throws -> String? {
        return try await mockStorage.read { [snode, groupId, dependencies] db in
            try SnodeReceivedMessageInfo.fetchLastNotExpired(
                db,
                for: snode,
                namespace: namespace,
                swarmPublicKey: groupId.hexString,
                using: dependencies
            )?.hash
        }
    }

    func storeCursor(_ hash: String, namespace: Network.StorageServer.Namespace = .configGroupInfo) async throws {
        try await mockStorage.write { [snode, groupId] db in
            _ = SnodeReceivedMessageInfo(
                snode: snode,
                swarmPublicKey: groupId.hexString,
                namespace: namespace,
                hash: hash,
                expirationDateMs: 9999999999999
            ).storeUpdatedLastHash(db)
        }
    }

    // MARK: - Kicks

    /// The status codes the group's keys, info and members namespaces return, in that order
    var configCodes: [Int] = [200, 200, 200]

    /// The time the kick was stored, which defaults to after the stubbed `joinedAt` of 2,000s and long before now
    var kickTimestampMs: Int64 = 3_000_000

    /// A group poll of `groupId`'s config namespaces and its revoked namespace
    lazy var kickPoller: GroupPoller = GroupPoller(
        pollerName: "TestGroupPoller",
        destination: .swarm(groupId.hexString),
        swarmDrainStrategy: .limitedReuse(count: 6),
        namespaces: [.configGroupKeys, .configGroupInfo, .configGroupMembers, .revokedRetrievableGroupMessages],
        failureCount: 0,
        numConsecutiveEmptyPolls: 0,
        shouldStoreMessages: false,
        logStartAndStopCalls: false,
        customAuthMethod: Authentication.groupAdmin(
            groupSessionId: groupId,
            ed25519SecretKey: Array(Data(hex: TestConstants.edSecretKey))
        ),
        key: nil,
        using: dependencies
    )

    /// Stub a poll in which the revoked namespace returns a kick of the current user, stored after they joined the group,
    /// while the current user holds no group keys. Each config namespace returns the matching entry of `configCodes`
    func stubKickPoll() async throws {
        try await stubPollPrerequisites()

        var secretKey: [UInt8] = Array(Data(hex: TestConstants.edSecretKey))
        var groupEdPK: [UInt8] = groupId.publicKey
        var infoConf: UnsafeMutablePointer<config_object>!
        var membersConf: UnsafeMutablePointer<config_object>!
        var keysConf: UnsafeMutablePointer<config_group_keys>!
        _ = groups_info_init(&infoConf, &groupEdPK, nil, nil, 0, nil)
        _ = groups_members_init(&membersConf, &groupEdPK, nil, nil, 0, nil)
        _ = groups_keys_init(&keysConf, &secretKey, &groupEdPK, nil, infoConf, membersConf, nil, 0, nil)
        try await mockLibSessionCache
            .when { $0.config(for: .groupKeys, sessionId: .any) }
            .thenReturn(.groupKeys(keysConf, info: infoConf, members: membersConf))
        try await mockLibSessionCache
            .when { $0.groupInfo(for: .any) }
            .thenReturn([
                LibSession.GroupInfo(
                    groupSessionId: groupId.hexString,
                    groupIdentityPrivateKey: nil,
                    name: "TestGroup",
                    authData: Data([1, 2, 3]),
                    priority: 0,
                    joinedAt: 2000,
                    invited: false,
                    wasKickedFromGroup: false,
                    wasGroupDestroyed: false
                )
            ])
        try await mockCrypto
            .when { [groupId] in
                try $0.tryGenerate(
                    .plaintextWithMultiEncrypt(
                        ciphertext: .any,
                        senderSessionId: groupId,
                        ed25519PrivateKey: .any,
                        domain: .any
                    )
                )
            }
            .thenReturn(try LibSessionMessage.groupKicked(memberId: userSessionId.hexString, groupKeysGen: 1).1)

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
            .thenReturn { [weak self] _ -> (ResponseInfoType, Data?) in
                let configResults: [String] = (self?.configCodes ?? []).map { code in
                    guard code == 200 else {
                        return "{\"code\":\(code),\"headers\":{},\"body\":\"retrieve signature verification failed\"}"
                    }

                    return "{\"code\":200,\"headers\":{},\"body\":{\"messages\":[],\"more\":false,\"hf\":[2,11],\"t\":0}}"
                }
                let kickResult: String = [
                    "{\"code\":200,\"headers\":{},\"body\":{\"messages\":[",
                    "{\"data\":\"\(Data([1, 2, 3]).base64EncodedString())\",\"expiration\":9999999999999,",
                    "\"hash\":\"K1\",\"timestamp\":\(self?.kickTimestampMs ?? 0)}",
                    "],\"more\":false,\"hf\":[2,11],\"t\":0}}"
                ].joined()

                return MockNetwork.response(
                    data: "{\"results\":[\((configResults + [kickResult]).joined(separator: ","))]}".data(using: .utf8)!
                )
            }
    }

    private func stubPollPrerequisites() async throws {
        try await mockNetwork.defaultInitialSetup(using: dependencies)
        try await mockNetwork
            .when { try await $0.getSwarm(for: .any, ignoreStrikeCount: .any) }
            .thenReturn([snode])
        try await mockGeneralCache.when { $0.userExists }.thenReturn(true)
        try await mockLibSessionCache.when { $0.activeHashes(for: .any) }.thenReturn([])
        try await stubNoGroupKeysConfig()
        try await mockCrypto
            .when { try $0.tryGenerate(.signature(message: .any, ed25519SecretKey: .any)) }
            .thenReturn(Authentication.Signature.standard(signature: Array("TestSignature".data(using: .utf8)!)))
    }

    /// Stub a poll whose retrieve returns `hashes`, running `resetWhileRetrieving` in its own write transaction while the
    /// retrieve is in flight - after the poll has read its cursor, before it has the response
    func stubCursorPoll(
        namespace: Network.StorageServer.Namespace = .configGroupInfo,
        hashes: [String],
        resetWhileRetrieving: ((ObservingDatabase) throws -> Void)?
    ) async throws {
        try await stubPollPrerequisites()

        let items: String = hashes
            .map { hash in
                [
                    "{\"data\":\"\(Data([1, 2, 3]).base64EncodedString())\",\"expiration\":9999999999999,",
                    "\"hash\":\"\(hash)\",\"timestamp\":1234567890}"
                ].joined()
            }
            .joined(separator: ",")
        /// The storage server's batch shape, `{"results": […]}` - not the bare array SOGS returns, which the batch decoder
        /// takes a different branch for
        let response: (ResponseInfoType, Data?) = MockNetwork.response(
            data: [
                "{\"results\":[{\"code\":200,\"headers\":{},\"body\":{\"messages\":[\(items)],",
                "\"more\":false,\"hf\":[2,11],\"t\":0}}]}"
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
            .thenReturn { [weak self, mockStorage, dependencies] args in
                if let body: Data = args[2] as? Data {
                    self?._sentBatchBodies.performUpdate { $0 + [body] }
                }

                if let reset = resetWhileRetrieving {
                    /// Synchronously and in its own transaction: the poll holds none while its retrieve is out
                    try? mockStorage.syncState.testDbWriter?.write { db in
                        try reset(ObservingDatabase.create(db, using: dependencies))
                    }
                    self?.lock.withLock { self?._resetRan = true }
                }

                return response
            }
    }

    // MARK: - Undecodable messages

    /// The `last_hash` each retrieve sent, in order; empty for a retrieve sent with no cursor
    var sentRetrieveCursors: [String] {
        sentBatchBodies.flatMap { body -> [String] in
            guard
                let json: [String: Any] = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                let requests: [[String: Any]] = json["requests"] as? [[String: Any]]
            else { return [] }

            return requests
                .filter { ($0["method"] as? String) == Network.StorageServer.Endpoint.getMessages.path }
                .compactMap { ($0["params"] as? [String: Any])?["last_hash"] as? String }
        }
    }

    private var _decodeCount: Int = 0

    /// Decode the group messages namespace's messages by position, in the order the node returned them, repeating for each poll
    ///
    /// By position because the decode generator carries nothing that identifies the message. Where `decodable` is `false`
    /// the content is not a protobuf, so the message fails to parse the way an undecodable payload does
    func stubDecodes(_ decodable: [Bool]) async throws {
        let content = SNProtoContent.builder()
        let dataMessage = SNProtoDataMessage.builder()
        dataMessage.setBody("Test")
        content.setDataMessage(try dataMessage.build())
        let validContent: Data = try content.build().serializedData()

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
            .thenReturn { [weak self] _ in
                let index: Int = (self?.lock.withLock { () -> Int in
                    defer { self?._decodeCount += 1 }
                    return (self?._decodeCount ?? 0)
                } ?? 0)

                return DecodedMessage(
                    content: (decodable[index % decodable.count] ? validContent : Data([0xFF, 0xFF, 0xFF])),
                    sender: SessionId(.standard, hex: TestConstants.blind15PublicKey),
                    decodedPro: nil,
                    decodedEnvelope: nil,
                    sentTimestampMs: 1234567890
                )
            }
    }

    // MARK: - Config jobs

    var mockJobRunner: MockJobRunner { mock(for: .jobRunner) }
    @ThreadSafeObject private var capturedJobs: [Job] = []

    /// The jobs the poller handed to the job runner, in order
    var addedJobs: [Job] { capturedJobs }

    /// The hashes carried by the first `ConfigMessageReceiveJob` the poller added, in order
    var addedConfigJobHashes: [String] {
        guard
            let details: Data = addedJobs.first(where: { $0.variant == .configMessageReceive })?.details,
            let decoded: ConfigMessageReceiveJob.Details = try? JSONDecoder(using: dependencies)
                .decode(ConfigMessageReceiveJob.Details.self, from: details)
        else { return [] }

        return decoded.messages.map { $0.serverHash }
    }

    /// Record every job added rather than running it
    func stubJobRunnerAdds() async throws {
        try await mockJobRunner
            .when { $0.add(.any, job: .any, initialDependencies: .any) }
            .thenReturn { [weak self] args -> Job? in
                if let job: Job = args[1] as? Job {
                    self?._capturedJobs.performUpdate { $0 + [job] }
                }

                return nil
            }
    }

    /// Process a response from `snode` for `groupId`'s `namespace`, storing the messages and handling them the way a normal poll does
    func processSnodeResponse(
        namespace: Network.StorageServer.Namespace,
        hashes: [String]
    ) async throws -> PollResult<SwarmPoller.PollResponse> {
        let messages: [Network.StorageServer.Message] = hashes.map { hash in
            Network.StorageServer.Message(
                snode: snode,
                publicKey: groupId.hexString,
                namespace: namespace,
                rawMessage: Network.StorageServer.GetMessagesResponse.RawMessage(
                    base64EncodedDataString: Data([1, 2, 3]).base64EncodedString(),
                    expirationMs: 9999999999999,
                    hash: hash,
                    timestampMs: 1234567890
                )
            )!
        }

        return try await mockStorage.write { [snode, groupId, dependencies] db in
            try SwarmPoller.processPollResponse(
                db,
                cat: .poller,
                source: .snode(snode),
                swarmPublicKey: groupId.hexString,
                shouldStoreMessages: true,
                ignoreDedupeFiles: false,
                forceSynchronousProcessing: false,
                sortedMessages: [(namespace: namespace, messages: messages, lastHash: nil)],
                using: dependencies
            ).2
        }
    }

    /// Run `reset` inside the poll's own write transaction, from the decode of the first message in the messages namespace -
    /// which comes after the poll's check that its cursors are unchanged, and before it stores that message's hash
    func resetInsideTheWriteBeforeFirstCursorWrite(_ reset: @escaping (ObservingDatabase) throws -> Void) async throws {
        var decodes: Int = 0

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
            .then { [weak self, mockStorage, dependencies] _ in
                decodes += 1
                guard decodes == 1 else { return }

                /// Re-entrant because this runs inside the poll's write, on the writer's queue
                try? mockStorage.syncState.testDbWriter?.unsafeReentrantWrite { db in
                    try reset(ObservingDatabase.create(db, using: dependencies))
                }
                self?.lock.withLock { self?._resetRan = true }
            }
            .thenThrow(MessageError.outdatedMessage)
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

        /// A poll which returns messages processes them inside a background task, and logs when that happens in the background.
        /// Tests which need the main app or the background stub these again
        try await mockAppContext.when { $0.isMainApp }.thenReturn(false)
        try await mockAppContext.when { $0.reportedApplicationState }.thenReturn(UIApplication.State.active)
        try await mockAppContext
            .when { $0.beginBackgroundTask(expirationHandler: {}) }
            .thenReturn(UIBackgroundTaskIdentifier.invalid)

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

// MARK: - Convenience

private extension ProcessedMessage {
    var groupAccess: LibSessionMessage.GroupAccess? {
        switch self {
            case .standard(_, _, let messageInfo, _): return (messageInfo.message as? LibSessionMessage)?.groupAccess
            default: return nil
        }
    }
}

private func configResponse(_ code: Int, hasBody: Bool = true) -> Network.StorageServer.PollResponse.Value? {
    return (info: Network.ResponseInfo(code: code), data: (hasBody ? (messages: [], lastHash: nil) : nil))
}

// MARK: - SignedAuthenticationMethod

/// Signs with fixed bytes so a poll can be built without stubbing crypto; nothing in these specs verifies the signature
private struct SignedAuthenticationMethod: AuthenticationMethod {
    let info: Authentication.Info

    func generateSignature(with verificationBytes: [UInt8], using dependencies: Dependencies) throws -> Authentication.Signature {
        return .standard(signature: Array(repeating: 1, count: 64))
    }
}

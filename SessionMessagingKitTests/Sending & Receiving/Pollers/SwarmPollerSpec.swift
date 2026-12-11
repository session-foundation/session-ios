// Copyright © 2026 Session Technology Foundation. All rights reserved.

import Foundation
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
                        .thenReturn(())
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
    var mockLibSessionCache: MockLibSessionCache { mock(cache: .libSession) }
    var mockNetwork: MockNetwork { mock(for: .network) }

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

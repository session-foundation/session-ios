// Copyright © 2026 Session Technology Foundation. All rights reserved.

import Foundation
import GRDB
import TestUtilities

import Quick
import Nimble

@testable import SessionNetworkingKit
@testable import SessionMessagingKit
@testable import SessionUtilitiesKit

class ConfigurationSyncJobSpec: AsyncSpec {
    override class func spec() {
        // MARK: Configuration

        @TestState var dependencies: TestDependencies! = TestDependencies { dependencies in
            dependencies.dateNow = Date(timeIntervalSince1970: 1234567890)
            dependencies.forceSynchronous = true
        }
        @TestState var mockStorage: Storage! = try! Storage.createForTesting(using: dependencies)
        @TestState var mockNetwork: MockNetwork! = .create(using: dependencies)
        @TestState var mockCrypto: MockCrypto! = .create(using: dependencies)
        @TestState var mockGeneralCache: MockGeneralCache! = .create(using: dependencies)
        @TestState var mockLibSessionCache: MockLibSessionCache! = .create(using: dependencies)
        @TestState var mockJobRunner: MockJobRunner! = .create(using: dependencies)
        @TestState var confirmedPushes: [(variant: ConfigDump.Variant, seqNo: Int64, hash: String?)]?

        /// A `userProfile` config too large for one message, so it is pushed as two, followed by a `contacts` config that fits in one
        let splitPushData: LibSession.PendingPushes.PushData = LibSession.PendingPushes.PushData(
            data: [Data("profilePart1".utf8), Data("profilePart2".utf8)],
            seqNo: 5,
            variant: .userProfile
        )
        let singlePushData: LibSession.PendingPushes.PushData = LibSession.PendingPushes.PushData(
            data: [Data("contacts".utf8)],
            seqNo: 7,
            variant: .contacts
        )

        func storeResponse(hash: String, code: Int = 200) -> Data {
            return try! JSONEncoder().with(outputFormatting: .sortedKeys).encode(
                Network.BatchSubResponse(
                    code: code,
                    headers: [:],
                    body: Network.StorageServer.SendMessagesResponse(
                        hash: hash,
                        swarm: [:],
                        hardFork: [1, 2],
                        timeOffset: 0
                    ),
                    failedToParseBody: false
                )
            )
        }

        func mockBatchResponse(_ subResponses: [(endpoint: Network.StorageServer.Endpoint, data: Data)]) async throws {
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
                .thenReturn(MockNetwork.batchResponseData(with: subResponses))
        }

        func runJob() async throws {
            _ = try await ConfigurationSyncJob.run(
                Job(variant: .configurationSync, threadId: "05\(TestConstants.publicKey)"),
                using: dependencies
            )
        }

        beforeEach {
            dependencies.set(singleton: .storage, to: mockStorage)
            dependencies.set(singleton: .network, to: mockNetwork)
            dependencies.set(singleton: .crypto, to: mockCrypto)
            dependencies.set(cache: .general, to: mockGeneralCache)
            dependencies.set(cache: .libSession, to: mockLibSessionCache)
            dependencies.set(singleton: .jobRunner, to: mockJobRunner)

            try await mockStorage.perform(migrations: SNMessagingKit.migrations)

            try await mockGeneralCache
                .when { $0.sessionId }
                .thenReturn(SessionId(.standard, hex: TestConstants.publicKey))
            try await mockGeneralCache
                .when { $0.ed25519Seed }
                .thenReturn(Array(Data(hex: TestConstants.edKeySeed)))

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
                .thenReturn(Authentication.Signature.standard(signature: Array("TestSignature".data(using: .utf8)!)))

            try await mockLibSessionCache.defaultInitialSetup()
            try await mockLibSessionCache
                .when { try $0.pendingPushes(swarmPublicKey: .any) }
                .thenReturn(
                    LibSession.PendingPushes(
                        pushData: [splitPushData, singlePushData],
                        obsoleteHashes: ["oldHash"]
                    )
                )
            try await mockLibSessionCache
                .when {
                    try $0.createDumpMarkingAsPushed(
                        data: .any,
                        sentTimestamp: .any,
                        swarmPublicKey: .any
                    )
                }
                .then { args in
                    confirmedPushes = (args[test: 0] as? [(pushData: LibSession.PendingPushes.PushData, hash: String?)])?
                        .map { ($0.pushData.variant, $0.pushData.seqNo, $0.hash) }
                }
                .thenReturn([])

            try await mockJobRunner
                .when { await $0.jobsMatching(filters: .any) }
                .thenReturn([:])
            try await mockJobRunner
                .when { $0.add(.any, job: .any, initialDependencies: .any) }
                .thenReturn(.mock)
            try await mockJobRunner
                .when { $0.removeJobDependencies(.any, .configSync("05\(TestConstants.publicKey)"), fromJobIds: nil) }
                .thenReturn([])

            try await mockNetwork.defaultInitialSetup(using: dependencies)
            await mockNetwork.removeRequestMocks()
        }

        // MARK: - a ConfigurationSyncJob
        describe("a ConfigurationSyncJob") {
            // MARK: -- when a config is split into several messages
            context("when a config is split into several messages") {
                // MARK: ---- confirms each config with the hashes of its own messages
                it("confirms each config with the hashes of its own messages") {
                    try await mockBatchResponse([
                        (.sendMessage, storeResponse(hash: "profileHash1")),
                        (.sendMessage, storeResponse(hash: "profileHash2")),
                        (.sendMessage, storeResponse(hash: "contactsHash")),
                        (.deleteMessages, Network.StorageServer.DeleteMessagesResponse.mockBatchSubResponse())
                    ])

                    await expect { try await runJob() }.toNot(throwError())

                    /// The split config reports both of its hashes, and the config after it reports its own hash rather than the
                    /// second part of the split config's
                    expect(confirmedPushes?.map { $0.variant }).to(equal([.userProfile, .userProfile, .contacts]))
                    expect(confirmedPushes?.map { $0.seqNo }).to(equal([5, 5, 7]))
                    expect(confirmedPushes?.map { $0.hash ?? "noHash" }).to(equal(["profileHash1", "profileHash2", "contactsHash"]))
                }

                // MARK: ---- reports a part that failed to store without a hash
                it("reports a part that failed to store without a hash") {
                    try await mockBatchResponse([
                        (.sendMessage, storeResponse(hash: "profileHash1")),
                        (.sendMessage, storeResponse(hash: "profileHash2", code: 500)),
                        (.sendMessage, storeResponse(hash: "contactsHash")),
                        (.deleteMessages, Network.StorageServer.DeleteMessagesResponse.mockBatchSubResponse())
                    ])

                    await expect { try await runJob() }.toNot(throwError())

                    /// The failed part reports no hash, and the config after it is still paired with its own hash rather than with
                    /// a neighbouring message's
                    expect(confirmedPushes?.map { $0.variant }).to(equal([.userProfile, .userProfile, .contacts]))
                    expect(confirmedPushes?.map { $0.hash ?? "noHash" }).to(equal(["profileHash1", "noHash", "contactsHash"]))
                }
            }
        }
    }
}

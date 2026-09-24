// Copyright © 2023 Rangeproof Pty Ltd. All rights reserved.

import Foundation
import Combine
import GRDB
import SessionNetworkingKit
import SessionUtilitiesKit

// MARK: - Log.Category

private extension Log.Category {
    static let cat: Log.Category = .create("ConfigMessageReceiveJob", defaultLevel: .info)
}

// MARK: - ConfigMessageReceiveJob

public enum ConfigMessageReceiveJob: JobExecutor {
    public static var maxFailureCount: Int = 0
    public static var requiresThreadId: Bool = true
    public static let requiresInteractionId: Bool = false
    
    public static func canRunConcurrentlyWith(
        runningJobs: [JobState],
        jobState: JobState,
        using dependencies: Dependencies
    ) -> Bool {
        return true
    }
    
    public static func run(_ job: Job, using dependencies: Dependencies) async throws -> JobExecutionResult {
        /// When the `configMessageReceive` job fails we want to unblock any `messageReceive` jobs it was blocking
        /// to ensure the user isn't losing any messages - this generally _shouldn't_ happen but if it does then having a temporary
        /// "outdated" state due to standard messages which would have been invalidated by a config change incorrectly being
        /// processed is less severe then dropping a bunch on messages just because they were processed in the same poll as
        /// invalid config messages
        let removeDependencyOnMessageReceiveJobs: () async -> () = {
            guard let jobId: Int64 = job.id else { return }
            
            let messageReceiveJobIds: Set<Int64> = ((try? await dependencies[singleton: .storage].read { db in
                try Job
                    .select(.id)
                    .filter(Job.Columns.variant == Job.Variant.messageReceive)
                    .asRequest(of: Int64.self)
                    .fetchSet(db)
            }) ?? [])
            
            if !messageReceiveJobIds.isEmpty {
                _ = try? await dependencies[singleton: .storage].write { db in
                    dependencies[singleton: .jobRunner].removeJobDependencies(
                        db,
                        .job(jobId),
                        fromJobIds: messageReceiveJobIds
                    )
                }
            }
        }
        
        guard
            let swarmPublicKey: String = job.threadId,
            let detailsData: Data = job.details,
            let details: Details = try? JSONDecoder(using: dependencies).decode(Details.self, from: detailsData)
        else {
            await removeDependencyOnMessageReceiveJobs()
            throw JobRunnerError.missingRequiredDetails
        }
        
        do {
            let tookInEverything: Bool = try await dependencies[singleton: .storage].write { db in
                try dependencies.mutate(cache: .libSession) { cache in
                    try cache.handleConfigMessages(
                        db,
                        swarmPublicKey: swarmPublicKey,
                        messages: details.messages
                    )
                }
            } ?? false

            /// Applied out here because the recovery store is an actor and the write above is synchronous. A merge which lost
            /// a message must not leave the swarm looking level - the message's `lastHash` has already moved past it, so it
            /// will never be offered again.
            ///
            /// A complete merge records nothing. This job is not a poll: it merges the messages it was handed and knows
            /// nothing about whether every config namespace answered, so it can say we lost something but never that we are
            /// level. The next poll whose config namespaces all answer empty says that
            if !tookInEverything {
                await dependencies[singleton: .configRecovery]
                    .markMergeIncompleteForSwarm(swarmPublicKey: swarmPublicKey)
            }
            
            return .success
        }
        catch {
            Log.error(.cat, "Couldn't receive config message due to error: \(error)")
            try Task.checkCancellation()

            /// After the cancellation check, which rethrows so the job can be run again - only a failure that is final loses
            /// the messages, and those are past the `lastHash` like any other merge that did not take them in
            await dependencies[singleton: .configRecovery]
                .markMergeIncompleteForSwarm(swarmPublicKey: swarmPublicKey)
            
            await removeDependencyOnMessageReceiveJobs()
            throw JobRunnerError.permanentFailure(error)
        }
    }
}

// MARK: - ConfigMessageReceiveJob.Details

extension ConfigMessageReceiveJob {
    public struct Details: Codable {
        public struct MessageInfo: Codable {
            private enum CodingKeys: String, CodingKey {
                case namespace
                case serverHash
                case serverTimestampMs
                case data
            }
            
            public let namespace: Network.StorageServer.Namespace
            public let serverHash: String
            public let serverTimestampMs: Int64
            public let data: Data
            
            public init(
                namespace: Network.StorageServer.Namespace,
                serverHash: String,
                serverTimestampMs: Int64,
                data: Data
            ) {
                self.namespace = namespace
                self.serverHash = serverHash
                self.serverTimestampMs = serverTimestampMs
                self.data = data
            }
        }
        
        public let messages: [MessageInfo]
        
        public init(messages: [ProcessedMessage]) {
            self.messages = messages
                .compactMap { processedMessage -> MessageInfo? in
                    switch processedMessage {
                        case .standard: return nil
                        case .config(_, let namespace, let serverHash, let serverTimestampMs, let data, _):
                            return MessageInfo(
                                namespace: namespace,
                                serverHash: serverHash,
                                serverTimestampMs: serverTimestampMs,
                                data: data
                            )
                    }
            }
        }
    }
}

// Copyright © 2023 Rangeproof Pty Ltd. All rights reserved.

import Foundation
import SessionUtilitiesKit
import SessionNetworkingKit

public final class LibSessionMessage: Message, NotProtoConvertible {
    private enum CodingKeys: String, CodingKey {
        case ciphertext
        case serverTimestampMs
        case groupAccess
    }

    public var ciphertext: Data

    /// The timestamp (ms) at which the message was stored on the swarm. Used to reject stale/replayed control messages
    /// (eg. a `groupKicked` message which predates the user's current group membership). Optional as it's only populated
    /// for messages received from a swarm origin - when `nil` any freshness check fails-safe (ie. proceeds as if fresh)
    public var serverTimestampMs: Int64?

    /// Whether the poll which fetched this message could still read the group. A `groupKicked` message needs this when
    /// the user holds no group keys, and it is `unknown` for a message which did not come from a group poll
    public var groupAccess: GroupAccess = .unknown
    
    // MARK: - Validation
    
    public override func validateMessage(isSending: Bool) throws {
        try super.validateMessage(isSending: isSending)
        
        if ciphertext.isEmpty { throw MessageError.missingRequiredField("ciphertext") }
    }

    // MARK: - Initialization
    
    internal init(ciphertext: Data, sender: String? = nil) {
        self.ciphertext = ciphertext
        
        super.init(sender: sender)
    }
    
    // MARK: - Codable
    
    required init(from decoder: Decoder) throws {
        let container: KeyedDecodingContainer<CodingKeys> = try decoder.container(keyedBy: CodingKeys.self)
        
        ciphertext = try container.decode(Data.self, forKey: .ciphertext)
        serverTimestampMs = try container.decodeIfPresent(Int64.self, forKey: .serverTimestampMs)
        groupAccess = (try container.decodeIfPresent(GroupAccess.self, forKey: .groupAccess) ?? .unknown)

        try super.init(from: decoder)
    }
    
    public override func encode(to encoder: Encoder) throws {
        try super.encode(to: encoder)
        
        var container: KeyedEncodingContainer<CodingKeys> = encoder.container(keyedBy: CodingKeys.self)
        
        try container.encode(ciphertext, forKey: .ciphertext)
        try container.encodeIfPresent(serverTimestampMs, forKey: .serverTimestampMs)
        try container.encode(groupAccess, forKey: .groupAccess)
    }
}

// MARK: - Group access

public extension LibSessionMessage {
    /// This is whether the storage server still lets the user read a group, as shown by the group's config namespaces in
    /// a single poll.
    ///
    /// The storage server refuses a revoked member's signature on the group's config namespaces while still serving the
    /// revoked namespace which carries the `groupKicked` message, so a refusal shows that the kick is current
    enum GroupAccess: String, Codable, Sendable {
        case granted
        case revoked
        case unknown
    }

    /// The time after a `groupKicked` message is stored during which a successful read of the group doesn't show that the
    /// kick is stale
    static let revocationGracePeriodMs: Int64 = (5 * 60 * 1000)

    enum GroupKickedDecision: Equatable {
        case apply
        case ignore

        /// The kick can't be judged until a poll shows whether the user can still read the group
        case hold
    }
}

// MARK: - Message types

public extension LibSessionMessage {
    // MARK: - groupKicked
    
    static func groupKicked(memberId: String, groupKeysGen: Int) throws -> (SessionId, Data) {
        guard
            let sessionId: SessionId = try? SessionId(from: memberId),
            let groupKeysGenData: Data = "\(groupKeysGen)".data(using: .ascii)
        else { throw MessageError.invalidMessage("Unable to generate group kicked message") }
        
        return (sessionId, Data(sessionId.publicKey.appending(contentsOf: Array(groupKeysGenData))))
    }
    
    static func groupKicked(plaintext: Data) throws -> (memberId: SessionId, groupKeysGen: Int) {
        /// Count of the sessionId excluding the prefix
        let pubkeyBytesCount: Int = (SessionId.byteCount - 1)
        
        guard
            plaintext.count > pubkeyBytesCount,
            let currentGenString: String = String(
                data: Data(plaintext[pubkeyBytesCount...]),
                encoding: .ascii
            ),
            let currentGen: Int = Int(currentGenString, radix: 10)
        else { throw MessageError.decodingFailed }
        
        return (SessionId(.standard, publicKey: Array(plaintext[0..<pubkeyBytesCount])), currentGen)
    }
    
    /// Throws `MessageError.ignorableMessage` unless the `groupKicked` message should be applied.
    ///
    /// A kick which has to be held is ignored here, because only the poller can hold one: it does so by not storing the
    /// revoked namespace's cursor, so that the next poll fetches the kick again
    static func validateGroupKickedMessage(
        plaintext: Data,
        userSessionId: SessionId,
        groupSessionId: SessionId,
        serverTimestampMs: Int64?,
        groupAccess: GroupAccess,
        using dependencies: Dependencies
    ) throws {
        let decision: GroupKickedDecision = try groupKickedDecision(
            plaintext: plaintext,
            userSessionId: userSessionId,
            groupSessionId: groupSessionId,
            serverTimestampMs: serverTimestampMs,
            groupAccess: groupAccess,
            using: dependencies
        )

        guard decision == .apply else { throw MessageError.ignorableMessage }
    }

    static func groupKickedDecision(
        plaintext: Data,
        userSessionId: SessionId,
        groupSessionId: SessionId,
        serverTimestampMs: Int64?,
        groupAccess: GroupAccess,
        using dependencies: Dependencies
    ) throws -> GroupKickedDecision {
        guard let (memberId, keysGen): (SessionId, Int) = try? LibSessionMessage.groupKicked(plaintext: plaintext) else {
            throw MessageError.invalidMessage("Could not process as group kicked message")
        }

        guard
            let currentKeysGen: Int = try? LibSession.currentGeneration(
                groupSessionId: groupSessionId,
                using: dependencies
            ),
            memberId == userSessionId
        else { return .ignore }

        /// A kick stays in the swarm for its full TTL, so it is fetched again after the user is re-invited. The kick is only
        /// stored in the admin-only `revokedRetrievableGroupMessages` namespace, so its swarm timestamp can be trusted, and a
        /// kick stored before the stored `joinedAt` can only belong to an earlier membership.
        ///
        /// The kick is only treated as stale when both timestamps are known, because failing to apply a genuine kick leaves
        /// an ex-member stuck in a group they can no longer read
        let joinedAtMs: Int64? = dependencies
            .mutate(cache: .libSession) { cache in
                cache.groupInfo(for: [groupSessionId.hexString]).first.flatMap { $0 }?.joinedAt
            }
            .map { Int64($0 * 1000) }
        let storedBeforeJoining: Bool = {
            guard
                let joinedAtMs: Int64 = joinedAtMs,
                let serverTimestampMs: Int64 = serverTimestampMs,
                joinedAtMs > 0,
                serverTimestampMs > 0
            else { return false }

            return (serverTimestampMs < joinedAtMs)
        }()

        /// With no keys the current generation reads as 0, which every kick passes, including one from a membership that a
        /// later invitation replaced. Waiting for keys would not help, because a member who is still revoked never receives
        /// any, so whether the storage server still lets the user read the group decides instead
        guard (try? LibSession.numKeys(groupSessionId: groupSessionId, using: dependencies)) != 0 else {
            guard groupAccess != .revoked else { return .apply }
            guard !storedBeforeJoining else { return .ignore }
            guard groupAccess == .granted else { return .hold }

            /// A successful read doesn't prove that a recent kick is stale, because the node which was polled may not have the
            /// revocation yet: a revocation takes time to reach every node in the swarm, and some clients store the kick before
            /// they revoke the member. A recent kick is held so that a later poll, which is normally sent to a different node,
            /// can see the revocation. The hold is limited because a kick which is still readable past this point is stale, and
            /// holding it longer would only fetch it again on every poll
            guard let serverTimestampMs: Int64 = serverTimestampMs else { return .ignore }

            let nowMs: Int64 = dependencies.networkOffsetTimestampMs()

            return ((nowMs - serverTimestampMs) < LibSessionMessage.revocationGracePeriodMs ? .hold : .ignore)
        }

        guard keysGen >= currentKeysGen, !storedBeforeJoining else { return .ignore }

        return .apply
    }
}

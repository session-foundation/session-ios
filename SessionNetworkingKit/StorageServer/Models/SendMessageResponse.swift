// Copyright © 2022 Rangeproof Pty Ltd. All rights reserved.

import Foundation
import SessionUtilitiesKit

extension Network.StorageServer {
    public final class SendMessagesResponse: BaseRecursiveResponse<SendMessagesResponse.SwarmItem> {
        private enum CodingKeys: String, CodingKey {
            case hash
            case swarm
        }
        
        public let hash: String

        /// Returns the hash that every node returned for this store, or `nil` if no node returned one or the nodes disagree.
        ///
        /// The hashes compared are the one at the top of the response and the one from each node in `swarm` that did not
        /// fail. An empty hash counts as no hash.
        public var hashReturnedByEveryNode: String? {
            let hashes: Set<String> = Set([hash] + swarm.values.filter { !$0.failed }.compactMap { $0.hash })
                .subtracting([""])

            return (hashes.count == 1 ? hashes.first : nil)
        }

        // MARK: - Initialization
        
        internal init(
            hash: String,
            swarm: [String: SwarmItem],
            hardFork: [Int],
            timeOffset: Int64
        ) {
            self.hash = hash
            
            super.init(
                swarm: swarm,
                hardFork: hardFork,
                timeOffset: timeOffset
            )
        }
        
        required init(from decoder: Decoder) throws {
            let container: KeyedDecodingContainer<CodingKeys> = try decoder.container(keyedBy: CodingKeys.self)
            
            hash = try container.decode(String.self, forKey: .hash)
            
            try super.init(from: decoder)
        }
        
        public override func encode(to encoder: any Encoder) throws {
            var container: KeyedEncodingContainer<CodingKeys> = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(hash, forKey: .hash)
            
            try super.encode(to: encoder)
        }
    }
}

// MARK: - SwarmItem

public extension Network.StorageServer.SendMessagesResponse {
    class SwarmItem: Network.StorageServer.BaseSwarmItem {
        private enum CodingKeys: String, CodingKey {
            case hash
            case already
        }
        
        public let hash: String?
        
        /// `true` if a message with this hash was already stored
        ///
        /// **Note:** The `hash` is still included and signed even if this occurs
        public let already: Bool
        
        // MARK: - Initialization
        
        required init(from decoder: Decoder) throws {
            let container: KeyedDecodingContainer<CodingKeys> = try decoder.container(keyedBy: CodingKeys.self)
            
            hash = try container.decodeIfPresent(String.self, forKey: .hash)
            already = ((try? container.decode(Bool.self, forKey: .already)) ?? false)
            
            try super.init(from: decoder)
        }
        
        public override func encode(to encoder: any Encoder) throws {
            var container: KeyedEncodingContainer<CodingKeys> = encoder.container(keyedBy: CodingKeys.self)
            try container.encodeIfPresent(hash, forKey: .hash)
            try container.encode(already, forKey: .already)
            
            try super.encode(to: encoder)
        }
    }
}

// MARK: - ValidatableResponse

extension Network.StorageServer.SendMessagesResponse: ValidatableResponse {
    typealias ValidationData = Void
    typealias ValidationResponse = Bool
    
    /// Half of the responses in the swarm must be valid
    internal static var requiredSuccessfulResponses: Int { -2 }
    
    internal func validResultMap(
        swarmPublicKey: String,
        validationData: Void,
        using dependencies: Dependencies
    ) throws -> [String: Bool] {
        let validationMap: [String: Bool] = swarm.reduce(into: [:]) { result, next in
            guard
                !next.value.failed,
                let signatureBase64: String = next.value.signatureBase64,
                let encodedSignature: Data = Data(base64Encoded: signatureBase64),
                let hash: String = next.value.hash
            else {
                result[next.key] = false
                
                if let reason: String = next.value.reason, let statusCode: Int = next.value.code {
                    Log.warn(.validator(self), "Couldn't store message on: \(next.key) due to error: \(reason) (\(statusCode)).")
                }
                else {
                    Log.warn(.validator(self), "Couldn't store message on: \(next.key).")
                }
                return
            }
            
            /// Signature of `hash` signed by the node's ed25519 pubkey
            let verificationBytes: [UInt8] = hash.bytes
            
            result[next.key] = dependencies[singleton: .crypto].verify(
                .signature(
                    message: verificationBytes,
                    publicKey: Data(hex: next.key).bytes,
                    signature: encodedSignature.bytes
                )
            )
        }
        
        return try Self.validated(map: validationMap)
    }
}

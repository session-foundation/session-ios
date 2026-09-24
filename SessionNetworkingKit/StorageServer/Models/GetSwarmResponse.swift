// Copyright © 2026 Session Technology Foundation. All rights reserved.

import Foundation

public extension Network.StorageServer {
    /// A storage server's answer to `get_swarm`: the members of a pubkey's swarm as that node currently sees them
    ///
    /// The server leaves out any member it has no contact details for, so this can be shorter than the swarm itself
    class GetSwarmResponse: BaseResponse {
        enum CodingKeys: String, CodingKey {
            case snodes
        }

        struct Member: Codable {
            enum CodingKeys: String, CodingKey {
                case ed25519PubkeyHex = "pubkey_ed25519"
            }

            let ed25519PubkeyHex: String
        }

        let snodes: [Member]

        // MARK: - Initialization

        required init(from decoder: Decoder) throws {
            let container: KeyedDecodingContainer<CodingKeys> = try decoder.container(keyedBy: CodingKeys.self)

            snodes = try container.decode([Member].self, forKey: .snodes)

            try super.init(from: decoder)
        }

        public override func encode(to encoder: any Encoder) throws {
            var container: KeyedEncodingContainer<CodingKeys> = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(snodes, forKey: .snodes)

            try super.encode(to: encoder)
        }
    }
}

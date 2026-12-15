// Copyright © 2025 Rangeproof Pty Ltd. All rights reserved.
//
// stringlint:disable

import Foundation
import Combine
import SessionUtil
import SessionUtilitiesKit

// MARK: - Log.Category

public extension Log.Category {
    static let sessionPro: Log.Category = .create("SessionPro", defaultLevel: .info)
}

public extension Network.SessionPro {
    /// Generate a pro proof for the provided `rotatingKeyPair`.
    ///
    /// Redemption is implicit: the Pro backend binds the account's unbound payments on any master-signed
    /// request, so after a purchase the client simply requests a proof here (there's no `/add_pro_payment`).
    ///
    /// **Note:** If the user doesn't currently have an active Session Pro subscription (and no in-flight
    /// payment to bind) then this will return an error.
    static func generateProProof(
        masterKeyPair: KeyPair,
        rotatingKeyPair: KeyPair,
        using dependencies: Dependencies
    ) throws -> Network.PreparedRequest<GenerateProProofResponse> {
        let masterPrivateKey: [UInt8] = masterKeyPair.secretKey
        let rotatingPrivateKey: [UInt8] = rotatingKeyPair.secretKey
        let timestampSeconds: Int64 = Int64(dependencies.networkOffsetTimestampMs() / 1000)
        let proRequest: ProRequest = try ProRequest {
            session_pro_backend_generate_pro_proof_request_build(
                masterPrivateKey,
                masterPrivateKey.count,
                rotatingPrivateKey,
                rotatingPrivateKey.count,
                timestampSeconds
            )
        }

        return try Network.PreparedRequest(
            request: try Request<Data, Endpoint>(
                method: .post,
                endpoint: proRequest.endpoint,
                headers: [.contentType: proRequest.contentType],
                body: proRequest.body,
                using: dependencies
            ),
            responseType: Data.self,
            using: dependencies
        )
        .map { _, data in GenerateProProofResponse(parsing: data) }
    }

    static func getProStatus(
        masterKeyPair: KeyPair,
        using dependencies: Dependencies
    ) throws -> Network.PreparedRequest<GetProStatusResponse> {
        let masterPrivateKey: [UInt8] = masterKeyPair.secretKey
        let timestampSeconds: Int64 = Int64(dependencies.networkOffsetTimestampMs() / 1000)
        let proRequest: ProRequest = try ProRequest {
            session_pro_backend_get_pro_status_request_build(
                masterPrivateKey,
                masterPrivateKey.count,
                timestampSeconds
            )
        }

        return try Network.PreparedRequest(
            request: try Request<Data, Endpoint>(
                method: .post,
                endpoint: proRequest.endpoint,
                headers: [.contentType: proRequest.contentType],
                body: proRequest.body,
                overallTimeout: Network.defaultTimeout,
                using: dependencies
            ),
            responseType: Data.self,
            using: dependencies
        )
        .map { _, data in GetProStatusResponse(parsing: data) }
    }

    /// Fetches the newest page of the account's payment history, newest first.
    static func getPaymentDetails(
        masterKeyPair: KeyPair,
        limit: UInt32,
        using dependencies: Dependencies
    ) throws -> Network.PreparedRequest<GetPaymentDetailsResponse> {
        let masterPrivateKey: [UInt8] = masterKeyPair.secretKey
        let timestampSeconds: Int64 = Int64(dependencies.networkOffsetTimestampMs() / 1000)
        let proRequest: ProRequest = try ProRequest {
            session_pro_backend_get_payment_details_request_build(
                masterPrivateKey,
                masterPrivateKey.count,
                timestampSeconds,
                limit,
                nil
            )
        }

        return try Network.PreparedRequest(
            request: try Request<Data, Endpoint>(
                method: .post,
                endpoint: proRequest.endpoint,
                headers: [.contentType: proRequest.contentType],
                body: proRequest.body,
                overallTimeout: Network.defaultTimeout,
                using: dependencies
            ),
            responseType: Data.self,
            using: dependencies
        )
        .map { _, data in GetPaymentDetailsResponse(parsing: data) }
    }

    static func getProRevocations(
        ticket: Int64,
        using dependencies: Dependencies
    ) throws -> Network.PreparedRequest<GetProRevocationsResponse> {
        let proRequest: ProRequest = try ProRequest {
            session_pro_backend_get_pro_revocations_request_build(ticket)
        }

        return try Network.PreparedRequest(
            request: try Request<Data, Endpoint>(
                method: .post,
                endpoint: proRequest.endpoint,
                headers: [.contentType: proRequest.contentType],
                body: proRequest.body,
                using: dependencies
            ),
            responseType: Data.self,
            using: dependencies
        )
        .map { _, data in GetProRevocationsResponse(parsing: data) }
    }
}

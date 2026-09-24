// Copyright © 2026 Session Technology Foundation. All rights reserved.

import Foundation
import SessionUtilitiesKit
import TestUtilities

import Quick
import Nimble

@testable import SessionNetworkingKit

class UpdateExpiryRequestSpec: AsyncSpec {
    override class func spec() {
        // MARK: Configuration

        @TestState var authMethod: AuthenticationMethod! = TestAuthentication()

        // MARK: - the signature
        describe("the signature") {
            // MARK: -- covers the shorten/extend flag
            it("covers the shorten/extend flag") {
                /// The server signs over `("expire" || ShortenOrExtend || expiry || messages...)`, so the flag has to be
                /// part of the signed material or the request is rejected once it's actually sent
                let base: [UInt8] = Network.StorageServer.UpdateExpiryRequest(
                    messageHashes: ["H1"],
                    expiryMs: 1,
                    authMethod: authMethod
                ).verificationBytes
                let extend: [UInt8] = Network.StorageServer.UpdateExpiryRequest(
                    messageHashes: ["H1"],
                    expiryMs: 1,
                    extend: true,
                    authMethod: authMethod
                ).verificationBytes
                let shorten: [UInt8] = Network.StorageServer.UpdateExpiryRequest(
                    messageHashes: ["H1"],
                    expiryMs: 1,
                    shorten: true,
                    authMethod: authMethod
                ).verificationBytes

                expect(extend).toNot(equal(base))
                expect(shorten).toNot(equal(base))
                expect(extend).toNot(equal(shorten))
                expect(String(decoding: extend)).to(contain("extend"))
                expect(String(decoding: shorten)).to(contain("shorten"))
            }
        }
    }
}

// MARK: - Convenience

/// Signs with a fixed value - this spec is about the bytes being signed, not about the signature itself
///
/// Note: `Authentication.standard` lives in `SessionMessagingKit`, which this target can't see
private struct TestAuthentication: AuthenticationMethod {
    var info: Authentication.Info {
        .standard(
            sessionId: SessionId(.standard, hex: TestConstants.publicKey),
            ed25519PublicKey: Array(Data(hex: TestConstants.edPublicKey))
        )
    }

    func generateSignature(
        with verificationBytes: [UInt8],
        using dependencies: Dependencies
    ) throws -> Authentication.Signature {
        return .standard(signature: Array("TestSignature".data(using: .utf8)!))
    }
}

private func String(decoding bytes: [UInt8]) -> String {
    return (Swift.String(data: Data(bytes), encoding: .utf8) ?? "")
}

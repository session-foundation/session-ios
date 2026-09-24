// Copyright © 2026 Session Technology Foundation. All rights reserved.

import Foundation
import SessionUtilitiesKit
import TestUtilities

import Quick
import Nimble

@testable import SessionNetworkingKit

/// Covers the config expiry detection rule itself; the guards and the recovery action are covered by `ConfigRecoverySpec` in
/// `SessionMessagingKitTests`
///
/// These tests exist because the detection logic is implemented independently on iOS, Android and Desktop rather than being
/// shared in `libSession`, so they are the only thing keeping the three consistent. Do not relax one to make it pass.
class ConfigExpiryDetectionSpec: AsyncSpec {
    override class func spec() {
        typealias Detection = Network.StorageServer.ConfigExpiryDetection
        typealias Result = Network.StorageServer.UpdateExpiryResponseResult

        // MARK: Configuration

        let h1: String = "H1"
        let h2: String = "H2"
        let expiry: UInt64 = 1234567890

        @TestState var dependencies: TestDependencies! = TestDependencies()
        @TestState var mockCrypto: MockCrypto! = .create(using: dependencies)

        beforeEach {
            dependencies.set(singleton: .crypto, to: mockCrypto)
        }

        /// An eligible sub-response which updated `updated` and still holds `unchanged`
        func node(updated: [String] = [], unchanged: [String] = []) -> Result {
            return Result(
                changed: updated.reduce(into: [:]) { result, hash in result[hash] = expiry },
                unchanged: unchanged.reduce(into: [:]) { result, hash in result[hash] = expiry },
                didError: false,
                hasUnchangedInfo: true
            )
        }

        /// A sub-response carrying `failed: true` which still reported what it holds
        ///
        /// `hasUnchangedInfo` is `true` deliberately, and the tests below depend on it. A node that failed *and* omitted
        /// `unchanged` is excluded by either half of the eligibility check, so a fixture in that shape cannot tell the two
        /// halves apart - the failed-check could be deleted outright and every test here would still pass. Giving it the
        /// `unchanged` key leaves *being failed* as the only reason to exclude it.
        ///
        /// The shape is real on the wire: a service node can report `failed` while still carrying `unchanged`, and reading such
        /// a node as usable makes its empty arrays authoritative - every requested hash reported missing, which authorises
        /// re-storing configs the swarm still holds and then deleting its older copies.
        ///
        /// Note: iOS's own `validResultMap` currently flattens any failure to `hasUnchangedInfo: false`, so this exact
        /// combination cannot arrive through that path today. `detect` is a pure function whose contract has to hold for every
        /// input its type admits, and the failed-check is what protects it if that flattening is ever relaxed
        func failedNode() -> Result {
            return Result(changed: [:], unchanged: [:], didError: true, hasUnchangedInfo: true)
        }

        /// An eligible sub-response which omitted the `unchanged` key entirely
        func nodeWithNoUnchangedKey(updated: [String]) -> Result {
            return Result(
                changed: updated.reduce(into: [:]) { result, hash in result[hash] = expiry },
                unchanged: [:],
                didError: false,
                hasUnchangedInfo: false
            )
        }

        // MARK: - ConfigExpiryDetection
        describe("ConfigExpiryDetection") {
            // MARK: -- when checking the detection rule
            context("when checking the detection rule") {
                // MARK: ---- reports nothing missing when every hash was updated
                it("reports nothing missing when every hash was updated") {
                    let result: Detection = Detection.detect(
                        requestedHashes: [h1, h2],
                        extendWasRequested: true,
                        resultMap: ["A": node(updated: [h1, h2])]
                    )

                    expect(result).to(equal(.checked(missingHashes: [])))
                }

                // MARK: ---- treats an unchanged hash as present
                it("treats an unchanged hash as present") {
                    let result: Detection = Detection.detect(
                        requestedHashes: [h1, h2],
                        extendWasRequested: true,
                        resultMap: ["A": node(updated: [h1], unchanged: [h2])]
                    )

                    expect(result).to(equal(.checked(missingHashes: [])))
                }

                // MARK: ---- marks a hash missing when it is in neither array
                it("marks a hash missing when it is in neither array") {
                    let result: Detection = Detection.detect(
                        requestedHashes: [h1, h2],
                        extendWasRequested: true,
                        resultMap: ["A": node(updated: [h1])]
                    )

                    expect(result).to(equal(.checked(missingHashes: [h2])))
                }

                // MARK: ---- treats one eligible node reporting absence as sufficient
                it("treats one eligible node reporting absence as sufficient") {
                    let result: Detection = Detection.detect(
                        requestedHashes: [h1, h2],
                        extendWasRequested: true,
                        resultMap: [
                            "A": node(updated: [h1]),
                            "B": node(updated: [h1, h2])
                        ]
                    )

                    expect(result).to(equal(.checked(missingHashes: [h2])))
                }

                // MARK: ---- excludes a failed node rather than reading it as absence
                it("excludes a failed node rather than reading it as absence") {
                    let result: Detection = Detection.detect(
                        requestedHashes: [h1, h2],
                        extendWasRequested: true,
                        resultMap: [
                            "A": node(updated: [h1, h2]),
                            "B": failedNode()
                        ]
                    )

                    expect(result).to(equal(.checked(missingHashes: [])))
                }

                // MARK: ---- is inconclusive when every node failed
                it("is inconclusive when every node failed") {
                    let result: Detection = Detection.detect(
                        requestedHashes: [h1, h2],
                        extendWasRequested: true,
                        resultMap: [
                            "A": failedNode(),
                            "B": failedNode()
                        ]
                    )

                    expect(result).to(equal(.inconclusive))
                    expect(result.missingHashes).to(beEmpty())
                }

                // MARK: ---- marks every hash missing when a node holds none of them
                it("marks every hash missing when a node holds none of them") {
                    let result: Detection = Detection.detect(
                        requestedHashes: [h1, h2],
                        extendWasRequested: true,
                        resultMap: ["A": node()]
                    )

                    expect(result).to(equal(.checked(missingHashes: [h1, h2])))
                }

                // MARK: ---- refuses to detect when the request didn't set extend
                it("refuses to detect when the request didn't set extend") {
                    /// The sub-response is deliberately READABLE, which the real one would not be. A server that never saw
                    /// `extend` omits `unchanged`, so the production shape satisfies *two* sufficient causes at once - the
                    /// request flag and the absent key - and a fixture carrying both passes with either guard deleted. It would
                    /// then be testing the absent-key case under this test's name.
                    ///
                    /// Handing it a response that *could* be read isolates the claim: we refuse because we never asked, not
                    /// because the answer was unusable
                    let result: Detection = Detection.detect(
                        requestedHashes: [h1, h2],
                        extendWasRequested: false,
                        resultMap: ["A": node(updated: [h1])]
                    )

                    expect(result).to(equal(.unavailable))
                    expect(result.missingHashes).to(beEmpty())
                }

                // MARK: ---- refuses to detect when the response omitted unchanged despite extend
                it("refuses to detect when the response omitted unchanged despite extend") {
                    /// The same verdict as the test above, reached by the other route. That one arrives via the request
                    /// flag - we know we never asked for `unchanged`, so we know the answer can't contain it. This one
                    /// arrives via the response key - we did ask, and the node didn't supply it anyway. A parser branching
                    /// only on the flag passes that test and fails this; one branching only on the key does the reverse, so
                    /// neither covers the other.
                    ///
                    /// The route matters because the second case is the one that happens in production without anyone changing
                    /// the request: the server silently forces extend-only semantics on a group *member* (whose subaccount lacks
                    /// `Delete`) and omits `unchanged` while our request still says `extend: true`
                    let result: Detection = Detection.detect(
                        requestedHashes: [h1, h2],
                        extendWasRequested: true,
                        resultMap: ["A": nodeWithNoUnchangedKey(updated: [h1])]
                    )

                    /// An absent key means "this response can't answer", never "nothing else is held" - the inverted reading
                    /// reports every config gone and re-stores the lot, which is why both halves are asserted
                    expect(result).to(equal(.unavailable))
                    expect(result.missingHashes).to(beEmpty())
                    expect(result.missingHashes).toNot(contain(h2))
                }

                // MARK: ---- evaluates each part of a multipart config independently
                it("evaluates each part of a multipart config independently") {
                    let result: Detection = Detection.detect(
                        requestedHashes: ["P1", "P2", "P3"],
                        extendWasRequested: true,
                        resultMap: ["A": node(updated: ["P1", "P3"])]
                    )

                    /// Only the absent part is missing - and since a config is only healthy when all of its parts are
                    /// present, this config is not healthy
                    expect(result).to(equal(.checked(missingHashes: ["P2"])))
                }

                // MARK: ---- is silent when the device holds no active hashes
                it("is silent when the device holds no active hashes") {
                    /// With no active hashes no expire sub-request is sent at all, so there is no response to interpret, and
                    /// the closest `detect` can be asked is with an empty hash list - which must not come back as a conclusive
                    /// "nothing is missing".
                    ///
                    /// The swarm is deliberately NOT empty. Asking with no hashes *and* no sub-responses satisfies two
                    /// sufficient causes - the empty ask and the absence of any usable answer - so that fixture returns
                    /// `inconclusive` with the empty-ask guard deleted, and would be testing the swarm instead of the ask. A
                    /// readable node isolates it
                    expect(Detection.detect(requestedHashes: [], extendWasRequested: true, resultMap: ["A": node(updated: [h1])]))
                        .to(equal(.inconclusive))

                    /// The authority for that case is the existing "no config messages in the first poll" check, which this
                    /// detection deliberately does not replace
                }

                // MARK: ---- treats an empty unchanged as a valid answer
                it("treats an empty unchanged as a valid answer") {
                    /// The distinction the extend-not-set test relies on, from the other side: with `extend` set the server
                    /// always assigns the key, serialising as `{}` when nothing was unchanged. So `unchanged: {}` is a
                    /// snode positively saying "I hold none of the rest", and conflating it with an absent key would
                    /// silently disable recovery in exactly the total-loss case this feature exists for
                    let present: Detection = Detection.detect(
                        requestedHashes: [h1, h2],
                        extendWasRequested: true,
                        resultMap: ["A": node()]
                    )
                    let absent: Detection = Detection.detect(
                        requestedHashes: [h1, h2],
                        extendWasRequested: true,
                        resultMap: ["A": nodeWithNoUnchangedKey(updated: [])]
                    )

                    expect(present).to(equal(.checked(missingHashes: [h1, h2])))
                    expect(absent).to(equal(.unavailable))
                }
            }

            // MARK: -- when the unchanged key is absent
            context("when the unchanged key is absent") {
                /// Note: The single-node case is the absent-unchanged test above; what is covered here is the *mixed* case,
                /// which is a different claim. Naming them apart matters - stated as two prose descriptions they read as
                /// duplicates, and one of a genuine pair gets deleted
                ///
                // MARK: ---- still detects from the nodes which did report it
                it("still detects from the nodes which did report it") {
                    let result: Detection = Detection.detect(
                        requestedHashes: [h1, h2],
                        extendWasRequested: true,
                        resultMap: [
                            "A": nodeWithNoUnchangedKey(updated: [h1]),
                            "B": node(updated: [h1])
                        ]
                    )

                    expect(result).to(equal(.checked(missingHashes: [h2])))
                }
            }

            // MARK: -- when there is nothing to check
            context("when there is nothing to check") {
                // MARK: ---- is inconclusive for an empty hash list
                it("is inconclusive for an empty hash list") {
                    /// Asking about nothing answers nothing - reporting this as a conclusive "nothing missing" would let it
                    /// override the separate check that actually covers a device holding no config hashes
                    let result: Detection = Detection.detect(
                        requestedHashes: [],
                        extendWasRequested: true,
                        resultMap: ["A": node()]
                    )

                    expect(result).to(equal(.inconclusive))
                }

                // MARK: ---- is inconclusive for an empty swarm
                it("is inconclusive for an empty swarm") {
                    let result: Detection = Detection.detect(
                        requestedHashes: [h1],
                        extendWasRequested: true,
                        resultMap: [:]
                    )

                    expect(result).to(equal(.inconclusive))
                }
            }
        }

        // MARK: - an UpdateExpiryResponse SwarmItem
        describe("an UpdateExpiryResponse SwarmItem") {
            // MARK: -- when decoding
            context("when decoding") {
                // MARK: ---- distinguishes an absent unchanged key from an empty one
                it("distinguishes an absent unchanged key from an empty one") {
                    /// This distinction is the whole basis of the rule above - the storage server only emits `unchanged`
                    /// when the request set `extend` or `shorten`, so defaulting an absent key to `[:]` would make every
                    /// hash it didn't happen to update look expired
                    let withoutKey: Data = "{\"updated\":[\"H1\"],\"expiry\":1}".data(using: .utf8)!
                    let withEmptyKey: Data = "{\"updated\":[\"H1\"],\"unchanged\":{},\"expiry\":1}".data(using: .utf8)!

                    let decodedWithoutKey = try? JSONDecoder()
                        .decode(Network.StorageServer.UpdateExpiryResponse.SwarmItem.self, from: withoutKey)
                    let decodedWithEmptyKey = try? JSONDecoder()
                        .decode(Network.StorageServer.UpdateExpiryResponse.SwarmItem.self, from: withEmptyKey)

                    expect(decodedWithoutKey?.unchanged).to(beNil())
                    expect(decodedWithEmptyKey?.unchanged).to(equal([:]))
                }

                // MARK: ---- decodes the unchanged hashes and their expiries
                it("decodes the unchanged hashes and their expiries") {
                    let jsonData: Data = "{\"updated\":[\"H1\"],\"unchanged\":{\"H2\":99},\"expiry\":1}"
                        .data(using: .utf8)!
                    let decoded = try? JSONDecoder()
                        .decode(Network.StorageServer.UpdateExpiryResponse.SwarmItem.self, from: jsonData)

                    expect(decoded?.updated).to(equal(["H1"]))
                    expect(decoded?.unchanged).to(equal(["H2": 99]))
                }
            }
        }

        // MARK: - a mixed UpdateExpiryResponse
        ///
        /// This layer, not `detect`, is where iOS decides what counts as an answer. `detect` receives a `resultMap` in
        /// which every unusable sub-response has already collapsed into `didError`, so a mixed-readability test written
        /// against `detect` is the failed-node test under another name. The distinction lives in `validResultMap`, so the
        /// case is asserted from the wire response down
        describe("a mixed UpdateExpiryResponse") {
            /// The swarm keys have to be hex - the validator feeds them to `Data(hex:)` to check each node's signature
            let readableNode: String = String(repeating: "a", count: 64)
            let unreadableNode: String = String(repeating: "b", count: 64)
            let failedNode: String = String(repeating: "c", count: 64)

            /// One node we can validate and two we cannot, one down each route, in a single response
            ///
            /// The unreadable node is missing its signature: it arrived, it claims nothing went wrong, and we still cannot
            /// treat anything in it as an answer. The failed node is the other route - it says it failed, yet carries every
            /// field a good answer has, signature included, so the `failed` flag is the only thing that can exclude it
            let mixedResponse: Data = """
            {
                "swarm": {
                    "\(readableNode)": {
                        "updated": ["H1"],
                        "unchanged": {},
                        "expiry": 1234567890,
                        "signature": "VGVzdFNpZ25hdHVyZQ=="
                    },
                    "\(unreadableNode)": {
                        "updated": [],
                        "expiry": 1234567890
                    },
                    "\(failedNode)": {
                        "failed": true,
                        "code": 503,
                        "reason": "Service unavailable",
                        "updated": [],
                        "unchanged": {},
                        "expiry": 1234567890,
                        "signature": "VGVzdFNpZ25hdHVyZQ=="
                    }
                },
                "hf": [19, 3],
                "t": 1234567890
            }
            """.data(using: .utf8)!

            // MARK: -- when one sub-response cannot be validated and another failed
            context("when one sub-response cannot be validated and another failed") {
                beforeEach {
                    try await mockCrypto
                        .when { $0.verify(.signature(message: .any, publicKey: .any, signature: .any)) }
                        .thenReturn(true)
                }

                // MARK: ---- honours the readable node without counting the unreadable or failed one
                it("honours the readable node without counting the unreadable or failed one") {
                    /// The mixed case neither the every-node-failed test nor the refuse-to-detect tests reach: the first is
                    /// every node failing, the others a response which can't answer at all. Here one node answers and two are
                    /// noise, and every half has to hold at once - dropping the readable node's verdict disables recovery,
                    /// while counting either other node's empty arrays as absence marks every hash we asked about as gone
                    let response: Network.StorageServer.UpdateExpiryResponse = try JSONDecoder(using: dependencies)
                        .decode(Network.StorageServer.UpdateExpiryResponse.self, from: mixedResponse)
                    let resultMap: [String: Result] = try response.validResultMap(
                        swarmPublicKey: "05\(TestConstants.publicKey)",
                        validationData: [h1, h2],
                        using: dependencies
                    )

                    /// The fixture is what it claims: one usable answer and one unusable one, both still present in the map
                    ///
                    /// Retaining the unusable entry matters beyond bookkeeping - `requiredSuccessfulResponses` is `-1`, so
                    /// filtering failures out of the map instead of flagging them would drop the success ratio below 100% and
                    /// throw the *whole* response away, silently disabling detection for any swarm with one bad node
                    expect(resultMap.count).to(equal(3))
                    expect(resultMap[readableNode]?.didError).to(beFalse())
                    expect(resultMap[readableNode]?.hasUnchangedInfo).to(beTrue())
                    expect(resultMap[unreadableNode]?.didError).to(beTrue())
                    expect(resultMap[failedNode]?.didError).to(beTrue())

                    let result: Detection = Detection.detect(
                        requestedHashes: [h1, h2],
                        extendWasRequested: true,
                        resultMap: resultMap
                    )

                    /// `H2` missing comes from the readable node; `H1` not missing is what proves neither of the others was
                    /// read as absence
                    expect(result).to(equal(.checked(missingHashes: [h2])))
                    expect(result.missingHashes).toNot(contain(h1))
                }
            }
        }
    }
}

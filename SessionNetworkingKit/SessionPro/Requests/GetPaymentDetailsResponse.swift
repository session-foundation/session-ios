// Copyright © 2026 Session Technology Foundation. All rights reserved.

import Foundation
import SessionUtil
import SessionUtilitiesKit

public extension Network.SessionPro {
    /// Parsed `get_payment_details` response: one page of the account's payment history, newest first. Only the newest page
    /// is fetched, so the cursor to older pages is not kept.
    struct GetPaymentDetailsResponse: Equatable {
        public let header: ResponseHeader
        public let items: [PaymentItem]

        /// Parse the raw response bytes via libsession, like the other Pro backend responses.
        public init(parsing data: Data) {
            var result = data.withUnsafeBytes { bytes in
                session_pro_backend_get_payment_details_response_parse(
                    bytes.baseAddress?.assumingMemoryBound(to: CChar.self),
                    data.count
                )
            }
            defer { session_pro_backend_get_payment_details_response_free(&result) }

            self.header = ResponseHeader(result.header)
            self.items = {
                guard let items = result.items, result.items_count > 0 else { return [] }

                return (0..<result.items_count).map { PaymentItem(items[$0]) }
            }()
        }
    }
}

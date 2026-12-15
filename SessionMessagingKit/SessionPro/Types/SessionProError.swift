// Copyright © 2025 Rangeproof Pty Ltd. All rights reserved.
//
// stringlint:disable

public enum SessionProError: Error, CustomStringConvertible {
    case productNotFound
    case transactionNotFound
    case purchasePending
    case purchaseCancelled
    case purchaseBelongsToAnotherAccount
    case refundCancelled
    case windowSceneRequired
    case failedToShowStoreKitUI(String)
    
    case purchaseFailed(String)
    case refundFailed(String)
    case generateProProofFailed(String)
    case getProStatusFailed(String)
    case getProRevocationsFailed(String)
    
    case noLatestPaymentItem
    case refundAlreadyRequestedForLatestPayment
    case nonOriginatedLatestPayment
    
    case unhandledBehaviour
    
    public var description: String {
        switch self {
            case .productNotFound: return "The request product was not found."
            case .transactionNotFound: return "The transaction was not found."
            case .purchasePending: return "The purchase is pending."
            case .purchaseCancelled: return "The purchase was cancelled."
            case .purchaseBelongsToAnotherAccount: return "The purchase is bound to a different Session account."
            case .refundCancelled: return "The refund was cancelled."
            case .windowSceneRequired: return "A window scene is required to present the UI."
            case .failedToShowStoreKitUI(let screen): return "Failed to show StoreKit UI: \(screen)."
                
            case .purchaseFailed(let error): return "The purchase failed due to error: \(error)."
            case .refundFailed(let error): return "The refund failed due to error: \(error)."
            case .generateProProofFailed(let error): return "Failed to generate the pro proof due to error: \(error)."
            case .getProStatusFailed(let error): return "Failed to get pro status due to error: \(error)."
            case .getProRevocationsFailed(let error): return "Failed to retrieve the latest pro revocations due to error: \(error)."
                
            case .noLatestPaymentItem: return "No latest payment item."
            case .refundAlreadyRequestedForLatestPayment: return "Refund already requested for latest payment"
            case .nonOriginatedLatestPayment: return "Latest payment wasn't originated from an Apple device"
                
            case .unhandledBehaviour: return "Unhandled behaviour."
        }
    }
}
